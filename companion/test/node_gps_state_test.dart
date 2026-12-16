// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/ble/ble_protocol.dart';
import 'package:oui_spy/core/db/app_database.dart';
import 'package:oui_spy/core/prefs.dart';
import 'package:shared_preferences/shared_preferences.dart';

MeshStatusData _status(List<MeshNodeGps> gps) => (
      enabled: true,
      peerCount: 1,
      connectedPeers: 1,
      rxCount: 0,
      txCount: 0,
      liveNodes: const [],
      keyFailures: 0,
      details: const [],
      filterPush: null,
      filterOp: null,
      signal: const [],
      channel: null,
      nodeGps: gps,
    );

MeshNodeGps _fix(int ageS) =>
    (id: 'AB12', latitude: 10.5, longitude: 20.5, altitudeM: 3, accuracyM: 2, satellites: 7, ageS: ageS);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (c) async => null);

  test('a node that keeps reporting the same position stays fresh', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final container = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      databaseProvider.overrideWithValue(db),
    ]);
    addTearDown(container.dispose);
    final app = container.read(appStateProvider);
    final ble = container.read(bleManagerProvider);

    ble.showDemoMeshStatus(_status([_fix(0)]));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(app.nodeGps('AB12')!.ageS, 0);

    await Future<void>.delayed(const Duration(milliseconds: 2100));
    ble.showDemoMeshStatus(_status([_fix(0)]));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(app.nodeGps('AB12')!.ageS, 0);
  });

  test('a fix the manager reports as older than 60 s is not shown', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final container = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      databaseProvider.overrideWithValue(db),
    ]);
    addTearDown(container.dispose);
    final app = container.read(appStateProvider);
    final ble = container.read(bleManagerProvider);

    ble.showDemoMeshStatus(_status([_fix(70)]));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(app.nodeGps('AB12'), isNull);
    expect(app.nodeGpsPositions, isEmpty);

    ble.showDemoMeshStatus(_status([_fix(50)]));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(app.nodeGps('AB12')!.ageS, inInclusiveRange(50, 51));
  });
}
