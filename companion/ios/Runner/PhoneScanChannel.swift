// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import CoreBluetooth
import Flutter
import UIKit

final class PhoneScanChannel: NSObject, FlutterStreamHandler, CBCentralManagerDelegate {
  private var central: CBCentralManager?
  private var services: [CBUUID]?
  private var sink: FlutterEventSink?
  private let lock = LockStateStream()

  func register(with messenger: FlutterBinaryMessenger) {
    FlutterMethodChannel(name: "ouispy/phone_scan", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in
        guard let self else {
          result(nil)
          return
        }
        switch call.method {
        case "startFiltered":
          let raw = (call.arguments as? [String: Any])?["services"] as? [String] ?? []
          let uuids = raw.compactMap(PhoneScanChannel.cbuuid)
          if uuids.isEmpty {
            result(false)
            return
          }
          self.services = uuids
          if self.central == nil {
            self.central = CBCentralManager(
              delegate: self, queue: nil,
              options: [CBCentralManagerOptionShowPowerAlertKey: false])
          } else {
            self.beginScan()
          }
          result(true)
        case "stop":
          self.services = nil
          if self.central?.isScanning == true { self.central?.stopScan() }
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
    FlutterEventChannel(name: "ouispy/phone_scan/results", binaryMessenger: messenger)
      .setStreamHandler(self)
    FlutterEventChannel(name: "ouispy/phone_scan/lock", binaryMessenger: messenger)
      .setStreamHandler(lock)
  }

  private static func cbuuid(_ s: String) -> CBUUID? {
    if let u = UUID(uuidString: s) { return CBUUID(nsuuid: u) }
    guard s.count == 4 || s.count == 8, s.allSatisfy(\.isHexDigit) else { return nil }
    return CBUUID(string: s)
  }

  private func beginScan() {
    guard let c = central, c.state == .poweredOn, let s = services else { return }
    c.scanForPeripherals(withServices: s, options: nil)
  }

  func centralManagerDidUpdateState(_ central: CBCentralManager) {
    beginScan()
  }

  func centralManager(
    _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
    advertisementData adv: [String: Any], rssi RSSI: NSNumber
  ) {
    guard let sink else { return }
    var m: [String: Any] = [
      "id": peripheral.identifier.uuidString,
      "rssi": RSSI.intValue,
      "name": adv[CBAdvertisementDataLocalNameKey] as? String ?? peripheral.name ?? "",
      "connectable": (adv[CBAdvertisementDataIsConnectable] as? NSNumber)?.boolValue ?? false,
    ]
    if let tx = adv[CBAdvertisementDataTxPowerLevelKey] as? NSNumber { m["tx"] = tx.intValue }
    if let d = adv[CBAdvertisementDataManufacturerDataKey] as? Data, d.count >= 2 {
      let b = [UInt8](d)
      m["mfg"] = [Int(b[0]) | (Int(b[1]) << 8): b.dropFirst(2).map { Int($0) }]
    }
    if let sd = adv[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] {
      var out: [String: [Int]] = [:]
      for (u, d) in sd { out[u.uuidString] = [UInt8](d).map { Int($0) } }
      m["svcData"] = out
    }
    let svc = (adv[CBAdvertisementDataServiceUUIDsKey] as? [CBUUID] ?? [])
      + (adv[CBAdvertisementDataOverflowServiceUUIDsKey] as? [CBUUID] ?? [])
    if !svc.isEmpty { m["svc"] = svc.map(\.uuidString) }
    sink(m)
  }

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError?
  {
    sink = events
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    sink = nil
    return nil
  }
}

final class LockStateStream: NSObject, FlutterStreamHandler {
  private var observers: [NSObjectProtocol] = []

  func onListen(withArguments arguments: Any?, eventSink events: @escaping FlutterEventSink)
    -> FlutterError?
  {
    let nc = NotificationCenter.default
    observers = [
      nc.addObserver(
        forName: UIApplication.protectedDataWillBecomeUnavailableNotification, object: nil,
        queue: .main
      ) { _ in events(true) },
      nc.addObserver(
        forName: UIApplication.protectedDataDidBecomeAvailableNotification, object: nil,
        queue: .main
      ) { _ in events(false) },
    ]
    events(!UIApplication.shared.isProtectedDataAvailable)
    return nil
  }

  func onCancel(withArguments arguments: Any?) -> FlutterError? {
    observers.forEach(NotificationCenter.default.removeObserver)
    observers = []
    return nil
  }
}
