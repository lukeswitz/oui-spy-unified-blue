// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter/material.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:shared_preferences/shared_preferences.dart';

const kHomeTourSeenKey = 'home_tour_seen';

class HomeTourKeys {
  HomeTourKeys._();
  static final connect = GlobalKey(debugLabel: 'tour-connect');
  static final phone = GlobalKey(debugLabel: 'tour-phone');
  static final scanners = GlobalKey(debugLabel: 'tour-scanners');
  static final detections = GlobalKey(debugLabel: 'tour-detections');
  static final map = GlobalKey(debugLabel: 'tour-map');
  static final settings = GlobalKey(debugLabel: 'tour-settings');
}

class TourStep {
  const TourStep(this.target, this.title, this.body, {this.pad = const EdgeInsets.all(8)});
  final GlobalKey target;
  final String title;
  final String body;
  final EdgeInsets pad;
}

const _tabPad = EdgeInsets.fromLTRB(36, 8, 36, 34);

final homeTourSteps = [
  TourStep(HomeTourKeys.connect, 'Connect a board',
      'Pair an OUI-SPY board over Bluetooth. It scans Wi-Fi and Bluetooth and can alert on its own, even with your phone in a pocket.'),
  TourStep(HomeTourKeys.phone, 'No board? Use this phone',
      'Scans with your phone\'s own Bluetooth. It finds fewer things than a board, but it works right away.'),
  TourStep(HomeTourKeys.scanners, 'What it looks for',
      'Each row is a scanner: Flock cameras, trackers, drones and more. A row lights up while it runs.'),
  TourStep(HomeTourKeys.detections, 'Detections',
      'Everything found, live as it comes in. Tap a row to see what it is and where it was.',
      pad: _tabPad),
  TourStep(HomeTourKeys.map, 'Map',
      'Where each thing was heard. The fence button on the map draws zones that alert on drones and aircraft.',
      pad: _tabPad),
  TourStep(HomeTourKeys.settings, 'Settings',
      'Choose what alerts you, set up your board, and export your data.',
      pad: _tabPad),
];

OverlayEntry? _tourEntry;
bool _tourChecked = false;

Future<void> maybeShowHomeTour(BuildContext context) async {
  if (_tourChecked) return;
  _tourChecked = true;
  final prefs = await SharedPreferences.getInstance();
  if (prefs.getBool(kHomeTourSeenKey) ?? false) return;
  if (!context.mounted) return;
  showHomeTour(context);
}

void showHomeTour(BuildContext context) {
  if (_tourEntry != null) return;
  final overlay = Overlay.of(context, rootOverlay: true);
  final steps = homeTourSteps.where((s) => s.target.currentContext != null).toList();
  if (steps.isEmpty) return;
  _tourEntry = OverlayEntry(
    builder: (_) => CoachMarks(
      steps: steps,
      onDone: () async {
        _tourEntry?.remove();
        _tourEntry = null;
        await (await SharedPreferences.getInstance()).setBool(kHomeTourSeenKey, true);
      },
    ),
  );
  overlay.insert(_tourEntry!);
}

class CoachMarks extends StatefulWidget {
  const CoachMarks({super.key, required this.steps, required this.onDone});
  final List<TourStep> steps;
  final VoidCallback onDone;

  @override
  State<CoachMarks> createState() => _CoachMarksState();
}

class _CoachMarksState extends State<CoachMarks> {
  int _i = 0;

  Rect? _rectOf(TourStep step) {
    final ctx = step.target.currentContext;
    final box = ctx?.findRenderObject() as RenderBox?;
    if (ctx == null || box == null || !box.hasSize || !box.attached) return null;
    final r = box.localToGlobal(Offset.zero) & box.size;
    var hole = Rect.fromLTRB(r.left - step.pad.left, r.top - step.pad.top, r.right + step.pad.right, r.bottom + step.pad.bottom);
    final view = Scrollable.maybeOf(ctx)?.context.findRenderObject() as RenderBox?;
    if (view != null && view.hasSize) hole = hole.intersect(view.localToGlobal(Offset.zero) & view.size);
    return hole;
  }

  void _next() {
    if (_i + 1 >= widget.steps.length) {
      widget.onDone();
    } else {
      setState(() => _i++);
    }
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final step = widget.steps[_i];
    final hole = _rectOf(step);
    final size = MediaQuery.sizeOf(context);
    final below = hole == null || hole.center.dy < size.height / 2;
    final last = _i + 1 == widget.steps.length;

    final card = Material(
      color: Colors.transparent,
      child: Container(
        constraints: const BoxConstraints(maxWidth: 380),
        padding: const EdgeInsets.fromLTRB(16, 14, 8, 6),
        decoration: BoxDecoration(
          color: t.surface,
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(color: AppTheme.accent.withValues(alpha: 0.6)),        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Text(step.title,
                  style: TextStyle(color: t.textPrimary, fontSize: 16, fontWeight: FontWeight.w700)),
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Text(step.body, style: TextStyle(color: t.textSecondary, fontSize: 13.5, height: 1.35)),
            ),
            Row(
              children: [
                Text('${_i + 1} of ${widget.steps.length}', style: TextStyle(color: t.textDim, fontSize: 12)),
                const Spacer(),
                if (!last)
                  TextButton(
                    key: const Key('tour-skip'),
                    onPressed: widget.onDone,
                    child: Text('Skip', style: TextStyle(color: t.textSecondary)),
                  ),
                TextButton(
                  key: const Key('tour-next'),
                  onPressed: _next,
                  child: Text(last ? 'Done' : 'Next'),
                ),
              ],
            ),
          ],
        ),
      ),
    );

    return Stack(
      children: [
        Positioned.fill(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: _next,
            child: CustomPaint(painter: _DimPainter(hole)),
          ),
        ),
        Positioned(
          left: 16,
          right: 16,
          top: below ? (hole?.bottom ?? size.height * 0.3) + 14 : null,
          bottom: below ? null : size.height - hole.top + 14,
          child: Align(alignment: Alignment.topCenter, child: card),
        ),
      ],
    );
  }
}

class _DimPainter extends CustomPainter {
  _DimPainter(this.hole);
  final Rect? hole;

  @override
  void paint(Canvas canvas, Size size) {
    final dim = Path()..addRect(Offset.zero & size);
    final h = hole;
    final path = h == null
        ? dim
        : Path.combine(
            PathOperation.difference,
            dim,
            Path()..addRRect(RRect.fromRectAndRadius(h, const Radius.circular(AppRadius.card))),
          );
    canvas.drawPath(path, Paint()..color = Colors.black.withValues(alpha: 0.74));
    if (h != null) {
      canvas.drawRRect(
        RRect.fromRectAndRadius(h, const Radius.circular(AppRadius.card)),
        Paint()
          ..style = PaintingStyle.stroke
          ..strokeWidth = 2
          ..color = AppTheme.accent,
      );
    }
  }

  @override
  bool shouldRepaint(_DimPainter old) => old.hole != hole;
}
