// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import ActivityKit
import Flutter
import UIKit

@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var liveActivityHandler: AnyObject?
  private var phoneScanChannel: PhoneScanChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    if #available(iOS 16.2, *) {
      Task {
        for _ in 0..<10 {
          await LiveActivityHandler.endAllActivitiesNow()
          if Activity<OuiSpyLiveActivityAttributes>.activities.isEmpty { break }
          try? await Task.sleep(nanoseconds: 300_000_000)
        }
      }
    }
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  override func applicationWillTerminate(_ application: UIApplication) {
    if #available(iOS 16.2, *) {
      LiveActivityHandler.endAllActivitiesBlocking()
    }
    super.applicationWillTerminate(application)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)

    // Register Live Activity platform channel
    if let messenger = engineBridge.pluginRegistry.registrar(forPlugin: "LiveActivityHandler")?.messenger() {
      registerLiveActivityChannel(messenger: messenger)
    }

    if let messenger = engineBridge.pluginRegistry.registrar(forPlugin: "PhoneScanChannel")?.messenger() {
      let handler = PhoneScanChannel()
      handler.register(with: messenger)
      phoneScanChannel = handler
    }
  }

  private func registerLiveActivityChannel(messenger: FlutterBinaryMessenger) {
    if #available(iOS 16.2, *) {
      let handler = LiveActivityHandler()
      handler.register(with: messenger)
      liveActivityHandler = handler
    } else {
      let handler = LiveActivityHandlerLegacy()
      handler.register(with: messenger)
      liveActivityHandler = handler
    }
  }
}
