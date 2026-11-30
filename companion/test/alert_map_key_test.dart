// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/notifications/notification_service.dart';

void main() {
  test('an iPhone alert key matches the scan detection of the same device', () {
    const uuid = '0f1e2d3c-4b5a-6978-8796-a5b4c3d2e1f0';
    expect(NotificationService.alertMapKey('BLE:${uuid.toUpperCase()}'), uuid.toUpperCase());
    expect(NotificationService.alertMapKey('aa:bb:cc:dd:ee:ff'), 'AA:BB:CC:DD:EE:FF');
  });
}
