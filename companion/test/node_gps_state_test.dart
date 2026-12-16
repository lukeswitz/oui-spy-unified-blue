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

List<int> _frame(int age10) => [
      BleProtocol.sysOpNodeGps, 0, 1,
      0xAB, 0x12,
      0x40, 0x2C, 0x42, 0x06,
      0x40, 0x0D, 0x38, 0x0C,
      0x03, 0x00,
      0x14, 0x00,
      7, age10,
    ];

Future<(AppState, BleManager)> _setup() async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(db.close);
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    databaseProvider.overrideWithValue(db),
  ]);
  addTearDown(container.dispose);
  return (container.read(appStateProvider), container.read(bleManagerProvider));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (c) async => null);

  test('a node GPS frame from the manager reaches app state through the system notify path', () async {
    final (app, ble) = await _setup();
    ble.injectSystemNotify(_frame(0));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    final g = app.nodeGps('AB12')!;
    expect(g.latitude, closeTo(10.5, 1e-9));
    expect(g.longitude, closeTo(20.5, 1e-9));
    expect(g.altitudeM, 3);
    expect(g.accuracyM, closeTo(2.0, 1e-9));
    expect(g.satellites, 7);
    expect(app.nodeGpsPositions.keys, ['AB12']);
  });

  test('a node that keeps reporting the same position stays fresh', () async {
    final (app, ble) = await _setup();
    ble.injectSystemNotify(_frame(0));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(app.nodeGps('AB12')!.ageS, 0);

    await Future<void>.delayed(const Duration(milliseconds: 2100));
    ble.injectSystemNotify(_frame(0));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(app.nodeGps('AB12')!.ageS, 0);
  });

  test('a fix the manager reports as older than 60 s is not shown', () async {
    final (app, ble) = await _setup();
    ble.injectSystemNotify(_frame(7));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(app.nodeGps('AB12'), isNull);
    expect(app.nodeGpsPositions, isEmpty);

    ble.injectSystemNotify(_frame(5));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(app.nodeGps('AB12')!.ageS, inInclusiveRange(50, 51));
  });
}
