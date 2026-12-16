// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/ble/ble_protocol.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/db/app_database.dart';
import 'package:oui_spy/core/node_positions.dart';
import 'package:oui_spy/core/prefs.dart';
import 'package:oui_spy/core/triangulation_state.dart';
import 'package:oui_spy/core/wardrive_state.dart';
import 'package:oui_spy/features/wardrive/wardrive_screen.dart';
import 'package:oui_spy/smoke_hook.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePhoneSource extends ChangeNotifier implements PhoneBleSource {
  @override
  bool get active => false;

  @override
  bool get scanning => false;

  @override
  bool get radioListening => false;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  test('smoke node GPS dummy data is built from firmware-layout bytes', () {
    final g = BleProtocol.decodeNodeGpsFrame(smokeNodeGpsFrame(51.4779, -0.0015))!;
    expect(g.map((e) => e.id), ['A1B2', 'C3D4']);
    expect(g[0].latitude, closeTo(51.4791, 1e-7));
    expect(g[0].longitude, closeTo(-0.0006, 1e-7));
    expect(g[0].accuracyM, closeTo(2.5, 1e-9));
    expect(g[0].satellites, 11);
    expect(g[1].ageS, 10);
  });

  testWidgets('smoke mode shows the dummy GPS nodes on the map, in the node sheet and in triangulation',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 3.0;
    addTearDown(tester.view.reset);
    final container = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      databaseProvider.overrideWithValue(db),
      phoneBleSourceProvider.overrideWith((ref) => _FakePhoneSource()),
      ...smokeOverrides(),
    ]);
    addTearDown(container.dispose);
    final app = container.read(appStateProvider);

    await tester.runAsync(() async {
      runSmokeIfEnabled(container);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });

    final gps = app.nodeGpsPositions;
    expect(gps.keys, containsAll(['A1B2', 'C3D4']));
    final a = gps['A1B2']!;
    expect(a.satellites, 11);
    final merged = triNodePositions(container.read(nodePositionsProvider), app);
    expect(merged['A1B2'], LatLng(a.latitude, a.longitude));

    final c = gps['C3D4']!;
    container.read(wardriveProvider).requestZoom((a.latitude + c.latitude) / 2, (a.longitude + c.longitude) / 2);
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(theme: AppTheme.darkTheme, home: const WardriveScreen()),
    ));
    await tester.pump();
    await tester.pump();
    expect(find.byKey(const Key('node-gps-A1B2')), findsOneWidget);
    expect(find.byKey(const Key('node-gps-C3D4')), findsOneWidget);

    await tester.tap(find.byKey(const Key('node-gps-A1B2')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.text('${a.latitude.toStringAsFixed(6)}, ${a.longitude.toStringAsFixed(6)}'), findsOneWidget);
    expect(find.textContaining('11 satellites'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, skip: !const bool.fromEnvironment('SMOKE'));
}
