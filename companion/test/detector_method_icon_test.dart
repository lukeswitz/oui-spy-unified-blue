// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/detector_signatures.dart';

void main() {
  test('detector map pins show what was found', () {
    expect(detectorMethodIcon('vehicle'), Icons.directions_car);
    expect(detectorMethodIcon('tracker'), Icons.track_changes);
    expect(detectorMethodIcon('mesh'), Icons.hub);
    expect(detectorMethodIcon('camera'), Icons.videocam);
    expect(detectorMethodIcon('axon'), Icons.local_police);
    expect(detectorMethodIcon('drone_ble'), Icons.flight);
    expect(detectorMethodIcon('unknown_method'), isNull);
  });

  test('every detector method has an icon', () {
    for (final methods in detectorMethodsByBit.values) {
      for (final m in methods) {
        expect(detectorMethodIcon(m), isNotNull, reason: m);
      }
    }
  });
}
