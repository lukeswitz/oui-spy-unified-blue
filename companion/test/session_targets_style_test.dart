// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/db/app_database.dart';
import 'package:oui_spy/core/prefs.dart';
import 'package:oui_spy/core/wardrive_state.dart';
import 'package:oui_spy/features/wardrive/session_launch.dart';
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
  int get radioMask => 3;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<ResolvedTheme> _pump(WidgetTester tester, AppStyle style) async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  addTearDown(db.close);
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    databaseProvider.overrideWithValue(db),
    phoneBleSourceProvider.overrideWith((ref) => _FakePhoneSource()),
  ]);
  container.read(wardriveProvider).selectedTargets.add(WardriveTarget.wigle);
  final brightness = style.brightness ?? Brightness.dark;
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: AppTheme.themeFor(style, brightness),
      home: const Scaffold(body: SessionTargets()),
    ),
  ));
  await tester.pump();
  return style.palette(brightness);
}

Container _chip(WidgetTester tester, WardriveTarget m) =>
    tester.widget<Container>(find.byKey(ValueKey('target-chip-${m.name}')));

void main() {
  for (final style in [AppStyle.paperDark, AppStyle.paper]) {
    testWidgets('${style.name}: unselected tile is surfaceLight with readable label, no border', (tester) async {
      final p = await _pump(tester, style);
      final deco = _chip(tester, WardriveTarget.drone).decoration! as BoxDecoration;
      expect(deco.color, p.surfaceLight);
      expect(deco.border, isNull);
      expect(deco.borderRadius, BorderRadius.circular(AppRadius.chip));
      final label = tester.widget<Text>(find.text('DRONE'));
      expect(label.style!.color, p.textPrimary);
      expect(AppTheme.contrast(label.style!.color!, p.surfaceLight), greaterThanOrEqualTo(4.5));
      await tester.pumpWidget(const SizedBox());
    });

    testWidgets('${style.name}: selected tile is textPrimary with background label', (tester) async {
      final p = await _pump(tester, style);
      final deco = _chip(tester, WardriveTarget.wigle).decoration! as BoxDecoration;
      expect(deco.color, p.textPrimary);
      final label = tester.widget<Text>(find.text('SCAN'));
      expect(label.style!.color, p.background);
      expect(AppTheme.contrast(label.style!.color!, p.textPrimary), greaterThanOrEqualTo(4.5));
      await tester.pumpWidget(const SizedBox());
    });
  }

  testWidgets('iPhone with no board shows the drone tile as BLE DRONE', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await _pump(tester, AppStyle.paperDark);
    expect(find.text('BLE DRONE'), findsOneWidget);
    expect(find.text('DRONE'), findsNothing);
    final mark = find.byKey(const ValueKey('drone-ble-only'));
    expect(find.descendant(of: mark, matching: find.byIcon(Icons.bluetooth)), findsOneWidget);
    expect(find.descendant(of: mark, matching: find.byIcon(WardriveTarget.drone.icon)), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('Android with no board keeps the plain DRONE tile', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    await _pump(tester, AppStyle.paperDark);
    expect(find.text('DRONE'), findsOneWidget);
    expect(find.byKey(const ValueKey('drone-ble-only')), findsNothing);
    await tester.pumpWidget(const SizedBox());
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('tiles are equal width, 60 high, gap 8', (tester) async {
    await _pump(tester, AppStyle.paperDark);
    final rects = [
      for (final m in WardriveController.selectableTargets)
        tester.getRect(find.byKey(ValueKey('target-chip-${m.name}'))),
    ];
    expect(rects.map((r) => r.height).toSet(), {60.0});
    expect(rects.map((r) => r.width.roundToDouble()).toSet().length, 1);
    for (var i = 1; i < rects.length; i++) {
      expect(rects[i].left - rects[i - 1].right, closeTo(8, 0.01));
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('radio picker is a borderless rounded track with the three segments inside', (tester) async {
    final p = await _pump(tester, AppStyle.paperDark);
    final control = find.byKey(const ValueKey('radio-control'));
    expect(control, findsOneWidget);
    final box = tester.widget<Container>(control);
    final deco = box.decoration! as BoxDecoration;
    expect(deco.color, p.surfaceLight);
    expect(deco.border, isNull);
    expect(deco.borderRadius, BorderRadius.circular(AppRadius.control));
    expect(box.padding, const EdgeInsets.all(3));
    for (final l in ['WiFi', 'BLE', 'WiFi+BLE']) {
      expect(find.descendant(of: control, matching: find.text(l)), findsOneWidget, reason: l);
    }
    expect(tester.getSize(control).height, 40);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('selected radio segment is a textPrimary pill with background text', (tester) async {
    final p = await _pump(tester, AppStyle.paperDark);
    final control = find.byKey(const ValueKey('radio-control'));
    final selected = find.descendant(
      of: control,
      matching: find.byWidgetPredicate((w) => w is Material && w.color == p.textPrimary),
    );
    expect(selected, findsOneWidget);
    expect(tester.getSize(selected).height, closeTo(34, 1));
    final both = tester.widget<Text>(find.descendant(of: control, matching: find.text('WiFi+BLE')));
    expect(both.style!.color, p.background);
    final wifi = tester.widget<Text>(find.descendant(of: control, matching: find.text('WiFi')));
    expect(wifi.style!.color, p.textSecondary);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('with no board, DRONE and DETECT toggle on the phone; FLOCK is dimmed without phone Wi-Fi', (tester) async {
    await _pump(tester, AppStyle.paperDark);
    final container = ProviderScope.containerOf(tester.element(find.byType(SessionTargets)));
    final wd = container.read(wardriveProvider);
    wd.selectedTargets.clear();
    await tester.pump();
    double opacity(WardriveTarget m) => tester
        .widget<Opacity>(find.ancestor(of: find.byKey(ValueKey('target-chip-${m.name}')), matching: find.byType(Opacity)).first)
        .opacity;
    for (final m in [WardriveTarget.drone, WardriveTarget.detector]) {
      expect(opacity(m), 1, reason: m.name);
      await tester.tap(find.byKey(ValueKey('target-chip-${m.name}')));
      await tester.pump();
    }
    expect(wd.selectedTargets, {WardriveTarget.drone, WardriveTarget.detector});
    expect(opacity(WardriveTarget.flock), lessThan(1));
    await tester.tap(find.byKey(const ValueKey('target-chip-flock')));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Flock WiFi needs a board. iPhones cannot scan Wi-Fi.'), findsOneWidget);
    expect(wd.selectedTargets, {WardriveTarget.drone, WardriveTarget.detector});
    expect(opacity(WardriveTarget.wigle), 1);
    wd.selectedTargets.add(WardriveTarget.flock);
    wd.dropBoardOnlyTargets((t) => t != WardriveTarget.flock);
    expect(wd.selectedTargets, {WardriveTarget.wigle, WardriveTarget.drone, WardriveTarget.detector});
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('with no board and nothing selected, SCAN shows selected and Start gets it', (tester) async {
    final p = await _pump(tester, AppStyle.paperDark);
    final container = ProviderScope.containerOf(tester.element(find.byType(SessionTargets)));
    final wd = container.read(wardriveProvider);
    wd.selectedTargets.clear();
    await tester.pump();
    expect((_chip(tester, WardriveTarget.wigle).decoration! as BoxDecoration).color, p.textPrimary);
    await tester.tap(find.byKey(const ValueKey('target-chip-wigle')));
    await tester.pump();
    expect(wd.selectedTargets, isEmpty);
    wd.dropBoardOnlyTargets((_) => true);
    expect(wd.selectedTargets, {WardriveTarget.wigle});
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('the SESSION eyebrow is gone from the widget', (tester) async {
    await _pump(tester, AppStyle.paperDark);
    expect(find.text('SESSION'), findsNothing);
    expect(find.text('IDLE'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  });

  for (final c in [(AppStyle.paperDark, 'Inter'), (AppStyle.terminal, 'Menlo')]) {
    testWidgets('${c.$1.name}: elevated, outlined and segmented labels use ${c.$2}', (tester) async {
      final theme = AppTheme.themeFor(c.$1, c.$1.brightness ?? Brightness.dark);
      expect(theme.elevatedButtonTheme.style!.textStyle!.resolve({})!.fontFamily, c.$2);
      expect(theme.outlinedButtonTheme.style!.textStyle!.resolve({})!.fontFamily, c.$2);
      expect(theme.segmentedButtonTheme.style!.textStyle!.resolve({})!.fontFamily, c.$2);
    });
  }
}
