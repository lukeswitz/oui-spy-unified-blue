// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/link/wifi_adapter_controller.dart';
import 'package:oui_spy/core/models/engine.dart';
import 'package:oui_spy/core/privacy.dart';
import 'package:oui_spy/core/wardrive_state.dart';

const phoneEngineSet = {Engine.skySpy, Engine.flockWifi};

String? engineBlockedReason(Engine e,
    {required bool boardConnected, required bool android, required bool phoneWifi, required bool adapterAttached}) {
  if (boardConnected || e == Engine.wardrive || e == Engine.foxhunter) return null;
  return switch (e) {
    Engine.skySpy => null,
    Engine.flockWifi when phoneWifi || adapterAttached => null,
    Engine.flockWifi => android
        ? 'Flock WiFi needs a board, a USB Wi-Fi adapter, or phone Wi-Fi scanning (off in receive-only mode)'
        : 'Flock WiFi needs a board. iPhones cannot scan Wi-Fi.',
    _ => '${e.label} needs a connected board',
  };
}

String? engineBlockedReasonOf(WidgetRef ref, Engine e) => engineBlockedReason(
      e,
      boardConnected: ref.read(appStateProvider).isConnected,
      android: Platform.isAndroid,
      phoneWifi: PhoneBleSource.canScanWifi && ref.read(rxOnlyProvider) != true,
      adapterAttached: ref.read(wifiAdapterControllerProvider).devices.isNotEmpty,
    );

String? targetBlockedReasonOf(WidgetRef ref, WardriveTarget t) => switch (t.phoneEngine) {
      Engine.wardrive || Engine.detector => null,
      final e => engineBlockedReasonOf(ref, e),
    };

Future<void> setEngineEnabled(WidgetRef ref, Engine e, bool on, {String? targetNodeId}) async {
  final wd = ref.read(wardriveProvider);
  if (!on && wd.ownsEngine(e)) return wd.stopOwnedEngine(e);
  final app = ref.read(appStateProvider);
  if (!app.isConnected && phoneEngineSet.contains(e)) {
    if (on) {
      final why = engineBlockedReasonOf(ref, e);
      if (why != null) throw StateError(why);
      ref.read(phoneBleSourceProvider).setActive(true);
    }
    app.setPhoneEngine(e, on);
    return;
  }
  final ble = ref.read(bleManagerProvider);
  if (on) {
    await ble.enableEngine(e, targetNodeId: targetNodeId, radio: app.engineRadio[e]);
  } else {
    if (e == Engine.foxhunter) app.endFoxhuntLiveActivity();
    await ble.disableEngine(e, targetNodeId: targetNodeId);
  }
}

List<Engine> engagedEngines(AppState app) => [
      for (final e in Engine.values)
        if (app.isEngineActive(e)) e,
    ];

Future<void> stopEngagedEngines(WidgetRef ref) async {
  final app = ref.read(appStateProvider);
  Object? failure;
  for (final e in engagedEngines(app)) {
    if (e == Engine.foxhunter && app.foxhuntViaPhone) {
      app.clearFoxhunterTarget();
      continue;
    }
    try {
      await setEngineEnabled(ref, e, false,
          targetNodeId: e == Engine.foxhunter ? app.foxhunterTargetNodeId : null);
    } catch (err) {
      failure ??= err;
    }
  }
  if (failure != null) throw failure;
}
