// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/board_caps.dart';
import 'package:oui_spy/core/node_channel_plan.dart';
import 'package:oui_spy/core/wardrive_state.dart';
import 'package:oui_spy/core/zigbee.dart';
import 'package:oui_spy/features/config/widgets/config_widgets.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/widgets/disabled_reason.dart';

const _bandLabels = {
  0: 'Same as Channels & Band',
  1: '2.4 GHz only',
  2: '5 GHz only',
  3: '2.4 and 5 GHz',
};

class MeshChannelSplitPage extends ConsumerWidget {
  const MeshChannelSplitPage({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final t = AppTheme.of(context);
    final app = ref.watch(appStateProvider);
    final wd = ref.watch(wardriveProvider);
    final cap = ref.watch(boardCapsProvider).managerOnly;
    final split = app.meshChannelSplit;
    final self = AppState.canonicalNodeId(app.nodeId);
    final nodes = [
      for (final id in app.liveKnownNodes)
        if (id != self && !app.isManagerNode(id)) id,
    ]..sort();
    final plan = Map<String, NodeChannelPlan>.of(app.nodeChannelPlan);
    NodeChannelPlan planFor(String id) =>
        plan[id] ?? NodeChannelPlan(start: wd.channelStart, end: wd.channelEnd);
    void save({bool? on, Map<String, NodeChannelPlan>? next}) =>
        ref.read(appStateProvider).setNodeChannelPlan(split: on ?? split, plan: next ?? plan);
    void setNode(String id, NodeChannelPlan p) => save(next: {...plan, id: p});
    final hint = TextStyle(color: t.textDim, fontSize: 12, height: 1.3);

    return ListView(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      children: [
        const ConfigSectionHeader(label: 'Split channels between nodes'),
        Padding(
          padding: const EdgeInsets.only(bottom: 8, left: 2),
          child: Text(
            'Off by default. While it is off, every mesh node scans the whole channel range '
            'set in Channels & Band. Turn it on to give each node its own channels.',
            style: hint,
          ),
        ),
        ConfigToggleRow(
          key: const Key('split-switch'),
          icon: Icons.call_split,
          label: 'Split channels between nodes',
          subtitle: split ? 'On: each node scans the channels below' : 'Off: every node scans every channel',
          color: AppTheme.wardrive,
          value: split,
          onChanged: cap.enabled
              ? (v) => save(
                    on: v,
                    next: v && plan.isEmpty ? evenChannelSplit(nodes, wd.channelStart, wd.channelEnd) : plan,
                  )
              : null,
        ),
        if (!cap.enabled) DisabledReason(cap.reason!),
        if (cap.enabled && split) ...[
          const SizedBox(height: 12),
          Row(
            children: [
              Expanded(
                child: Text(
                  nodes.isEmpty ? 'No node is live in the mesh right now.' : '${nodes.length} live node${nodes.length == 1 ? '' : 's'}',
                  style: hint,
                ),
              ),
              TextButton.icon(
                key: const Key('split-evenly'),
                icon: const Icon(Icons.horizontal_distribute, size: 18),
                label: const Text('Split evenly'),
                onPressed: nodes.isEmpty
                    ? null
                    : () {
                        final even = evenChannelSplit(nodes, wd.channelStart, wd.channelEnd);
                        save(next: {
                          ...plan,
                          for (final e in even.entries) e.key: e.value.copyWith(band: plan[e.key]?.band ?? 0),
                        });
                      },
              ),
            ],
          ),
          for (final id in nodes)
            _NodeChannelCard(
              key: Key('split-node-$id'),
              label: app.labelForNode(id),
              board: app.nodeBoard(id) ?? '',
              plan: planFor(id),
              onChanged: (p) => setNode(id, p),
            ),
        ],
      ],
    );
  }
}

class _NodeChannelCard extends StatelessWidget {
  const _NodeChannelCard({
    super.key,
    required this.label,
    required this.board,
    required this.plan,
    required this.onChanged,
  });

  final String label;
  final String board;
  final NodeChannelPlan plan;
  final ValueChanged<NodeChannelPlan> onChanged;

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final c5 = boardHas802154(board);
    Widget channel(String text, int value, int min, int max, ValueChanged<int> set) => Expanded(
          child: Row(
            children: [
              Text(text, style: TextStyle(color: t.textSecondary, fontSize: 13)),
              const SizedBox(width: 8),
              DropdownButton<int>(
                value: value,
                items: [
                  for (var c = min; c <= max; c++) DropdownMenuItem(value: c, child: Text('$c')),
                ],
                onChanged: (v) => v == null ? null : set(v),
              ),
            ],
          ),
        );
    return Container(
      margin: const EdgeInsets.only(top: 10),
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      decoration: BoxDecoration(
        color: t.surfaceLight,
        borderRadius: BorderRadius.circular(AppRadius.card),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: TextStyle(color: t.textPrimary, fontSize: 15, fontWeight: FontWeight.w600)),
          Text(board.isEmpty ? 'Board not reported yet' : board,
              style: TextStyle(color: t.textDim, fontSize: 12)),
          const SizedBox(height: 6),
          Text('2.4 GHz channels', style: TextStyle(color: t.textSecondary, fontSize: 12)),
          Row(
            children: [
              channel('From', plan.start, 1, plan.end, (v) => onChanged(plan.copyWith(start: v))),
              channel('To', plan.end, plan.start, 14, (v) => onChanged(plan.copyWith(end: v))),
            ],
          ),
          if (c5) ...[
            const SizedBox(height: 4),
            Text('Band', style: TextStyle(color: t.textSecondary, fontSize: 12)),
            DropdownButton<int>(
              key: const Key('split-band'),
              isExpanded: true,
              value: plan.band,
              items: [
                for (final e in _bandLabels.entries) DropdownMenuItem(value: e.key, child: Text(e.value)),
              ],
              onChanged: (v) => v == null ? null : onChanged(plan.copyWith(band: v)),
            ),
          ],
        ],
      ),
    );
  }
}
