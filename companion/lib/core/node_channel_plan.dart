// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:typed_data';

const nodeChannelPlanTag = 0xC5;

class NodeChannelPlan {
  const NodeChannelPlan({required this.start, required this.end, this.band = 0});

  final int start;
  final int end;
  final int band;

  NodeChannelPlan copyWith({int? start, int? end, int? band}) =>
      NodeChannelPlan(start: start ?? this.start, end: end ?? this.end, band: band ?? this.band);

  String encode() => '$start,$end,$band';

  static NodeChannelPlan? decode(String s) {
    final p = s.split(',');
    if (p.length != 3) return null;
    final a = int.tryParse(p[0]), b = int.tryParse(p[1]), c = int.tryParse(p[2]);
    if (a == null || b == null || c == null || a < 1 || b > 14 || a > b) return null;
    return NodeChannelPlan(start: a, end: b, band: c & 0x03);
  }

  @override
  bool operator ==(Object other) =>
      other is NodeChannelPlan && other.start == start && other.end == end && other.band == band;

  @override
  int get hashCode => Object.hash(start, end, band);
}

Map<String, NodeChannelPlan> evenChannelSplit(List<String> nodes, int start, int end) {
  final out = <String, NodeChannelPlan>{};
  final n = nodes.length;
  if (n == 0 || start < 1 || end > 14 || start > end) return out;
  final span = end - start + 1;
  for (var i = 0; i < n; i++) {
    final s = start + (span * i) ~/ n;
    var e = start + (span * (i + 1)) ~/ n - 1;
    if (e < s) e = s;
    out[nodes[i]] = NodeChannelPlan(start: s, end: e);
  }
  return out;
}

Uint8List encodeNodeChannelPlan(bool split, Map<String, NodeChannelPlan> plan) {
  final entries = plan.entries.where((e) => e.key.length == 4).take(255).toList();
  return Uint8List.fromList([
    nodeChannelPlanTag,
    split ? 1 : 0,
    entries.length,
    for (final e in entries) ...[
      ...e.key.codeUnits,
      e.value.start,
      e.value.end,
      e.value.band & 0x03,
    ],
  ]);
}
