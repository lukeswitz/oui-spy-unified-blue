// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter/material.dart';
import 'package:oui_spy/theme/app_theme.dart';

class DAction {
  const DAction({
    required this.icon,
    required this.label,
    required this.onTap,
    this.key,
    this.primary = false,
    this.danger = false,
  });
  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final Key? key;
  final bool primary;
  final bool danger;
}

class DActionGrid extends StatelessWidget {
  const DActionGrid({super.key, required this.actions});
  final List<DAction> actions;

  static const double _gap = 8;
  static const double _minTile = 84;
  static const double _tileHeight = 92;

  @override
  Widget build(BuildContext context) {
    if (actions.isEmpty) return const SizedBox.shrink();
    return LayoutBuilder(builder: (context, box) {
      final cols = (box.maxWidth / _minTile).floor().clamp(3, 6);
      final w = (box.maxWidth - _gap * (cols - 1)) / cols;
      return Wrap(
        spacing: _gap,
        runSpacing: _gap,
        children: [
          for (final a in actions)
            SizedBox(width: w, height: _tileHeight, child: _tile(context, a)),
        ],
      );
    });
  }

  Widget _tile(BuildContext context, DAction a) {
    final t = AppTheme.of(context);
    const shape = RoundedRectangleBorder(borderRadius: BorderRadius.all(Radius.circular(AppRadius.control)));
    const pad = EdgeInsets.fromLTRB(2, 8, 2, 6);
    final label = Text(
      a.label,
      maxLines: 4,
      overflow: TextOverflow.ellipsis,
      textAlign: TextAlign.center,
      style: const TextStyle(fontSize: 11.5, height: 1.15, fontWeight: FontWeight.w500),
    );
    Widget body(Color? iconColor) => Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(a.icon, size: 20, color: iconColor),
            const SizedBox(height: 4),
            Flexible(child: label),
          ],
        );
    if (a.primary) {
      return ElevatedButton(
        key: a.key,
        onPressed: a.onTap,
        style: ElevatedButton.styleFrom(minimumSize: Size.zero, padding: pad, shape: shape),
        child: body(a.onTap == null ? null : t.buttonMark),
      );
    }
    return OutlinedButton(
      key: a.key,
      onPressed: a.onTap,
      style: OutlinedButton.styleFrom(
        minimumSize: Size.zero,
        padding: pad,
        shape: shape,
        side: a.danger ? BorderSide(color: AppTheme.error) : null,
        foregroundColor: a.danger ? AppTheme.error : null,
      ),
      child: body(null),
    );
  }
}
