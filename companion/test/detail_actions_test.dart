// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:io';
import 'dart:ui' as ui;

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/classify/observation.dart';
import 'package:oui_spy/core/classify/signature_engine.dart';
import 'package:oui_spy/core/db/app_database.dart' show AppDatabase, databaseProvider;
import 'package:oui_spy/core/models/detection.dart';
import 'package:oui_spy/core/models/engine.dart';
import 'package:oui_spy/core/prefs.dart';
import 'package:oui_spy/features/devices/devices_screen.dart';
import 'package:oui_spy/features/feed/detection_row.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/widgets/d/d_action_grid.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakePhoneSource extends ChangeNotifier implements PhoneBleSource {
  @override
  bool get active => false;
  @override
  bool get radioListening => false;
  @override
  String get name => 'test';
  @override
  Stream<Observation> get observations => const Stream.empty();
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

const _tagMac = 'C2:00:00:00:00:01';

ClassifiedDevice _device({required bool tag}) => ClassifiedDevice(
      const Observation(
        key: 'BLE:$_tagMac',
        kind: RadioKind.ble,
        mac: _tagMac,
        name: 'Test tag',
        serviceUuids: ['FD44'],
        rssi: -58,
        lastSeenMs: 1,
      ),
      [
        if (tag) const Signature(id: 't', name: 'Find My tag', kind: SignatureClass.finder),
        if (!tag) const Signature(id: 'h', name: 'Thermostat', kind: SignatureClass.thermostat),
      ],
      {'phone'},
    );

Detection _trackerDetection() => Detection(
      id: 'x',
      sessionId: 's',
      nodeId: 'n',
      macAddress: _tagMac,
      engine: Engine.detector,
      method: 'tracker',
      rssi: -60,
      channel: 0,
      deviceTimestampMs: 0,
      appTimestamp: DateTime.now(),
      sourceNodeId: 'AABBCC',
    );

Future<void> _realFonts() async {
  final flutterRoot = Platform.environment['FLUTTER_ROOT'];
  for (final (family, files) in [
    ('Inter', ['assets/fonts/Inter-Regular.ttf', 'assets/fonts/Inter-Medium.ttf', 'assets/fonts/Inter-SemiBold.ttf']),
    ('JetBrainsMono', ['assets/fonts/JetBrainsMono-Regular.ttf', 'assets/fonts/JetBrainsMono-Medium.ttf']),
    ('MaterialIcons', [if (flutterRoot != null) '$flutterRoot/bin/cache/artifacts/material_fonts/MaterialIcons-Regular.otf']),
  ]) {
    final loader = FontLoader(family);
    for (final f in files) {
      if (File(f).existsSync()) loader.addFont(Future.value(ByteData.sublistView(File(f).readAsBytesSync())));
    }
    await loader.load();
  }
}

Future<ProviderContainer> _open(WidgetTester tester, Widget Function(BuildContext, WidgetRef) open,
    {Size size = const Size(390, 844)}) async {
  final tmp = Directory.systemTemp.createTempSync('detail_actions');
  addTearDown(() => tmp.deleteSync(recursive: true));
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (c) async => null);
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/path_provider'), (c) async => tmp.path);
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  final container = ProviderContainer(overrides: [
    sharedPreferencesProvider.overrideWithValue(prefs),
    databaseProvider.overrideWithValue(db),
    phoneBleSourceProvider.overrideWith((ref) => _FakePhoneSource()),
  ]);
  addTearDown(db.close);
  await _realFonts();
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.reset);
  Widget home(BuildContext _) => Scaffold(body: Consumer(builder: (context, ref, _) => open(context, ref)));
  await tester.pumpWidget(UncontrolledProviderScope(
    container: container,
    child: RepaintBoundary(
      key: const Key('shot'),
      child: MaterialApp.router(
        theme: AppTheme.darkTheme,
        routerConfig: GoRouter(routes: [
          GoRoute(path: '/', builder: (context, _) => home(context)),
          GoRoute(path: '/engine/foxhunter', builder: (_, _) => const Scaffold(body: Text('FOXHUNTER PAGE'))),
        ]),
      ),
    ),
  ));
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return container;
}

Future<void> _shot(WidgetTester tester, String name) async {
  final dir = Platform.environment['DETAIL_SHOT_DIR'];
  if (dir == null) return;
  final boundary = tester.renderObject<RenderRepaintBoundary>(find.byKey(const Key('shot')));
  await tester.runAsync(() async {
    final image = await boundary.toImage();
    final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
    File('$dir/$name.png').writeAsBytesSync(bytes!.buffer.asUint8List());
  });
}

