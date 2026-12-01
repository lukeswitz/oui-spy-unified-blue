// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/engine_control.dart';
import 'package:oui_spy/core/models/engine.dart';

String? why(Engine e, {bool board = false, bool android = false, bool phoneWifi = false, bool adapter = false}) =>
    engineBlockedReason(e, boardConnected: board, android: android, phoneWifi: phoneWifi, adapterAttached: adapter);

void main() {
  test('a connected board runs every engine', () {
    for (final e in Engine.values) {
      expect(why(e, board: true), isNull, reason: e.name);
    }
  });

  test('iPhone with no board runs Remote ID and foxhunt only', () {
    expect(why(Engine.skySpy), isNull);
    expect(why(Engine.foxhunter), isNull);
    expect(why(Engine.flockWifi), contains('iPhones cannot scan Wi-Fi'));
    for (final e in [Engine.flockBle, Engine.detector, Engine.uniPwn, Engine.pcap]) {
      expect(why(e), contains('needs a connected board'), reason: e.name);
    }
  });

  test('Android Flock WiFi runs from phone Wi-Fi or a USB adapter', () {
    expect(why(Engine.flockWifi, android: true, phoneWifi: true), isNull);
    expect(why(Engine.flockWifi, android: true, adapter: true), isNull);
    expect(why(Engine.flockWifi, android: true), contains('USB Wi-Fi adapter'));
  });

  test('phone engines are the ones with a phone path', () {
    expect(phoneEngineSet, {Engine.skySpy, Engine.flockWifi});
  });
}
