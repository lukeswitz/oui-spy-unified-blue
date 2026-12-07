// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:async';

import 'package:flutter/foundation.dart' show LicenseEntryWithLineBreaks, LicenseRegistry;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:oui_spy/app.dart';
import 'package:oui_spy/features/detections/detections_screen.dart';
import 'package:oui_spy/bench_hook.dart';
import 'package:oui_spy/smoke_hook.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/ble/gatt_uuids.dart';
import 'package:oui_spy/core/capture_recorder.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/detector_signatures.dart' show detectorSigMaskProvider;
import 'package:oui_spy/core/notifications/class_alerts.dart' show detectorHitOf;import 'package:oui_spy/core/melody_state.dart';
import 'package:oui_spy/core/wardrive_state.dart';
import 'package:oui_spy/core/debug_log.dart';
import 'package:oui_spy/core/link/usb_autoconnect.dart';
import 'package:oui_spy/core/link/wifi_adapter_controller.dart';
import 'package:oui_spy/core/meshtastic/mesh_alerts.dart';
import 'package:oui_spy/core/meshtastic/meshtastic_state.dart';
import 'package:oui_spy/core/notifications/live_activity_service.dart';
import 'package:oui_spy/core/notifications/notification_service.dart';
import 'package:oui_spy/core/oui/oui_lookup_service.dart';
import 'package:oui_spy/core/phone_watch.dart';
import 'package:oui_spy/core/probes/probe_store.dart';
import 'package:oui_spy/core/watch_alerts.dart';
import 'package:oui_spy/core/triangulation_state.dart';
import 'package:oui_spy/core/prefs.dart';
import 'package:oui_spy/core/update/update_controller.dart';
import 'package:oui_spy/features/onboarding/permissions_screen.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

void main() async {
  WidgetsFlutterBinding.ensureInitialized();
  LicenseRegistry.addLicense(() async* {
    yield LicenseEntryWithLineBreaks(
      const ['Fieldwatch', 'buttplug.io', 'Theengs Decoder', 'WhisperPair', 'Home Assistant', 'ouispy-detector'],
      await rootBundle.loadString('NOTICE'),
    );
  });
  await DebugLog.init();

  FlutterError.onError = (details) {
    DebugLog.log('FLUTTER ERROR: ${details.exceptionAsString()}');
    FlutterError.presentError(details);
  };
  WidgetsBinding.instance.platformDispatcher.onError = (error, stack) {
    DebugLog.log('UNCAUGHT: $error\n$stack');
    return true;
  };

  // System UI overlay adapts per-theme in MaterialApp; set transparent here.
  SystemChrome.setSystemUIOverlayStyle(
    const SystemUiOverlayStyle(
      statusBarColor: Colors.transparent,
    ),
  );

  final prefs = await SharedPreferences.getInstance();
  final container = ProviderContainer(
    overrides: [sharedPreferencesProvider.overrideWithValue(prefs), ...smokeOverrides()],
  );

  if (!const bool.fromEnvironment('BENCH')) {
    final steps = await pendingPermissionSteps(prefs);
    if (steps.isNotEmpty) {
      final done = Completer<void>();
      runApp(UncontrolledProviderScope(
        container: container,
        child: PermissionsOnboardingApp(onDone: done.complete, steps: steps),
      ));
      await done.future;
    }
    await prefs.setBool(kPermissionsOnboardedKey, true);
  }

  // Load OUI vendor database (async, non-blocking)
  container.read(ouiLookupProvider).init();

  // Initialize notification service (async, non-blocking)
  container.read(notificationServiceProvider).init(ask: false);

  // Initialize Live Activity service (iOS Dynamic Island, non-blocking)
  container.read(liveActivityServiceProvider).init();

  container.read(appStateProvider);
  container.read(wardriveProvider);
  container.read(bleManagerProvider).classifyDetector = (d) {
    final reg = container.read(deviceRegistryProvider);
    final dev = reg.explain(d);
    return detectorHitOf(dev, container.read(detectorSigMaskProvider), evidenceOf: (s) => reg.evidenceOf(dev, s));
  };
  container.read(deviceRegistryProvider);
  if (const int.fromEnvironment('BENCH') == 0) container.read(captureRecorderProvider);
  container.read(probeStoreProvider);
  container.read(melodyProvider);
  container.read(usbAutoConnectProvider);
  container.read(wifiAdapterControllerProvider);
  container.read(phoneWatchProvider);
  container.read(watchAlertsProvider);
  container.read(triangulationProvider);
  container.read(meshAlertProvider);
  container.read(meshtasticProvider);

  runApp(UncontrolledProviderScope(
    container: container,
    child: const OuiSpyApp(),
  ));

  final notif = container.read(notificationServiceProvider);
  notif.onTap = (kind) => _openFromNotification(container, kind);
  WidgetsBinding.instance.addPostFrameCallback((_) {
    final kind = notif.takeLaunchKind();
    if (kind != null) _openFromNotification(container, kind);
  });

  if (container.read(updateCheckAtLaunchProvider)) {
    unawaited(container.read(updateControllerProvider.notifier).check(quiet: true));
  }

  runBenchIfEnabled(container);
  runSmokeIfEnabled(container);

  WidgetsBinding.instance.addPostFrameCallback((_) {
    _forceCleanBleState().then((_) async {
      if (await container.read(usbAutoConnectProvider).connectFirstAttached()) return;
      final prefs = await SharedPreferences.getInstance();
      final autoConnect = prefs.getBool('autoConnectEnabled') ?? false;
      final offlineScan = prefs.getBool('offlineScanEnabled') ?? false;
      if (autoConnect || offlineScan) {
        await _autoConnect(container);
      }
    });
  });
}