Future<void> _release(WidgetTester tester, ProviderContainer container) async {
  await tester.pumpWidget(const SizedBox());
  container.read(deviceRegistryProvider).dispose();
}

Widget _deviceOpener(BuildContext context, ClassifiedDevice d) => TextButton(
      onPressed: () => showModalBottomSheet<void>(
        context: context,
        isScrollControlled: true,
        builder: (_) => DeviceDetailSheet(device: d),
      ),
      child: const Text('open'),
    );

void main() {
  testWidgets('a finder tag in Devices offers the sound action; it needs a board', (tester) async {
    final c = await _open(tester, (context, _) => _deviceOpener(context, _device(tag: true)));
    expect(tester.takeException(), isNull);
    final ring = find.widgetWithText(OutlinedButton, 'Play a sound (needs a board)');
    expect(ring, findsOneWidget);
    expect(tester.widget<OutlinedButton>(ring).onPressed, isNull);
    expect(find.text('Make a signature from this device'), findsOneWidget);
    expect(find.text('Name, group and notes'), findsOneWidget);
    expect(find.text('Export this device'), findsOneWidget);
    expect(find.text('Mute alerts for this device'), findsOneWidget);
    expect(tester.getTopLeft(find.text('IDENTITY')).dy, lessThan(844));
    await _shot(tester, 'devices_tag');
    await _release(tester, c);
  });

  testWidgets('a device that is not a tag has no sound action', (tester) async {
    final c = await _open(tester, (context, _) => _deviceOpener(context, _device(tag: false)));
    expect(find.textContaining('Play a sound'), findsNothing);
    expect(find.text('Make it play a sound'), findsNothing);
    await _release(tester, c);
  });

  testWidgets('a detector tracker alert offers the sound action and every other action fits at 360 px', (tester) async {
    final c = await _open(
      tester,
      (context, ref) => TextButton(
        onPressed: () => showDetectionDetails(context, ref, _trackerDetection()),
        child: const Text('open'),
      ),
      size: const Size(360, 780),
    );
    expect(tester.takeException(), isNull);
    expect(find.widgetWithText(OutlinedButton, 'Play a sound (needs a board)'), findsOneWidget);
    for (final label in ['Foxhunt this device', 'Alert when a board hears it', 'Name, group and notes',
        'Export this device', 'Copy', 'Delete']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    await _shot(tester, 'detection_tracker');
    await _release(tester, c);
  });

  testWidgets('Foxhunt in detection details sets the target and opens the Foxhunter page', (tester) async {
    final c = await _open(
      tester,
      (context, ref) => TextButton(
        onPressed: () => showDetectionDetails(context, ref, _trackerDetection()),
        child: const Text('open'),
      ),
    );
    await tester.tap(find.text('Foxhunt this device'));
    await tester.pumpAndSettle();
    expect(find.text('FOXHUNTER PAGE'), findsOneWidget);
    expect(c.read(appStateProvider).foxhunterTarget?.toUpperCase(), _tagMac);
    await _release(tester, c);
  });

  test('tiles split into the fewest rows, as evenly as possible', () {
    expect(DActionGrid.rowSizesFor(0, 4), isEmpty);
    expect(DActionGrid.rowSizesFor(2, 4), [2]);
    expect(DActionGrid.rowSizesFor(5, 4), [3, 2]);
    expect(DActionGrid.rowSizesFor(9, 4), [3, 3, 3]);
    expect(DActionGrid.rowSizesFor(10, 4), [4, 3, 3]);
    expect(DActionGrid.rowSizesFor(7, 6), [4, 3]);
  });

  testWidgets('every row of tiles fills the sheet width', (tester) async {
    final c = await _open(
      tester,
      (context, ref) => TextButton(
        onPressed: () => showDetectionDetails(context, ref, _trackerDetection()),
        child: const Text('open'),
      ),
      size: const Size(430, 900),
    );
    final grid = find.byType(DActionGrid);
    final gridBox = tester.getRect(grid);
    final rows = <double, List<Rect>>{};
    for (final e in find.descendant(of: grid, matching: find.byType(OutlinedButton)).evaluate().followedBy(
        find.descendant(of: grid, matching: find.byType(ElevatedButton)).evaluate())) {
      final r = tester.getRect(find.byWidget(e.widget));
      rows.putIfAbsent(r.top, () => []).add(r);
    }
    expect(rows.length, greaterThan(1));
    for (final row in rows.values) {
      row.sort((a, b) => a.left.compareTo(b.left));
      expect(row.first.left, closeTo(gridBox.left, 0.5));
      expect(row.last.right, closeTo(gridBox.right, 0.5));
    }
    await _shot(tester, 'detection_wide');
    await _release(tester, c);
  });
}
