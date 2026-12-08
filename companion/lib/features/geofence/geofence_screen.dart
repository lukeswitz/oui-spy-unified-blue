// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:convert';
import 'dart:math';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:latlong2/latlong.dart';
import 'package:drift/drift.dart' as drift;
import 'package:oui_spy/core/db/app_database.dart';
import 'package:oui_spy/core/debug_log.dart';
import 'package:oui_spy/core/geofence/geofence_filter.dart';
import 'package:oui_spy/core/gps/gps_provider.dart';
import 'package:oui_spy/core/watch_alerts.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/widgets/map_tiles.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

const kZonesHowToSeenKey = 'zones_howto_seen';

class GeofenceScreen extends ConsumerStatefulWidget {
  const GeofenceScreen({super.key});

  @override
  ConsumerState<GeofenceScreen> createState() => _GeofenceScreenState();
}

enum _DrawMode { none, circle, polygon }

class _GeofenceScreenState extends ConsumerState<GeofenceScreen> {
  final _mapController = MapController();
  _DrawMode _mode = _DrawMode.none;
  String _name = '';
  bool _alertZone = true;

  LatLng? _circleCenter;
  double _circleRadiusM = 200;

  final List<LatLng> _polyPoints = [];

  List<Geofence> _geofences = [];
  bool _loaded = false;
  bool _howTo = false;
  double? _labelZoom;

  @override
  void initState() {
    super.initState();
    _loadGeofences();
    SharedPreferences.getInstance().then((p) {
      if (mounted && !(p.getBool(kZonesHowToSeenKey) ?? false)) setState(() => _howTo = true);
    });
  }

  @override
  void dispose() {
    _mapController.dispose();
    super.dispose();
  }

  Future<void> _closeHowTo() async {
    setState(() => _howTo = false);
    await (await SharedPreferences.getInstance()).setBool(kZonesHowToSeenKey, true);
  }

  Future<void> _loadGeofences() async {
    final db = ref.read(databaseProvider);
    final rows = await (db.select(db.geofences)
          ..orderBy([(g) => drift.OrderingTerm.desc(g.createdAt)]))
        .get();
    if (mounted) setState(() { _geofences = rows; _loaded = true; });
  }

  void _startCircle() {
    setState(() {
      _mode = _DrawMode.circle;
      _circleCenter = null;
      _circleRadiusM = 200;
      _polyPoints.clear();
      _alertZone = true;
    });
  }

  void _startPolygon() {
    setState(() {
      _mode = _DrawMode.polygon;
      _circleCenter = null;
      _polyPoints.clear();
      _alertZone = true;
    });
  }

  void _cancelDraw() {
    setState(() {
      _mode = _DrawMode.none;
      _circleCenter = null;
      _polyPoints.clear();
    });
  }

  void _onMapTap(TapPosition tapPos, LatLng point) {
    if (_mode == _DrawMode.circle && _circleCenter == null) {
      setState(() => _circleCenter = point);
    } else if (_mode == _DrawMode.polygon) {
      setState(() => _polyPoints.add(point));
    } else if (_mode == _DrawMode.none) {
      final hits = [
        for (final g in _geofences)
          if (geofenceContains(g, point.latitude, point.longitude)) g,
      ]..sort((a, b) => zoneAreaM2(a).compareTo(zoneAreaM2(b)));
      if (hits.isNotEmpty) _openZone(hits.first);
    }
  }

  void _undoLastPoint() {
    if (_polyPoints.isNotEmpty) {
      setState(() => _polyPoints.removeLast());
    }
  }

  Future<void> _saveZone() async {
    final name = _name.trim().isEmpty ? 'Zone ${_geofences.length + 1}' : _name.trim();
    final db = ref.read(databaseProvider);
    final id = const Uuid().v4();

    if (_mode == _DrawMode.circle && _circleCenter != null) {
      await db.upsertGeofence(GeofencesCompanion(
        id: drift.Value(id),
        name: drift.Value(name),
        zoneType: const drift.Value('circle'),
        centerLat: drift.Value(_circleCenter!.latitude),
        centerLon: drift.Value(_circleCenter!.longitude),
        radiusM: drift.Value(_circleRadiusM),
        excludeFromWardrive: drift.Value(!_alertZone),
        enabled: const drift.Value(true),
        createdAt: drift.Value(DateTime.now().millisecondsSinceEpoch),
      ));
    } else if (_mode == _DrawMode.polygon && _polyPoints.length >= 3) {
      final json = jsonEncode(
        _polyPoints.map((p) => {'lat': p.latitude, 'lon': p.longitude}).toList(),
      );
      final cLat = _polyPoints.map((p) => p.latitude).reduce((a, b) => a + b) / _polyPoints.length;
      final cLon = _polyPoints.map((p) => p.longitude).reduce((a, b) => a + b) / _polyPoints.length;
      await db.upsertGeofence(GeofencesCompanion(
        id: drift.Value(id),
        name: drift.Value(name),
        zoneType: const drift.Value('polygon'),
        centerLat: drift.Value(cLat),
        centerLon: drift.Value(cLon),
        polygonJson: drift.Value(json),
        excludeFromWardrive: drift.Value(!_alertZone),
        enabled: const drift.Value(true),
        createdAt: drift.Value(DateTime.now().millisecondsSinceEpoch),
      ));
    } else {
      return;
    }

    if (_alertZone) await ref.read(watchAlertsProvider).set('zone_entry', true);
    _cancelDraw();
    _name = '';
    await _loadGeofences();
    ref.read(geofenceFilterProvider).reload();
    HapticFeedback.mediumImpact();
    final saved = _geofences.where((g) => g.id == id).firstOrNull;
    if (saved != null && mounted) _openZone(saved);
  }

