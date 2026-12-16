// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:convert';
import 'dart:math';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'dart:io';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_map/flutter_map.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:oui_spy/core/debug_log.dart';
import 'package:latlong2/latlong.dart';
import 'package:oui_spy/core/db/app_database.dart' hide Detection;
import 'package:oui_spy/core/db/detection_mapper.dart';
import 'package:oui_spy/core/classify/signature_engine.dart';
import 'package:oui_spy/core/classify/class_style.dart';
import 'package:oui_spy/core/detector_signatures.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/ble/ble_protocol.dart';
import 'package:oui_spy/core/mesh_node_info.dart';
import 'package:oui_spy/core/link/wifi_adapter_controller.dart';
import 'package:oui_spy/core/classify/device_registry.dart';
import 'package:oui_spy/core/export/wigle_csv_import.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/gps/gps_provider.dart';
import 'package:oui_spy/core/models/detection.dart';
import 'package:oui_spy/core/models/engine.dart';
import 'package:oui_spy/core/notifications/notification_service.dart';
import 'package:oui_spy/core/radio_classifier.dart';
import 'package:oui_spy/core/zigbee.dart';
import 'package:oui_spy/core/watchlist_state.dart';

import 'package:oui_spy/core/oui/oui_lookup_service.dart';
import 'package:oui_spy/core/ble/ble_permissions.dart';
import 'package:oui_spy/core/drone_grouping.dart';
import 'package:oui_spy/core/drone_tags.dart';
import 'package:oui_spy/core/wardrive_state.dart';
import 'package:oui_spy/core/wigle/wigle_provider.dart';
import 'package:oui_spy/core/wdgwars/wdgwars_provider.dart';
import 'package:oui_spy/features/feed/detection_row.dart';
import 'package:oui_spy/features/onboarding/permissions_screen.dart';
import 'package:oui_spy/features/wardrive/drone_markers.dart';
import 'package:oui_spy/features/wardrive/session_launch.dart';
import 'package:oui_spy/features/geofence/geofence_screen.dart';
import 'package:oui_spy/features/wardrive/flock_panel.dart';
import 'package:oui_spy/core/map_pins.dart';
import 'package:oui_spy/widgets/text_prompt_dialog.dart';
import 'package:oui_spy/core/node_positions.dart';
import 'package:oui_spy/core/triangulation.dart';
import 'package:oui_spy/core/triangulation_state.dart';
import 'package:oui_spy/core/offline/offline_maps.dart' show offlineAllowed, offlineRefusal, offlineSizeLabel;
import 'package:oui_spy/features/wardrive/offline_download_dialog.dart';
import 'package:oui_spy/features/wardrive/wardrive_report_screen.dart';
import 'package:oui_spy/features/wardrive/wardrive_stats.dart';
import 'package:oui_spy/core/app_time.dart';
import 'package:oui_spy/core/deflock/deflock_api.dart';
import 'package:oui_spy/core/deflock/deflock_provider.dart';
import 'package:oui_spy/core/privacy.dart';
import 'package:oui_spy/features/alerts/alerts_view.dart' show showAlertSheet;
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/widgets/map_tiles.dart';
import 'package:share_plus/share_plus.dart';

part 'wardrive_controls.dart';
part 'wardrive_sessions.dart';
part 'wardrive_overlays.dart';
part 'wardrive_popups.dart';

final _alertRowOf = Expando<Map<String, dynamic>>('alertRowOf');

class WardriveScreen extends ConsumerStatefulWidget {
  const WardriveScreen({super.key});

  @override
  ConsumerState<WardriveScreen> createState() => _WardriveScreenState();
}

class _WardriveScreenState extends ConsumerState<WardriveScreen> with WidgetsBindingObserver {
  final _mapController = MapController();
  bool _followMode = true;
  String? _followDroneKey;
  Detection? _followDroneDet;
  LatLng? _followDroneLast;
  bool _followDroneZoom = false;
  bool _measuring = false;
  final List<LatLng> _measurePts = [];
  int _lastSessionLoadEpoch = 0;
  bool _initialFitDone = false;
  bool _idleCenteredDone = false;
  bool _feedCollapsed = true;
  final _statsKey = GlobalKey();
  double _statsHeight = 0;
  final _completedBarKey = GlobalKey();
  double _completedBarHeight = 0;
  final _chipsKey = GlobalKey();
  double _chipsHeight = 0;
  double _currentZoom = 15;
  double _currentRotation = 0;
  double _povHeading = double.nan;
  _DetectionLayers? _cachedLayers;
  Detection? _focusedDetection;
  List<Detection> _classGroup = const [];
  String _classGroupLabel = '';
  String _cachedLayersKey = '';
  List<Geofence> _exclusionZones = [];
  bool _alwaysLocationMissing = false;

