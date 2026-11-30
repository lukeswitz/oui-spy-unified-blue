// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/board_caps.dart';
import 'package:oui_spy/core/find_it.dart';
import 'package:oui_spy/core/models/engine.dart';
import 'package:oui_spy/features/engines/find_it_pulse.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/widgets/disabled_reason.dart';
import 'package:oui_spy/widgets/info_sheet.dart';

class FoxhunterScreen extends ConsumerStatefulWidget {
  const FoxhunterScreen({super.key});

  @override
  ConsumerState<FoxhunterScreen> createState() => _FoxhunterScreenState();
}

class _FoxhunterScreenState extends ConsumerState<FoxhunterScreen> {
  final _macController = TextEditingController();
  String? _lastSyncedTarget;
  bool _buzz = true;
  Timer? _tick;

  @override
  void initState() {
    super.initState();
    _tick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _tick?.cancel();
    _macController.dispose();
    super.dispose();
  }

  int _channelForMac(String mac) {
    final state = ref.read(appStateProvider);
    final macLower = mac.toLowerCase();
    for (final d in state.recentDetections) {
      if (d.macAddress.toLowerCase() == macLower && d.channel > 0) {
        return d.channel;
      }
    }
    return 0;
  }

  void _setTarget() {
    final mac = _macController.text.trim();
    if (mac.length != 17) return;
    final channel = _channelForMac(mac);
    final st = ref.read(appStateProvider);
    final node = st.isManagerConnected ? st.foxhunterTargetNodeId : null;
    st.setFoxhunterTarget(mac, channel: channel, nodeId: node);
  }

  void _clearTarget() {
    ref.read(appStateProvider).clearFoxhunterTarget();
    _macController.clear();
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final state = ref.watch(appStateProvider);
    final isActive = state.isEngineActive(Engine.foxhunter);
    final target = state.foxhunterTarget;
    final reading = target == null ? null : state.foxhunterReading();
    final rssi = reading?.rssi ?? state.foxhunterRssi;
    final intervalMs = state.foxhunterIntervalMs;
    final channel = state.foxhunterChannel;
    final targetLost = isActive && intervalMs == 0 && reading == null;
    final canBuzz = findItHapticsAvailable();
    final managerCap = ref.watch(boardCapsProvider).managerOnly;
    final normalized = ((rssi + 100) / 70).clamp(0.0, 1.0);
    final color = targetLost
        ? t.textDim
        : Color.lerp(AppTheme.error, AppTheme.success, normalized)!;

    if (target != null && target != _lastSyncedTarget) {
      _macController.text = target;
    }
    _lastSyncedTarget = target;

    return Scaffold(
      backgroundColor: t.background,
      appBar: AppBar(
        title: const Text('FOXHUNTER'),
        actions: [
          IconButton(
            icon: const Icon(Icons.info_outline),
            tooltip: 'About',
            onPressed: () => showInfoSheet(context, t, 'Foxhunter', const [
              'Tracks one target device by its signal strength.',
              'Beep rate rises as you get closer; boards without a buzzer show an RSSI meter instead.',
              'Pick a target, then move around to narrow down where it is.',
            ]),
          ),
          Container(
            margin: const EdgeInsets.only(right: 8),
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
            decoration: BoxDecoration(
              color: (isActive ? AppTheme.foxhunter : t.textDim).withValues(alpha: 0.15),
              borderRadius: BorderRadius.circular(AppRadius.chip),
              border: Border.all(
                color: (isActive ? AppTheme.foxhunter : t.textDim).withValues(alpha: 0.3),
              ),
            ),
            child: Text(
              isActive
                  ? (channel > 0 ? 'CH $channel' : 'SCANNING')
                  : 'OFF',
              style: TextStyle(
                color: isActive ? AppTheme.foxhunter : t.textDim,
                fontSize: 10, fontWeight: FontWeight.w700, letterSpacing: 1,
              ),
            ),
          ),
          if (target != null)
            IconButton(
              icon: Icon(Icons.clear, color: AppTheme.error),
              onPressed: _clearTarget,
              tooltip: 'Clear target',
            ),
        ],
      ),
      body: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          children: [
            _NodeTargetPicker(
              selected: state.foxhunterTargetNodeId,
              enabled: !isActive && managerCap.enabled,
              onChanged: (v) =>
                  ref.read(appStateProvider).setFoxhunterTargetNode(v),
            ),
            if (!managerCap.enabled) DisabledReason(managerCap.reason!),
            const SizedBox(height: 12),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _macController,
                    style: TextStyle(color: t.textPrimary, fontFamily: AppTheme.mono, fontSize: 14),
                    decoration: const InputDecoration(
                      hintText: 'AA:BB:CC:DD:EE:FF',
                      labelText: 'Target MAC',
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                ElevatedButton(
                  onPressed: target != null
                      ? _clearTarget
                      : ((state.isManagerConnected &&
                              state.foxhunterTargetNodeId == null)
                          ? null
                          : _setTarget),
                  style: target != null
                      ? ElevatedButton.styleFrom(
                          backgroundColor: AppTheme.error)
                      : null,
                  child: Text(target != null ? 'STOP' : 'HUNT'),
                ),
              ],
            ),
            if (target != null) ...[
              const SizedBox(height: 8),
              Row(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Container(
                    width: 6, height: 6,
                    decoration: BoxDecoration(
                      color: isActive ? AppTheme.foxhunter : t.textDim,
                      shape: BoxShape.circle,
                    ),
                  ),
                  const SizedBox(width: 6),
                  Text(
                    'Tracking: ${target.toUpperCase()}',
                    style: TextStyle(
                      color: isActive ? AppTheme.foxhunter : t.textDim,
                      fontSize: 11, fontFamily: AppTheme.mono,
                    ),
                  ),
                  if (channel > 0) ...[
                    const SizedBox(width: 8),
                    Text('CH $channel',
                      style: TextStyle(
                        color: AppTheme.foxhunter.withValues(alpha: 0.6),
                        fontSize: 10, fontFamily: AppTheme.mono,
                      ),
                    ),
                  ],
                ],
              ),
            ],
            const Spacer(),
            SizedBox(
              width: 200, height: 200,
              child: FindItPulse(
                rssi: reading?.rssi,
                color: color,
                onPulse: _buzz && canBuzz ? HapticFeedback.heavyImpact : null,
                child: CustomPaint(
                  painter: RssiGaugePainter(rssi: rssi, normalized: normalized, color: color),
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text('$rssi', style: TextStyle(
                          color: color, fontSize: 48, fontWeight: FontWeight.w300, fontFamily: AppTheme.mono,
                        )),
                        Text(targetLost ? 'LOST' : 'dBm', style: TextStyle(
                          color: color.withValues(alpha: 0.6), fontSize: 14,
                        )),
                      ],
                    ),
                  ),
                ),
              ),
            ),
            if (target != null) ...[
              const SizedBox(height: 12),
              Text(
                key: const Key('find-it-heard-by'),
                reading == null
                    ? 'Waiting for a node to hear it.'
                    : 'Strongest at ${state.labelForNode(reading.nodeId)}. Walk toward the faster pulse.',
                textAlign: TextAlign.center,
                style: TextStyle(color: t.textDim, fontSize: 12),
              ),
              TextButton.icon(
                key: const Key('find-it-buzz'),
                onPressed: canBuzz ? () => setState(() => _buzz = !_buzz) : null,
                icon: Icon(_buzz && canBuzz ? Icons.vibration : Icons.mobile_off, size: 18),
                label: Text(_buzz && canBuzz ? 'Buzz on' : 'Buzz off'),
              ),
              if (!canBuzz) const DisabledReason('This device cannot vibrate: no phone buzz on a Mac or Linux.'),
            ],
            const SizedBox(height: 24),
            Text(targetLost ? 'TARGET LOST — scanning...' : 'Beep interval: ${intervalMs}ms',
                style: TextStyle(
                  color: targetLost ? AppTheme.error.withValues(alpha: 0.7) : t.textDim,
                  fontSize: 11, fontFamily: AppTheme.mono,
                )),
            const Spacer(),
          ],
        ),
      ),
    );
  }
}

