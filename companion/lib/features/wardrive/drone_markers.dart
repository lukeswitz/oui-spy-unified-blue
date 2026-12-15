// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:latlong2/latlong.dart';
import 'package:oui_spy/core/classify/class_style.dart';
import 'package:oui_spy/core/detector_signatures.dart';
import 'package:oui_spy/core/drone_flights.dart';
import 'package:oui_spy/core/drone_tags.dart';
import 'package:oui_spy/core/models/detection.dart';
import 'package:oui_spy/core/models/engine.dart';
import 'package:oui_spy/core/oui/oui_lookup_service.dart';
import 'package:oui_spy/theme/app_theme.dart';

class FanGeometry {
  const FanGeometry(this.angle, this.length);
  final double angle;
  final double length;
}

/// Rounded key identifying co-located markers (same plotted point).
String plotKey(Detection d) {
  final rid = d.engine == Engine.skySpy ? droneRidPoint(d) : null;
  final lat = rid?.latitude ?? d.latitude;
  final lon = rid?.longitude ?? d.longitude;
  if (lat == null || lon == null) return '';
  return '${(lat * 1e5).round()},${(lon * 1e5).round()}';
}

FanGeometry fanGeometry(int index, int count,
    {double baseAngle = -pi / 2, double spacing = 30}) {
  if (count <= 1) return FanGeometry(baseAngle, 23);
  final r0 = max(19.0, spacing * 0.9);
  final single = count * spacing / (2 * pi);
  if (single <= r0 + 2 * spacing) {
    return FanGeometry(baseAngle + 2 * pi * index / count, max(r0, single));
  }
  var start = 0;
  for (var ring = 0;; ring++) {
    final radius = r0 + ring * spacing;
    final cap = max(1, (2 * pi * radius / spacing).floor());
    if (index < start + cap) {
      final inRing = min(cap, count - start);
      final stagger = ring.isOdd ? pi / inRing : 0.0;
      return FanGeometry(
          baseAngle + stagger + 2 * pi * (index - start) / inRing, radius);
    }
    start += cap;
  }
}

class FannedPin extends StatelessWidget {
  const FannedPin({
    super.key,
    required this.geo,
    required this.head,
    required this.lineColor,
    this.headExtent = 40.0,
    this.mapRefZoom,
    this.minMapScale = 0,
  });
  final FanGeometry geo;
  final Widget head;
  final Color lineColor;
  final double headExtent;
  final double? mapRefZoom;
  final double minMapScale;

  static double mapScale(double zoom, double refZoom, double minScale) =>
      max(minScale, pow(2, zoom - refZoom).toDouble());

  @override
  Widget build(BuildContext context) {
    final box = (geo.length + headExtent) * 2;
    final dx = geo.length * cos(geo.angle);
    final dy = geo.length * sin(geo.angle);
    final body = _body(box, dx, dy);
    final r = mapRefZoom;
    if (r == null) return body;
    final s = mapScale(MapCamera.of(context).zoom, r, minMapScale);
    return OverflowBox(
      minWidth: box,
      maxWidth: box,
      minHeight: box,
      maxHeight: box,
      child: Transform.scale(scale: s, child: body),
    );
  }

  Widget _body(double box, double dx, double dy) {
    return SizedBox(
      width: box,
      height: box,
      child: Stack(
        alignment: Alignment.center,
        clipBehavior: Clip.none,
        children: [
          CustomPaint(
            size: Size(box, box),
            painter: _LeaderPainter(dx: dx, dy: dy, color: lineColor),
          ),
          Transform.translate(offset: Offset(dx, dy), child: head),
        ],
      ),
    );
  }
}

class _LeaderPainter extends CustomPainter {
  _LeaderPainter({required this.dx, required this.dy, required this.color});
  final double dx;
  final double dy;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final c = Offset(size.width / 2, size.height / 2);
    final line = Paint()
      ..color = color.withValues(alpha: 0.85)
      ..strokeWidth = 1.8
      ..style = PaintingStyle.stroke;
    canvas.drawLine(c, c + Offset(dx, dy), line);
    canvas.drawCircle(c, 3.0, Paint()..color = color);
    canvas.drawCircle(
        c,
        3.0,
        Paint()
          ..color = Colors.white
          ..strokeWidth = 1.0
          ..style = PaintingStyle.stroke);
  }

  @override
  bool? hitTest(Offset position) => false;

  @override
  bool shouldRepaint(_LeaderPainter old) =>
      old.dx != dx || old.dy != dy || old.color != color;
}

Color droneMarkerColor(Detection d, Map<String, DroneTag> tags) =>
    tags[droneIdOf(d)]?.color ?? droneColorForMac(d.macAddress);

String droneRangeText(double meters, UnitSystem units) => meters < 1000
    ? UnitFormatter.altitude(meters, units)
    : UnitFormatter.distance(meters / 1000, units);

/// The dashed line from where you first heard a flight to the drone, with its range.
({Polyline line, List<Marker> markers})? detectionLocationLayers({
  required LatLng? here,
  required LatLng? drone,
  required Color color,
  required UnitSystem units,
}) {
  if (here == null || drone == null) return null;
  final meters = metersBetween(here, drone);
  final mid = LatLng((here.latitude + drone.latitude) / 2,
      (here.longitude + drone.longitude) / 2);
  return (
    line: Polyline(
      points: [here, drone],
      color: color.withValues(alpha: 0.75),
      strokeWidth: 1.6,
      pattern: StrokePattern.dashed(segments: const [3, 6]),
    ),
    markers: [
      Marker(
        point: here,
        width: 22,
        height: 22,
        child: Container(
          key: const Key('detection-location-pin'),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: AppTheme.gpsGood,
            border: Border.all(color: color, width: 2.4),
          ),
          child: const Icon(Icons.hearing, size: 12, color: Colors.black),
        ),
      ),
      Marker(
        point: mid,
        width: 78,
        height: 22,
        child: Container(
          key: const Key('detection-range-label'),
          alignment: Alignment.center,
          decoration: BoxDecoration(
            color: Colors.black.withValues(alpha: 0.75),
            borderRadius: BorderRadius.circular(AppRadius.chip),
            border: Border.all(color: color, width: 1),
          ),
          child: Text(
            droneRangeText(meters, units),
            style: const TextStyle(
                color: Colors.white, fontSize: 10, fontWeight: FontWeight.w700),
          ),
        ),
      ),
    ],
  );
}

