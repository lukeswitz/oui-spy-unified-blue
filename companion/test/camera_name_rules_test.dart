// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/classify/observation.dart';
import 'package:oui_spy/core/classify/signature_engine.dart';
import 'package:oui_spy/core/classify/vendor_class.dart';

void main() {
  final engine = SignatureEngine(Signature.parseCatalog(File('assets/fieldwatch-signatures-v2.json').readAsStringSync()));
  List<String> cameraHits(String name, {RadioKind kind = RadioKind.ble}) => engine
      .match(Observation(key: 'X:1', kind: kind, mac: '5A:00:00:00:00:01', name: name))
      .where((s) => s.kind == SignatureClass.camera || s.kind == SignatureClass.surveillance)
      .map((s) => s.id)
      .toList();

  test('brand words alone and everyday names are not cameras', () {
    for (final name in [
      'eufy T9146',
      'eufy',
      'eufy Clean',
      'Wyze Scale',
      'Wyze Band',
      'Tapo_Plug_1A2B',
      'Tapo P100',
      'Carlos\'s iPhone',
      'Arlo',
      'Gestapo',
      'Vigilante',
      'quasi-proof',
      'Arbitrator',
      'Rhombus',
      'Hanwha Q.HOME',
      'Sony LiveView',
      'Nest-1A2B',
      'ONE X',
      'GO3 speaker',
    ]) {
      expect(cameraHits(name), isEmpty, reason: name);
      expect(cameraHits(name, kind: RadioKind.wifi), isEmpty, reason: name);
    }
  });

  test('documented camera names still match', () {
    for (final name in [
      'Tapo_Cam_1A2B',
      'EufyCam 2C',
      'WyzeCam v3',
      'Ring-a1b2c3',
      'Ring Setup a1b2',
      'ARLO_VMB_1234',
      'EZVIZ_D12345678',
      'X3 123456',
      'ONE RS 123456',
    ]) {
      expect(cameraHits(name, kind: RadioKind.wifi), isNotEmpty, reason: name);
    }
    expect(cameraHits('GoPro 1234'), isNotEmpty);
    expect(cameraHits('FS Ext Battery'), isNotEmpty);
  });

  test('camera maker rules match whole words only', () {
    expect(VendorClass.ruleFor('Align Engineering LLC')?.bucket, isNot('camera'));
    expect(VendorClass.ruleFor('Ring LLC')?.bucket, 'camera');
  });
}