  Future<void> _updateZone(Geofence g, GeofencesCompanion change) async {
    final db = ref.read(databaseProvider);
    await (db.update(db.geofences)..where((t) => t.id.equals(g.id))).write(change);
    await _loadGeofences();
    ref.read(geofenceFilterProvider).reload();
  }

  Future<void> _toggleGeofence(Geofence g) => _updateZone(g, GeofencesCompanion(enabled: drift.Value(!g.enabled)));

  Future<void> _deleteGeofence(Geofence g) async {
    final db = ref.read(databaseProvider);
    await (db.delete(db.geofences)..where((t) => t.id.equals(g.id))).go();
    await _loadGeofences();
    ref.read(geofenceFilterProvider).reload();
  }

  void _zoomTo(Geofence g) {
    if (g.centerLat != null && g.centerLon != null) {
      _mapController.move(LatLng(g.centerLat!, g.centerLon!), g.zoneType == 'circle' ? 16 : 15);
    }
  }

  Future<void> _openZone(Geofence g) async {
    _zoomTo(g);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: AppTheme.of(context).surface,
      shape: const RoundedRectangleBorder(borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.sheet))),
      builder: (_) => _ZoneSheet(
        zoneId: g.id,
        zones: () => _geofences,
        onChange: _updateZone,
        onDelete: (z) async {
          await _deleteGeofence(z);
          if (mounted) Navigator.of(context).pop();
        },
      ),
    );
  }

  bool get _canSave {
    if (_mode == _DrawMode.circle) return _circleCenter != null;
    if (_mode == _DrawMode.polygon) return _polyPoints.length >= 3;
    return false;
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final mapStyle = ref.watch(mapStyleProvider);
    final gps = ref.read(gpsProvider).lastPosition;
    final center = gps != null
        ? LatLng(gps.latitude, gps.longitude)
        : const LatLng(38.627, -90.199);

    return Scaffold(
      backgroundColor: t.background,
      body: SafeArea(
        child: Stack(
          children: [
            FlutterMap(
              mapController: _mapController,
              options: MapOptions(
                initialCenter: center,
                initialZoom: 15,
                backgroundColor: mapStyle.isDark ? Colors.black : Colors.white,
                onTap: _onMapTap,
                onMapReady: () => setState(() => _labelZoom = _mapController.camera.zoom),
                onPositionChanged: (camera, _) {
                  if ((camera.zoom - (_labelZoom ?? -1)).abs() > 0.01) setState(() => _labelZoom = camera.zoom);
                },
              ),
              children: [
                mapTileLayer(mapStyle),
                ..._existingZoneLayers(t),
                ..._drawingPreviewLayers(t),
                mapAttribution(mapStyle),
              ],
            ),

            Positioned(
              top: 0, left: 0, right: 0,
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: t.background.withValues(alpha: 0.92),
                  border: Border(bottom: BorderSide(color: t.border, width: 0.5)),
                ),
                child: Row(
                  children: [
                    GestureDetector(
                      onTap: () => Navigator.pop(context),
                      child: Icon(Icons.arrow_back, size: 20, color: t.textPrimary),
                    ),
                    const SizedBox(width: 12),
                    Icon(Icons.fence, size: 16, color: AppTheme.warning),
                    const SizedBox(width: 6),
                    Text('Zones', style: TextStyle(
                      color: t.textPrimary, fontSize: 15, fontWeight: FontWeight.w700,
                    )),
                    const Spacer(),
                    if (_geofences.isNotEmpty)
                      Text('${_geofences.where((g) => g.enabled).length} on',
                        style: TextStyle(
                          color: AppTheme.warning, fontSize: 11,
                          fontFamily: AppTheme.mono, fontWeight: FontWeight.w600,
                        ),
                      ),
                    const SizedBox(width: 4),
                    IconButton(
                      key: const Key('zones-help'),
                      tooltip: 'How zones work',
                      visualDensity: VisualDensity.compact,
                      icon: Icon(Icons.help_outline, size: 20, color: t.textPrimary),
                      onPressed: () => setState(() => _howTo = true),
                    ),
                  ],
                ),
              ),
            ),

            if (_mode != _DrawMode.none)
              Positioned(
                top: 52, left: 0, right: 0,
                child: _DrawingToolbar(
                  mode: _mode,
                  canSave: _canSave,
                  polyPointCount: _polyPoints.length,
                  circleRadiusM: _circleRadiusM,
                  hasCircleCenter: _circleCenter != null,
                  nameController: _name,
                  onNameChanged: (v) => setState(() => _name = v),
                  alertZone: _alertZone,
                  onAlertZoneChanged: (v) => setState(() => _alertZone = v),
                  onRadiusChanged: (v) => setState(() => _circleRadiusM = v),
                  onUndo: _undoLastPoint,
                  onCancel: _cancelDraw,
                  onSave: _saveZone,
                ),
              ),

            if (_mode == _DrawMode.none)
              Positioned(
                bottom: 0, left: 0, right: 0,
                child: _BottomPanel(
                  geofences: _geofences,
                  loaded: _loaded,
                  onStartCircle: _startCircle,
                  onStartPolygon: _startPolygon,
                  onToggle: _toggleGeofence,
                  onDelete: _deleteGeofence,
                  onOpen: _openZone,
                ),
              ),

            if (_howTo) Positioned.fill(child: _ZonesHowTo(onDone: _closeHowTo)),
          ],
        ),
      ),
    );
  }

  List<LatLng>? _polygonPoints(Geofence g) {
    try {
      return (jsonDecode(g.polygonJson!) as List)
          .cast<Map<String, dynamic>>()
          .map((p) => LatLng((p['lat'] as num).toDouble(), (p['lon'] as num).toDouble()))
          .toList();
    } on FormatException catch (e) {
      DebugLog.log('ZONES: zone ${g.id} has an unreadable shape: $e');
      return null;
    }
  }

  List<Widget> _existingZoneLayers(ResolvedTheme t) {
    final circles = <CircleMarker>[];
    final polygons = <Polygon>[];

    for (final g in _geofences) {
      final base = g.excludeFromWardrive ? AppTheme.textDim : AppTheme.warning;
      final color = g.enabled ? base.withValues(alpha: 0.3) : AppTheme.textDim.withValues(alpha: 0.12);
      final borderColor = g.enabled ? base.withValues(alpha: 0.8) : AppTheme.textDim.withValues(alpha: 0.3);

      if (g.zoneType == 'circle' && g.centerLat != null && g.centerLon != null) {
        circles.add(CircleMarker(
          point: LatLng(g.centerLat!, g.centerLon!),
          radius: g.radiusM ?? 200,
          useRadiusInMeter: true,
          color: color,
          borderColor: borderColor,
          borderStrokeWidth: 2,
        ));
      } else if (g.zoneType == 'polygon' && g.polygonJson != null) {
        final pts = _polygonPoints(g);
        if (pts != null) {
          polygons.add(Polygon(
            points: pts,
            color: color,
            borderColor: borderColor,
            borderStrokeWidth: 2,
          ));
        }
      }
    }

    final labeled = [
      for (final g in _geofences)
        if (g.centerLat != null && g.centerLon != null) g,
    ];
    final anchors = [for (final g in labeled) LatLng(g.centerLat!, g.centerLon!)];
    final zoom = _labelZoom;
    final labelPoints = zoom == null
        ? anchors
        : spreadZoneLabels(
            anchors,
            project: (p) => _mapController.camera.crs.latLngToPoint(p, zoom),
            unproject: (p) => _mapController.camera.crs.pointToLatLng(p, zoom),
          );

    return [
      if (circles.isNotEmpty) CircleLayer(circles: circles),
      if (polygons.isNotEmpty) PolygonLayer(polygons: polygons),
      MarkerLayer(markers: [
        for (final (i, g) in labeled.indexed)
            Marker(
              point: labelPoints[i],
              width: zoneLabelWidth,
              height: 26,
              child: IgnorePointer(
               ignoring: _mode != _DrawMode.none,
               child: GestureDetector(
                onTap: () => _openZone(g),
                child: Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                    decoration: BoxDecoration(
                      color: t.background.withValues(alpha: 0.85),
                      borderRadius: BorderRadius.circular(AppRadius.chip),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(g.excludeFromWardrive ? Icons.visibility_off : Icons.notifications_active,
                            size: 12, color: g.excludeFromWardrive ? t.textDim : AppTheme.warning),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(g.name, overflow: TextOverflow.ellipsis,
                              style: TextStyle(color: t.textPrimary, fontSize: 11, fontWeight: FontWeight.w600)),
                        ),
                      ],
                    ),
                  ),
                ),
               ),
              ),
            ),
      ]),
    ];
  }

  List<Widget> _drawingPreviewLayers(ResolvedTheme t) {
    final layers = <Widget>[];

    if (_mode == _DrawMode.circle && _circleCenter != null) {
      layers.add(CircleLayer(circles: [
        CircleMarker(
          point: _circleCenter!,
          radius: _circleRadiusM,
          useRadiusInMeter: true,
          color: AppTheme.accent.withValues(alpha: 0.2),
          borderColor: AppTheme.accent.withValues(alpha: 0.8),
          borderStrokeWidth: 2,
        ),
      ]));
      layers.add(MarkerLayer(markers: [
        Marker(
          point: _circleCenter!,
          width: 12, height: 12,
          child: Container(decoration: BoxDecoration(
            color: AppTheme.accent, shape: BoxShape.circle,
            border: Border.all(color: Colors.white, width: 2),
          )),
        ),
      ]));
    }

    if (_mode == _DrawMode.polygon && _polyPoints.isNotEmpty) {
      if (_polyPoints.length >= 3) {
        layers.add(PolygonLayer(polygons: [
          Polygon(
            points: _polyPoints,
            color: AppTheme.accent.withValues(alpha: 0.2),
            borderColor: AppTheme.accent.withValues(alpha: 0.8),
            borderStrokeWidth: 2,
          ),
        ]));
      } else if (_polyPoints.length == 2) {
        layers.add(PolylineLayer(polylines: [
          Polyline(
            points: _polyPoints,
            color: AppTheme.accent.withValues(alpha: 0.6),
            strokeWidth: 2,
          ),
        ]));
      }
      layers.add(MarkerLayer(
        markers: _polyPoints.asMap().entries.map((e) {
          final isFirst = e.key == 0;
          return Marker(
            point: e.value,
            width: isFirst ? 14 : 10,
            height: isFirst ? 14 : 10,
            child: Container(decoration: BoxDecoration(
              color: isFirst ? AppTheme.success : AppTheme.accent,
              shape: BoxShape.circle,
              border: Border.all(color: Colors.white, width: 1.5),
            )),
          );
        }).toList(),
      ));
    }

    return layers;
  }
}

