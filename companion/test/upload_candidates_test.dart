// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/db/app_database.dart';
import 'package:oui_spy/core/export/wigle_csv.dart';
import 'package:oui_spy/core/models/engine.dart';

void main() {
  late AppDatabase db;
  setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<void> insert(String sid, String mac, {double? lat = 10}) => db.insertDetection(DetectionsCompanion(
        sessionId: drift.Value(sid),
        nodeId: const drift.Value('default'),
        macAddress: drift.Value(mac),
        engine: const drift.Value('wardrive'),
        detectionMethod: const drift.Value('ble_adv'),
        rssi: const drift.Value(-60),
        channel: const drift.Value(0),
        deviceTimestampMs: const drift.Value(0),
        appTimestamp: const drift.Value(0),
        latitude: drift.Value(lat),
        longitude: drift.Value(lat),
      ));

  bool uploadable(List<({String mac, String method, String engine, double lat, double lon})> rows) =>
      rows.any((r) => WigleCsv.isUploadableRow(
          mac: r.mac, method: r.method, engine: Engine.wardrive, latitude: r.lat, longitude: r.lon));

  test('an iPhone-only session has nothing to upload; a session with a MAC does', () async {
    await insert('ios', '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0');
    await insert('ios', '1a2b3c4d-5e6f-7081-92a3-b4c5d6e7f809');
    await insert('mixed', '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0');
    await insert('mixed', 'aa:bb:cc:dd:ee:ff');
    await insert('nofix', 'aa:bb:cc:dd:ee:01', lat: null);
    expect(uploadable(await db.uploadCandidates('ios')), isFalse);
    expect(uploadable(await db.uploadCandidates('mixed')), isTrue);
    expect(uploadable(await db.uploadCandidates('nofix')), isFalse);
  });
}
