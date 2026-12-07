// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/ble/ble_protocol.dart';
import 'package:oui_spy/core/detector_evidence.dart';
import 'package:oui_spy/core/detector_signatures.dart';
import 'package:oui_spy/core/models/detection.dart';
import 'package:oui_spy/features/feed/detection_row.dart' show detectorEvidenceLine;
import 'package:oui_spy/core/notifications/notification_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

List<int> _detectorPacket(
    {required int method, required String desc, int? confidence, int? evidence, int isFullMac = 0, int channel = 0x06}) {
  final d = utf8.encode(desc);
  return [
    0x00,
    0x02, 0x00, 0x00, 0x00, 0x00, 0x01,
    0xC4,
    channel,
    0, 0, 0, 0,
    method,
    0, 0, 0, 0, 0,
    isFullMac,
    ...d,
    ...List.filled(32 - d.length, 0),
    ?confidence,
    ?evidence,
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  SharedPreferences.setMockInitialValues({});

  test('confidence byte at ext[33] decodes; old 52-byte records read as 0', () {
    final withTier = BleProtocol.decodeDetection(
      _detectorPacket(method: 11, desc: 'Cafe cloned BSSID', confidence: 1),
      sessionId: 's', nodeId: 'n', appTimestamp: DateTime(2026),
    );
    expect(withTier.method, 'evil_twin');
    expect(withTier.detector?.confidence, 1);
    expect(withTier.detector?.filterDescription, 'Cafe cloned BSSID');

    final legacy = BleProtocol.decodeDetection(
      _detectorPacket(method: 2, desc: 'Find My tracker following 4s'),
      sessionId: 's', nodeId: 'n', appTimestamp: DateTime(2026),
    );
    expect(legacy.detector?.confidence, 0);
  });

  test('evidence byte at ext[34] says what matched; 53-byte records read as unknown', () {
    Detection dec(int? ev) => BleProtocol.decodeDetection(
          _detectorPacket(method: 18, desc: 'Tesla vehicle', confidence: 2, evidence: ev, channel: 0),
          sessionId: 's', nodeId: 'n', appTimestamp: DateTime(2026),
        );
    final tesla = dec(evName);
    expect(tesla.detector?.evidence, evName);
    expect(detectorEvidenceLine(tesla), 'Matched by Bluetooth name · High');
    expect(dec(null).detector?.evidence, 0);
    expect(detectorEvidenceLine(dec(null)), isNull);
    final moto = BleProtocol.decodeDetection(
      _detectorPacket(method: 8, desc: 'Motorola Solutions', confidence: 1, evidence: evMacPrefix),
      sessionId: 's', nodeId: 'n', appTimestamp: DateTime(2026),
    );
    expect(detectorEvidenceLine(moto), 'Matched by vendor MAC prefix only · Suspected');
    expect(detectorEvidenceLabel(evMacPrefix | evName, wifi: true), 'Matched by network name + vendor MAC prefix');
  });

  test('new detector methods 11..13 decode by name', () {
    String m(int id) => BleProtocol.decodeDetection(
          _detectorPacket(method: id, desc: 'x', confidence: 2),
          sessionId: 's', nodeId: 'n', appTimestamp: DateTime(2026),
        ).method;
    expect([m(10), m(11), m(12), m(13)], ['amazon', 'evil_twin', 'karma', 'mesh']);
  });

  test('suspected detector hits use the quiet channel and carry the tier', () {
    final det = BleProtocol.decodeDetection(
      _detectorPacket(method: 8, desc: 'Motorola Solutions', confidence: 1),
      sessionId: 's', nodeId: 'n', appTimestamp: DateTime(2026),
    );
    final (_, subtitle, _, channel) = NotificationService.detectionNotificationText(det)!;
    expect(channel, NotifChannel.detectorQuiet);
    expect(subtitle, endsWith('· Suspected'));

    final high = BleProtocol.decodeDetection(
      _detectorPacket(method: 8, desc: 'Axon (Law Enforcement)', confidence: 2),
      sessionId: 's', nodeId: 'n', appTimestamp: DateTime(2026),
    );
    expect(NotificationService.detectionNotificationText(high)!.$4, NotifChannel.detector);
  });

  test('confidence threshold only filters tiered hits', () {
    final n = NotificationService()..minDetectorConfidence = NotificationService.confHigh;
    expect(n.belowConfidence(0), isFalse);
    expect(n.belowConfidence(1), isTrue);
    expect(n.belowConfidence(2), isFalse);
    expect(n.belowConfidence(3), isFalse);
  });

  test('milestones widen: 1k 5k 10k 25k 50k then every 100k', () {
    expect(NotificationService.milestoneFor(999), 0);
    expect(NotificationService.milestoneFor(4999), 1000);
    expect(NotificationService.milestoneFor(7167), 5000);
    expect(NotificationService.milestoneFor(26000), 25000);
    expect(NotificationService.milestoneFor(99999), 50000);
    expect(NotificationService.milestoneFor(250000), 200000);
  });

  test('UTF-8 SSIDs survive decode; control bytes and malformed sequences do not crash', () {
    final det = BleProtocol.decodeDetection(
      _detectorPacket(method: 5, desc: 'Café\u0007Ñ'),
      sessionId: 's', nodeId: 'n', appTimestamp: DateTime(2026),
    );
    expect(det.detector?.filterDescription, 'CaféÑ');
    final bad = _detectorPacket(method: 5, desc: 'ab');
    bad[20] = 0xC3;
    expect(
      BleProtocol.decodeDetection(bad, sessionId: 's', nodeId: 'n', appTimestamp: DateTime(2026))
          .detector
          ?.filterDescription,
      isNotNull,
    );
  });

  test('device-info keyed fields parse past the optional temperature field', () {
    final kv = BleManager.deviceInfoKeyed(['0.7.0', 'OUISPY-ABCD', 'xiao_s3', 'node', '123456', 'proto=2', 'epoch=0a1b2c3d', 'boot=17', 'spool=1']);
    expect(kv, {'proto': '2', 'epoch': '0a1b2c3d', 'boot': '17', 'spool': '1'});
  });

  test('radio policy rides as hardware-config byte 7 only when known', () {
    final without = BleProtocol.encodeHardwareConfig(buzzer: true, led: true, neopixelBrightness: 50, buzzerVolume: 100);
    expect(without.length, 7);
    final withPol = BleProtocol.encodeHardwareConfig(
      buzzer: true, led: true, neopixelBrightness: 50, buzzerVolume: 100,
      radioPolicy: BleProtocol.radioPolicyActiveProbe | BleProtocol.radioPolicyPassiveBle,
    );
    expect(withPol.length, 8);
    expect(withPol[7], 0x03);
  });

  test('mesh signature takes the ninth mask bit', () {
    expect(sigMesh, 0x100);
    expect(sigAll & sigMesh, sigMesh);
    expect(detectorMethodsByBit[sigProbe], ['probe_ssid']);
    expect(detectorMethodsByBit[sigRogueAp], containsAll(['evil_twin', 'karma']));
    expect(sigAll & sigRogueAp, sigRogueAp);
  });

  test('Bluetooth PIN command carries six digits little-endian behind the magic', () {
    expect(BleProtocol.blePinValid('123456'), isTrue);
    expect(BleProtocol.blePinValid('012345'), isFalse);
    expect(BleProtocol.blePinValid('12345'), isFalse);
    expect(BleProtocol.blePinValid('1234567'), isFalse);
    expect(BleProtocol.blePinValid('12a456'), isFalse);
    expect(BleProtocol.encodeBlePin(987654), [0x14, 0xC0, 0xDE, 0x06, 0x12, 0x0F, 0x00]);
  });

  test('node identify, locate and reboot ride engine control with the target envelope', () {
    expect(BleProtocol.encodeNodeIdentify('AB12'),
        [0x20, 0x00, 0xFE, 0x41, 0x42, 0x31, 0x32, 0x00, 10, 0x03]);
    expect(BleProtocol.encodeNodeIdentify(null, seconds: 5, beep: false), [0x20, 0x00, 5, 0x02]);
    expect(BleProtocol.encodeNodeLocate('AB12', on: false), [0x21, 0x00, 0xFE, 0x41, 0x42, 0x31, 0x32, 0x00, 0]);
    expect(BleProtocol.encodeNodeReboot(null), [0x22, 0x00, 0xC0, 0xDE]);
  });

  test('wearable, vehicle and drone signatures decode from methods 17-19', () {
    for (final (m, name, bit) in [
      (17, 'wearable_cam', sigWearable),
      (18, 'vehicle', sigVehicle),
      (19, 'drone_ble', sigDrone),
    ]) {
      final d = BleProtocol.decodeDetection(
        _detectorPacket(method: m, desc: 'GoPro camera', confidence: 2),
        sessionId: 's', nodeId: 'n', appTimestamp: DateTime(2026),
      );
      expect(d.method, name);
      expect(detectorMethodsByBit[bit], [name]);
      expect(sigAll & bit, bit);
      expect(NotificationService.detectorMethodName(name), isNotNull);
    }
    expect(sigAll, 0x3FFF);
    expect(detectorSignatures.map((s) => s.bit).toSet().length, detectorSignatures.length);
  });
}