const zoneLabelWidth = 140.0;
const zoneLabelStep = 28.0;

List<LatLng> spreadZoneLabels(
  List<LatLng> anchors, {
  required Point<double> Function(LatLng) project,
  required LatLng Function(Point<double>) unproject,
}) {
  final placed = <Point<double>>[];
  final out = <LatLng>[];
  for (final a in anchors) {
    final p = project(a);
    var y = p.y;
    var moved = true;
    while (moved) {
      moved = false;
      for (final q in placed) {
        if ((q.x - p.x).abs() < zoneLabelWidth && (q.y - y).abs() < zoneLabelStep) {
          y = q.y + zoneLabelStep;
          moved = true;
        }
      }
    }
    final at = Point(p.x, y);
    placed.add(at);
    out.add(y == p.y ? a : unproject(at));
  }
  return out;
}

double zoneAreaM2(Geofence g) {
  if (g.zoneType == 'polygon' && g.polygonJson != null) {
    try {
      final pts = (jsonDecode(g.polygonJson!) as List).cast<Map<String, dynamic>>();
      if (pts.length < 3) return double.infinity;
      final lat0 = (pts.first['lat'] as num).toDouble() * pi / 180;
      double x(Map<String, dynamic> p) => (p['lon'] as num).toDouble() * 111320.0 * cos(lat0);
      double y(Map<String, dynamic> p) => (p['lat'] as num).toDouble() * 110540.0;
      var s = 0.0;
      for (var i = 0; i < pts.length; i++) {
        final a = pts[i];
        final b = pts[(i + 1) % pts.length];
        s += x(a) * y(b) - x(b) * y(a);
      }
      return s.abs() / 2;
    } on FormatException {
      return double.infinity;
    }
  }
  final r = g.radiusM ?? 0;
  return pi * r * r;
}

