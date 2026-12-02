// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/classify/observation.dart';
import 'package:oui_spy/core/classify/signature_engine.dart';
import 'package:oui_spy/core/classify/vendor_class.dart';

void main() {
  final engine = SignatureEngine(Signature.parseCatalog(File('assets/fieldwatch-signatures-v2.json').readAsStringSync()));
  List<String> ids(Observation o) => [for (final s in engine.match(o)) s.id];

  test('a renamed Meshtastic radio matches by its Meshtastic service UUID', () {
    const o = Observation(
      key: 'BLE:AC:A7:04:00:00:01',
      kind: RadioKind.ble,
      mac: 'AC:A7:04:00:00:01',
      name: 'c5ah_e190',
      serviceUuids: ['0000180f-0000-1000-8000-00805f9b34fb', '6ba1b218-15a8-461f-9fa8-5dcae273eafd'],
    );
    expect(ids(o), contains('fleet-meshtastic'));
  });

  test('the Meshtastic service matches in the uppercase form iOS reports', () {
    const o = Observation(
      key: 'BLE:02:00:00:00:00:03',
      kind: RadioKind.ble,
      mac: '02:00:00:00:00:03',
      serviceUuids: ['6BA1B218-15A8-461F-9FA8-5DCAE273EAFD'],
    );
    expect(ids(o), contains('fleet-meshtastic'));
  });

  test('another 128-bit service does not match the Meshtastic rule', () {
    const o = Observation(
      key: 'BLE:02:00:00:00:00:04',
      kind: RadioKind.ble,
      mac: '02:00:00:00:00:04',
      serviceUuids: ['6ba1b219-15a8-461f-9fa8-5dcae273eafd'],
    );
    expect(ids(o), isNot(contains('fleet-meshtastic')));
  });

  test('Heltec and RAKwireless addresses read as mesh radios', () {
    expect(VendorClass.ruleForKind('Heltec Automation', RadioKind.ble)?.bucket, 'mesh');
    expect(VendorClass.ruleForKind('shenzhen RAKwireless technology Co.,Ltd', RadioKind.ble)?.bucket, 'mesh');
  });

  test('a radio named Meshtastic still matches by name', () {
    const o = Observation(key: 'BLE:02:00:00:00:00:02', kind: RadioKind.ble, mac: '02:00:00:00:00:02', name: 'Meshtastic_1a2b');
    expect(ids(o), contains('fleet-meshtastic'));
  });
}