class _NodeTargetPicker extends ConsumerWidget {
  const _NodeTargetPicker({
    required this.selected,
    required this.enabled,
    required this.onChanged,
  });
  final String? selected;
  final bool enabled;
  final ValueChanged<String?> onChanged;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final appState = ref.watch(appStateProvider);
    final t = AppTheme.of(context);
    final nodes = appState.liveKnownNodes.toList()..sort();
    if (nodes.isEmpty) {
      return Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: t.surface,
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(color: t.border),
        ),
        child: Text('No mesh nodes seen yet.',
            style: TextStyle(color: t.textDim, fontSize: 12)),
      );
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: t.surface,
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: t.border),
      ),
      child: Row(
        children: [
          Icon(Icons.memory, color: t.textDim, size: 18),
          const SizedBox(width: 8),
          Text('HUNT FROM',
              style: TextStyle(color: t.textDim, fontSize: 11, letterSpacing: 1.5)),
          const SizedBox(width: 8),
          Expanded(
            child: DropdownButton<String>(
              isExpanded: true,
              value: nodes.contains(selected) ? selected : null,
              hint: const Text('— Pick Node —'),
              underline: const SizedBox.shrink(),
              onChanged: enabled ? onChanged : null,
              items: nodes.map((id) {
                final label = appState.labelForNode(id);
                return DropdownMenuItem(
                  value: id,
                  child: Text(label == id ? id : '$label ($id)',
                      overflow: TextOverflow.ellipsis, maxLines: 1),
                );
              }).toList(),
            ),
          ),
        ],
      ),
    );
  }
}

class RssiGaugePainter extends CustomPainter {
  RssiGaugePainter({required this.rssi, required this.normalized, required this.color});
  final int rssi;
  final double normalized;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final center = Offset(size.width / 2, size.height / 2);
    final radius = size.width / 2 - 8;

    final bgPaint = Paint()
      ..color = AppTheme.border
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6
      ..strokeCap = StrokeCap.round;

    canvas.drawArc(Rect.fromCircle(center: center, radius: radius),
        math.pi * 0.75, math.pi * 1.5, false, bgPaint);

    final valuePaint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 6
      ..strokeCap = StrokeCap.round;

    canvas.drawArc(Rect.fromCircle(center: center, radius: radius),
        math.pi * 0.75, math.pi * 1.5 * normalized, false, valuePaint);
  }

  @override
  bool shouldRepaint(covariant RssiGaugePainter old) =>
      old.rssi != rssi || old.normalized != normalized;
}
