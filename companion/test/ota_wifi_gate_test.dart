// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/ota/ota_service.dart';
import 'package:oui_spy/features/config/ota_progress_stepper.dart';

class _BoardEvents extends BleManager {
  final StreamController<({int status, int bytesRead})> events =
      StreamController<({int status, int bytesRead})>.broadcast();

  @override
  Stream<({int status, int bytesRead})> get wifiOtaUpdates => events.stream;
}

OtaRelease _release() => OtaRelease(
      tag: 'v0.7.1',
      version: const [0, 7, 1],
      assetName: 'oui-spy-node-xiao_c5-v0.7.1.bin',
      assetUrl: 'https://example.invalid/oui-spy-node-xiao_c5-v0.7.1.bin',
      body: '',
      publishedAt: DateTime.utc(2026, 12, 17),
    );

void main() {
  test('WiFi update still sends while an earlier update marked the board active', () async {
    final ota = OtaService(BleManager());
    final phases = <OtaPhase>[];
    final sub = ota.progress.listen((p) => phases.add(p.phase));
    ota.markOtaActive(ttl: const Duration(minutes: 8));

    final ok = await ota.performWifiUpdate(_release());
    await Future<void>.delayed(Duration.zero);

    expect(ok, isFalse);
    expect(phases.first, OtaPhase.uploading);
    expect(phases.last, OtaPhase.error);
    await sub.cancel();
    ota.clearOtaActive();
  });

  test('a WiFi update error from the board clears the active flag and reports it', () async {
    final ble = _BoardEvents();
    final ota = OtaService(ble);
    final errors = <String?>[];
    final sub = ota.progress.listen((p) {
      if (p.phase == OtaPhase.error) errors.add(p.error);
    });
    ota.markOtaActive();

    ble.events.add((status: 0x82, bytesRead: 0));
    await Future<void>.delayed(Duration.zero);

    expect(ota.otaActive.value, isFalse);
    expect(errors, ['Download failed (HTTP/HTTPS)']);
    expect(ota.lastWifiError, 0x82);
    await sub.cancel();
  });

  test('each WiFi update error marks the step where it happened', () {
    expect(OtaStepperModel.fromWifi(0x80, 0).failedIndex, 0);
    expect(OtaStepperModel.fromWifi(0x81, 0).failedIndex, 0);
    expect(OtaStepperModel.fromWifi(0x82, 0).failedIndex, 1);
    expect(OtaStepperModel.fromWifi(0x83, 0).failedIndex, 2);
    expect(OtaStepperModel.fromWifi(0x84, 0).failedIndex, 1);
    expect(OtaStepperModel.fromWifi(0x83, 0).detail, 'Image validation failed');
  });

  test('WiFi progress from the board leaves the active flag set', () async {
    final ble = _BoardEvents();
    final ota = OtaService(ble);
    ota.markOtaActive();

    ble.events.add((status: 0x03, bytesRead: 16384));
    await Future<void>.delayed(Duration.zero);

    expect(ota.otaActive.value, isTrue);
    ota.clearOtaActive();
  });
}
