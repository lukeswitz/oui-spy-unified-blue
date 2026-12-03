// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/classify/observation.dart';
import 'package:oui_spy/core/db/app_database.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/ble/ble_protocol.dart';
import 'package:oui_spy/core/capture_recorder.dart';
import 'package:oui_spy/core/models/engine.dart';
import 'package:oui_spy/core/prefs.dart';
import 'package:oui_spy/smoke_hook.dart' show smokeFrame;
import 'package:oui_spy/core/privacy.dart';
import 'package:oui_spy/features/config/widgets/config_widgets.dart';
import 'package:oui_spy/core/trusted_networks.dart';
import 'package:oui_spy/features/config/device_config.dart';
import 'package:oui_spy/core/classify/signature_engine.dart';
import 'package:oui_spy/core/classify/user_signatures.dart';
import 'package:oui_spy/features/detections/detections_screen.dart';
import 'package:oui_spy/features/devices/devices_screen.dart';
import 'package:oui_spy/widgets/command_bar.dart';
import 'package:oui_spy/features/devices/suggestions_sheet.dart';
import 'package:oui_spy/features/signatures/user_signatures_screen.dart';
import 'package:oui_spy/features/signatures/signature_sets_screen.dart';
import 'package:oui_spy/core/classify/signature_sets.dart';
import 'package:oui_spy/features/stops/stops_screen.dart';
import 'package:oui_spy/features/trusted/trusted_networks_screen.dart';
import 'package:oui_spy/features/wardrive/wardrive_report_screen.dart';
import 'package:flutter_map/flutter_map.dart' show FlutterMap;
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/widgets/d/d_tabs.dart';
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

Future<(ProviderContainer, AppDatabase)> _container() async {
  SharedPreferences.setMockInitialValues({});
  final prefs = await SharedPreferences.getInstance();
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  return (
    ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      databaseProvider.overrideWithValue(db),
      phoneBleSourceProvider.overrideWith((ref) => _FakePhoneSource()),
    ]),
    db,
  );
}

Future<void> _pump(WidgetTester tester, ProviderContainer c, Widget home) async {
  await tester.binding.setSurfaceSize(const Size(430, 2600));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  await tester.pumpWidget(UncontrolledProviderScope(
    container: c,
    child: MaterialApp(theme: AppTheme.darkTheme, home: home),
  ));
}

