// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/ble/ble_protocol.dart';
import 'package:oui_spy/core/models/detection.dart';
import 'package:oui_spy/core/models/engine.dart';
import 'package:oui_spy/core/notifications/notification_service.dart';

List<int> _hex(String s) => [for (var i = 0; i < s.length; i += 2) int.parse(s.substring(i, i + 2), radix: 16)];

void main() {
  test('synthetic records: join flood and tag flood methods decode and are named', () {
    Detection decode(String methodHex) => BleProtocol.decodeDetection(
          _hex('00020000000002a70621210000$methodHex'
              '0000000000004d794e6574776f726b0000000000000000000000000000000000000000000000'),
          sessionId: 's',
          nodeId: 'n',
          appTimestamp: DateTime(2026),
        );
    expect(decode('0e').method, 'join_flood');
    expect(decode('0f').method, 'tag_flood');
    expect(NotificationService.detectorMethodName('join_flood'), 'Wi-Fi Join Flood');
    expect(NotificationService.detectorMethodName('tag_flood'), 'Tracker Tag Flood');
  });

  test('synthetic record: watchlist hit notification titled by its rule description', () {
    final det = BleProtocol.decodeDetection(
      _hex('00020000000001a9064a1a000001000000000000486f6d6520726f75746572000000000000000000000000000000000000000000'),
      sessionId: 's',
      nodeId: 'n',
      appTimestamp: DateTime(2026),
    );
    final (title, subtitle, body, channel) = NotificationService.detectionNotificationText(det)!;
    expect(title, 'Watchlist: Home router');
    expect(subtitle, 'Detector');
    expect(body, '-87 dBm · ch 6\n02:00:00:00:00:01');
    expect(channel, NotifChannel.detector);
  });

  test('synthetic record: probe-SSID detector record titled by its description', () {
    final det = BleProtocol.decodeDetection(
      _hex('00020000000002a70621210000050000000000004d794e6574776f726b0000000000000000000000000000000000000000000000'),
      sessionId: 's',
      nodeId: 'n',
      appTimestamp: DateTime(2026),
    );
    final (title, subtitle, body, _) = NotificationService.detectionNotificationText(det)!;
    expect(title, 'Probe request for "MyNetwork"');
    expect(subtitle, 'Detector');
    expect(body, '-89 dBm · ch 6\n02:00:00:00:00:02');
  });

  test('deauth hit carries hit, engine and device data; pwnagotchi mute keys', () {
    final det = Detection(
      id: 'x',
      sessionId: 's',
      nodeId: 'n',
      macAddress: 'de:ad:be:ef:00:01',
      engine: Engine.detector,
      method: 'deauth_storm',
      rssi: -61,
      channel: 6,
      deviceTimestampMs: 0,
      appTimestamp: DateTime(2026),
      deviceName: 'pwny',
      sourceNodeId: 'node2',
    );
    final (title, subtitle, body, channel) = NotificationService.detectionNotificationText(det)!;
    expect(title, 'Deauth Attack');
    expect(subtitle, 'Detector');
    expect(body, '-61 dBm · ch 6\npwny\nDE:AD:BE:EF:00:01\nvia node node2');
    expect(channel, NotifChannel.detector);
    expect(NotificationService.muteKeyOf(det.copyWith(method: 'pwnagotchi')), 'det:pwnagotchi');
    expect(NotificationService.muteLabel('det:pwnagotchi'), 'Pwnagotchi');
    expect(NotificationService.muteLabel('det:amazon'), 'Security cameras & Amazon');
    expect(NotificationService.muteKeyOf(det.copyWith(method: 'wifi_watchlist')), 'det:watchlist');
  });

  test('subtitle never repeats a word already in the title', () {
    expect(NotificationService.withoutTitleWords('Deauth / disassoc attack', ['Detector', 'DEAUTH', 'High']),
        'Detector · High');
    expect(NotificationService.withoutTitleWords('Flock camera', ['Flock BLE', 'FLOCK GATT']), 'BLE · GATT');
    expect(NotificationService.withoutTitleWords('Foxhunt target', ['Foxhunter', 'PROXIMITY']), 'PROXIMITY');
    expect(NotificationService.withoutTitleWords('Motorola Solutions', ['Detector', 'BLE OUI', 'Suspected']),
        'Detector · BLE OUI · Suspected');
  });

  test('drone notification carries height, speed and operator', () {
    final det = Detection(
      id: 'd',
      sessionId: 's',
      nodeId: 'n',
      macAddress: '02:00:00:00:00:01',
      engine: Engine.skySpy,
      method: 'odid_ble',
      rssi: -70,
      channel: 6,
      deviceTimestampMs: 0,
      appTimestamp: DateTime(2026),
      odid: const OdidExtension(uavId: 'UAV1', heightAgl: 42, droneSpeed: 7, operatorId: 'OP1'),
    );
    final (title, _, body, channel) = NotificationService.detectionNotificationText(det)!;
    expect(title, 'Drone: UAV1');
    expect(body, '-70 dBm · ch 6\n42 m AGL · 7 m/s · Operator OP1\n02:00:00:00:00:01');
    expect(channel, NotifChannel.drone);
    expect(NotificationService.muteKeyOf(det), 'drone');
  });
}
