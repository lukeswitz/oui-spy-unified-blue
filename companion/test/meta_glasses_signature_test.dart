// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/classify/observation.dart';
import 'package:oui_spy/core/classify/signature_engine.dart';

void main() {
  final engine = SignatureEngine(Signature.parseCatalog(File('assets/fieldwatch-signatures-v2.json').readAsStringSync()));
  bool glasses(Observation o) => engine.match(o).any((s) => s.id == SignatureEngine.metaGlassesFleetId);
  Observation ble({String mac = '5A:00:00:00:00:01', String name = '', List<MfgRecord> mfg = const [], List<String> uuids = const []}) =>
      Observation(key: 'B:1', kind: RadioKind.ble, mac: mac, name: name, mfgRecords: mfg, serviceUuids: uuids);

  test('a Quest advertising only Meta IDs is not Meta glasses', () {
    expect(glasses(ble(mfg: const [MfgRecord(0x058E, '0102030405')])), isFalse);
    expect(glasses(ble(mfg: const [MfgRecord(0x01AB, '10')])), isFalse);
    expect(glasses(ble(uuids: const ['FEB8'])), isFalse);
    expect(glasses(ble(name: 'Quest 3', mfg: const [MfgRecord(0x058E, '01')])), isFalse);
  });

  test('glasses-specific evidence still matches', () {
    expect(glasses(ble(mfg: const [MfgRecord(0x0D53, '00')])), isTrue);
    expect(glasses(ble(mfg: const [MfgRecord(0x058E, '4D4554415F52425F474C415353')])), isTrue);
    expect(glasses(ble(name: 'Ray-Ban Meta 0A1B')), isTrue);
    expect(glasses(ble(name: 'RayBan Stories')), isTrue);
    expect(glasses(ble(name: 'Oakley Meta HSTN', mfg: const [MfgRecord(0x01AB, '00')])), isTrue);
  });
}