Future<void> _until(WidgetTester tester, bool Function() done) async {
  for (var i = 0; i < 100 && !done(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }
  await tester.pump();
}

Future<void> _settle(WidgetTester tester) async {
  await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 300)));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('Detection & Alerts splits into sub-pages and moves long text behind info buttons', (tester) async {
    final (c, db) = await _container();
    await _pump(tester, c, const DeviceConfigScreen());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Detection & Alerts'));
    await tester.pumpAndSettle();
    for (final sub in ['What to Watch For', 'Notifications', 'Your Lists', 'This Phone', 'Privacy']) {
      expect(find.text(sub), findsOneWidget, reason: sub);
    }
    Future<void> openSub(String sub) async {
      await tester.tap(find.text(sub));
      await tester.pumpAndSettle();
    }
    Future<void> back() async {
      await tester.tap(find.byTooltip('Detection & Alerts'));
      await tester.pumpAndSettle();
    }
    await openSub('Your Lists');
    for (final label in ['Watchlist', 'My signatures', 'Signature sets', 'Trusted networks', 'Ignore list', 'Search all captures']) {
      expect(find.text(label), findsOneWidget, reason: label);
    }
    await back();
    await openSub('Privacy');
    expect(find.byTooltip('About Privacy screen'), findsOneWidget);
    expect(find.textContaining('Display only. The database'), findsNothing);
    await back();
    await openSub('What to Watch For');
    expect(find.byTooltip('About detection & alerts'), findsOneWidget);
    final list = find.ancestor(of: find.text('Flock'), matching: find.byType(Scrollable)).first;
    for (final label in [
      'About Alert threshold',
      'Drone loitering',
      'Aircraft circling you',
      'Car following you',
      'Crossing your mesh',
      'Wi-Fi beacon floods',
      'More device types',
    ]) {
      final target = label.startsWith('About ') ? find.byTooltip(label) : find.text(label);
      await tester.scrollUntilVisible(target, 200, scrollable: list);
      expect(target, findsOneWidget, reason: label);
    }
    await tester.drag(find.text('More device types'), const Offset(0, 4000));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.byTooltip('About Alert threshold'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('About Alert threshold'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Verified: two independent signals'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await db.close();
  });

  test('iOS probe targets connectable adverts with no data, named or not, that are not our board', () {
    ScanResult r({bool connectable = true, String name = '', Map<int, List<int>> mfg = const {}, int rssi = -60}) =>
        ScanResult(
          device: BluetoothDevice.fromId('00000000-0000-0000-0000-000000000001'),
          advertisementData: AdvertisementData(
            advName: name,
            txPowerLevel: null,
            appearance: null,
            connectable: connectable,
            manufacturerData: mfg,
            serviceData: const {},
            serviceUuids: const [],
          ),
          rssi: rssi,
          timeStamp: DateTime(2026),
        );
    expect(PhoneBleSource.probeCandidate(r(), ownBoard: false), isTrue);
    expect(PhoneBleSource.probeCandidate(r(), ownBoard: true), isFalse);
    expect(PhoneBleSource.probeCandidate(r(connectable: false), ownBoard: false), isFalse);
    expect(PhoneBleSource.probeCandidate(r(name: 'Thing'), ownBoard: false), isTrue);
    expect(PhoneBleSource.probeCandidate(r(mfg: {0x0075: [1]}), ownBoard: false), isFalse);
    expect(PhoneBleSource.probeCandidate(r(rssi: PhoneBleSource.probeRssiFloor - 1), ownBoard: false), isFalse);
  });

  test('the board byte follows the one Receive only switch, whatever the board had', () {
    for (final p in [0, 1, 2, 3, 0x83]) {
      final on = BleManager.appPolicy(p, rxOnly: true);
      expect(on & BleProtocol.radioPolicyActiveProbe, 0, reason: '$p');
      expect(on & BleProtocol.radioPolicyPassiveBle, BleProtocol.radioPolicyPassiveBle, reason: '$p');
      expect(on & 0x80, p & 0x80, reason: '$p');
      final off = BleManager.appPolicy(p, rxOnly: false);
      expect(off & BleProtocol.radioPolicyActiveProbe, BleProtocol.radioPolicyActiveProbe, reason: '$p');
      expect(off & BleProtocol.radioPolicyPassiveBle, 0, reason: '$p');
      expect(off & 0x80, p & 0x80, reason: '$p');
    }
  });

  testWidgets('Receive only switch is at the top of Detection & Alerts → Privacy and persists', (tester) async {
    final (c, db) = await _container();
    await _pump(tester, c, const DeviceConfigScreen());
    await tester.pumpAndSettle();
    await tester.tap(find.text('Detection & Alerts'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Privacy'));
    await tester.pumpAndSettle();
    expect(find.byTooltip('About Radio privacy'), findsOneWidget);
    expect(find.text('Quiet Wi-Fi scanning'), findsNothing);
    expect(find.text('Quiet Bluetooth scanning'), findsNothing);
    expect(find.text('While off'), findsOneWidget);
    expect(find.textContaining('boards send Wi-Fi probe requests from a random address'), findsOneWidget);
    final row = find.ancestor(of: find.text('Receive only'), matching: find.byType(ConfigToggleRow));
    expect(row, findsOneWidget);
    expect(c.read(rxOnlyProvider), isFalse);
    await tester.tap(find.descendant(of: row, matching: find.byType(Switch)));
    await tester.pumpAndSettle();
    expect(c.read(rxOnlyProvider), isTrue);
    expect((await SharedPreferences.getInstance()).getBool('radio_rx_only'), isTrue);
    expect(find.text('While on'), findsOneWidget);
    expect(find.text('Boards send no Wi-Fi probe requests. A probe request asks every nearby network to answer.'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await db.close();
  });

  testWidgets('a new Flock hit shows in Alerts while the tab is open', (tester) async {
    const storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, (call) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, null));
    final (c, db) = await _container();
    final recorder = c.read(captureRecorderProvider);
    await _pump(tester, c, const Scaffold(body: DetectionHistoryView()));
    await _settle(tester);
    expect(find.text('NO ALERTS YET'), findsOneWidget);
    List<int> str(String s, int n) => [...utf8.encode(s), ...List.filled(n - s.length, 0)];
    c.read(bleManagerProvider).injectDetectionFrame(smokeFrame(Engine.flockBle, '02:00:00:00:04:00', -60, 37, 1,
        [1, ...str('1.3.2', 16), 3, ...str('Penguin-TEST', 32), 0x47]));
    await tester.pump();
    expect(recorder.pending, 1);
    await tester.runAsync(recorder.flush);
    expect(recorder.rows, 1);
    await tester.pump(const Duration(milliseconds: 500));
    await _settle(tester);
    expect(find.text('Penguin-TEST'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
    await db.close();
  });

  testWidgets('Alerts tab lists alerts, opens one, and deletes it', (tester) async {
    const storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, (call) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, null));
    final (c, db) = await _container();
    await tester.runAsync(() async {
      await db.insertClassAlert(
        macAddress: 'GPS',
        deviceName: '',
        alertClass: 'gps_watch',
        title: 'GPS warning',
        reason: 'An app on this phone is setting the GPS location',
        isBle: false,
        rssi: 0,
        channel: 0,
        alertedAt: DateTime.now().millisecondsSinceEpoch,
      );
    });
    await _pump(tester, c, const Scaffold(body: DetectionHistoryView()));
    await _settle(tester);
    expect(find.text('GPS warning'), findsOneWidget);
    expect(find.text('GPS · An app on this phone is setting the GPS location'), findsOneWidget);
    await tester.tap(find.text('GPS warning'));
    await tester.pumpAndSettle();
    expect(find.text('Device details'), findsNothing);
    await tester.tap(find.text('Delete'));
    await _settle(tester);
    expect(find.text('NO ALERTS YET'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await db.close();
  });

  testWidgets('Alerts tab row shows the device name of a class alert', (tester) async {
    const storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, (call) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, null));
    final (c, db) = await _container();
    await tester.runAsync(() async {
      await db.insertClassAlert(
        macAddress: 'AA:BB:CC:DD:EE:01',
        deviceName: 'Test Tag',
        alertClass: 'finder',
        title: 'Trackers: AirTag',
        reason: 'Signature match',
        isBle: true,
        rssi: -60,
        channel: 0,
        alertedAt: DateTime.now().millisecondsSinceEpoch,
      );
    });
    await _pump(tester, c, const Scaffold(body: DetectionHistoryView()));
    await _settle(tester);
    expect(find.text('Test Tag'), findsOneWidget);
    expect(find.textContaining('Trackers: AirTag'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await db.close();
  });

  testWidgets('Alerts tab row shows the device name of a board detector hit', (tester) async {
    const storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, (call) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, null));
    final (c, db) = await _container();
    await tester.runAsync(() async {
      await db.insertDetection(DetectionsCompanion(
        sessionId: const drift.Value('s1'),
        nodeId: const drift.Value('n'),
        macAddress: const drift.Value('AA:BB:CC:DD:EE:02'),
        deviceName: const drift.Value('Test Node'),
        engine: const drift.Value('detector'),
        detectionMethod: const drift.Value('name_match'),
        rssi: const drift.Value(-70),
        channel: const drift.Value(0),
        deviceTimestampMs: const drift.Value(0),
        appTimestamp: drift.Value(DateTime.now().millisecondsSinceEpoch),
      ));
    });
    await _pump(tester, c, const Scaffold(body: DetectionHistoryView()));
    await _settle(tester);
    expect(find.text('Test Node'), findsOneWidget);
    expect(find.textContaining('BLE NAME'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await db.close();
  });

  for (final width in [360.0, 430.0]) {
    testWidgets('all three Detections tabs fit at $width px in the real fonts with big counts', (tester) async {
      for (final (family, files) in [
        ('Inter', ['Inter-Regular.ttf', 'Inter-Medium.ttf', 'Inter-SemiBold.ttf']),
        ('JetBrainsMono', ['JetBrainsMono-Regular.ttf', 'JetBrainsMono-Medium.ttf']),
      ]) {
        final loader = FontLoader(family);
        for (final f in files) {
          loader.addFont(Future.value(ByteData.sublistView(File('assets/fonts/$f').readAsBytesSync())));
        }
        await loader.load();
      }
      await tester.binding.setSurfaceSize(Size(width, 400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(
        theme: AppTheme.darkTheme,
        home: Scaffold(
          body: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 20),
            child: DUnderlineTabs<DetectionsView>(
              items: const [
                (DetectionsView.live, 'Live'),
                (DetectionsView.devices, 'Devices'),
                (DetectionsView.alerts, 'Alerts'),
              ],
              selected: DetectionsView.live,
              counts: const {DetectionsView.live: 12345, DetectionsView.devices: 1234, DetectionsView.alerts: 99},
              onSelect: (_) {},
            ),
          ),
        ),
      ));
      await tester.pump();
      expect(tester.getRect(find.text('99')).right, lessThanOrEqualTo(width - 20));
      expect(tester.getRect(find.text('Alerts')).right, lessThanOrEqualTo(width - 20));
    });
  }

  testWidgets('Detections screen has an Alerts tab that opens the alert list', (tester) async {
    final (c, db) = await _container();
    await _pump(tester, c, const DetectionsScreen());
    await tester.pump();
    expect(find.text('Alerts'), findsOneWidget);
    await tester.tap(find.text('Alerts'));
    await tester.pump();
    expect(c.read(detectionsViewProvider), DetectionsView.alerts);
    expect(find.text('ALERTS'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    c.read(deviceRegistryProvider).dispose();
    await db.close();
  });

  test('a tapped notification opens the tab that holds its alert', () {
    expect(viewForAlertKind('detector'), DetectionsView.alerts);
    expect(viewForAlertKind('flock'), DetectionsView.alerts);
    expect(viewForAlertKind('drone'), DetectionsView.alerts);
    expect(viewForAlertKind('gps_watch'), DetectionsView.alerts);
    expect(viewForAlertKind('trusted_network'), DetectionsView.alerts);
    expect(viewForAlertKind('finder'), DetectionsView.alerts);
    expect(viewForAlertKind('foxhunt'), isNull);
  });

  testWidgets('Suggested signatures: SAVE on a name group saves a signature that reclassifies its radios', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final reg = DeviceRegistry(engine: SignatureEngine(const []));
    for (var n = 1; n <= 3; n++) {
      reg.ingest(Observation(
        key: 'BLE:02:00:00:00:00:0$n',
        kind: RadioKind.ble,
        mac: '02:00:00:00:00:0$n',
        name: 'Zyx-0$n',
        serviceUuids: const ['FFE0'],
        lastSeenMs: n,
      ));
      reg.ingest(Observation(key: 'BLE:02:00:00:00:01:0$n', kind: RadioKind.ble, mac: '02:00:00:00:01:0$n', name: 'Qrs-0$n', lastSeenMs: n));
    }
    final c = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      deviceRegistryProvider.overrideWith((ref) {
        ref.listen(userSignaturesProvider, (_, next) => reg.setExtraSignatures(next.items));
        return reg;
      }),
    ]);
    await _pump(tester, c, const Scaffold(body: SuggestionsSheet()));
    await tester.pumpAndSettle();
    expect(find.text('3 radios · Service FFE0'), findsOneWidget);
    expect(find.text('Also share: Name like "Zyx-01"'), findsOneWidget);
    expect(find.text('3 radios · Name like "Qrs-01"'), findsOneWidget);
    expect(find.text('SAVE'), findsNWidgets(2));
    await tester.tap(find.text('SAVE').last);
    await tester.pumpAndSettle();
    expect(find.text('Save signature'), findsOneWidget);
    expect(find.text('Name Qrs-*'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'Qrs sensors');
    await tester.tap(find.widgetWithText(ElevatedButton, 'SAVE'));
    await tester.pumpAndSettle();
    expect(find.text('SAVED'), findsOneWidget);
    final sig = c.read(userSignaturesProvider).items.single;
    expect((sig.name, sig.alert, sig.rules.single.text), ('Qrs sensors', true, 'Qrs-*'));
    expect(reg.devices.where((d) => d.signatures.any((s) => s.name == 'Qrs sensors')), hasLength(3));
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets('Make a signature: traits from one device, live count, All saves a narrower signature', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final reg = DeviceRegistry(engine: SignatureEngine(const []));
    for (var n = 1; n <= 3; n++) {
      reg.ingest(Observation(
        key: 'BLE:02:00:00:00:00:0$n',
        kind: RadioKind.ble,
        mac: '02:00:00:00:00:0$n',
        name: 'Zyx-0$n',
        serviceUuids: const ['FFE0'],
        lastSeenMs: n,
      ));
    }
    reg.ingest(const Observation(key: 'BLE:02:00:00:00:01:01', kind: RadioKind.ble, mac: '02:00:00:00:01:01', name: 'Qrs-01', lastSeenMs: 1));
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final c = ProviderContainer(overrides: [
      sharedPreferencesProvider.overrideWithValue(prefs),
      databaseProvider.overrideWithValue(db),
      phoneBleSourceProvider.overrideWith((ref) => _FakePhoneSource()),
      deviceRegistryProvider.overrideWith((ref) {
        ref.listen(userSignaturesProvider, (_, next) => reg.setExtraSignatures(next.items));
        return reg;
      }),
    ]);
    final device = reg.devices.firstWhere((d) => d.obs.name == 'Zyx-01');
    await _pump(
        tester,
        c,
        Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showCommandSheet<void>(context: context, builder: (_) => DeviceDetailSheet(device: device)),
              child: const Text('OPEN'),
            ),
          ),
        ));
    tester.view.physicalSize = const Size(430, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.binding.setSurfaceSize(const Size(430, 900));
    await tester.pumpAndSettle();
    await tester.tap(find.text('OPEN'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.text('Make a signature from this device'));
    await tester.tap(find.text('Make a signature from this device'));
    await tester.pumpAndSettle();
    expect(find.text('MAKE A SIGNATURE'), findsOneWidget);
    expect(find.text('Bluetooth service'), findsOneWidget);
    expect(find.text('Name starts with'), findsOneWidget);
    expect(find.text('Name is'), findsOneWidget);
    expect(find.text('Exact address'), findsNothing);
    expect(find.text('Matches 3 radios heard now.'), findsOneWidget);

    await tester.tap(find.text('Name is'));
    await tester.pumpAndSettle();
    expect(find.text('Matches 3 radios heard now.'), findsOneWidget);
    await tester.ensureVisible(find.text('All traits'));
    await tester.tap(find.text('All traits'));
    await tester.pumpAndSettle();
    expect(find.text('Matches 1 radio heard now.'), findsOneWidget);

    await tester.enterText(find.byType(TextField), 'Zyx one');
    await tester.ensureVisible(find.text('SAVE SIGNATURE'));
    await tester.tap(find.text('SAVE SIGNATURE'));
    await tester.pumpAndSettle();
    expect(find.text('SAVE SIGNATURE'), findsNothing);
    expect(find.textContaining('Saved Zyx one.'), findsOneWidget);
    final sig = c.read(userSignaturesProvider).items.single;
    expect((sig.name, sig.matchAny), ('Zyx one', false));
    expect(sig.rules.map((r) => r.kind), [RuleKind.serviceUuid, RuleKind.nameGlob]);
    expect(reg.devices.where((d) => d.signatures.any((s) => s.name == 'Zyx one')).map((d) => d.obs.name), ['Zyx-01']);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
    await db.close();
  });

  testWidgets('Signature sets: turning on Home Assistant downloads it once and shows what it adds', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final dir = Directory.systemTemp.createTempSync('sets_ui');
    addTearDown(() => dir.deleteSync(recursive: true));
    final asked = <Uri>[];
    final c = ProviderContainer(overrides: [
      signatureSetsProvider.overrideWith((ref) => SignatureSets(
            fetch: (u) async {
              asked.add(u);
              return '''
BLUETOOTH: Final[list[dict[str, bool | str | int | list[int]]]] = [
    {
        "domain": "example_ble",
        "local_name": "EXM-*",
    },
]
''';
            },
            dir: () async => dir,
            builtIn: () async => const [],
          )),
    ]);
    await _pump(tester, c, const SignatureSetsScreen());
    final store = c.read(signatureSetsProvider);
    var loaded = false;
    store.loaded.then((_) => loaded = true);
    await _until(tester, () => loaded);
    expect(find.text('Fieldwatch stock catalog'), findsOneWidget);
    expect(find.text('Home Assistant Bluetooth devices'), findsOneWidget);
    expect(find.text('Add a link or a file with +.'), findsOneWidget);
    await tester.tap(find.byType(Switch).at(1));
    await _until(tester, () => store.sets[1].updatedAt != null && store.busy.isEmpty);
    expect(asked.single.path, endsWith('homeassistant/generated/bluetooth.py'));
    expect(find.textContaining('Adds 1 signature ·'), findsOneWidget);
    expect(c.read(signatureSetsProvider).signatures.single.name, 'Example');
    await tester.tap(find.byTooltip('Add a set'));
    await tester.pumpAndSettle();
    expect(find.text('ADD A LINK'), findsOneWidget);
    expect(find.text('IMPORT A FILE'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets('My signatures lists a saved signature, toggles its alert and removes it', (tester) async {
    SharedPreferences.setMockInitialValues({
      UserSignatures.prefsKey: jsonEncode([
        const Signature(
          id: 'user-1',
          name: 'Qrs sensors',
          kind: SignatureClass.other,
          rules: [MatchRule(RuleKind.nameGlob, text: 'Qrs-*')],
          alert: true,
        ).toJson(),
      ]),
    });
    final c = ProviderContainer();
    await _pump(tester, c, const UserSignaturesScreen());
    await _settle(tester);
    expect(find.text('Qrs sensors'), findsOneWidget);
    expect(find.text('Name Qrs-* · Other'), findsOneWidget);
    await tester.tap(find.byType(Switch));
    await _settle(tester);
    expect(c.read(userSignaturesProvider).items.single.alert, isFalse);
    await tester.tap(find.byTooltip('Remove Qrs sensors'));
    await _settle(tester);
    expect(find.text('No signatures yet'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    c.dispose();
  });

  testWidgets('Wardrive report renders a session with no route and shares text', (tester) async {
    const storage = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, (call) async => null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(storage, null));
    final (c, db) = await _container();
    await _pump(
      tester,
      c,
      const WardriveReportScreen(
        session: Session(
          id: 's1',
          name: 'Drive',
          nodeId: 'default',
          startedAt: 0,
          endedAt: 125000,
          enginesActive: 0,
          detectionCount: 0,
          uniqueMacCount: 0,
          distanceKm: 0,
          exported: false,
          isWardrive: true,
        ),
      ),
    );
    await _settle(tester);
    expect(find.text('Wardrive Report'), findsOneWidget);
    expect(find.text('Seen before'), findsOneWidget);
    expect(find.text('Flock cameras'), findsOneWidget);
    expect(find.text('Uploads'), findsOneWidget);
    expect(find.byType(FlutterMap), findsNothing);
    expect(find.byTooltip('Share as text'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await db.close();
  });

  testWidgets('Seen at your stops shows its empty state on an empty database', (tester) async {
    final (c, db) = await _container();
    await _pump(tester, c, const StopsScreen());
    await _settle(tester);
    expect(find.text('Nothing seen at two stops'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await db.close();
  });

  testWidgets('Trusted networks shows empty state, then a learning network', (tester) async {
    final (c, db) = await _container();
    await _pump(tester, c, const TrustedNetworksScreen());
    await tester.pumpAndSettle();
    expect(find.text('No trusted networks'), findsOneWidget);
    await tester.runAsync(() => c.read(trustedNetworksProvider).trust('MyNetwork', const [], DateTime.now().millisecondsSinceEpoch));
    await tester.pumpAndSettle();
    expect(find.text('MyNetwork'), findsOneWidget);
    expect(find.textContaining('learning'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await db.close();
  });
}