  Future<void> _checkAlwaysLocation() async {
    if (!Platform.isAndroid && !Platform.isMacOS) return;
    final missing = !await BlePermissions.alwaysLocationGranted();
    if (mounted && missing != _alwaysLocationMissing) {
      setState(() => _alwaysLocationMissing = missing);
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _loadExclusionZones();
    _checkAlwaysLocation();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      final ok = await _primeLocationPermission();
      if (ok && mounted) ref.read(gpsProvider).start();
    });
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _mapController.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      _checkAlwaysLocation();
      DebugLog.log('WardriveScreen: resumed, priming permissions');
      _primeLocationPermission().then((success) {
        if (!mounted) return;
        DebugLog.log('WardriveScreen: prime permission success=$success');
        if (success && ref.read(wardriveProvider).isActive) {
          DebugLog.log('WardriveScreen: session active, restarting GPS');
          ref.read(gpsProvider).start();
        }
      });
    }
  }

  Future<bool> _primeLocationPermission() => primeLocationPermission(context);

  void _onMapReady() {
    if (_initialFitDone) return;
    final wd = ref.read(wardriveProvider);
    if (!wd.hasSessionData || wd.isActive) return;
    _initialFitDone = true;
    setState(() => _followMode = false);
    _fitToSessionBounds(wd, includeCurrentPosition: true);
  }

  Future<void> _loadExclusionZones() async {
    final db = ref.read(databaseProvider);
    final zones = await db.getWardriveExclusionGeofences();
    if (mounted) setState(() => _exclusionZones = zones);
  }

  void _fitToSessionBounds(WardriveController wd, {bool includeCurrentPosition = false}) {
    final points = <LatLng>[
      ...wd.routePoints.where((p) => p.latitude.isFinite && p.longitude.isFinite),
      ...wd.dedupedDetections
          .where((d) => _hasMapCoord(d.latitude, d.longitude))
          .where((d) => wd.isWithinSession(d.latitude!, d.longitude!))
          .map((d) => LatLng(d.latitude!, d.longitude!)),
    ];

    if (includeCurrentPosition) {
      final pos = wd.currentPosition ?? ref.read(gpsProvider).lastPosition;
      if (pos != null && pos.latitude.isFinite && pos.longitude.isFinite) {
        points.add(LatLng(pos.latitude, pos.longitude));
      }
    }

    _fitToPoints(points);
  }

  void _fitToPoints(List<LatLng> points) {
    if (points.length < 2) {
      if (points.length == 1) {
        _mapController.move(points.first, 16);
      }
      return;
    }

    var minLat = points.first.latitude;
    var maxLat = points.first.latitude;
    var minLon = points.first.longitude;
    var maxLon = points.first.longitude;

    for (final p in points) {
      minLat = math.min(minLat, p.latitude);
      maxLat = math.max(maxLat, p.latitude);
      minLon = math.min(minLon, p.longitude);
      maxLon = math.max(maxLon, p.longitude);
    }

    if (!minLat.isFinite || !maxLat.isFinite ||
        !minLon.isFinite || !maxLon.isFinite) {
      return;
    }

    // Min span guard for start≈stop GPS jitter (prevents snap to max zoom).
    const minHalfSpanM = 75.0;
    final refLat = (minLat + maxLat) / 2.0;
    final cosLat = math.max(0.1, math.cos(refLat * math.pi / 180.0));
    final minHalfLat = minHalfSpanM / 111320.0;
    final minHalfLon = minHalfSpanM / (111320.0 * cosLat);
    if ((maxLat - minLat) < minHalfLat * 2) {
      minLat = refLat - minHalfLat;
      maxLat = refLat + minHalfLat;
    }
    if ((maxLon - minLon) < minHalfLon * 2) {
      final refLon = (minLon + maxLon) / 2.0;
      minLon = refLon - minHalfLon;
      maxLon = refLon + minHalfLon;
    }

    _mapController.fitCamera(
      CameraFit.bounds(
        bounds: LatLngBounds(
          LatLng(minLat, minLon),
          LatLng(maxLat, maxLon),
        ),
        padding: const EdgeInsets.all(48),
        maxZoom: 17.0,
      ),
    );


    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final z = _mapController.camera.zoom;
      if ((z - _currentZoom).abs() > 0.05) {
        setState(() => _currentZoom = z);
      }
    });
  }

  void _zoomToDetection(Detection d) {
    if (!_hasMapCoord(d.latitude, d.longitude)) return;
    setState(() {
      _focusedDetection = d;
      _followMode = false;
      _followDroneKey = null;
      _followDroneDet = null;
    });
    _cameraTo(d, LatLng(d.latitude!, d.longitude!));
  }

  List<LatLng> _droneFocusPoints(Detection d) {
    if (d.engine != Engine.skySpy) return const [];
    final wd = ref.read(wardriveProvider);
    final app = ref.read(appStateProvider);
    final key = AppState.droneTrackKey(d);
    final saved = wd.viewingSavedSession;
    final rid = droneRidPoint(d);
    final pilot = pilotRidPoint(d);
    return [
      if (_hasMapCoord(d.latitude, d.longitude)) LatLng(d.latitude!, d.longitude!),
      ...?(saved ? wd.loadedDroneTrack(key) : app.droneTrack(key)),
      ...?(saved ? wd.loadedPilotTrack(key) : app.pilotTrack(key)),
      ?rid,
      ?pilot,
    ];
  }

  void _cameraTo(Detection d, LatLng fallback) {
    final pts = _droneFocusPoints(d);
    if (pts.length >= 2) {
      _fitToPoints(pts);
    } else {
      _mapController.move(fallback, 18);
    }
  }

  void _clearFocusedDetection() {
    if (_focusedDetection == null) return;
    setState(() => _focusedDetection = null);
  }

  static String _classLabelOf(Detection d) {
    final cls = detectionAlertClass[d];
    if (cls == null) return d.engine.label;
    for (final c in SignatureClass.values) {
      if (c.name == cls) return c.label;
    }
    return cls;
  }

  Future<void> _showAllOfClass() async {
    final f = _focusedDetection;
    if (f == null) return;
    final cls = detectionAlertClass[f];
    final List<Detection> group;
    if (cls != null) {
      final rows = await ref.read(databaseProvider).getClassAlertMaps();
      group = [
        for (final r in rows)
          if (r['alertClass'] == cls) detectionFromDbRow(r),
      ];
    } else {
      final seen = <String>{};
      group = [
        for (final d in [
          ...ref.read(wardriveProvider).dedupedDetections,
          ...ref.read(appStateProvider).recentDetections,
        ])
          if (d.engine == f.engine && seen.add(d.macAddress)) d,
      ];
    }
    final geo = group.where((d) => _hasMapCoord(d.latitude, d.longitude)).toList();
    if (!mounted) return;
    setState(() {
      _focusedDetection = null;
      _classGroup = geo;
      _classGroupLabel = _classLabelOf(f);
      _followMode = false;
      _followDroneKey = null;
      _followDroneDet = null;
    });
    _fitToPoints([for (final d in geo) LatLng(d.latitude!, d.longitude!)]);
  }

  void _clearClassGroup() {
    if (_classGroup.isEmpty && _classGroupLabel.isEmpty) return;
    setState(() {
      _classGroup = const [];
      _classGroupLabel = '';
    });
  }

  void _startDroneFollow(Detection d) {
    _followDroneKey = AppState.droneTrackKey(d);
    _followDroneDet = d;
    _followDroneLast = null;
    _followDroneZoom = true;
    _followMode = false;
    _initialFitDone = true;
    _focusedDetection = null;
    _classGroup = const [];
    _classGroupLabel = '';
  }

  void _releaseDroneFollow() {
    if (_followDroneKey == null) return;
    setState(() {
      _followDroneKey = null;
      _followDroneDet = null;
      _followDroneLast = null;
    });
  }

  LatLng? _followedDronePoint() {
    final key = _followDroneKey;
    if (key == null) return null;
    final app = ref.read(appStateProvider);
    final track = app.droneTrack(key);
    if (track != null && track.isNotEmpty) return track.last;
    for (final d in app.recentDetections) {
      if (d.engine == Engine.skySpy && AppState.droneTrackKey(d) == key) {
        final p = droneRidPoint(d);
        if (p != null) return p;
      }
    }
    final seed = _followDroneDet;
    return seed == null ? null : droneRidPoint(seed);
  }

  void _trackFollowedDrone() {
    final p = _followedDronePoint();
    if (p == null) return;
    final last = _followDroneLast;
    if (last != null && last.latitude == p.latitude && last.longitude == p.longitude) return;
    _followDroneLast = p;
    final firstLock = _followDroneZoom;
    _followDroneZoom = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _followDroneKey == null) return;
      _centerInView(p, zoom: firstLock ? math.max(_mapController.camera.zoom, 16.0) : null);
    });
  }

  static bool _hasMapCoord(double? lat, double? lon) {
    if (lat == null || lon == null) return false;
    if (!lat.isFinite || !lon.isFinite) return false;
    if (lat == 0.0 && lon == 0.0) return false;
    if (lat.abs() > 89.5) return false; // pole-locked glitch
    return true;
  }


  static const double _povMoveOnThreshold = 0.3; // m/s — engage rotate
  static const double _povMoveOffThreshold = 0.1; // m/s — disengage (hysteresis)

  void _focusMap(WardriveController wd) {
    _releaseDroneFollow();
    final pos = wd.currentPosition ?? ref.read(gpsProvider).lastPosition;
    if (pos == null) return;
    if (!_followMode) setState(() => _followMode = true);
    final here = LatLng(pos.latitude, pos.longitude);
    if (wd.isActive && pos.speed > _povMoveOnThreshold && pos.heading.isFinite) {
      _povHeading = pos.heading;
      _applyFollowCamera(here, pos.heading);
    } else if (!_povHeading.isNaN) {
      _applyFollowCamera(here, _povHeading);
    } else {
      _centerInView(here);
    }
  }

  void _applyFollowCamera(LatLng here, double headingDeg) {
    final cam = _mapController.camera;
    final size = cam.nonRotatedSize;
    DebugLog.log('FollowCam: heading=${headingDeg.toStringAsFixed(1)} '
        'size=${size.x.toInt()}x${size.y.toInt()} zoom=${cam.zoom.toStringAsFixed(2)} '
        'curRot=${cam.rotation.toStringAsFixed(1)}');
    if (size.x <= 0 || size.y <= 0) {
      _mapController.moveAndRotate(here, cam.zoom, -headingDeg);
      return;
    }
    _mapController.rotate(-headingDeg);
    _centerInView(here);
  }

  double _bottomHeight = 0;
  final _bottomKey = GlobalKey();

  void _centerInView(LatLng here, {double? zoom}) {
    final top = _statsHeight + 8 + _chipsHeight;
    final bottom = _bottomHeight + 16;
    _mapController.move(here, zoom ?? _mapController.camera.zoom, offset: Offset(0, (top - bottom) / 2));
  }

  Widget _measureButton() => _IconBtn(
        icon: Icons.straighten,
        active: _measuring,
        tooltip: _measuring ? 'Measuring: tap the map to add points. Tap here to stop' : 'Measure a distance',
        onTap: () => setState(() {
          _measuring = !_measuring;
          _measurePts.clear();
        }),
      );

  Widget _downloadButton() {
    final style = ref.watch(mapStyleProvider);
    final allowed = offlineAllowed(style);
    return _IconBtn(
      icon: Icons.download,
      disabled: !allowed,
      tooltip: allowed ? 'Save this map area for offline use' : offlineRefusal,
      onTap: () async {
        final messenger = ScaffoldMessenger.of(context);
        if (!allowed) {
          messenger.showSnackBar(const SnackBar(content: Text(offlineRefusal)));
          return;
        }
        final cam = _mapController.camera;
        final area = await showOfflineDownloadDialog(
          context,
          style: style,
          bounds: cam.visibleBounds,
          zoom: cam.zoom,
        );
        if (area == null) return;
        messenger.showSnackBar(SnackBar(
          content: Text('Saved ${area.styleLabel} map area (${offlineSizeLabel(area.bytes)})'),
        ));
      },
    );
  }

  List<Widget> _pinAndMeasureLayers() {
    final t = AppTheme.of(context);
    final pins = ref.watch(mapPinsProvider);
    final units = ref.watch(unitSystemProvider);
    return [
      if (pins.isNotEmpty)
        MarkerLayer(markers: [
          for (final p in pins)
            Marker(
              point: p.at,
              width: 140,
              height: 46,
              alignment: Alignment.topCenter,
              child: GestureDetector(
                onTap: () => _editPin(p),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (p.name.isNotEmpty)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                        decoration: BoxDecoration(
                          color: t.surface.withValues(alpha: 0.92),
                          borderRadius: BorderRadius.circular(AppRadius.control),
                          border: Border.all(color: t.border),
                        ),
                        child: Text(p.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: t.textPrimary, fontSize: 11, fontWeight: FontWeight.w600)),
                      ),
                    Icon(Icons.push_pin, size: 22, color: AppTheme.accent),
                  ],
                ),
              ),
            ),
        ]),
      if (_measuring && _measurePts.isNotEmpty) ...[
        PolylineLayer(polylines: [
          Polyline(points: List.of(_measurePts), color: AppTheme.accent, strokeWidth: 3),
        ]),
        CircleLayer(circles: [
          for (final p in _measurePts)
            CircleMarker(point: p, radius: 5, color: AppTheme.accent, borderColor: Colors.white, borderStrokeWidth: 1.5),
        ]),
        MarkerLayer(markers: [
          Marker(
            point: _measurePts.last,
            width: 120,
            height: 28,
            alignment: Alignment.bottomCenter,
            child: Container(
              alignment: Alignment.center,
              padding: const EdgeInsets.symmetric(horizontal: 6),
              decoration: BoxDecoration(
                color: t.surface.withValues(alpha: 0.95),
                borderRadius: BorderRadius.circular(AppRadius.control),
                border: Border.all(color: AppTheme.accent),
              ),
              child: Text(
                UnitFormatter.distance(pathLengthM(_measurePts) / 1000, units),
                style: TextStyle(color: AppTheme.accent, fontSize: 12, fontFamily: AppTheme.mono, fontWeight: FontWeight.w700),
              ),
            ),
          ),
        ]),
      ],
    ];
  }

  Future<void> _dropPin(LatLng at) async {
    final name = await showDialog<String>(
      context: context,
      builder: (_) => const TextPromptDialog(
        title: 'Drop a pin',
        confirmLabel: 'DROP',
        hintText: 'Name (optional)',
        maxLength: 32,
      ),
    );
    if (name == null) return;
    await ref.read(mapPinsProvider.notifier).add(name.trim(), at);
  }

  Future<void> _editPin(MapPin pin) async {
    final result = await showDialog<String>(
      context: context,
      builder: (_) => TextPromptDialog(
        title: 'Pin',
        confirmLabel: 'SAVE',
        initial: pin.name,
        hintText: 'Name',
        maxLength: 32,
        destructiveLabel: 'REMOVE',
        destructiveResult: '__remove__',
      ),
    );
    if (result == null) return;
    final pins = ref.read(mapPinsProvider.notifier);
    if (result == '__remove__') {
      await pins.remove(pin.id);
    } else {
      await pins.rename(pin.id, result.trim());
    }
  }

  List<Widget> _exclusionZoneLayers() {
    if (_exclusionZones.isEmpty) return [];
    final circles = <CircleMarker>[];
    final polygons = <Polygon>[];
    final zoneColor = AppTheme.warning.withValues(alpha: 0.19);
    final zoneBorder = AppTheme.warning.withValues(alpha: 0.6);

    for (final g in _exclusionZones) {
      if (g.zoneType == 'circle' && g.centerLat != null && g.centerLon != null) {
        circles.add(CircleMarker(
          point: LatLng(g.centerLat!, g.centerLon!),
          radius: g.radiusM ?? 200,
          useRadiusInMeter: true,
          color: zoneColor,
          borderColor: zoneBorder,
          borderStrokeWidth: 1.5,
        ));
      } else if (g.zoneType == 'polygon' && g.polygonJson != null) {
        try {
          final pts = (jsonDecode(g.polygonJson!) as List)
              .cast<Map<String, dynamic>>()
              .map((p) => LatLng(
                    (p['lat'] as num).toDouble(),
                    (p['lon'] as num).toDouble(),
                  ))
              .toList();
          polygons.add(Polygon(
            points: pts,
            color: zoneColor,
            borderColor: zoneBorder,
            borderStrokeWidth: 1.5,
          ));
        } catch (_) {}
      }
    }

    return [
      if (circles.isNotEmpty) CircleLayer(circles: circles),
      if (polygons.isNotEmpty) PolygonLayer(polygons: polygons),
    ];
  }

  List<Widget> _remoteGpsNodeLayers() {
    final app = ref.watch(appStateProvider);
    final gpsNodes = app.nodeGpsPositions;
    if (gpsNodes.isEmpty) return const [];
    final t = AppTheme.of(context);
    final units = ref.watch(unitSystemProvider);
    final rings = <CircleMarker>[
      for (final e in gpsNodes.entries)
        if (e.value.accuracy > 0)
          CircleMarker(
            point: LatLng(e.value.latitude, e.value.longitude),
            radius: max(e.value.accuracy, 2.0),
            useRadiusInMeter: true,
            color: AppTheme.success.withValues(alpha: 0.12),
            borderColor: AppTheme.success.withValues(alpha: 0.5),
            borderStrokeWidth: 1.2,
          ),
    ];
    return [
      if (rings.isNotEmpty) CircleLayer(circles: rings),
      MarkerLayer(markers: [
        for (final e in gpsNodes.entries)
          Marker(
            point: LatLng(e.value.latitude, e.value.longitude),
            width: 150,
            height: 48,
            alignment: Alignment.topCenter,
            rotate: true,
            child: GestureDetector(
              key: Key('remote-node-gps-${e.key}'),
              behavior: HitTestBehavior.opaque,
              onTap: () => _showRemoteNodeGpsSheet(e.key, app.labelForNode(e.key), e.value, units),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: t.surface.withValues(alpha: 0.92),
                      borderRadius: BorderRadius.circular(AppRadius.control),
                      border: Border.all(color: AppTheme.success),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(Icons.gps_fixed, size: 11, color: AppTheme.success),
                        const SizedBox(width: 3),
                        Flexible(
                          child: Text(
                            app.labelForNode(e.key),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(color: t.textPrimary, fontSize: 11, fontWeight: FontWeight.w600),
                          ),
                        ),
                      ],
                    ),
                  ),
                  Icon(Icons.hub, size: 22, color: AppTheme.success),
                ],
              ),
            ),
          ),
      ]),
    ];
  }

  void _showRemoteNodeGpsSheet(String id, String label, MeshNodeGps gps, UnitSystem units) {
    final t = AppTheme.of(context);
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: t.surface,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(Icons.gps_fixed, size: 18, color: AppTheme.success),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '$label ($id)',
                      style: TextStyle(color: t.textPrimary, fontSize: 16, fontWeight: FontWeight.w600),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 10),
              Text(
                'Position: ${gps.latitude.toStringAsFixed(6)}, ${gps.longitude.toStringAsFixed(6)}',
                style: TextStyle(color: t.textPrimary, fontSize: 13, fontFamily: AppTheme.mono),
              ),
              const SizedBox(height: 4),
              Text(
                'Altitude: ${UnitFormatter.altitude(gps.altitude, units)}'
                '  ·  Accuracy: ${gps.accuracy > 0 ? '±${UnitFormatter.altitude(gps.accuracy, units)}' : '—'}',
                style: TextStyle(color: t.textDim, fontSize: 13),
              ),
              const SizedBox(height: 4),
              Text(
                'Satellites: ${gps.satellites}  ·  Updated ${formatAge(gps.ageS)}',
                style: TextStyle(color: t.textDim, fontSize: 13),
              ),
            ],
          ),
        ),
      ),
    );
  }

  List<Widget> _triangulationLayers() {
    final settings = ref.watch(triSettingsProvider);
    if (!settings.enabled) return const [];
    final t = AppTheme.of(context);
    final placed = ref.watch(nodePositionsProvider);
    final app = ref.watch(appStateProvider);
    final gpsNodes = app.nodeGpsPositions;
    if (placed.isEmpty && gpsNodes.isEmpty) return const [];
    final units = ref.watch(unitSystemProvider);
    final priv = ref.watch(privacyScreenProvider);
    final fixes = ref.watch(triangulationProvider).fixes;
    final lines = <Polyline>[];
    final rings = <CircleMarker>[];
    final fixMarkers = <Marker>[];
    for (final f in fixes) {
      final c = f.fix.errM < kTriGoodErrorM ? AppTheme.success : AppTheme.warning;
      rings.add(CircleMarker(
        point: f.fix.at,
        radius: max(f.fix.errM, 2.0),
        useRadiusInMeter: true,
        color: c.withValues(alpha: 0.14),
        borderColor: c,
        borderStrokeWidth: 1.6,
      ));
      for (final r in f.fix.ranges) {
        lines.add(Polyline(
          points: [r.at, f.fix.at],
          color: c.withValues(alpha: 0.7),
          strokeWidth: 1.2,
          pattern: StrokePattern.dashed(segments: const [5, 5]),
        ));
      }
      fixMarkers.add(Marker(
        point: f.fix.at,
        width: 150,
        height: 46,
        alignment: Alignment.topCenter,
        rotate: true,
        child: GestureDetector(
          key: Key('tri-fix-${f.mac}'),
          behavior: HitTestBehavior.opaque,
          onTap: () {
            for (final d in app.recentDetections) {
              if (d.macAddress.toUpperCase() == f.mac) {
                showDetectionDetails(context, ref, d);
                return;
              }
            }
          },
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: t.surface.withValues(alpha: 0.92),
                  borderRadius: BorderRadius.circular(AppRadius.control),
                  border: Border.all(color: c),
                ),
                child: Text(
                  '${maskMac(f.mac, priv)}  ±${UnitFormatter.altitude(f.fix.errM, units)}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(color: t.textPrimary, fontSize: 10, fontFamily: AppTheme.mono, fontWeight: FontWeight.w600),
                ),
              ),
              Icon(Icons.my_location, size: 20, color: c),
            ],
          ),
        ),
      ));
    }
    return [
      if (rings.isNotEmpty) CircleLayer(circles: rings),
      if (lines.isNotEmpty) PolylineLayer(polylines: lines),
      MarkerLayer(markers: [
        for (final e in placed.entries)
          if (!gpsNodes.containsKey(e.key))
            Marker(
              point: e.value,
              width: 140,
              height: 46,
              alignment: Alignment.topCenter,
              rotate: true,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                    decoration: BoxDecoration(
                      color: t.surface.withValues(alpha: 0.92),
                      borderRadius: BorderRadius.circular(AppRadius.control),
                      border: Border.all(color: t.border),
                    ),
                    child: Text(app.labelForNode(e.key),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: t.textPrimary, fontSize: 11, fontWeight: FontWeight.w600)),
                  ),
                  Icon(Icons.hub, size: 22, color: AppTheme.success),
                ],
              ),
            ),
        ...fixMarkers,
      ]),
    ];
  }

  GeoBounds? _visibleGeoBounds() {
    try {
      final v = _mapController.camera.visibleBounds;
      return GeoBounds(
        south: v.south,
        west: v.west,
        north: v.north,
        east: v.east,
      );
    } catch (_) {
      return null;
    }
  }

  /// Mapped ALPRs (OSM / DeFlock), culled to the visible viewport.
  List<Widget> _alprLayers(DeflockProvider df) {
    if (!df.showAlpr) return const [];
    final view = _visibleGeoBounds();
    if (view == null) return const [];
    final nodes = df.nodesIn(view);
    if (nodes.isEmpty) return const [];
    return [
      MarkerLayer(
        markers: [
          for (final n in nodes)
            Marker(
              point: n.position,
              width: 22,
              height: 22,
              child: Tooltip(
                message: n.label,
                child: Icon(
                  Icons.videocam_outlined,
                  size: 18,
                  color: n.isFlock ? AppTheme.flockWifi : AppTheme.textDim,
                ),
              ),
            ),
        ],
      ),
    ];
  }

  void _refreshAlprForView() {
    final df = ref.read(deflockProvider);
    if (!df.showAlpr) return;
    final view = _visibleGeoBounds();
    if (view == null) return;
    final messenger = ScaffoldMessenger.of(context);
    df.ensureBounds(view).then((_) {
      final err = df.error;
      if (err == null || !mounted) return;
      df.clearError();
      messenger.showSnackBar(SnackBar(
        content: Text(err),
        backgroundColor: AppTheme.warning,
        duration: const Duration(seconds: 3),
      ));
    });
  }

  /// WDGWars gang territory hulls, culled to the visible viewport.
  List<Widget> _territoryLayers(WdgwarsProvider wdg) {
    if (!wdg.showTerritories) return const [];
    if (wdg.territories.isEmpty) {
      if (!wdg.territoriesLoading) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) ref.read(wdgwarsProvider).loadTerritories();
        });
      }
      return const [];
    }

    LatLngBounds? view;
    try {
      view = _mapController.camera.visibleBounds;
    } catch (_) {
      view = null;
    }

    final polygons = <Polygon>[];
    for (final t in wdg.territories) {
      final b = t.bounds;
      if (view != null &&
          (b.minLat > view.north ||
              b.maxLat < view.south ||
              b.minLon > view.east ||
              b.maxLon < view.west)) {
        continue;
      }
      polygons.add(Polygon(
        points: t.hull,
        color: t.color.withValues(alpha: 0.13),
        borderColor: t.color.withValues(alpha: 0.75),
        borderStrokeWidth: 1.4,
        label: t.name.isEmpty ? null : t.name,
        labelStyle: TextStyle(
          color: t.color,
          fontSize: 10,
          fontWeight: FontWeight.w700,
          letterSpacing: 1,
        ),
      ));
    }
    if (polygons.isEmpty) return const [];
    return [PolygonLayer(polygons: polygons)];
  }

  @override
  Widget build(BuildContext context) {
    final t = AppTheme.of(context);
    final mapStyle = ref.watch(mapStyleProvider);
    final wd = ref.watch(wardriveProvider);
    final appEngines = ref.watch(appStateProvider);
    ref.watch(droneTagsProvider);
    ref.watch(unitSystemProvider);
    final gpsPos = ref.watch(gpsProvider).lastPosition;
    final selfPos = wd.currentPosition ?? gpsPos;
    final center = wd.currentPosition != null
        ? LatLng(wd.currentPosition!.latitude, wd.currentPosition!.longitude)
        : gpsPos != null
            ? LatLng(gpsPos.latitude, gpsPos.longitude)
            : const LatLng(38.627, -90.199);

    // Fit to session bounds when a saved session is loaded
    final loadedId = wd.loadedSessionId;
    if (loadedId != null &&
        wd.sessionLoadEpoch != _lastSessionLoadEpoch &&
        wd.hasSessionData) {
      _lastSessionLoadEpoch = wd.sessionLoadEpoch;
      _focusedDetection = null;
      _classGroup = const [];
      _classGroupLabel = '';
      _followMode = false;
      _followDroneKey = null;
      _followDroneDet = null;
      _initialFitDone = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _fitToSessionBounds(wd);
      });
    }

    if (!wd.isActive &&
        loadedId == null &&
        !_idleCenteredDone &&
        selfPos != null) {
      _idleCenteredDone = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _mapController.move(LatLng(selfPos.latitude, selfPos.longitude), 15);
      });
    }
    if (wd.isActive) _idleCenteredDone = false;

    // Consume pending zoom target from cross-tab navigation
    if (wd.pendingZoomTarget != null) {
      final zoom = wd.consumeZoomTarget()!;
      final focus = wd.consumeZoomDetection();
      _followMode = false;
      _followDroneKey = null;
      _followDroneDet = null;
      _initialFitDone = true;
      _focusedDetection = focus;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        if (focus != null) {
          _cameraTo(focus, zoom);
        } else {
          _mapController.move(zoom, 18);
        }
      });
    }

    final followReq = wd.consumeFollowDrone();
    if (followReq != null) _startDroneFollow(followReq);
    _trackFollowedDrone();

    final gpsPos2 = wd.currentPosition ?? gpsPos;
    final povActive = gpsPos2 != null && wd.isActive && _followMode;
    if (povActive) {
      final here = LatLng(gpsPos2.latitude, gpsPos2.longitude);
      final speed = gpsPos2.speed;
      final headingValid = gpsPos2.heading.isFinite;
      final wasFollowing = !_povHeading.isNaN;
      // Hysteresis: engage at >0.3 m/s, disengage at <0.1 m/s.
      final engaged = headingValid &&
          (speed > _povMoveOnThreshold ||
              (wasFollowing && speed > _povMoveOffThreshold));
      if (engaged) {
        final delta = _shortAngleDelta(
          _povHeading.isNaN ? 0 : _povHeading,
          gpsPos2.heading,
        );
        if (_povHeading.isNaN || delta.abs() > 2.0) {
          _povHeading = gpsPos2.heading;
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          if (!(wd.isActive && _followMode)) return;
          _applyFollowCamera(here, _povHeading);
        });
      } else if (wasFollowing) {
        // Stopped but had a heading — hold last heading, recenter.
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          if (!(wd.isActive && _followMode)) return;
          _applyFollowCamera(here, _povHeading);
        });
      } else if (_followMode) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || !_followMode) return;
          _centerInView(here);
        });
      }
    } else if (!_povHeading.isNaN) {
      _povHeading = double.nan;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _mapController.rotate(0);
      });
    }

    ref.watch(notificationServiceProvider.select((n) => n.classAlertedMacs.length));
    final detectionLayers = _buildDetectionLayers(wd);
    final darkBase = mapStyle.isDark;
    final screenPrivacy = ref.watch(privacyScreenProvider);
    final followDet = _followDroneDet;
    final followId = followDet?.odid?.uavId;
    final followLabel = followDet == null
        ? ''
        : (followId != null && followId.isNotEmpty)
            ? maskName(followId, screenPrivacy)
            : maskMac(followDet.macAddress.toUpperCase(), screenPrivacy);

    final mapWidget = FlutterMap(
              mapController: _mapController,
              options: MapOptions(
                initialCenter: center,
                initialZoom: 15,
                backgroundColor: mapStyle.isDark ? Colors.black : Colors.white,
                onMapReady: _onMapReady,
                onTap: (_, p) {
                  if (_measuring) setState(() => _measurePts.add(p));
                },
                onLongPress: (_, p) => _dropPin(p),
                interactionOptions: const InteractionOptions(
                  flags: InteractiveFlag.all,
                ),
                onMapEvent: (event) {
                  const userSources = {
                    MapEventSource.dragStart,
                    MapEventSource.onDrag,
                    MapEventSource.dragEnd,
                    MapEventSource.multiFingerGestureStart,
                    MapEventSource.onMultiFinger,
                    MapEventSource.multiFingerEnd,
                    MapEventSource.scrollWheel,
                    MapEventSource.doubleTap,
                    MapEventSource.doubleTapHold,
                    MapEventSource.doubleTapZoomAnimationController,
                    MapEventSource.flingAnimationController,
                  };
                  if (userSources.contains(event.source)) {
                    if (_followMode) setState(() => _followMode = false);
                    _releaseDroneFollow();
                  }
                  if (event is MapEventMove ||
                      event is MapEventMoveEnd ||
                      event is MapEventDoubleTapZoom ||
                      event is MapEventDoubleTapZoomEnd ||
                      event is MapEventFlingAnimation ||
                      event is MapEventFlingAnimationEnd ||
                      event is MapEventScrollWheelZoom ||
                      event is MapEventNonRotatedSizeChange) {
                    final z = _mapController.camera.zoom;
                    if ((z - _currentZoom).abs() > 0.05) {
                      setState(() => _currentZoom = z);
                    }
                  }
                  if (event is MapEventMoveEnd ||
                      event is MapEventFlingAnimationEnd ||
                      event is MapEventDoubleTapZoomEnd ||
                      event is MapEventScrollWheelZoom) {
                    _refreshAlprForView();
                  }
                  if (event is MapEventRotate || event is MapEventRotateEnd) {
                    final r = _mapController.camera.rotation;
                    if ((r - _currentRotation).abs() > 0.5) {
                      setState(() => _currentRotation = r);
                    }
                  }
                },
              ),
              children: [
                mapTileLayer(mapStyle),
                ..._territoryLayers(ref.watch(wdgwarsProvider)),
                ..._alprLayers(ref.watch(deflockProvider)),
                if (detectionLayers.heat.isNotEmpty)
                  CircleLayer(circles: detectionLayers.heat),
                ..._exclusionZoneLayers(),
                ..._triangulationLayers(),
                ..._remoteGpsNodeLayers(),
                ..._pinAndMeasureLayers(),
                if (wd.routePoints.length >= 2)
                  PolylineLayer(polylines: [
                    Polyline(
                      points: wd.routePoints,
                      color: Colors.white.withValues(alpha: 0.85),
                      strokeWidth: 2.4,
                      borderColor: darkBase
                          ? Colors.black.withValues(alpha: 0.35)
                          : Colors.white.withValues(alpha: 0.45),
                      borderStrokeWidth: 1.0,
                    ),
                  ]),
                if (detectionLayers.rings.isNotEmpty)
                  CircleLayer(circles: detectionLayers.rings),
                if (detectionLayers.trails.isNotEmpty)
                  PolylineLayer(polylines: detectionLayers.trails),
                if (detectionLayers.tethers.isNotEmpty)
                  PolylineLayer(polylines: detectionLayers.tethers),
                if (_currentZoom < 16.0) ...[
                  if (detectionLayers.pins.isNotEmpty)
                    MarkerLayer(markers: detectionLayers.pins),
                  if (detectionLayers.clusters.isNotEmpty)
                    MarkerLayer(markers: detectionLayers.clusters),
                ] else ...[
                  if (detectionLayers.clusters.isNotEmpty)
                    MarkerLayer(markers: detectionLayers.clusters),
                  if (detectionLayers.pins.isNotEmpty)
                    MarkerLayer(markers: detectionLayers.pins),
                ],
                if (selfPos != null)
                  MarkerLayer(markers: [
                    Marker(
                      point: LatLng(selfPos.latitude, selfPos.longitude),
                      width: 16,
                      height: 16,
                      child: const _CurrentPosMarker(),
                    ),
                  ]),
              ],
            );

    return Scaffold(
      backgroundColor: t.background,
      body: SafeArea(
        child: Builder(builder: (context) {
          final pills = [
            for (final m in WardriveController.selectableTargets)
              if (m != WardriveTarget.wigle &&
                  ((wd.isActive && wd.isTargetSelected(m)) ||
                      targetEngineRunning(appEngines, m)))
                _ScanningPill(color: m.color, label: m.label),
          ];

          return Stack(children: [
            Positioned.fill(child: mapWidget),

            // Stats bar (top, only when active)
            if (wd.isActive)
              Positioned(
                top: 0, left: 0, right: 0,
                child: _MeasuredBox(
                  statsKey: _statsKey,
                  onHeightChanged: (h) {
                    if ((_statsHeight - h).abs() > 1) {
                      setState(() => _statsHeight = h);
                    }
                  },
                  child: WardriveStats(stats: wd.currentStats),
                ),
              ),

            if (wd.radioTransition != null)
              Positioned(
                top: 0, left: 0, right: 0,
                child: Container(
                  color: t.background.withValues(alpha: 0.96),
                  padding: const EdgeInsets.symmetric(vertical: 16),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      SizedBox(
                        width: 16, height: 16,
                        child: CircularProgressIndicator(
                            strokeWidth: 2, color: AppTheme.accent),
                      ),
                      const SizedBox(width: 12),
                      Text(
                        wd.radioTransition == 'stopping'
                            ? 'RADIO SHUTTING DOWN…'
                            : 'RADIO STARTING UP…',
                        style: TextStyle(
                          color: AppTheme.accent,
                          fontSize: 12,
                          fontWeight: FontWeight.w700,
                          letterSpacing: 1.5,
                        ),
                      ),
                    ],
                  ),
                ),
              ),

            if (wd.radioTransition == null && wd.boardLostRemaining != null)
              Positioned(
                top: 0, left: 0, right: 0,
                child: Container(
                  color: AppTheme.error.withValues(alpha: 0.92),
                  padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 16),
                  child: Text(
                    'BOARD LOST · SESSION ENDS IN '
                    '${wd.boardLostRemaining!.inMinutes}:${(wd.boardLostRemaining!.inSeconds % 60).toString().padLeft(2, '0')}'
                    ' · RECONNECT TO KEEP GOING',
                    textAlign: TextAlign.center,
                    style: const TextStyle(
                      color: Colors.white,
                      fontSize: 12,
                      fontWeight: FontWeight.w700,
                      letterSpacing: 1.2,
                    ),
                  ),
                ),
              ),

            Positioned(
              top: (wd.isActive
                      ? _statsHeight
                      : (wd.hasSessionData ? _completedBarHeight : 0)) +
                  8,
              left: 0, right: 0,
              child: _MeasuredBox(
                statsKey: _chipsKey,
                onHeightChanged: (h) {
                  if ((_chipsHeight - h).abs() > 1) {
                    setState(() => _chipsHeight = h);
                  }
                },
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    spacing: 6,
                    children: [
                      if (pills.isNotEmpty)
                        Wrap(
                          spacing: 6,
                          runSpacing: 4,
                          alignment: WrapAlignment.center,
                          children: pills,
                        ),
                      if (_focusedDetection != null)
                        _FocusedDetectionChip(
                          detection: _focusedDetection!,
                          classLabel: _classLabelOf(_focusedDetection!),
                          onShowAll: _showAllOfClass,
                          onClear: _clearFocusedDetection,
                        )
                      else if (_classGroup.isNotEmpty)
                        _ClassGroupChip(
                          label: _classGroupLabel,
                          count: _classGroup.length,
                          onClear: _clearClassGroup,
                        ),
                      if (_followDroneDet != null)
                        _FollowDroneChip(
                          label: followLabel,
                          color: droneMarkerColor(_followDroneDet!, ref.watch(droneTagsProvider)),
                          onClear: _releaseDroneFollow,
                        ),
                      if (wd.isActive && (wd.inExclusion || wd.geofenceSuppressed > 0))
                        Container(
                          padding: const EdgeInsets.symmetric(
                              horizontal: 10, vertical: 6),
                          decoration: BoxDecoration(
                            color: t.surface.withValues(alpha: 0.92),
                            borderRadius: BorderRadius.circular(AppRadius.card),
                            border: Border.all(
                                color: AppTheme.warning.withValues(alpha: 0.7)),
                          ),
                          child: Text(
                            wd.inExclusion
                                ? 'RADIOS OFF — INSIDE EXCLUSION ZONE'
                                : '${wd.geofenceSuppressed} HIDDEN — INSIDE EXCLUSION ZONE',
                            style: TextStyle(
                              color: AppTheme.warning,
                              fontSize: 10,
                              fontWeight: FontWeight.w700,
                              letterSpacing: 1,
                            ),
                          ),
                        ),
                      if (_alwaysLocationMissing)
                        Padding(
                          padding: EdgeInsets.fromLTRB(12, pills.isEmpty ? 44 : 0, 12, 0),
                          child: Container(
                            padding: const EdgeInsets.only(left: 12, right: 4),
                            decoration: BoxDecoration(
                              color: t.surface.withValues(alpha: 0.96),
                              borderRadius: BorderRadius.circular(AppRadius.card),
                              border: Border.all(color: AppTheme.warning),
                            ),
                            child: Row(
                              children: [
                                Icon(Icons.my_location, size: 18, color: AppTheme.warning),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Text(
                                    Platform.isMacOS
                                        ? 'Location is off for OUI-APEX. The map needs it.'
                                        : 'Location is not set to ${Platform.isAndroid ? 'Allow all the time' : 'Always'}. '
                                            'The map stops when the screen turns off.',
                                    style: TextStyle(color: t.textPrimary, fontSize: 13),
                                  ),
                                ),
                                TextButton(
                                  onPressed: openAlwaysLocationSettings,
                                  child: Text(
                                    'TURN ON',
                                    style: TextStyle(
                                      color: AppTheme.warning,
                                      fontWeight: FontWeight.w700,
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),

            // Map style + wardrive theme pickers (top-left)
            Positioned(
              top: wd.isActive
                  ? _statsHeight + 8
                  : (wd.hasSessionData ? _completedBarHeight + 8 : 8),
              left: 12,
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _MapStyleButton(
                    ref: ref,
                    mapStyle: mapStyle,
                    onAlprToggled: _refreshAlprForView,
                  ),
                  const SizedBox(width: 8),
                  _LayerLoadingPill(
                    alprLoading: ref.watch(deflockProvider).loading,
                    territoriesLoading:
                        ref.watch(wdgwarsProvider).territoriesLoading,
                  ),
                ],
              ),
            ),

            // Idle: completed session summary (if map data present)
            if (!wd.isActive && wd.hasSessionData)
              Positioned(
                top: 0, left: 0, right: 0,
                child: _MeasuredBox(
                  statsKey: _completedBarKey,
                  onHeightChanged: (h) {
                    if ((_completedBarHeight - h).abs() > 1) {
                      setState(() => _completedBarHeight = h);
                    }
                  },
                  child: _CompletedSessionBar(
                    wd: wd,
                    onZoomDetection: (d) => _zoomToDetection(d),
                  ),
                ),
              ),

            if (!wd.isActive)
              Positioned(
                top: (wd.hasSessionData ? _completedBarHeight : 0) + 12,
                right: 12,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    _measureButton(),
                    const SizedBox(height: 6),
                    _downloadButton(),
                  ],
                ),
              ),

            // Idle: mode selector + start
            if (!wd.isActive)
              Positioned(
                bottom: 24, left: 0, right: 0,
                child: _IdleControls(
                  wd: wd,
                  ref: ref,
                  onGeofenceReturn: _loadExclusionZones,
                ),
              ),

            // Active: focus button (top-right, below stats + chip rows)
            if (wd.isActive)
              Positioned(
                top: _statsHeight + 8 + _chipsHeight + 8,
                right: 12,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.end,
                  children: [
                    _IconBtn(
                      icon: _followMode
                          ? Icons.my_location
                          : Icons.gps_not_fixed,
                      onTap: () => _focusMap(wd),
                      active: _followMode,
                      tooltip: _followMode
                          ? 'Following: map follows you and rotates with heading'
                          : 'Center on me + follow',
                    ),
                    const SizedBox(height: 6),
                    _measureButton(),
                    const SizedBox(height: 6),
                    _downloadButton(),
                    if (_currentRotation.abs() > 0.5) ...[
                      const SizedBox(height: 6),
                      _CompassResetBtn(
                        rotation: _currentRotation,
                        onTap: () {
                          _mapController.rotate(0);
                          setState(() => _currentRotation = 0);
                        },
                      ),
                    ],
                    if (wd.includesFlock) ...[
                      const SizedBox(height: 6),
                      FlockPanel(
                        detections: wd.flockDetections,
                        onDetectionTap: (d) => _zoomToDetection(d),
                      ),
                    ],
                    if (wd.includesDrone) ...[
                      const SizedBox(height: 6),
                      FlockPanel(
                        detections: wd.droneDetections,
                        icon: Icons.flight,
                        accent: Engine.skySpy.color,
                        onDetectionTap: (d) => _zoomToDetection(d),
                      ),
                    ],
                    if (wd.includesDetector) ...[
                      const SizedBox(height: 6),
                      FlockPanel(
                        detections: wd.detectorDetections,
                        icon: Icons.radar,
                        accent: Engine.detector.color,
                        onDetectionTap: (d) => _zoomToDetection(d),
                      ),
                    ],
                    if (wd.foxhuntTarget != null) ...[
                      const SizedBox(height: 6),
                      _FoxhuntBadge(mac: wd.foxhuntTarget!),
                    ],
                  ],
                ),
              ),

            // Active: node stats overlay (top-left, below map style btn)
            if (wd.isActive &&
                ((ref.watch(appStateProvider).isManagerConnected && ref.watch(appStateProvider).meshEnabled) ||
                    ref.watch(phoneBleSourceProvider).scanning ||
                    wd.detectionsPerNode.keys.any((k) => BleManager.isUsbWifiNode(k) || BleManager.isUsbBleNode(k)) ||
                    const {WifiAdapterState.running, WifiAdapterState.starting}
                        .contains(ref.watch(wifiAdapterStateProvider).valueOrNull)))
              Positioned(
                top: _statsHeight + 8 + math.max(40.0, _chipsHeight + 8),
                left: 12,
                child: _NodeStatsOverlay(ref: ref),
              ),

            // Active: pause/stop controls + flock panel below
            if (wd.isActive)
              Positioned(
                bottom: 16, left: 0, right: 0,
                child: _MeasuredBox(
                  statsKey: _bottomKey,
                  onHeightChanged: (h) {
                    if ((_bottomHeight - h).abs() > 1) {
                      setState(() => _bottomHeight = h);
                    }
                  },
                  child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _runControls(ref, wd),
                    const SizedBox(height: 8),
                    if (wd.dedupedDetections.isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 4),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Center(
                              child: _FeedToggle(
                                count: wd.dedupedDetections.length,
                                collapsed: _feedCollapsed,
                                onTap: () => setState(
                                    () => _feedCollapsed = !_feedCollapsed),
                              ),
                            ),
                            if (!_feedCollapsed) ...[
                              const SizedBox(height: 4),
                              _DetectionList(
                                detections: wd.dedupedDetections,
                                onDetectionTap: (d) => _zoomToDetection(d),
                              ),
                            ],
                          ],
                        ),
                      ),
                  ],
                ),
                ),
              ),
            mapAttribution(mapStyle),
          ]);
        }),
      ),
    );
  }

  _DetectionLayers _buildDetectionLayers(WardriveController wd) {
    final recentLen = ref.read(appStateProvider).recentDetections.length;
    final focus = _focusedDetection;
    final alerted = ref.read(notificationServiceProvider).classAlertedMacs.length;
    final key = '$alerted|${wd.sessionAlertRows.length}|${wd.dedupedDetections.length}|$recentLen|${wd.flockFilter}|'
        '${wd.detectorFilter}|${wd.droneFilter}|${_currentZoom.toStringAsFixed(1)}|${wd.sessionId}|'
        '${focus == null ? '' : '${focus.macAddress}|${focus.engine.name}'}|'
        '$_classGroupLabel|${_classGroup.length}|${wd.markerDistanceM.round()}|'
        '${Object.hashAll(ref.read(droneTagsProvider).entries.map((e) => '${e.key}${e.value.name}'))}|'
        '${ref.read(unitSystemProvider).name}';
    if (_cachedLayersKey == key && _cachedLayers != null) return _cachedLayers!;
    final layers = _computeDetectionLayers(wd);
    _cachedLayers = layers;
    _cachedLayersKey = key;
    return layers;
  }

  _DetectionLayers _computeDetectionLayers(WardriveController wd) {
    final appState = ref.read(appStateProvider);
    final notif = ref.read(notificationServiceProvider);
    final alertedMacs = <String>{
      if (wd.isActive) ...notif.classAlertedMacs,
      ...wd.sessionAlertMacs,
    };
    final alertKinds = <String, String>{
      if (wd.isActive) ...notif.classAlertKinds,
      ...wd.sessionAlertKinds,
    };
    bool isAlerted(Detection d) => alertedMacs.contains(d.macAddress.toUpperCase());
    final source = <Detection>[...wd.dedupedDetections];
    String seenKey(Detection d) => '${NotificationService.alertMapKey(d.macAddress)}|${d.engine.name}';
    final seenKeys = <String>{
      for (final d in source) seenKey(d),
    };
    for (final r in wd.sessionAlertRows) {
      if (!_hasMapCoord(r['latitude'] as double?, r['longitude'] as double?)) continue;
      final d = detectionFromDbRow(r);
      _alertRowOf[d] = r;
      if (seenKeys.add(seenKey(d))) source.add(d);
    }
    for (final d in appState.recentDetections) {
      if (d.engine != Engine.skySpy &&
          d.engine != Engine.flockBle &&
          d.engine != Engine.flockWifi &&
          d.engine != Engine.detector) {
        continue;
      }
      if (!_hasMapCoord(d.latitude, d.longitude) &&
          droneRidPoint(d) == null) {
        continue;
      }
      if (seenKeys.add(seenKey(d))) source.add(d);
    }
    final allGeo = source
        .where((d) =>
            _hasMapCoord(d.latitude, d.longitude) || droneRidPoint(d) != null)
        .where((d) => wd.isWithinSession(
            d.latitude ?? droneRidPoint(d)!.latitude,
            d.longitude ?? droneRidPoint(d)!.longitude))
        .toList();
    final focused = _focusedDetection;
    final filterActive = wd.flockFilter || wd.detectorFilter || wd.droneFilter;
    final List<Detection> geoDetections;
    if (focused != null) {
      final hits = allGeo
          .where((d) =>
              d.macAddress == focused.macAddress && d.engine == focused.engine)
          .toList();
      // The feed can focus a detection this session's map never held.
      geoDetections = hits.isNotEmpty
          ? hits
          : (_hasMapCoord(focused.latitude, focused.longitude)
              ? [focused]
              : const <Detection>[]);
    } else if (_classGroup.isNotEmpty) {
      geoDetections = _classGroup;
    } else if (filterActive) {
      geoDetections = allGeo.where((d) {
        if (wd.flockFilter &&
            (d.engine == Engine.flockBle || d.engine == Engine.flockWifi)) {
          return true;
        }
        if (wd.detectorFilter && (d.engine == Engine.detector || isAlerted(d))) return true;
        if (wd.droneFilter && d.engine == Engine.skySpy) return true;
        return false;
      }).toList();
    } else {
      geoDetections = allGeo;
    }
    if (geoDetections.isEmpty) return const _DetectionLayers.empty();

    final zoom = _currentZoom;
    final zoomScale = ((zoom - 12.0) / 5.0).clamp(0.55, 1.7);

    final priority = <Detection>[];
    final strongestByDevice = <String, Detection>{};
    for (final d in geoDetections) {
      final isFlock = d.engine == Engine.flockBle || d.engine == Engine.flockWifi;
      final isDrone = d.engine == Engine.skySpy;
      final isDetector = d.engine == Engine.detector;
      if (isFlock || isDrone || isDetector || isAlerted(d)) {
        priority.add(d);
      } else {
        final k = '${d.engine.name}|${d.macAddress}';
        final prev = strongestByDevice[k];
        if (prev == null || d.rssi > prev.rssi) strongestByDevice[k] = d;
      }
    }
    final clusterable = strongestByDevice.values.toList();

    final droneById = <String, Detection>{};
    final priorityDeduped = <Detection>[];
    final byDevice = <String, Detection>{};
    int pinRank(Detection d) => switch (d.engine) {
          Engine.flockBle || Engine.flockWifi => 0,
          Engine.detector => 2,
          _ => _alertRowOf[d] == null ? 1 : 3,
        };
    for (final d in priority) {
      if (d.engine != Engine.skySpy) {
        final k = NotificationService.alertMapKey(d.macAddress);
        final ex = byDevice[k];
        if (ex == null || pinRank(d) < pinRank(ex)) byDevice[k] = d;
        continue;
      }
      final id = (d.odid?.uavId?.isNotEmpty ?? false)
          ? d.odid!.uavId!
          : d.macAddress;
      final ex = droneById[id];
      if (ex == null || odidCompleteness(d.odid) > odidCompleteness(ex.odid)) {
        droneById[id] = d;
      }
    }
    priorityDeduped
      ..addAll(byDevice.values)
      ..addAll(droneById.values);
    priority
      ..clear()
      ..addAll(priorityDeduped);

    final meanLat = clusterable.isNotEmpty
        ? clusterable.first.latitude!
        : (priority.isNotEmpty
            ? (priority.first.latitude ??
                droneRidPoint(priority.first)?.latitude ??
                0.0)
            : 0.0);
    final mPerPx = _metersPerPixel(meanLat, zoom);
    final pixelBucketRadius = 28.0;
    final bucketRadiusM = max(wd.markerDistanceM.toDouble(),
        pixelBucketRadius * mPerPx);
    final cellM = bucketRadiusM * 2.0;
    final cosMean = cos(meanLat * pi / 180);

    final centers = <LatLng>[];
    final counts = <int>[];
    final engineMix = <Map<Engine, int>>[];
    final sumLat = <double>[];
    final sumLon = <double>[];
    final cellClusters = <int, List<int>>{};
    final clusterIdxOf = <int>[]; // parallel to clusterable
    final members = <List<Detection>>[];
    int cellKey(int gx, int gy) => (gx & 0x3FFFFFF) << 26 | (gy & 0x3FFFFFF);
    for (final d in clusterable) {
      final yM = d.latitude! * 111320.0;
      final xM = d.longitude! * 111320.0 * cosMean;
      final gx = (yM / cellM).floor();
      final gy = (xM / cellM).floor();
      int? idx;
      var bestM2 = bucketRadiusM * bucketRadiusM;
      for (var dx = -1; dx <= 1; dx++) {
        for (var dy = -1; dy <= 1; dy++) {
          for (final c in cellClusters[cellKey(gx + dx, gy + dy)] ?? const <int>[]) {
            final cy = sumLat[c] / counts[c] * 111320.0;
            final cx = sumLon[c] / counts[c] * 111320.0 * cosMean;
            final d2 = (cy - yM) * (cy - yM) + (cx - xM) * (cx - xM);
            if (d2 <= bestM2) {
              bestM2 = d2;
              idx = c;
            }
          }
        }
      }
      if (idx == null) {
        idx = centers.length;
        (cellClusters[cellKey(gx, gy)] ??= <int>[]).add(idx);
        centers.add(LatLng(d.latitude!, d.longitude!));
        counts.add(0);
        engineMix.add(<Engine, int>{});
        sumLat.add(0);
        sumLon.add(0);
        members.add(<Detection>[]);
      }
      members[idx].add(d);
      counts[idx] = counts[idx] + 1;
      sumLat[idx] = sumLat[idx] + d.latitude!;
      sumLon[idx] = sumLon[idx] + d.longitude!;
      engineMix[idx][d.engine] = (engineMix[idx][d.engine] ?? 0) + 1;
      clusterIdxOf.add(idx);
    }
    for (var i = 0; i < centers.length; i++) {
      centers[i] = LatLng(sumLat[i] / counts[i], sumLon[i] / counts[i]);
    }

    final sortedCounts = List<int>.from(counts)..sort();
    int percentile(double p) {
      if (sortedCounts.isEmpty) return 1;
      final idx = (sortedCounts.length * p).floor()
          .clamp(0, sortedCounts.length - 1);
      return sortedCounts[idx];
    }
    final p50 = percentile(0.50);
    final p90 = percentile(0.90);
    final p99 = percentile(0.99);

    final heatRadiusM = max(bucketRadiusM * 0.42, 6.0);
    final heatStride = clusterable.length > 800
        ? (clusterable.length / 800).ceil()
        : 1;
    final heat = <CircleMarker>[];
    for (var i = 0; i < clusterable.length; i += heatStride) {
      final d = clusterable[i];
      final ci = clusterIdxOf[i];
      final densityTint = _percentileBlend(
          d.isZigbeeDetection ? zigbeeColor : d.engine.color, counts[ci], p50, p90, p99);
      heat.add(CircleMarker(
        point: LatLng(d.latitude!, d.longitude!),
        radius: heatRadiusM,
        useRadiusInMeter: true,
        color: densityTint.withValues(alpha: 0.07),
        borderStrokeWidth: 0,
      ));
    }

    final clusters = <Marker>[];
    for (var i = 0; i < centers.length; i++) {
      final center = centers[i];
      final n = counts[i];
      final entries = engineMix[i].entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      final dominant = entries.first.key;
      final secondary = entries.length > 1 && entries[1].value > 0
          ? entries[1].key
          : null;

      final base = 22.0 + 8.0 * (log(n + 1) / ln10);
      final size = (base * zoomScale).clamp(26.0, 60.0);
      final allZigbee = members[i].every((d) => d.isZigbeeDetection);
      final domColor = allZigbee ? zigbeeColor : dominant.color;
      final secColor = allZigbee ? null : secondary?.color;
      final heatColor = _percentileBlend(domColor, n, p50, p90, p99);
      clusters.add(Marker(
        point: center,
        width: size + 16,
        height: size + 16,
        alignment: Alignment.center,
        rotate: true,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: () => _showClusterDevices(context, ref, members[i]),
          child: _ClusterDot(
            fill: heatColor,
            engineColor: domColor,
            secondaryEngineColor: secColor,
            size: size,
            count: n,
          ),
        ),
      ));
    }

    final pins = <Marker>[];
    final tethers = <Polyline>[];
    final trails = <Polyline>[];
    final rings = <CircleMarker>[];
    final pinHead = (24.0 * zoomScale).clamp(18.0, 32.0);
    const pinTap = kMinInteractiveDimension;
    const pinSpacing = pinTap + 6;
    const fanRefZoom = 17.0;
    const fanMax = 16;
    const fanFoldScale = 0.5;
    const fanHead = 24.0;
    final fanScale = FannedPin.mapScale(zoom, fanRefZoom, fanFoldScale);
    final fanFolded = pow(2, zoom - fanRefZoom) < fanFoldScale;
    final joinM = pinSpacing * _metersPerPixel(meanLat, fanRefZoom);
    final grpAnchor = <LatLng>[];
    final grpSize = <int>[];
    final grpMembers = <List<Detection>>[];
    final grpCells = <int, List<int>>{};
    final grpOf = Map<Detection, (int, int)>.identity();
    for (final d in priority) {
      if (d.engine == Engine.skySpy && droneRidPoint(d) != null) continue;
      final lat = d.latitude;
      final lon = d.longitude;
      if (lat == null || lon == null) continue;
      final yM = lat * 111320.0;
      final xM = lon * 111320.0 * cosMean;
      final gx = (yM / joinM).floor();
      final gy = (xM / joinM).floor();
      int? g;
      var bestM2 = joinM * joinM;
      for (var dx = -1; dx <= 1; dx++) {
        for (var dy = -1; dy <= 1; dy++) {
          for (final c in grpCells[cellKey(gx + dx, gy + dy)] ?? const <int>[]) {
            final cy = grpAnchor[c].latitude * 111320.0;
            final cx = grpAnchor[c].longitude * 111320.0 * cosMean;
            final d2 = (cy - yM) * (cy - yM) + (cx - xM) * (cx - xM);
            if (d2 <= bestM2) {
              bestM2 = d2;
              g = c;
            }
          }
        }
      }
      if (g == null) {
        g = grpAnchor.length;
        grpAnchor.add(LatLng(lat, lon));
        grpSize.add(0);
        grpMembers.add(<Detection>[]);
        (grpCells[cellKey(gx, gy)] ??= <int>[]).add(g);
      }
      grpMembers[g].add(d);
      grpOf[d] = (g, grpSize[g]);
      grpSize[g] = grpSize[g] + 1;
    }
    final grpBase = <double>[
      for (final a in grpAnchor)
        switch (_routeBearingRad(a, wd.routePoints)) {
          final b? => b + _currentRotation * pi / 180.0,
          null => -pi / 2,
        },
    ];
    for (final d in priority) {
      final isDrone = d.engine == Engine.skySpy;
      final isDetector = d.engine == Engine.detector;
      final grp = grpOf[d];
      final anchor = grp == null ? null : grpAnchor[grp.$1];
      if (grp != null &&
          (grpSize[grp.$1] > fanMax || (fanFolded && grpSize[grp.$1] > 1))) {
        if (grp.$2 != 0) continue;
        final members = grpMembers[grp.$1];
        final color = isAlerted(d) &&
                d.engine != Engine.detector &&
                d.engine != Engine.flockBle &&
                d.engine != Engine.flockWifi
            ? alertKindColor(alertKinds[d.macAddress.toUpperCase()])
            : d.engine.color;
        const size = pinTap - 8;
        final leader = FanGeometry(grpBase[grp.$1], pinTap);
        final leaderBox = (leader.length + size / 2 + 13) * 2;
        pins.add(Marker(
          point: anchor!,
          width: leaderBox,
          height: leaderBox,
          alignment: Alignment.center,
          rotate: true,
          child: FannedPin(
            geo: leader,
            lineColor: color,
            headExtent: size / 2 + 13,
            head: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => _showClusterDevices(context, ref, members),
              child: _ClusterDot(
                fill: color,
                engineColor: color,
                secondaryEngineColor: null,
                size: size,
                count: members.length,
              ),
            ),
          ),
        ));
        continue;
      }
      final fan = grp == null
          ? fanGeometry(0, 1)
          : fanGeometry(grp.$2, grpSize[grp.$1],
              baseAngle: grpBase[grp.$1], spacing: pinSpacing);

      if (isDrone) {
        final color = droneMarkerColor(d, ref.read(droneTagsProvider));
        final ridPt = droneRidPoint(d);
        final spot = wd.viewingSavedSession
            ? null
            : detectionLocationLayers(
                here: appState.droneHome(AppState.droneTrackKey(d)),
                drone: ridPt,
                color: color,
                units: ref.read(unitSystemProvider),
              );
        if (spot != null) {
          tethers.add(spot.line);
          pins.addAll(spot.markers);
        }

        if (ridPt == null) {
          final isBle = isBleMethod(d.method);
          final rangeM = rssiToMeters(d.rssi, isBle: isBle);
          final obs = LatLng(d.latitude!, d.longitude!);
          rings.add(CircleMarker(
            point: obs,
            radius: rangeM,
            useRadiusInMeter: true,
            color: Colors.transparent,
            borderColor: color.withValues(alpha: 0.9),
            borderStrokeWidth: 2.0,
          ));
          final droneBox = (fan.length + 22) * 2 * fanScale;
          pins.add(Marker(
            point: anchor ?? obs,
            width: droneBox,
            height: droneBox,
            alignment: Alignment.center,
            rotate: true,
            child: FannedPin(
              geo: fan,
              lineColor: color,
              headExtent: 22,
              mapRefZoom: fanRefZoom,
              minMapScale: fanFoldScale,
              head: GestureDetector(
                behavior: HitTestBehavior.opaque,
                onTap: () => showDetectionDetails(context, ref, d),
                child: DroneRangePin(
                  color: color,
                  label: rssiRangeLabel(d.rssi, isBle: isBle),
                  fresh: droneIsFresh(d),
                ),
              ),
            ),
          ));
          continue;
        }

        final dronePt = ridPt;
        final trackKey = AppState.droneTrackKey(d);
        final droneTrack = wd.viewingSavedSession
            ? wd.loadedDroneTrack(trackKey)
            : appState.droneTrack(trackKey);
        if (droneTrack != null && droneTrack.length >= 2) {
          trails.add(Polyline(
            points: droneTrack,
            color: color,
            strokeWidth: 2.2,
          ));
        }
        final pilotTrack = wd.viewingSavedSession
            ? wd.loadedPilotTrack(trackKey)
            : appState.pilotTrack(trackKey);
        if (pilotTrack != null && pilotTrack.length >= 2) {
          trails.add(Polyline(
            points: pilotTrack,
            color: color.withValues(alpha: 0.8),
            strokeWidth: 1.8,
            pattern: StrokePattern.dashed(segments: const [5, 5]),
          ));
        }
        final box = pinHead + 16;
        pins.add(Marker(
          point: dronePt,
          width: box,
          height: box,
          alignment: Alignment.center,
          rotate: true,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () => showDetectionDetails(context, ref, d),
            child: DronePin(color: color, size: pinHead, fresh: droneIsFresh(d)),
          ),
        ));
        final pilotPt = pilotRidPoint(d);
        if (pilotPt != null) {
          final psize = pinHead * 0.8;
          final pbox = psize + 14;
          pins.add(Marker(
            point: pilotPt,
            width: pbox,
            height: pbox,
            alignment: Alignment.center,
            rotate: true,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: () => showDetectionDetails(context, ref, d),
              child: PilotPin(
                color: color,
                size: psize,
                isTakeoff: (d.odid?.opLocationType ?? -1) == 0,
              ),
            ),
          ));
          tethers.add(Polyline(
            points: [dronePt, pilotPt],
            color: color.withValues(alpha: 0.65),
            strokeWidth: 1.6,
            pattern: StrokePattern.dashed(segments: const [6, 6]),
          ));
        }
        continue;
      }

      final classPin = isAlerted(d) && d.engine != Engine.detector && d.engine != Engine.flockBle && d.engine != Engine.flockWifi;
      final alertKind = alertKinds[d.macAddress.toUpperCase()];
      final pinColor = classPin ? alertKindColor(alertKind) : d.engine.color;
      final box = (fan.length + pinTap / 2 + 5) * 2 * fanScale;
      pins.add(Marker(
        point: anchor ?? LatLng(d.latitude!, d.longitude!),
        width: box,
        height: box,
        alignment: Alignment.center,
        rotate: true,
        child: FannedPin(
          geo: fan,
          lineColor: pinColor,
          headExtent: pinTap / 2 + 5,
          mapRefZoom: fanRefZoom,
          minMapScale: fanFoldScale,
          head: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: () {
              final row = _alertRowOf[d];
              if (row != null) {
                showAlertSheet(context, ref, row, ref.read(privacyScreenProvider));
              } else {
                showDetectionDetails(context, ref, d);
              }
            },
            child: SizedBox(
              width: pinTap,
              height: pinTap,
              child: Center(
                child: Container(
                  width: fanHead,
                  height: fanHead,
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    color: pinColor,
                    border: Border.all(color: Colors.white, width: 2),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    isDetector
                        ? detectorMethodIcon(d.method) ?? Icons.radar
                        : OuiLookupService.isLawEnforcement(d.macAddress)
                            ? Icons.local_police
                            : classPin
                                ? alertKindIcon(alertKind)
                                : Icons.videocam,
                    size: fanHead * 0.58,
                    color: Colors.white,
                  ),
                ),
              ),
            ),
          ),
        ),
      ));
    }

    return _DetectionLayers(
        heat: heat,
        clusters: clusters,
        pins: pins,
        tethers: tethers,
        trails: trails,
        rings: rings);
  }

  static void _showClusterDevices(BuildContext context, WidgetRef ref, List<Detection> devices) {
    final t = AppTheme.of(context);
    final priv = ref.read(privacyScreenProvider);
    final oui = ref.read(ouiLookupProvider);
    final list = [...devices]..sort((a, b) => b.rssi.compareTo(a.rssi));
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: t.surface,
      showDragHandle: true,
      isScrollControlled: true,
      builder: (ctx) => SafeArea(
        child: ConstrainedBox(
          constraints: BoxConstraints(maxHeight: MediaQuery.of(ctx).size.height * 0.7),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 8),
                child: Text('${list.length} ${list.length == 1 ? 'DEVICE' : 'DEVICES'} HERE',
                    style: TextStyle(color: t.textDim, fontSize: 12, letterSpacing: 2, fontWeight: FontWeight.w700)),
              ),
              Flexible(
                child: ListView.separated(
                  key: const Key('cluster-list'),
                  shrinkWrap: true,
                  itemCount: list.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, i) {
                    final d = list[i];
                    final name = d.deviceName.isNotEmpty ? d.deviceName : d.ssid;
                    final vendor = oui.lookup(zigbeeVendorKey(d));
                    final zb = d.isZigbeeDetection;
                    return ListTile(
                      dense: true,
                      leading: Icon(zb ? zigbeeIcon : d.engine.icon, color: zb ? zigbeeColor : d.engine.color),
                      title: Text(
                        zb
                            ? zigbeeHeadline(d)
                            : name.isNotEmpty ? maskName(name, priv) : maskMac(d.macAddress.toUpperCase(), priv),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      subtitle: Text(
                        [
                          methodLabel(d.method),
                          if (vendor != null && vendor.isNotEmpty) vendor,
                          detectionScanner(d),
                          '${d.rssi} dBm',
                        ].join(' · '),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: t.textDim, fontSize: 12),
                      ),
                      onTap: () {
                        Navigator.pop(ctx);
                        showDetectionDetails(context, ref, d);
                      },
                    );
                  },
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  static double? _routeBearingRad(LatLng p, List<LatLng> route) {
    if (route.length < 2) return null;
    final cosLat = cos(p.latitude * pi / 180);
    var best = 0;
    var bestD = double.infinity;
    for (var i = 0; i < route.length; i++) {
      final dLat = route[i].latitude - p.latitude;
      final dLon = (route[i].longitude - p.longitude) * cosLat;
      final d = dLat * dLat + dLon * dLon;
      if (d < bestD) {
        bestD = d;
        best = i;
      }
    }
    final a = route[(best - 1).clamp(0, route.length - 1)];
    final b = route[(best + 1).clamp(0, route.length - 1)];
    final dN = b.latitude - a.latitude;
    final dE = (b.longitude - a.longitude) * cosLat;
    if (dN == 0 && dE == 0) return null;
    return atan2(dE, dN);
  }

  static double _shortAngleDelta(double from, double to) {
    var d = (to - from) % 360.0;
    if (d > 180) d -= 360;
    if (d < -180) d += 360;
    return d;
  }

  static double _metersPerPixel(double lat, double zoom) =>
      156543.03392 * cos(lat * pi / 180) / pow(2, zoom);

  static const List<Color> _densityStops = [
    Color(0xFF3B82F6), // blue     — singletons / very sparse
    Color(0xFF06B6D4), // cyan
    Color(0xFF22C55E), // green
    Color(0xFFEAB308), // yellow
    Color(0xFFF97316), // orange
    Color(0xFFEF4444), // red
    Color(0xFFEC4899), // magenta  — peak density
  ];

  static Color _densityLerp(double t) {
    final clamped = t.clamp(0.0, 1.0);
    final scaled = clamped * (_densityStops.length - 1);
    final idx = scaled.floor().clamp(0, _densityStops.length - 2);
    final f = scaled - idx;
    return Color.lerp(_densityStops[idx], _densityStops[idx + 1], f)!;
  }

  static Color _percentileBlend(
      Color engineColor, int count, int p50, int p90, int p99) {
    double t;
    if (count <= p50) {
      final span = max(1, p50);
      t = 0.5 * (count / span);
    } else if (count <= p90) {
      final span = max(1, p90 - p50);
      t = 0.5 + 0.33 * ((count - p50) / span);
    } else {
      final span = max(1, p99 - p90);
      t = 0.83 + 0.17 * ((count - p90) / span).clamp(0.0, 1.0);
    }
    return _densityLerp(t);
  }

  Widget _runControls(WidgetRef ref, WardriveController wd) {
    if (wd.state == WardriveState.idle) return const SizedBox.shrink();
    return WardriveRunCard(
      showButtons: wd.radioTransition != 'stopping',
      stats: wd.currentStats,
      targets: wd.activeLabel,
      paused: wd.state == WardriveState.paused,
      onPause: () => ref.read(wardriveProvider).pauseSession(),
      onResume: () => ref.read(wardriveProvider).resumeSession(),
      onStop: () => ref.read(wardriveProvider).stopSession(),
    );
  }
}