void _openFromNotification(ProviderContainer container, String kind) {
  final view = viewForAlertKind(kind);
  if (view == null) return;
  container.read(detectionsViewProvider.notifier).state = view;
  container.read(routerProvider).go('/detections');
}

Future<void> _forceCleanBleState() async {
  try {
    await Future.delayed(const Duration(milliseconds: 500));
    final connected = FlutterBluePlus.connectedDevices;
    for (final d in connected) {
      if (d.platformName.contains('OUI-SPY')) continue;
      try {
        await d.disconnect(queue: false);
        DebugLog.log('BLE: force-disconnect on launch ${d.platformName}');
      } on Exception catch (e) {
        DebugLog.log('BLE: force-disconnect error $e');
      }
    }
  } on Exception catch (e) {
    DebugLog.log('BLE: force-clean failed $e');
  }
}

Future<void> _autoConnect(ProviderContainer container) async {
  try {
    await Future.delayed(const Duration(seconds: 2));
    final adapterState = await FlutterBluePlus.adapterState
        .firstWhere((s) => s != BluetoothAdapterState.unknown)
        .timeout(const Duration(seconds: 5), onTimeout: () => BluetoothAdapterState.off);

    if (adapterState != BluetoothAdapterState.on) {
      DebugLog.log('AUTO: BLE not on ($adapterState)');
      return;
    }

    container.read(bleManagerProvider).signalAutoReconnect(true);
    final stops = container.read(bleManagerProvider).stopCount;
    bool stopped() {
      final s = container.read(bleManagerProvider).stopCount != stops;
      if (s) DebugLog.log('AUTO: stopped by user');
      return s;
    }

    final prefs = await SharedPreferences.getInstance();
    final lastPrimaryId = prefs.getString('lastPrimaryDeviceId');

    final connected = FlutterBluePlus.connectedDevices;
    BluetoothDevice? connMgr;
    BluetoothDevice? connNode;
    for (final device in connected) {
      if (!device.platformName.contains('OUI-SPY')) continue;
      if (device.platformName.toUpperCase().contains('MGR')) {
        connMgr = device;
      } else {
        connNode ??= device;
      }
    }
    if (connMgr != null) {
      DebugLog.log('AUTO: reconnecting to system-remembered manager ${connMgr.platformName}');
      final ble = container.read(bleManagerProvider);
      await ble.connect(connMgr, sessionId: const Uuid().v4());
      ble.markAsPrimary();
      await _onConnected(container, connMgr.remoteId.toString());
      return;
    }

    final paired = await BleManager.pairedBoards();
    if (paired.isNotEmpty) {
      final pick = paired.firstWhere((b) => b.id == lastPrimaryId,
          orElse: () => paired.firstWhere((b) => b.name.contains('MGR'), orElse: () => paired.first));
      DebugLog.log('AUTO: connecting to paired ${pick.name} without a scan');
      if (await container.read(bleManagerProvider).connectByIdAndReady(pick.id, autoConnect: true)) {
        await _onConnected(container, pick.id);
        return;
      }
      if (stopped()) return;
      DebugLog.log('AUTO: paired board not reachable — scanning for boards open to pairing');
    }

    final lastPrimaryIsManager = prefs.getBool('lastPrimaryIsManager') ?? false;

    DebugLog.log('AUTO: scanning (OUI-SPY service filter, 8s)...');

    final completer = Completer<BluetoothDevice?>();
    BluetoothDevice? preferredDevice;
    Timer? fallbackGrace;

    final sub = FlutterBluePlus.onScanResults.listen((results) {
      for (final r in results) {
        final name = r.device.platformName;
        final advName = r.advertisementData.advName;
        final id = r.device.remoteId.toString();
        final serviceUuids = r.advertisementData.serviceUuids;

        // Match by name or by service UUID
        final nameMatch = name.contains('OUI-SPY') ||
            name.contains('OUI') ||
            advName.contains('OUI-SPY') ||
            advName.contains('OUI');
        final uuidMatch = serviceUuids.any(
            (u) => u.toString().endsWith('0a15-4b70-ba00-c010ae1ba01c'));
        final isOuiSpy = nameMatch || uuidMatch;

        if (name.isNotEmpty || advName.isNotEmpty || uuidMatch) {
          DebugLog.log('AUTO: saw "$name"/"$advName" $id uuids=$serviceUuids');
        }

        if (isOuiSpy) {
          final isMgr = name.toUpperCase().contains('MGR') ||
              advName.toUpperCase().contains('MGR');
          if (isMgr) {
            DebugLog.log('AUTO: MANAGER MATCH (preferred): $name/$advName');
            FlutterBluePlus.stopScan();
            if (!completer.isCompleted) completer.complete(r.device);
            return;
          }
          if (lastPrimaryId != null && id == lastPrimaryId) {
            DebugLog.log('AUTO: lastPrimary match — connecting now: $name/$advName');
            FlutterBluePlus.stopScan();
            if (!completer.isCompleted) completer.complete(r.device);
            return;
          } else if (preferredDevice == null) {
            preferredDevice = r.device;
            DebugLog.log('AUTO: node MATCH (fallback): $name/$advName');
            fallbackGrace = Timer(const Duration(milliseconds: 1500), () {
              if (!completer.isCompleted) completer.complete(preferredDevice);
            });
          }
        }
      }
    });

    FlutterBluePlus.startScan(
        withServices: [GattUuids.service],
        timeout: const Duration(seconds: 8));

    final found = await completer.future
        .timeout(const Duration(seconds: 10),
            onTimeout: () => preferredDevice ?? connNode);

    fallbackGrace?.cancel();
    await sub.cancel();
    await FlutterBluePlus.stopScan();
    if (stopped()) return;

    if (found == null &&
        lastPrimaryIsManager &&
        lastPrimaryId != null &&
        lastPrimaryId.isNotEmpty) {
      DebugLog.log('AUTO: nothing advertising — reconnect by id $lastPrimaryId (manager)');
      final ble = container.read(bleManagerProvider);
      final ok = await ble.connectByIdAndReady(lastPrimaryId,
          timeout: const Duration(seconds: 12));
      if (ok) {
        ble.markAsPrimary();
        await _onConnected(container, lastPrimaryId);
        return;
      }
      DebugLog.log('AUTO: reconnect by id failed');
      if (stopped()) return;
    }

    if (found != null) {
      DebugLog.log('AUTO: connecting to ${found.platformName}...');
      final ble = container.read(bleManagerProvider);
      await ble.connect(found, sessionId: const Uuid().v4());
      ble.markAsPrimary();
      await _onConnected(container, found.remoteId.toString());
      DebugLog.log('AUTO: connected');
    } else {
      DebugLog.log('AUTO: no OUI-SPY found after scan');
      container.read(bleManagerProvider).signalAutoReconnect(false);
    }
  } catch (e) {
    DebugLog.log('AUTO: failed: $e');
    container.read(bleManagerProvider).signalAutoReconnect(false);
  }
}

Future<void> _onConnected(ProviderContainer container, String deviceId) async {
  final prefs = await SharedPreferences.getInstance();
  await prefs.setString('lastPrimaryDeviceId', deviceId);
}