String zoneSummary(Geofence g) {
  if (g.excludeFromWardrive) return 'Hides everything heard while you are inside';
  final names = [
    if (g.alertOnDrone) 'drones',
    if (g.alertOnPilot) 'drone pilots',
    if (g.alertOnAircraft) 'aircraft',
  ];
  if (names.isEmpty) return 'Alerts on nothing yet. Tap to pick';
  final list = names.length == 1
      ? names.first
      : '${names.sublist(0, names.length - 1).join(', ')} and ${names.last}';
  return 'Alerts on $list inside it';
}

class _ZonesHowTo extends StatelessWidget {
  const _ZonesHowTo({required this.onDone});
  final VoidCallback onDone;

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    Widget step(int n, IconData icon, String title, String body) => Padding(
          padding: const EdgeInsets.only(bottom: 14),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              CircleAvatar(
                radius: 13,
                backgroundColor: AppTheme.accent.withValues(alpha: 0.18),
                child: Text('$n', style: TextStyle(color: AppTheme.accent, fontSize: 12, fontWeight: FontWeight.w700)),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(children: [
                      Icon(icon, size: 15, color: t.textPrimary),
                      const SizedBox(width: 6),
                      Flexible(child: Text(title, style: TextStyle(color: t.textPrimary, fontSize: 14, fontWeight: FontWeight.w700))),
                    ]),
                    const SizedBox(height: 3),
                    Text(body, style: TextStyle(color: t.textSecondary, fontSize: 12.5, height: 1.35)),
                  ],
                ),
              ),
            ],
          ),
        );

    return GestureDetector(
      onTap: () {},
      child: Container(
        color: Colors.black.withValues(alpha: 0.72),
        alignment: Alignment.center,
        padding: const EdgeInsets.all(20),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 420),
          padding: const EdgeInsets.fromLTRB(18, 18, 18, 10),
          decoration: BoxDecoration(
            color: t.surface,
            borderRadius: BorderRadius.circular(AppRadius.sheet),
            border: Border.all(color: t.border),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('How zones work', style: TextStyle(color: t.textPrimary, fontSize: 18, fontWeight: FontWeight.w700)),
              const SizedBox(height: 14),
              step(1, Icons.draw_outlined, 'Draw a zone',
                  'Tap Circle or Shape at the bottom, then tap the map. A circle needs one tap and a size. A shape needs three or more taps around the area.'),
              step(2, Icons.notifications_active_outlined, 'Alert zone',
                  'Tells you when a drone, a drone pilot or an aircraft is inside. These send their own GPS, so the app knows where they are, not just where you are.'),
              step(3, Icons.visibility_off_outlined, 'Hide zone',
                  'For places like home. Nothing heard while you are inside is saved, mapped or alerted.'),
              step(4, Icons.touch_app_outlined, 'Tap a zone to change it',
                  'Tap a zone on the map or in the list to rename it, turn it off, or pick what it alerts on.'),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  key: const Key('zones-howto-done'),
                  onPressed: onDone,
                  child: const Text('Got it'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ZoneSheet extends ConsumerStatefulWidget {
  const _ZoneSheet({required this.zoneId, required this.zones, required this.onChange, required this.onDelete});
  final String zoneId;
  final List<Geofence> Function() zones;
  final Future<void> Function(Geofence, GeofencesCompanion) onChange;
  final Future<void> Function(Geofence) onDelete;

  @override
  ConsumerState<_ZoneSheet> createState() => _ZoneSheetState();
}

class _ZoneSheetState extends ConsumerState<_ZoneSheet> {
  late final TextEditingController _name;

  Geofence? get _g => widget.zones().where((z) => z.id == widget.zoneId).firstOrNull;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: _g?.name ?? '');
  }

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
  }

  Future<void> _set(GeofencesCompanion c) async {
    final g = _g;
    if (g == null) return;
    await widget.onChange(g, c);
    if (mounted) setState(() {});
  }

  void _saveName(Geofence g) {
    final v = _name.text.trim();
    if (v.isNotEmpty && v != g.name) _set(GeofencesCompanion(name: drift.Value(v)));
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final g = _g;
    if (g == null) return const SizedBox.shrink();
    final watch = ref.watch(watchAlertsProvider);
    final alert = !g.excludeFromWardrive;

    Widget target(String label, String help, IconData icon, bool on, GeofencesCompanion Function(bool) change) =>
        CheckboxListTile(
          value: on,
          onChanged: (v) => _set(change(v ?? false)),
          dense: true,
          contentPadding: EdgeInsets.zero,
          controlAffinity: ListTileControlAffinity.leading,
          secondary: Icon(icon, size: 20, color: on ? AppTheme.warning : t.textDim),
          title: Text(label, style: TextStyle(color: t.textPrimary, fontSize: 14, fontWeight: FontWeight.w600)),
          subtitle: Text(help, style: TextStyle(color: t.textSecondary, fontSize: 12)),
        );

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: SafeArea(
        top: false,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(18, 12, 18, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Center(
                child: Container(width: 36, height: 4,
                    decoration: BoxDecoration(color: t.border, borderRadius: BorderRadius.circular(AppRadius.chip))),
              ),
              const SizedBox(height: 12),
              Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const Key('zone-name'),
                      controller: _name,
                      style: TextStyle(color: t.textPrimary, fontSize: 17, fontWeight: FontWeight.w700),
                      decoration: const InputDecoration(isDense: true, border: InputBorder.none, hintText: 'Zone name'),
                      onSubmitted: (_) => _saveName(g),
                      onTapOutside: (_) {
                        FocusManager.instance.primaryFocus?.unfocus();
                        _saveName(g);
                      },
                    ),
                  ),
                  Text(g.enabled ? 'On' : 'Off', style: TextStyle(color: t.textSecondary, fontSize: 13)),
                  Switch(
                    key: const Key('zone-enabled'),
                    value: g.enabled,
                    onChanged: (v) => _set(GeofencesCompanion(enabled: drift.Value(v))),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Text('What this zone does',
                  style: TextStyle(color: t.textSecondary, fontSize: 12, fontWeight: FontWeight.w600)),
              const SizedBox(height: 6),
              SegmentedButton<bool>(
                segments: const [
                  ButtonSegment(value: true, icon: Icon(Icons.notifications_active_outlined), label: Text('Alert me')),
                  ButtonSegment(value: false, icon: Icon(Icons.visibility_off_outlined), label: Text('Hide it')),
                ],
                selected: {alert},
                onSelectionChanged: (s) async {
                  await _set(GeofencesCompanion(excludeFromWardrive: drift.Value(!s.first)));
                  if (s.first) await ref.read(watchAlertsProvider).set('zone_entry', true);
                },
              ),
              const SizedBox(height: 10),
              if (alert) ...[
                Text('Alert me when one of these is inside',
                    style: TextStyle(color: t.textSecondary, fontSize: 12, fontWeight: FontWeight.w600)),
                target('Drones', 'Remote ID drones, by the position the drone sends', Icons.flight,
                    g.alertOnDrone, (v) => GeofencesCompanion(alertOnDrone: drift.Value(v))),
                target('Drone pilots', 'The pilot or takeoff spot the drone sends', Icons.person_pin_circle_outlined,
                    g.alertOnPilot, (v) => GeofencesCompanion(alertOnPilot: drift.Value(v))),
                target('Aircraft', 'Planes and helicopters on ADS-B. Needs an RTL-SDR on ADS-B', Icons.connecting_airports,
                    g.alertOnAircraft, (v) => GeofencesCompanion(alertOnAircraft: drift.Value(v))),
                const SizedBox(height: 4),
                Text(
                  'Other devices don\'t send their location. The app only knows where you were when it heard them, so they can\'t be placed inside a zone.',
                  style: TextStyle(color: t.textDim, fontSize: 11.5, height: 1.35),
                ),
                if (!watch.isOn('zone_entry')) ...[
                  const SizedBox(height: 10),
                  Container(
                    padding: const EdgeInsets.fromLTRB(12, 4, 4, 4),
                    decoration: BoxDecoration(
                      color: AppTheme.warning.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(AppRadius.control),
                      border: Border.all(color: AppTheme.warning.withValues(alpha: 0.4)),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text('Zone alerts are off for all zones',
                              style: TextStyle(color: t.textPrimary, fontSize: 12.5)),
                        ),
                        TextButton(
                          onPressed: () => ref.read(watchAlertsProvider).set('zone_entry', true),
                          child: const Text('Turn on'),
                        ),
                      ],
                    ),
                  ),
                ],
              ] else
                Text(
                  'While you are inside this zone, nothing your scanners hear is saved, mapped, uploaded or alerted. Use it for home or work.',
                  style: TextStyle(color: t.textSecondary, fontSize: 12.5, height: 1.35),
                ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  key: const Key('zone-delete'),
                  style: TextButton.styleFrom(foregroundColor: AppTheme.error),
                  icon: const Icon(Icons.delete_outline, size: 18),
                  label: const Text('Delete zone'),
                  onPressed: () => widget.onDelete(g),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _DrawingToolbar extends StatelessWidget {
  const _DrawingToolbar({
    required this.mode,
    required this.canSave,
    required this.polyPointCount,
    required this.circleRadiusM,
    required this.hasCircleCenter,
    required this.nameController,
    required this.onNameChanged,
    required this.alertZone,
    required this.onAlertZoneChanged,
    required this.onRadiusChanged,
    required this.onUndo,
    required this.onCancel,
    required this.onSave,
  });

  final bool alertZone;
  final ValueChanged<bool> onAlertZoneChanged;
  final _DrawMode mode;
  final bool canSave;
  final int polyPointCount;
  final double circleRadiusM;
  final bool hasCircleCenter;
  final String nameController;
  final ValueChanged<String> onNameChanged;
  final ValueChanged<double> onRadiusChanged;
  final VoidCallback onUndo;
  final VoidCallback onCancel;
  final VoidCallback onSave;

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final isCircle = mode == _DrawMode.circle;
    final hint = isCircle
        ? (hasCircleCenter ? 'Drag the slider to size it, then Save' : 'Tap the map where the middle goes')
        : polyPointCount < 3
            ? 'Tap the map around the area (${3 - polyPointCount} more)'
            : 'Keep tapping to add corners, or Save';

    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 12),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: t.background.withValues(alpha: 0.95),
        borderRadius: BorderRadius.circular(AppRadius.card),
        border: Border.all(color: AppTheme.accent.withValues(alpha: 0.4)),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(
                isCircle ? Icons.circle_outlined : Icons.pentagon_outlined,
                size: 16, color: AppTheme.accent,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(hint, style: TextStyle(color: t.textPrimary, fontSize: 13, fontWeight: FontWeight.w600)),
              ),
            ],
          ),
          const SizedBox(height: 8),
          SizedBox(
            height: 36,
            child: TextField(
              onChanged: onNameChanged,
              style: TextStyle(color: t.textPrimary, fontSize: 13),
              decoration: InputDecoration(
                hintText: 'Zone name (optional)',
                hintStyle: TextStyle(color: t.textDim, fontSize: 13),
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(AppRadius.control),
                  borderSide: BorderSide(color: t.border),
                ),
                enabledBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(AppRadius.control),
                  borderSide: BorderSide(color: t.border),
                ),
                focusedBorder: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(AppRadius.control),
                  borderSide: BorderSide(color: AppTheme.accent),
                ),
              ),
            ),
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              _SmallBtn(
                label: 'Alert me',
                color: alertZone ? AppTheme.accent : t.textDim,
                onTap: () => onAlertZoneChanged(true),
              ),
              const SizedBox(width: 6),
              _SmallBtn(
                label: 'Hide it',
                color: alertZone ? t.textDim : AppTheme.accent,
                onTap: () => onAlertZoneChanged(false),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  alertZone
                      ? 'Alerts when a drone, pilot or aircraft is inside'
                      : 'Hides everything heard while you are inside',
                  style: TextStyle(color: t.textSecondary, fontSize: 11),
                ),
              ),
            ],
          ),
          if (isCircle && hasCircleCenter) ...[
            const SizedBox(height: 6),
            Row(
              children: [
                Text('Size', style: TextStyle(color: t.textSecondary, fontSize: 11, fontWeight: FontWeight.w600)),
                Expanded(
                  child: SliderTheme(
                    data: SliderThemeData(overlayShape: SliderComponentShape.noOverlay),
                    child: Slider(
                      value: circleRadiusM,
                      min: 50, max: 5000,
                      activeColor: AppTheme.accent,
                      inactiveColor: t.border,
                      onChanged: onRadiusChanged,
                    ),
                  ),
                ),
                SizedBox(
                  width: 56,
                  child: Text(
                    circleRadiusM >= 1000
                        ? '${(circleRadiusM / 1000).toStringAsFixed(1)} km'
                        : '${circleRadiusM.round()} m',
                    textAlign: TextAlign.right,
                    style: TextStyle(
                      color: AppTheme.accent, fontSize: 11,
                      fontFamily: AppTheme.mono, fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          Row(
            children: [
              if (!isCircle && polyPointCount > 0)
                _SmallBtn(label: 'Undo', color: AppTheme.warning, onTap: onUndo),
              const Spacer(),
              _SmallBtn(label: 'Cancel', color: AppTheme.error, onTap: onCancel),
              const SizedBox(width: 8),
              _SmallBtn(
                label: 'Save',
                color: canSave ? AppTheme.success : AppTheme.textDim,
                onTap: canSave ? onSave : null,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _SmallBtn extends StatelessWidget {
  const _SmallBtn({required this.label, required this.color, this.onTap});
  final String label;
  final Color color;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        decoration: BoxDecoration(
          color: color.withValues(alpha: onTap != null ? 0.15 : 0.05),
          borderRadius: BorderRadius.circular(AppRadius.control),
          border: Border.all(color: color.withValues(alpha: onTap != null ? 0.5 : 0.15)),
        ),
        child: Text(label, style: TextStyle(
          color: color.withValues(alpha: onTap != null ? 1.0 : 0.4),
          fontSize: 12, fontWeight: FontWeight.w700,
        )),
      ),
    );
  }
}

class _BottomPanel extends StatelessWidget {
  const _BottomPanel({
    required this.geofences,
    required this.loaded,
    required this.onStartCircle,
    required this.onStartPolygon,
    required this.onToggle,
    required this.onDelete,
    required this.onOpen,
  });

  final List<Geofence> geofences;
  final bool loaded;
  final VoidCallback onStartCircle;
  final VoidCallback onStartPolygon;
  final void Function(Geofence) onToggle;
  final void Function(Geofence) onDelete;
  final void Function(Geofence) onOpen;

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    return Container(
      constraints: const BoxConstraints(maxHeight: 340),
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: t.background.withValues(alpha: 0.95),
        borderRadius: const BorderRadius.vertical(top: Radius.circular(AppRadius.card)),
        border: Border.all(color: t.border),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(height: 10),
          Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              _DrawBtn(icon: Icons.circle_outlined, label: 'Circle', onTap: onStartCircle),
              const SizedBox(width: 12),
              _DrawBtn(icon: Icons.pentagon_outlined, label: 'Shape', onTap: onStartPolygon),
            ],
          ),
          const SizedBox(height: 8),
          if (loaded && geofences.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 6, 20, 16),
              child: Text(
                'No zones yet. Draw one with Circle or Shape.',
                textAlign: TextAlign.center,
                style: TextStyle(color: t.textSecondary, fontSize: 12.5),
              ),
            )
          else if (geofences.isNotEmpty)
            Flexible(
              child: ListView.builder(
                padding: const EdgeInsets.symmetric(horizontal: 12),
                shrinkWrap: true,
                itemCount: geofences.length,
                itemBuilder: (_, i) => _GeofenceRow(
                  geofence: geofences[i],
                  onToggle: () => onToggle(geofences[i]),
                  onDelete: () => onDelete(geofences[i]),
                  onOpen: () => onOpen(geofences[i]),
                ),
              ),
            ),
          const SizedBox(height: 8),
        ],
      ),
    );
  }
}