const String kDroneSvgAsset = 'assets/icons/drone.svg';
const String kPilotSvgAsset = 'assets/icons/pilot.svg';

LatLng? droneRidPoint(Detection d) {
  final o = d.odid;
  if (o == null) return null;
  return _validPoint(o.droneLat, o.droneLon);
}

LatLng? pilotRidPoint(Detection d) {
  final o = d.odid;
  if (o == null) return null;
  return _validPoint(o.pilotLat, o.pilotLon);
}

LatLng? _validPoint(double? lat, double? lon) {
  if (lat == null || lon == null) return null;
  if (lat == 0 && lon == 0) return null;
  if (lat.abs() > 90 || lon.abs() > 180) return null;
  if (lat.isNaN || lon.isNaN) return null;
  return LatLng(lat, lon);
}

bool droneIsFresh(Detection d,
    {Duration window = const Duration(seconds: 5)}) {
  return DateTime.now().difference(d.appTimestamp) <= window;
}

Color droneColorForMac(String mac) {
  var hash = 0;
  for (var i = 0; i < mac.length; i++) {
    hash = mac.codeUnitAt(i) + ((hash << 5) - hash);
  }
  final hue = (hash.abs() % 360).toDouble();
  return HSLColor.fromAHSL(1.0, hue, 0.75, 0.6).toColor();
}

IconData detectionPinIcon(Detection d, {bool classPin = false, String? alertKind}) =>
    d.engine == Engine.detector
        ? detectorMethodIcon(d.method) ?? Icons.radar
        : OuiLookupService.isLawEnforcement(d.macAddress)
            ? Icons.local_police
            : classPin
                ? alertKindIcon(alertKind)
                : Icons.videocam;

class DetectionPinHead extends StatelessWidget {
  const DetectionPinHead({
    super.key,
    required this.color,
    required this.icon,
    this.size = 24,
  });
  final Color color;
  final IconData icon;
  final double size;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color,
        border: Border.all(color: Colors.white, width: 2),
      ),
      alignment: Alignment.center,
      child: Icon(icon, size: size * 0.58, color: Colors.white),
    );
  }
}

class DronePin extends StatelessWidget {
  const DronePin({
    super.key,
    required this.color,
    required this.size,
    this.fresh = false,
  });
  final Color color;
  final double size;
  final bool fresh;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: SizedBox(
        width: size + 16,
        height: size + 16,
        child: Center(
          child: Stack(
            alignment: Alignment.center,
            children: [
              if (fresh)
                Container(
                  width: size + 12,
                  height: size + 12,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(color: AppTheme.success, width: 2.2),
                  ),
                ),
              Container(
                width: size,
                height: size,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: color,
                  border: Border.all(
                    color: Colors.black.withValues(alpha: 0.8),
                    width: 1.6,
                  ),
                ),
                alignment: Alignment.center,
                child: SvgPicture.asset(
                  kDroneSvgAsset,
                  width: size * 0.62,
                  height: size * 0.62,
                  colorFilter:
                      const ColorFilter.mode(Colors.white, BlendMode.srcIn),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class DroneRangePin extends StatelessWidget {
  const DroneRangePin({
    super.key,
    required this.color,
    required this.label,
    this.fresh = false,
  });
  final Color color;
  final String label;
  final bool fresh;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Container(
            width: 32,
            height: 32,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color.withValues(alpha: 0.95),
              border: Border.all(
                color: fresh ? AppTheme.success : Colors.white,
                width: 2.4,
              ),
            ),
            alignment: Alignment.center,
            child: SvgPicture.asset(
              kDroneSvgAsset,
              width: 20,
              height: 20,
              colorFilter: const ColorFilter.mode(Colors.white, BlendMode.srcIn),
            ),
          ),
          const SizedBox(height: 3),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 2),
            decoration: BoxDecoration(
              color: AppTheme.of(context).background.withValues(alpha: 0.9),
              borderRadius: BorderRadius.circular(AppRadius.chip),
              border: Border.all(color: color, width: 1),
            ),
            child: Text(
              label,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 10,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class PilotPin extends StatelessWidget {
  const PilotPin({
    super.key,
    required this.color,
    required this.size,
    this.isTakeoff = false,
  });
  final Color color;
  final double size;

  final bool isTakeoff;

  @override
  Widget build(BuildContext context) {
    return RepaintBoundary(
      child: SizedBox(
        width: size + 14,
        height: size + 14,
        child: Center(
          child: Container(
            width: size,
            height: size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: color.withValues(alpha: 0.85),
              border: Border.all(
                color: Colors.black.withValues(alpha: 0.8),
                width: 1.4,
              ),
            ),
            alignment: Alignment.center,
            child: isTakeoff
                ? Icon(
                    Icons.flight_takeoff,
                    size: size * 0.62,
                    color: Colors.white,
                  )
                : SvgPicture.asset(
                    kPilotSvgAsset,
                    width: size * 0.6,
                    height: size * 0.6,
                    colorFilter:
                        const ColorFilter.mode(Colors.white, BlendMode.srcIn),
                  ),
          ),
        ),
      ),
    );
  }
}
