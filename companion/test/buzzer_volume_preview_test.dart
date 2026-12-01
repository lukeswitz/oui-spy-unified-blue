// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/board_caps.dart';
import 'package:oui_spy/core/db/app_database.dart';
import 'package:oui_spy/core/melody_state.dart';
import 'package:oui_spy/core/prefs.dart';
import 'package:oui_spy/features/config/device_config.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Ble extends BleManager {
  final calls = <String>[];
  final volumes = <int>[];
  final ops = <List<int>>[];

  @override
  NodeConnectionState get currentConnectionState => NodeConnectionState.ready;

  @override
  Stream<NodeConnectionState> get connectionState => const Stream.empty();

  @override
  Future<void> writeHardwareConfig({
    required bool buzzer,
    required bool led,
    required int neopixelBrightness,
    required int buzzerVolume,
    bool extendedOui = false,
    bool offlineScan = false,
    bool allowOuiOnly = false,
    int? radioPolicy,
  }) async {
    calls.add('config');
    volumes.add(buzzerVolume);
  }

  @override
  Future<void> writeMelodyOps(List<List<int>> o) async {
    calls.add('melody');
    ops.addAll(o);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the slider only saves the volume; Test sound saves it, then plays a tone', (tester) async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (c) async => null);
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final ble = _Ble();
    final container = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      databaseProvider.overrideWithValue(db),
      boardCapsProvider.overrideWithValue(const BoardCaps(board: 'v3_app_controlled', connected: true, manager: false)),
      bleManagerProvider.overrideWithValue(ble),
    ]);
    addTearDown(container.dispose);
    await tester.binding.setSurfaceSize(const Size(430, 2600));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(UncontrolledProviderScope(
      container: container,
      child: MaterialApp(theme: AppTheme.darkTheme, home: const DeviceConfigScreen()),
    ));
    container.read(appStateProvider).connectionState = NodeConnectionState.ready;
    container.read(appStateProvider).notifyListeners();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Node'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sound & Lights'));
    await tester.pumpAndSettle();
    final slider = find.descendant(of: find.ancestor(of: find.text('Buzzer Volume'), matching: find.byType(Column)).first,
        matching: find.byType(Slider));
    expect(slider, findsOneWidget);
    ble.calls.clear();
    await tester.drag(slider, const Offset(-120, 0));
    await tester.pumpAndSettle();
    expect(ble.calls, ['config']);
    ble.calls.clear();
    await tester.tap(find.text('Test sound'));
    await tester.pumpAndSettle();
    expect(ble.calls, ['config', 'melody']);
    expect(ble.volumes.toSet().length, 1);
    expect(ble.ops.single.first, MelodyState.previewOp(const [MelodyNote(84, 120, 60)]).first);
  });
}