class _DrawBtn extends StatelessWidget {
  const _DrawBtn({required this.icon, required this.label, required this.onTap});
  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
        decoration: BoxDecoration(
          color: AppTheme.accent.withValues(alpha: 0.12),
          borderRadius: BorderRadius.circular(AppRadius.control),
          border: Border.all(color: AppTheme.accent.withValues(alpha: 0.4)),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 16, color: AppTheme.accent),
            const SizedBox(width: 6),
            Text(label, style: TextStyle(
              color: AppTheme.accent, fontSize: 13, fontWeight: FontWeight.w700,
            )),
          ],
        ),
      ),
    );
  }
}

class _GeofenceRow extends StatelessWidget {
  const _GeofenceRow({
    required this.geofence,
    required this.onToggle,
    required this.onDelete,
    required this.onOpen,
  });

  final Geofence geofence;
  final VoidCallback onToggle;
  final VoidCallback onDelete;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final g = geofence;
    final enabled = g.enabled;
    final hide = g.excludeFromWardrive;
    final shape = g.zoneType == 'circle' ? '${(g.radiusM ?? 0).round()} m circle' : 'shape';

    return GestureDetector(
      onTap: onOpen,
      child: Container(
        margin: const EdgeInsets.only(bottom: 4),
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        decoration: BoxDecoration(
          color: enabled ? AppTheme.warning.withValues(alpha: 0.06) : t.surface,
          borderRadius: BorderRadius.circular(AppRadius.card),
          border: Border.all(
            color: enabled ? AppTheme.warning.withValues(alpha: 0.25) : t.border,
          ),
        ),
        child: Row(
          children: [
            Icon(hide ? Icons.visibility_off_outlined : Icons.notifications_active_outlined, size: 18,
                color: enabled ? (hide ? t.textSecondary : AppTheme.warning) : t.textDim),
            const SizedBox(width: 10),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(g.name, style: TextStyle(
                    color: enabled ? t.textPrimary : t.textDim,
                    fontSize: 13, fontWeight: FontWeight.w600,
                  )),
                  Text('${hide ? 'Hide' : 'Alert'} · $shape', style: TextStyle(color: t.textSecondary, fontSize: 11)),
                ],
              ),
            ),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onToggle,
              child: Container(
                constraints: const BoxConstraints(minWidth: 56, minHeight: 40),
                alignment: Alignment.center,
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 9),
                decoration: BoxDecoration(
                  color: enabled
                      ? AppTheme.success.withValues(alpha: 0.14)
                      : AppTheme.error.withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(AppRadius.control),
                  border: Border.all(
                    color: (enabled ? AppTheme.success : AppTheme.error).withValues(alpha: 0.5),
                  ),
                ),
                child: Text(
                  enabled ? 'On' : 'Off',
                  style: TextStyle(
                    color: enabled ? AppTheme.success : AppTheme.error,
                    fontSize: 14, fontWeight: FontWeight.w800,
                  ),
                ),
              ),
            ),
            const SizedBox(width: 8),
            GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: onDelete,
              child: Container(
                width: 44,
                height: 44,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: AppTheme.error.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(AppRadius.control),
                  border: Border.all(color: AppTheme.error.withValues(alpha: 0.35)),
                ),
                child: Icon(Icons.delete_outline, size: 22, color: AppTheme.error.withValues(alpha: 0.9)),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
