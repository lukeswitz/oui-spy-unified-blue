// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/node_channel_plan.dart';

void main() {
  test('even split gives each node its own part of the range', () {
    final p = evenChannelSplit(['AAAA', 'BBBB'], 1, 11);
    expect(p['AAAA'], const NodeChannelPlan(start: 1, end: 5));
    expect(p['BBBB'], const NodeChannelPlan(start: 6, end: 11));
    expect(evenChannelSplit(['AAAA'], 1, 11)['AAAA'], const NodeChannelPlan(start: 1, end: 11));
    expect(evenChannelSplit(const [], 1, 11), isEmpty);
  });

  test('the wire form matches the firmware layout: tag, split, count, then id, start, end, band', () {
    final b = encodeNodeChannelPlan(true, {
      'AAAA': const NodeChannelPlan(start: 1, end: 6, band: 2),
      'TOOLONG': const NodeChannelPlan(start: 1, end: 11),
    });
    expect(b, [0xC5, 1, 1, 0x41, 0x41, 0x41, 0x41, 1, 6, 2]);
    expect(encodeNodeChannelPlan(false, const {}), [0xC5, 0, 0]);
  });

  test('saved plans round-trip and reject bad ranges', () {
    const p = NodeChannelPlan(start: 3, end: 9, band: 3);
    expect(NodeChannelPlan.decode(p.encode()), p);
    expect(NodeChannelPlan.decode('9,3,0'), isNull);
    expect(NodeChannelPlan.decode('0,3,0'), isNull);
    expect(NodeChannelPlan.decode('1,15,0'), isNull);
  });
}
