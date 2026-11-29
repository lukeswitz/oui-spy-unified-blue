// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/ble/ble_protocol.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/classify/observation.dart';
import 'package:oui_spy/core/classify/signature_engine.dart';

List<int> _frame(List<int> mac, String model) => [BleProtocol.sysOpDeviceModel, ...mac, model.length, ...model.codeUnits];

void main() {
  test('decodes the board model frame and refuses a bad one', () {
    final m = BleProtocol.decodeDeviceModel(_frame([0x4a, 0x00, 0x00, 0x00, 0x00, 0x01], 'Watch6,1'))!;
    expect((m.mac, m.model), ('4A:00:00:00:00:01', 'Watch6,1'));
    expect(BleProtocol.decodeDeviceModel([BleProtocol.sysOpDeviceModel, 1, 2, 3, 4, 5, 6, 0]), isNull);
    expect(BleProtocol.decodeDeviceModel([..._frame([1, 2, 3, 4, 5, 6], 'Watch6,1'), 0x41]), isNull);
    expect(BleProtocol.decodeDeviceModel([0x16, ..._frame([1, 2, 3, 4, 5, 6], 'Watch6,1').skip(1)]), isNull);
  });

  test('a board-read model turns a board-heard Apple device into an Apple Watch, either order', () {
    final catalog = File(DeviceRegistry.catalogAsset).readAsStringSync();
    DeviceRegistry reg() => DeviceRegistry(engine: SignatureEngine(Signature.parseCatalog(catalog)));
    const watch = Observation(
      key: 'BLE:4A:00:00:00:00:01',
      kind: RadioKind.ble,
      mac: '4A:00:00:00:00:01',
      rssi: -50,
      lastSeenMs: 1,
      mfgRecords: [MfgRecord(0x004C, '1005031C')],
    );

    final a = reg()..ingest(watch, source: 'esp32');
    expect(a.devices.single.primaryClass, SignatureClass.phone);
    a.applyModel('4a:00:00:00:00:01', 'Watch6,1');
    final d = a.devices.single;
    expect(d.obs.gattModel, 'Watch6,1');
    expect(d.primaryClass, SignatureClass.wearable);
    expect(d.signatures.map((s) => s.id), contains('fleet-apple-watch'));
    expect((d.obs.rssi, d.obs.mfgRecords.length), (-50, 1));

    final b = reg()..applyModel('4A:00:00:00:00:01', 'Watch6,1');
    expect(b.devices, isEmpty);
    b.ingest(watch, source: 'esp32');
    expect(b.devices.single.primaryClass, SignatureClass.wearable);

    final c = reg()..ingest(watch, source: 'esp32');
    c.applyModel('4A:00:00:00:00:01', 'iPhone14,2');
    expect(c.devices.single.signatures.map((s) => s.id), contains('fleet-apple-device'));
    expect(c.devices.single.signatures.map((s) => s.id), isNot(contains('fleet-apple-watch')));
  });
}
