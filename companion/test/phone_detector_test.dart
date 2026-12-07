// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/classify/signature_engine.dart';
import 'package:oui_spy/core/detector_evidence.dart';
import 'package:oui_spy/core/detector_signatures.dart';
import 'package:oui_spy/core/models/detection.dart';
import 'package:oui_spy/core/models/engine.dart';
import 'package:oui_spy/core/notifications/class_alerts.dart';

void main() {
  final reg = DeviceRegistry(
    engine: SignatureEngine(
      Signature.parseCatalog(File('assets/fieldwatch-signatures-v2.json').readAsStringSync()),
    ),
  );

  Detection bleAdv(String name, List<int> adv) {
    final ext = WardriveExtension(deviceName: name);
    if (adv.isNotEmpty) wardriveAdvRaw[ext] = adv;
    return Detection(
      id: 'x',
      sessionId: 's',
      nodeId: 'phone',
      macAddress: '02:00:00:00:00:01',
      engine: Engine.wardrive,
      method: 'ble_adv',
      rssi: -60,
      channel: 0,
      deviceTimestampMs: 0,
      appTimestamp: DateTime.fromMillisecondsSinceEpoch(1000),
      deviceName: name,
      wardrive: ext,
    );
  }

  const meshtasticSvc = [
    0xfd, 0xea, 0x73, 0xe2, 0xca, 0x5d, 0xa8, 0x9f, //
    0x1f, 0x46, 0xa8, 0x15, 0x18, 0xb2, 0xa1, 0x6b,
  ];

  test('phone BLE advert with the Meshtastic service is a mesh detector hit', () {
    final d = bleAdv('', [17, 0x07, ...meshtasticSvc]);
    expect(detectorHitOf(reg.explain(d), sigMesh)?.method, 'mesh');
  });

  test('phone BLE advert named Meshtastic is a mesh detector hit', () {
    expect(detectorHitOf(reg.explain(bleAdv('Meshtastic_1a2b', const [])), sigMesh)?.method, 'mesh');
  });

  test('phone hit carries what matched: Meshtastic service vs Meshtastic name', () {
    final bySvc = reg.explain(bleAdv('', [17, 0x07, ...meshtasticSvc]));
    final byName = reg.explain(bleAdv('Meshtastic_1a2b', const []));
    final svcHit = detectorHitOf(bySvc, sigMesh, evidenceOf: (s) => reg.evidenceOf(bySvc, s))!;
    final nameHit = detectorHitOf(byName, sigMesh, evidenceOf: (s) => reg.evidenceOf(byName, s))!;
    expect(svcHit.evidence & evService, evService);
    expect(svcHit.evidence & evName, 0);
    expect(nameHit.evidence, evName);
    expect(detectorEvidenceLabel(nameHit.evidence, wifi: false), 'Matched by Bluetooth name');
  });

  test('mesh hit is dropped when the Mesh detector type is off', () {
    expect(detectorHitOf(reg.explain(bleAdv('Meshtastic_1a2b', const [])), sigAll & ~sigMesh), isNull);
  });
}
