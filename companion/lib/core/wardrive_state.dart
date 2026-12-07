// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:latlong2/latlong.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/ble/ble_protocol.dart';
import 'package:oui_spy/core/db/app_database.dart' hide Detection, Session;
import 'package:oui_spy/core/db/detection_mapper.dart';
import 'package:oui_spy/core/db/session_detection_store.dart';
import 'package:oui_spy/core/export/detections_csv.dart';
import 'package:oui_spy/core/debug_log.dart';
import 'package:oui_spy/core/drone_grouping.dart';
import 'package:oui_spy/core/export/wigle_csv.dart';
import 'package:oui_spy/core/export/wigle_csv_import.dart';
import 'package:oui_spy/core/oui/oui_lookup_service.dart';
import 'package:oui_spy/core/watch_alert_log.dart' show alertsFeedProvider;
import 'package:oui_spy/core/watchlist_state.dart';
import 'package:oui_spy/core/app_state.dart';
import 'package:oui_spy/core/gps/gps_provider.dart';
import 'package:oui_spy/core/gps/gps_types.dart';
import 'package:oui_spy/core/geofence/geofence_filter.dart';
import 'package:oui_spy/core/ignore_list_state.dart';
import 'package:oui_spy/core/link/wifi_adapter.dart';
import 'package:oui_spy/core/models/detection.dart';
import 'package:oui_spy/core/models/engine.dart';
import 'package:oui_spy/core/radio_classifier.dart';
import 'package:oui_spy/core/zigbee.dart';
import 'package:oui_spy/core/models/session.dart';
import 'package:oui_spy/core/notifications/live_activity_service.dart';
import 'package:oui_spy/theme/app_theme.dart';
import 'package:oui_spy/core/notifications/notification_service.dart';
import 'package:oui_spy/core/detector_evidence.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:drift/drift.dart' as drift;
import 'package:path_provider/path_provider.dart';
import 'package:path/path.dart' as path;
import 'package:uuid/uuid.dart';
import 'package:wakelock_plus/wakelock_plus.dart';

enum WardriveState { idle, running, paused }

enum WardriveTarget {
  flock('FLOCK', 'Flock Safety cameras', Icons.videocam),
  drone('DRONE', 'FAA Remote ID drones', Icons.flight),
  wigle('SCAN', 'All Wi-Fi and BLE devices', Icons.wifi_find),
  detector('DETECT', 'Watchlist devices', Icons.radar),
  wigleFlock('WIGLE+FLOCK', 'All networks + Flock', Icons.hub);

  const WardriveTarget(this.label, this.description, this.icon);
  final String label;
  final String description;
  final IconData icon;

  Color get color => AppTheme.themed(switch (this) {
    WardriveTarget.flock => const Color(0xFFB44AFF),
    WardriveTarget.drone => const Color(0xFF4AFFEA),
    WardriveTarget.wigle => const Color(0xFFFFAA4A),
    WardriveTarget.detector => const Color(0xFF4A9EFF),
    WardriveTarget.wigleFlock => const Color(0xFF4A9EFF),
  });

  List<Engine> engines(WardriveRadio radio) => switch (this) {
    WardriveTarget.flock => switch (radio) {
      WardriveRadio.wifi => [Engine.flockWifi],
      WardriveRadio.ble => [Engine.flockBle],
      WardriveRadio.both => [Engine.flockWifi, Engine.flockBle],
    },
    WardriveTarget.drone => [Engine.skySpy],
    WardriveTarget.wigle => [Engine.wardrive],
    WardriveTarget.detector => [Engine.detector],
    WardriveTarget.wigleFlock => switch (radio) {
      WardriveRadio.wifi => [Engine.wardrive, Engine.flockWifi],
      WardriveRadio.ble => [Engine.wardrive, Engine.flockBle],
      WardriveRadio.both => [Engine.wardrive, Engine.flockBle, Engine.flockWifi],
    },
  };

  bool get hasRadioChoice => true;

  bool get usesPerNodeRadio => this == wigle || this == wigleFlock;

  Engine? get radioMaskEngine => switch (this) {
    WardriveTarget.wigle || WardriveTarget.wigleFlock => Engine.wardrive,
    WardriveTarget.detector => Engine.detector,
    WardriveTarget.drone => Engine.skySpy,
    WardriveTarget.flock => null,
  };

  /// Whether this target includes flock detection engines.
  bool get includesFlock => this == flock || this == wigleFlock;

  /// The engine whose phone path backs this target when no board is connected.
  Engine get phoneEngine => switch (this) {
    WardriveTarget.flock || WardriveTarget.wigleFlock => Engine.flockWifi,
    WardriveTarget.drone => Engine.skySpy,
    WardriveTarget.detector => Engine.detector,
    WardriveTarget.wigle => Engine.wardrive,
  };
}

enum WardriveRadio {
  wifi('WiFi'), ble('BLE'), both('WiFi+BLE');
  const WardriveRadio(this.label);
  final String label;
}

Set<WardriveTarget> targetsFromEngineMask(int mask) {
  final targets = <WardriveTarget>{};
  if ((mask & (Engine.flockWifi.bitmask | Engine.flockBle.bitmask)) != 0) {
    targets.add(WardriveTarget.flock);
  }
  if ((mask & Engine.skySpy.bitmask) != 0) targets.add(WardriveTarget.drone);
  if ((mask & Engine.detector.bitmask) != 0) targets.add(WardriveTarget.detector);
  return targets;
}

Set<WardriveTarget> reconciledTargets(
    int mask, Set<WardriveTarget> current, bool keepRunning) {
  final t = targetsFromEngineMask(mask);
  if (current.contains(WardriveTarget.wigle) && !keepRunning) {
    t.add(WardriveTarget.wigle);
  }
  return t;
}

Future<void> reconcileDanglingWardriveSessions(AppDatabase db) async {
  final rows = await db.getWardriveSessions();
  for (final s in rows) {
    if (s.endedAt != null) continue;
    final dets = await db.getDetectionsForSession(s.id);
    if (dets.isEmpty) {
      await db.deleteSession(s.id);
      continue;
    }
    final uniq = await db.uniqueMacCount(s.id);
    await db.updateSession(SessionsCompanion(
      id: drift.Value(s.id),
      endedAt: drift.Value(dets.first.appTimestamp),
      detectionCount: drift.Value(dets.length),
      uniqueMacCount: drift.Value(uniq),
    ));
  }
}

enum WifiBand { band24, band5, both }

Detection mergeWardriveSighting(Detection existing, Detection detection) {
  WardriveExtension? mergedWardrive = detection.wardrive ?? existing.wardrive;
  if (detection.wardrive != null && existing.wardrive != null) {
    final newAuth = detection.wardrive!.authMode;
    final oldAuth = existing.wardrive!.authMode;
    mergedWardrive = detection.wardrive!.copyWith(
      authMode: newAuth > 0 ? newAuth : oldAuth,
      ssid: detection.wardrive!.ssid.isNotEmpty
          ? detection.wardrive!.ssid
          : existing.wardrive!.ssid,
      deviceName: detection.wardrive!.deviceName.isNotEmpty
          ? detection.wardrive!.deviceName
          : existing.wardrive!.deviceName,
    );
  }
  final hasFix = detection.latitude != null && detection.longitude != null;
  final keepAp = existing.method == 'wifi_ap' && detection.method == 'wifi_client';
  final adv = (detection.wardrive == null ? null : wardriveAdvRaw[detection.wardrive!]) ??
      (existing.wardrive == null ? null : wardriveAdvRaw[existing.wardrive!]);
  if (mergedWardrive != null && adv != null) wardriveAdvRaw[mergedWardrive] = adv;
  final merged = detection.copyWith(
    count: existing.count + 1,
    rssi: detection.rssi > existing.rssi ? detection.rssi : existing.rssi,
    wardrive: mergedWardrive,
    method: keepAp ? existing.method : detection.method,
    latitude: hasFix ? detection.latitude : existing.latitude,
    longitude: hasFix ? detection.longitude : existing.longitude,
    accuracy: hasFix ? detection.accuracy : existing.accuracy,
  );
  detectionRssiMin[merged] = math.min(
      math.min(detectionRssiMin[existing] ?? existing.rssi, detectionRssiMin[detection] ?? detection.rssi),
      existing.rssi);
  detectionRssiMax[merged] = math.max(
      math.max(detectionRssiMax[existing] ?? existing.rssi, detectionRssiMax[detection] ?? detection.rssi),
      merged.rssi);
  final clientOf = detectionClientAp[detection] ?? detectionClientAp[existing];
  if (clientOf != null) detectionClientAp[merged] = clientOf;
  detectionRssiLast[merged] = detectionRssiLast[detection] ?? detection.rssi;
  return merged;
}

LatLng? ridLatLng(double? lat, double? lon) {
  if (lat == null || lon == null) return null;
  if (!lat.isFinite || !lon.isFinite) return null;
  if (lat == 0 && lon == 0) return null;
  if (lat.abs() > 90 || lon.abs() > 180) return null;
  return LatLng(lat, lon);
}

class DroneTrackGate {
  static const stepMeters = 3.0;
  final _stored = <String, ({LatLng? drone, LatLng? pilot})>{};

  void clear() => _stored.clear();

  bool moved(String key, Detection d) {
    final o = d.odid;
    if (d.engine != Engine.skySpy || o == null) return false;
    final drone = ridLatLng(o.droneLat, o.droneLon);
    final pilot = ridLatLng(o.pilotLat, o.pilotLon);
    final last = _stored[key];
    if (last == null) return drone != null || pilot != null;
    bool far(LatLng? now, LatLng? was) =>
        now != null && (was == null || const Distance().as(LengthUnit.Meter, now, was) >= stepMeters);
    return far(drone, last.drone) || far(pilot, last.pilot);
  }

  void note(String key, Detection d) {
    final o = d.odid;
    if (d.engine != Engine.skySpy || o == null) return;
    _stored[key] = (
      drone: ridLatLng(o.droneLat, o.droneLon) ?? _stored[key]?.drone,
      pilot: ridLatLng(o.pilotLat, o.pilotLon) ?? _stored[key]?.pilot,
    );
  }
}

Map<String, Detection> foldSessionRows(Iterable<Detection> rowsAsc) {
  final out = <String, Detection>{};
  final lastSeen = <String, int>{};
  for (final row in rowsAsc) {
    final key = '${row.macAddress}|${row.engine.name}';
    final existing = out.remove(key);
    if (existing == null) {
      out[key] = row;
    } else {
      final merged = mergeWardriveSighting(existing, row);
      final folded = merged.copyWith(
        count: math.max(row.count, existing.count + 1),
        appTimestamp: existing.appTimestamp.isBefore(row.appTimestamp)
            ? existing.appTimestamp
            : row.appTimestamp,
      );
      detectionRssiMin[folded] = detectionRssiMin[merged];
      detectionRssiMax[folded] = detectionRssiMax[merged];
      final clientOf = detectionClientAp[merged];
      if (clientOf != null) detectionClientAp[folded] = clientOf;
      detectionRssiLast[folded] = detectionRssiLast[merged];
      out[key] = folded;
    }
    final seen = detectionLastSeenMs[row] ?? row.appTimestamp.millisecondsSinceEpoch;
    lastSeen[key] = math.max(lastSeen[key] ?? 0, seen);
  }
  for (final e in out.entries) {
    detectionLastSeenMs[e.value] = lastSeen[e.key];
  }
  return out;
}

class WardriveController extends ChangeNotifier {
  WardriveController(this._ble, this._gps, this._db, this._ignoreList, this._geofenceFilter, this._notificationService, this._liveActivity) {
    _geofenceFilter.addListener(_onZonesChanged);
    _connSub = _ble.connectionState.listen((connState) {
      if (connState == NodeConnectionState.ready) {
        SharedPreferences.getInstance().then(
            (p) => offlineGpsTag = p.getBool('offlineGpsTagEnabled') ?? false);
        _boardLostTimer?.cancel();
        _boardLostTimer = null;
        final lostAt = _boardLostAt;
        _boardLostAt = null;
        if (state == WardriveState.running &&
            _droppedWhileRunning &&
            !_ble.offlineScanEnabled &&
            lostAt != null &&
            _boardNeeded &&
            DateTime.now().difference(lostAt) >= boardLostWindow) {
          _droppedWhileRunning = false;
          _endSessionBoardLost();
          return;
        }
        if (state == WardriveState.running &&
            _droppedWhileRunning &&
            !_ble.offlineScanEnabled) {
          _droppedWhileRunning = false;
          if (!_ble.boardRestarted) {
            DebugLog.log('WARDRIVE: link blip, board did not restart — continuing session');
            continueAfterReconnect();
            return;
          }
          DebugLog.log('WARDRIVE: board restarted mid session — engines back on, asking whether to keep going');
          unawaited(continueAfterReconnect());
          pendingReconnectPrompt = true;
          notifyListeners();
          return;
        }
        _droppedWhileRunning = false;
        _adoptFirmwareState();
        _pushWifiBand();
      } else if (connState == NodeConnectionState.disconnected ||
          connState == NodeConnectionState.reconnecting) {
        if (state == WardriveState.idle && _tailSessionId != null) unawaited(_endTail());
        if (state == WardriveState.running) {
          _droppedWhileRunning = true;
          if (!_ble.offlineScanEnabled && _boardLostAt == null) {
            _boardLostAt = DateTime.now();
            _boardLostTimer?.cancel();
            _boardLostTimer = Timer(boardLostWindow, () {
              if (state != WardriveState.running || !_droppedWhileRunning || _boardLostAt == null) return;
              if (_boardNeeded) {
                _endSessionBoardLost();
              } else {
                DebugLog.log('WARDRIVE: board gone ${boardLostWindow.inMinutes} min — session continues on the other radios');
                _boardLostAt = null;
                notifyListeners();
              }
            });
          }
        }
      }
    });
    _tailStateSub = _ble.engineStates.listen((s) => _onTailEngineStates(s.states));
    _importedDetSub = _ble.importedDetections.listen(_onImportedDetection);
    _wdLogSub = _ble.wdLogFrames.listen((frame) {
      _wdLogChain = _wdLogChain.then((_) => _onWdLogFrame(frame));
    });
    _awayLiveSub = _ble.awayLiveDetections.listen(_onAwayLiveDetection);
    _spoolImportSub = _ble.spoolImport.listen(_onSpoolProgress);
    _prefsLoaded = _loadPrefs();
    _reconciled = reconcileDanglingWardriveSessions(_db);
  }

  late final Future<void> _reconciled;
  Future<void>? _prefsLoaded;

  Future<void> _loadPrefs() async {
    final p = await SharedPreferences.getInstance();
    offlineGpsTag = p.getBool('offlineGpsTagEnabled') ?? false;
    _sessionOpenPersisted = p.getBool('wd_session_open') ?? false;
    _wifiRssiRelogDb = p.getInt('wd_wifiRssiRelog') ?? 20;
    _bleRssiRelogDb = p.getInt('wd_bleRssiRelog') ?? 15;
    _wifiScanInterval = math.max(p.getInt('wd_wifiScanInterval') ?? 350, minDwellMs);
    _wifiDwellPerCh = math.max(p.getInt('wd_wifiDwellPerCh') ?? 150, minDwellMs);
    _wifiSweepEveryMs = p.getInt('wd_wifiSweepEveryMs') ?? (p.getInt('wd_wifiSweepEverySec') ?? 0) * 1000;
    _bleScanDuration = p.getInt('wd_bleScanDuration') ?? 800;
    _bleScanInterval = p.getInt('wd_bleScanInterval') ?? 3000;
    _channelStart = p.getInt('wd_channelStart') ?? 1;
    _channelEnd = p.getInt('wd_channelEnd') ?? 14;
    _wardrive24Mode = p.getInt('wd_wardrive24Mode') ?? 0;
    _wifiBand = WifiBand.values[
        (p.getInt('wd_wifiBand') ?? WifiBand.both.index)
            .clamp(0, WifiBand.values.length - 1)];
    radio = radioFromMask(p.getInt('wd_radio') ?? 0x03);
    if (!_zigbeeChanged) zigbee = p.getBool('wd_zigbee') ?? false;
    final savedTargets = p.getStringList('wd_targets');
    if (savedTargets != null) {
      selectedTargets
        ..clear()
        ..addAll(savedTargets
            .map((n) => WardriveTarget.values
                .where((t) => t.name == n)
                .cast<WardriveTarget?>()
                .firstWhere((t) => t != null, orElse: () => null))
            .whereType<WardriveTarget>());
    }
    if (!(p.getBool('wd_dwellFast_v6') ?? false)) {
      _wifiScanInterval = 300;
      _wifiDwellPerCh = 110;
      _channelEnd = 14;
      await p.setInt('wd_wifiScanInterval', _wifiScanInterval);
      await p.setInt('wd_wifiDwellPerCh', _wifiDwellPerCh);
      await p.setInt('wd_channelEnd', _channelEnd);
      await p.setInt('wd_wardrive24Mode', _wardrive24Mode);
      await p.setBool('wd_dwellFast_v6', true);
    }
    _pushAdapterTiming();
    notifyListeners();
  }

  Future<void> _savePrefs() async {
    final p = await SharedPreferences.getInstance();
    p.setInt('wd_wifiRssiRelog', _wifiRssiRelogDb);
    p.setInt('wd_bleRssiRelog', _bleRssiRelogDb);
    p.setInt('wd_wifiScanInterval', _wifiScanInterval);
    p.setInt('wd_wifiDwellPerCh', _wifiDwellPerCh);
    p.setInt('wd_wifiSweepEveryMs', _wifiSweepEveryMs);
    p.setInt('wd_bleScanDuration', _bleScanDuration);
    p.setInt('wd_bleScanInterval', _bleScanInterval);
    p.setInt('wd_channelStart', _channelStart);
    p.setInt('wd_channelEnd', _channelEnd);
    p.setInt('wd_wardrive24Mode', _wardrive24Mode);
    p.setInt('wd_wifiBand', _wifiBand.index);
    p.setInt('wd_radio', radioBitmask);
    p.setBool('wd_zigbee', zigbee);
    p.setStringList('wd_targets', selectedTargets.map((t) => t.name).toList());
  }

  /// Map a radio mask (0x01/0x02/0x03) to the [WardriveRadio] enum.
  static WardriveRadio radioFromMask(int mask) => switch (mask & 0x03) {
    0x01 => WardriveRadio.wifi,
    0x02 => WardriveRadio.ble,
    _ => WardriveRadio.both,
  };

  final BleManager _ble;
  final GpsProvider _gps;
  final AppDatabase _db;
  final IgnoreListState _ignoreList;
  final GeofenceFilter _geofenceFilter;
  final NotificationService _notificationService;
  final LiveActivityService _liveActivity;
  StreamSubscription<NodeConnectionState>? _connSub;
  StreamSubscription<Detection>? _importedDetSub;
  StreamSubscription<({int available, int active, List<EngineState> states})>? _tailStateSub;
  StreamSubscription<WdLogFrame>? _wdLogSub;
  Future<void> _wdLogChain = Future<void>.value();
  final _wdLogKeys = <String>{};
  int _wdLogExpected = -1;
  int _wdLogInserted = 0;
  String? _wdLogSessionId;
  StreamSubscription<Detection>? _awayLiveSub;
  StreamSubscription<SpoolImportProgress>? _spoolImportSub;
  String? _spoolSessionId;
  Future<String>? _spoolSessionIdFuture;
  int _spoolInserted = 0;
  int _spoolExpectedTotal = -1;
  bool _spoolDone = false;
  bool _spoolConfirmed = false;
  final _importedKeys = <String>{};

  bool isImperial = false;

  bool offlineGpsTag = false;

  WardriveState state = WardriveState.idle;
  String? radioTransition;
  /// Detections dropped because they fell inside a wardrive-exclusion zone.
  int geofenceSuppressed = 0;
  bool _userStopped = false;
  bool _droppedWhileRunning = false;
  bool pendingReconnectPrompt = false;
  final Set<WardriveTarget> selectedTargets = {};
  static const List<WardriveTarget> selectableTargets = [
    WardriveTarget.flock,
    WardriveTarget.drone,
    WardriveTarget.wigle,
    WardriveTarget.detector,
  ];
  bool isTargetSelected(WardriveTarget t) => selectedTargets.contains(t);
  bool get keepRunningEnabled => _ble.offlineScanEnabled;
  WardriveTarget get primaryTarget {
    for (final t in selectableTargets) {
      if (selectedTargets.contains(t)) return t;
    }
    return WardriveTarget.wigle;
  }
  WardriveTarget get target => primaryTarget;
  bool get includesFlock => selectedTargets.any((t) => t.includesFlock);

  bool ownsEngine(Engine e) => isActive && _fleetEngines.contains(e);
  String get activeLabel => selectableTargets
      .where(selectedTargets.contains)
      .map((t) => t.label)
      .join(' + ');
  WardriveRadio radio = WardriveRadio.both;
  bool zigbee = false;
  bool _zigbeeChanged = false;
  bool Function() meshHas802154 = () => false;
  bool get zigbeeAvailable => boardHas802154(_ble.board) || meshHas802154();
  bool get zigbeeActive => zigbee && zigbeeAvailable;
  bool flockFilter = false;
  bool detectorFilter = false;
  bool droneFilter = false;
  double _markerDistanceM = 10.0;

  int _wifiRssiRelogDb = 20;
  int get wifiRssiRelogDb => _wifiRssiRelogDb;
  set wifiRssiRelogDb(int v) { _wifiRssiRelogDb = v; notifyListeners(); _savePrefs(); }

  int _bleRssiRelogDb = 15;
  int get bleRssiRelogDb => _bleRssiRelogDb;
  set bleRssiRelogDb(int v) { _bleRssiRelogDb = v; notifyListeners(); _savePrefs(); }

  static const minDwellMs = 110;

  int _wifiScanInterval = 350;
  int get wifiScanInterval => _wifiScanInterval;
  set wifiScanInterval(int v) { _wifiScanInterval = math.max(v, minDwellMs); notifyListeners(); _savePrefs(); _pushWardriveConfigLive(); _pushAdapterTiming(); }

  int _wifiDwellPerCh = 150;
  int get wifiDwellPerCh => _wifiDwellPerCh;
  set wifiDwellPerCh(int v) { _wifiDwellPerCh = math.max(v, minDwellMs); notifyListeners(); _savePrefs(); _pushWardriveConfigLive(); _pushAdapterTiming(); }

  int _wifiSweepEveryMs = 0;
  int get wifiSweepEveryMs => _wifiSweepEveryMs;
  set wifiSweepEveryMs(int v) {
    _wifiSweepEveryMs = v.clamp(0, 600000);
    notifyListeners();
    _savePrefs();
    _pushWardriveConfigLive();
    _pushAdapterTiming();
  }

  int _bleScanDuration = 800;
  int get bleScanDuration => _bleScanDuration;
  set bleScanDuration(int v) { _bleScanDuration = v; notifyListeners(); _savePrefs(); _pushWardriveConfigLive(); _pushAdapterTiming(); }

  int _bleScanInterval = 3000;
  int get bleScanInterval => _bleScanInterval;
  set bleScanInterval(int v) { _bleScanInterval = v; notifyListeners(); _savePrefs(); _pushWardriveConfigLive(); _pushAdapterTiming(); }

  void _pushAdapterTiming() {
    final bleOn = math.max(_bleScanDuration, 100);
    WifiAdapter.setTiming(
      sweepMs: _wifiSweepEveryMs,
      priDwellMs: _wifiScanInterval,
      otherDwellMs: _wifiDwellPerCh,
      bleOnMs: bleOn,
      bleEveryMs: math.max(_bleScanInterval, bleOn + 100),
      bandMask: wifiBandMask,
    );
  }

  int _channelStart = 1;
  int get channelStart => _channelStart;
  set channelStart(int v) { _channelStart = v.clamp(1, 14); notifyListeners(); _savePrefs(); _pushWardriveConfigLive(); }

  int _channelEnd = 14;
  int get channelEnd => _channelEnd;
  set channelEnd(int v) { _channelEnd = v.clamp(_channelStart, 14); notifyListeners(); _savePrefs(); _pushWardriveConfigLive(); }

  int _wardrive24Mode = 0;
  int get wardrive24Mode => _wardrive24Mode;
  set wardrive24Mode(int v) { _wardrive24Mode = v.clamp(0, 1); notifyListeners(); _savePrefs(); _pushWardriveConfigLive(); }

  WifiBand _wifiBand = WifiBand.both;
  WifiBand get wifiBand => _wifiBand;
  int get wifiBandMask => switch (_wifiBand) {
        WifiBand.band24 => 0x01,
        WifiBand.band5 => 0x02,
        WifiBand.both => 0x03,
      };
  set wifiBand(WifiBand v) { _wifiBand = v; notifyListeners(); _savePrefs(); _pushWifiBand(); _pushAdapterTiming(); }

  int get _sweepSecForBoard => (_wifiSweepEveryMs + 999) ~/ 1000;

  Uint8List get _wardriveConfigPayload => Uint8List.fromList([
        wardriveWireRadio,
        wifiScanInterval & 0xFF, (wifiScanInterval >> 8) & 0xFF,
        wifiDwellPerCh & 0xFF, (wifiDwellPerCh >> 8) & 0xFF,
        bleScanDuration & 0xFF, (bleScanDuration >> 8) & 0xFF,
        bleScanInterval & 0xFF, (bleScanInterval >> 8) & 0xFF,
        channelStart,
        channelEnd,
        wardrive24Mode,
        _sweepSecForBoard & 0xFF, (_sweepSecForBoard >> 8) & 0xFF,
      ]);

  void _pushWardriveConfigLive() {
    if (!isActive) return;
    if (!activeEngines.contains(Engine.wardrive)) return;
    _ble.sendEngineConfig(Engine.wardrive, _wardriveConfigPayload);
  }

  void _pushWifiBand() {
    if (!isActive) return;
    _ble.sendWifiBand(wifiBandMask);
  }

  double get markerDistanceM => _markerDistanceM;
  set markerDistanceM(double v) {
    _markerDistanceM = v;
    notifyListeners();
  }

  int rawWifiCount = 0;
  int rawBleCount = 0;
  int rawZigbeeCount = 0;

  /// Per-source-node WiFi/BLE detection counts for overlay display.
  final Map<String, int> nodeWifiCounts = {};
  final Map<String, int> nodeBleCount = {};

  static List<Engine> wardriveFirst(Iterable<Engine> engines) {
    final list = engines.toList();
    if (list.remove(Engine.wardrive)) list.insert(0, Engine.wardrive);
    return list;
  }

  List<Engine> get activeEngines {
    final phoneOnly = !_ble.isConnected;
    final set = <Engine>{};
    for (final t in selectedTargets) {
      set.addAll(phoneOnly ? t.engines(radio).where((e) => e != Engine.flockBle) : t.engines(radio));
    }
    return wardriveFirst(set);
  }

  List<Engine> get _fleetEngines {
    if (!_ble.isManagerConnected) return activeEngines;
    final set = <Engine>{};
    for (final t in selectedTargets) {
      set.addAll(t.engines(WardriveRadio.both));
    }
    return wardriveFirst(set);
  }

  /// Local-only WiFi/BLE counts (excludes peer detections).
  int get localWifiCount =>
      rawWifiCount - nodeWifiCounts.values.fold(0, (a, b) => a + b);
  int get localBleCount =>
      rawBleCount - nodeBleCount.values.fold(0, (a, b) => a + b);

  Map<String, int> get detectionsPerNode {
    final m = <String, int>{};
    for (final k in {...nodeWifiCounts.keys, ...nodeBleCount.keys}) {
      m[k] = (nodeWifiCounts[k] ?? 0) + (nodeBleCount[k] ?? 0);
    }
    return m;
  }

  String? foxhuntTarget;
  String sessionId = '';

  LatLng? pendingZoomTarget;

  /// Detection the map should isolate when it consumes [pendingZoomTarget].
  Detection? pendingZoomDetection;

  int sessionLoadEpoch = 0;

  /// Request the wardrive map to zoom to a specific location.
  void requestZoom(double lat, double lon, {Detection? detection}) {
    pendingZoomTarget = LatLng(lat, lon);
    pendingZoomDetection = detection;
    notifyListeners();
  }

  /// Consume the pending zoom target (called by wardrive screen after moving camera).
  LatLng? consumeZoomTarget() {
    final target = pendingZoomTarget;
    pendingZoomTarget = null;
    return target;
  }

  Detection? consumeZoomDetection() {
    final d = pendingZoomDetection;
    pendingZoomDetection = null;
    return d;
  }

  Detection? pendingFollowDrone;

  /// Ask the map to lock its camera on this Remote ID drone.
  void requestFollowDrone(Detection drone) {
    pendingFollowDrone = drone;
    notifyListeners();
  }

  Detection? consumeFollowDrone() {
    final d = pendingFollowDrone;
    pendingFollowDrone = null;
    return d;
  }

  DateTime? startTime;
  final Map<String, Detection> _dedupedByMac = {};
  late final SessionDetectionStore _store = SessionDetectionStore(_db);
  List<Map<String, dynamic>> sessionAlertRows = const [];

  Set<String> get sessionAlertMacs =>
      {for (final r in sessionAlertRows) NotificationService.alertMapKey(r['macAddress'] as String)};

  Map<String, String> get sessionAlertKinds => {
        for (final r in sessionAlertRows)
          NotificationService.alertMapKey(r['macAddress'] as String): r['alertClass'] as String,
      };

  final _droneGate = DroneTrackGate();
  static LatLng? _ridPoint(double? lat, double? lon) => ridLatLng(lat, lon);

  final Map<String, List<LatLng>> _loadedDroneTracks = {};
  final Map<String, List<LatLng>> _loadedPilotTracks = {};
  bool _loadedFromHistory = false;
  bool get viewingSavedSession => !isActive && _loadedFromHistory;
  List<LatLng>? loadedDroneTrack(String key) => _loadedDroneTracks[key];
  List<LatLng>? loadedPilotTrack(String key) => _loadedPilotTracks[key];

  Future<void> refreshSessionAlerts() async {
    final sid = sessionId;
    if (sid.isEmpty) return;
    final rows = await _db.getClassAlertsForSession(sid);
    if (sid != sessionId) return;
    sessionAlertRows = rows;
    notifyListeners();
  }
  List<Detection>? _newestFirst;
  List<Detection> get detections =>
      _newestFirst ??= _dedupedByMac.values.toList().reversed.toList();
  int rawDetectionCount = 0;
  final Set<String> uniqueMacs = {};
  final Set<String> _wifiNetworkMacs = {};
  final Set<String> _flockMacs = {};
  final Map<String, Detection> _flockByMac = {};
  List<Detection>? _cachedFlockDetections;
  final Set<String> _detectorMacs = {};
  final Map<String, Detection> _detectorByMac = {};
  List<Detection>? _cachedDetectorDetections;
  final List<LatLng> routePoints = [];
  double distanceKm = 0;
  LatLng? sessionCenter;
  double _sessionOutlierKm = 200.0;
  GpsPosition? lastGpsForDistance;
  GpsPosition? currentPosition;
  final List<GpsPosition> _track = [];
  int get droneCount => droneDetections.length;

  List<WatchlistEntry> Function()? _watchlistGetter;
  void setWatchlistGetter(List<WatchlistEntry> Function() g) {
    _watchlistGetter = g;
  }

  String? Function(String mac)? _makerLookup;
  void setMakerLookup(String? Function(String mac) g) {
    _makerLookup = g;
  }

  String? _rescanSessionId;
  int _rescanCur = 0;
  int _rescanTotal = 0;
  int _rescanNewDetector = 0;
  int _rescanNewFlock = 0;
  String? get rescanSessionId => _rescanSessionId;
  int get rescanCur => _rescanCur;
  int get rescanTotal => _rescanTotal;
  int get rescanNewDetector => _rescanNewDetector;
  int get rescanNewFlock => _rescanNewFlock;

  List<Detection> get dedupedDetections => detections;

  StreamSubscription<Detection>? _detSub;
  StreamSubscription<GpsPosition>? _gpsSub;
  Timer? _statsTimer;
  String? _tailSessionId;
  final Set<Engine> _tailEngines = {};
  final Set<Engine> _tailSeenOff = {};
  Timer? _tailSaveTimer;
  Future<void> _finalizing = Future.value();
  bool _inExclusion = false;
  bool get inExclusion => _inExclusion;

  bool get isRunning => state == WardriveState.running;
  bool get isActive => state != WardriveState.idle;

  bool ownsDetection(Detection d) => isActive || _ownsTail(d);

  bool _ownsTail(Detection d) =>
      _tailSessionId != null && _tailSessionId == sessionId && _tailEngines.contains(d.engine);

  void _onTailEngineStates(List<EngineState> states) {
    if (_tailEngines.isEmpty) return;
    for (final e in _tailEngines.toList()) {
      if (e.index >= states.length) continue;
      if (states[e.index] == EngineState.disabled) {
        _tailSeenOff.add(e);
      } else if (_tailSeenOff.contains(e)) {
        _tailEngines.remove(e);
        DebugLog.log('WARDRIVE: ${e.name} started again — its detections leave session $_tailSessionId');
      }
    }
    if (_tailEngines.isEmpty) unawaited(_endTail());
  }

  void _scheduleTailSave() {
    _tailSaveTimer ??= Timer(_store.flushEvery, () {
      _tailSaveTimer = null;
      DebugLog.log('WARDRIVE: late rows after stop, re-saving $_tailSessionId');
      _finalizeQueued();
    });
  }

  Future<void> _finalizeQueued() => _finalizing = _finalizing.then((_) => _finalizeSession());

  Future<void> _endTail() async {
    final pending = _tailSaveTimer != null;
    _tailSaveTimer?.cancel();
    _tailSaveTimer = null;
    if (pending) {
      await _finalizeQueued();
    } else {
      await _finalizing;
    }
    _tailSessionId = null;
    _tailEngines.clear();
    _tailSeenOff.clear();
    if (state == WardriveState.idle) {
      await _detSub?.cancel();
      _detSub = null;
    }
  }
  int get flockCount => _flockMacs.length;
  int get detectorCount => {
        for (final m in _detectorMacs) NotificationService.alertMapKey(m),
        ...sessionAlertMacs,
      }.length;

  List<Detection> get flockDetections {
    if (_cachedFlockDetections != null) return _cachedFlockDetections!;
    final list = _flockByMac.values.toList();
    list.sort((a, b) => b.appTimestamp.compareTo(a.appTimestamp));
    _cachedFlockDetections = list;
    return list;
  }

  List<Detection> get detectorDetections {
    if (_cachedDetectorDetections != null) return _cachedDetectorDetections!;
    final list = _detectorByMac.values.toList();
    list.sort((a, b) => b.appTimestamp.compareTo(a.appTimestamp));
    _cachedDetectorDetections = list;
    return list;
  }

  bool get includesDrone =>
      selectedTargets.any((t) => t.engines(radio).contains(Engine.skySpy));

  bool get includesDetector =>
      selectedTargets.any((t) => t.engines(radio).contains(Engine.detector));

  List<Detection> get droneDetections {
    final byKey = <String, Detection>{};
    for (final d in detections) {
      if (d.engine != Engine.skySpy) continue;
      final id = (d.odid?.uavId?.isNotEmpty ?? false)
          ? d.odid!.uavId!
          : d.macAddress;
      final ex = byKey[id];
      if (ex == null ||
          odidCompleteness(d.odid) > odidCompleteness(ex.odid)) {
        byKey[id] = d;
      }
    }
    final list = byKey.values.toList();
    list.sort((a, b) => b.appTimestamp.compareTo(a.appTimestamp));
    return list;
  }

  void toggleTarget(WardriveTarget t) {
    if (isActive) return;
    if (selectedTargets.contains(t)) {
      selectedTargets.remove(t);
    } else {
      selectedTargets.add(t);
    }
    notifyListeners();
    _savePrefs();
  }

  /// With no board, the phone always records the scan target and keeps the targets its own radios can run.
  void dropBoardOnlyTargets(bool Function(WardriveTarget) phoneCanRun) {
    final next = {...selectedTargets.where(phoneCanRun), WardriveTarget.wigle};
    if (next.length == selectedTargets.length && next.containsAll(selectedTargets)) return;
    selectedTargets
      ..clear()
      ..addAll(next);
    DebugLog.log('WARDRIVE: no board, session targets -> $activeLabel');
    notifyListeners();
  }

  bool get phoneFlockOn =>
      state == WardriveState.running && selectedTargets.any((t) => t.includesFlock);

  bool get phoneDetectOn => state == WardriveState.running && selectedTargets.contains(WardriveTarget.detector);

  WatchlistMatcher? _phoneWatch;

  static bool _isPhoneSource(String id) =>
      id == BleManager.phoneNodeId || BleManager.isUsbWifiNode(id) || BleManager.isUsbBleNode(id);

  void _matchPhoneWatchlist(Detection d) {
    final watch = _phoneWatch;
    if (watch == null || d.engine != Engine.wardrive || _ble.isConnected || !_isPhoneSource(d.sourceNodeId)) return;
    final hit = watch.match(d.macAddress, d.deviceName.isNotEmpty ? d.deviceName : d.ssid);
    if (hit == null) return;
    _onDetection(d.copyWith(
      id: '${d.id}_watch',
      engine: Engine.detector,
      method: d.isBleDetection ? (hit.byName ? 'name_match' : 'ble_watchlist') : 'wifi_watchlist',
      detector: DetectorExtension(
        filterDescription: hit.description.isEmpty ? null : hit.description,
        isFullMac: hit.isFullMac,
        evidence: hit.byName ? evName : (hit.isFullMac ? evFullMac : evMacPrefix),
      ),
    ));
  }

  Future<void> onChipTap(WardriveTarget t, Set<WardriveTarget> liveTargets) async {
    if (state != WardriveState.running) {
      if (selectedTargets.contains(t)) {
        selectedTargets.remove(t);
      } else {
        selectedTargets.add(t);
      }
      notifyListeners();
      _savePrefs();
      return;
    }
    if (selectedTargets.contains(t)) {
      await _removeTargetLive(t);
    } else {
      await _addTargetLive(t);
    }
  }

  Future<void> _addTargetLive(WardriveTarget t) async {
    selectedTargets.add(t);
    _savePrefs();
    notifyListeners();
    await _ensureLoggingAttached();
    final engines =
        _ble.isManagerConnected ? t.engines(WardriveRadio.both) : t.engines(radio);
    await _enableEnginesSequentially(engines);
    notifyListeners();
    DebugLog.log('WARDRIVE: added target $t live -> $activeLabel');
  }

  Future<void> _removeTargetLive(WardriveTarget t) async {
    selectedTargets.remove(t);
    final keep = <Engine>{};
    for (final rt in selectedTargets) {
      keep.addAll(rt.engines(radio));
    }
    final toStop = t.engines(radio).toSet()..removeAll(keep);
    for (final e in toStop) {
      try {
        await _ble.disableEngine(e);
      } catch (err) {
        DebugLog.log('WARDRIVE: removeTargetLive $e error: $err');
      }
    }
    _savePrefs();
    _updateLiveActivity();
    notifyListeners();
    DebugLog.log('WARDRIVE: removed target $t live -> $activeLabel');
  }

  void setTarget(WardriveTarget t) {
    if (isActive) return;
    selectedTargets
      ..clear()
      ..add(t);
    notifyListeners();
    _savePrefs();
  }

  void setRadio(WardriveRadio r) {
    if (isActive) return;
    radio = r;
    notifyListeners();
    _savePrefs();
  }

  void setZigbee(bool on) {
    if (isActive) return;
    _zigbeeChanged = true;
    zigbee = on;
    notifyListeners();
    _savePrefs();
  }

  Future<void> stopOwnedEngine(Engine e) async {
    if (!isActive) return;
    if (e == Engine.wardrive) {
      await stopSession();
      return;
    }
    final removed = selectedTargets.where((t) => t.engines(radio).contains(e)).toSet();
    if (removed.isEmpty) {
      try {
        await _ble.disableEngine(e);
      } catch (err) {
        DebugLog.log('WARDRIVE: stopOwnedEngine $e error: $err');
      }
      return;
    }
    final remaining = selectedTargets.where((t) => !removed.contains(t)).toSet();
    if (remaining.isEmpty) {
      await stopSession();
      return;
    }
    final keep = <Engine>{};
    for (final t in remaining) {
      keep.addAll(t.engines(radio));
    }
    final toStop = <Engine>{};
    for (final t in removed) {
      toStop.addAll(t.engines(radio));
    }
    toStop.removeAll(keep);
    selectedTargets
      ..clear()
      ..addAll(remaining);
    for (final eng in toStop) {
      try {
        await _ble.disableEngine(eng);
      } catch (err) {
        DebugLog.log('WARDRIVE: stopOwnedEngine $eng error: $err');
      }
    }
    _updateLiveActivity();
    notifyListeners();
  }

  Future<void> removeDetectionGroup(Detection d) async {
    final uav = d.odid?.uavId;
    final byUav = uav != null && uav.isNotEmpty;
    final macs = <String>{};
    final keys = <String>[];
    _dedupedByMac.forEach((k, det) {
      final match =
          byUav ? (det.odid?.uavId == uav) : (det.macAddress == d.macAddress);
      if (match) {
        keys.add(k);
        macs.add(det.macAddress);
      }
    });
    for (final k in keys) {
      _dedupedByMac.remove(k);
    }
    _newestFirst = null;
    for (final m in macs) {
      _flockByMac.remove(m);
      _detectorByMac.remove(m);
      _flockMacs.remove(m);
      _detectorMacs.remove(m);
      uniqueMacs.remove(m);
    }
    _cachedFlockDetections = null;
    _cachedDetectorDetections = null;
    final sid = sessionId.isNotEmpty ? sessionId : (_lastCompletedSessionId ?? '');
    if (sid.isNotEmpty && macs.isNotEmpty) {
      try {
        await _db.deleteDetectionsByMacs(sid, macs.toList());
      } catch (e) {
        DebugLog.log('WARDRIVE: deleteDetectionsByMacs failed: $e');
      }
    }
    notifyListeners();
  }

  Future<void> startSession() async {
    if (isActive) {
      DebugLog.log('WARDRIVE: start ignored — already $state');
      return;
    }
    if (selectedTargets.isEmpty) {
      DebugLog.log('WARDRIVE: start ignored — no targets selected');
      return;
    }
    await _endTail();
    final gpsOk = await _gps.start();
    if (!gpsOk) {
      DebugLog.log('WARDRIVE: GPS failed to start — check permissions/services');
    }

    try {
      final m = await _ble.readCommandedEngineMask().timeout(const Duration(seconds: 2));
      _preSessionEngineMask = m < 0 ? 0 : m;
    } catch (_) {
      _preSessionEngineMask = 0;
    }
    DebugLog.log('WARDRIVE: engines already on before session mask=0x${_preSessionEngineMask.toRadixString(16)}');

    startTime = DateTime.now();
    sessionId = const Uuid().v4();
    _store.reset();
    _routePending.clear();
    sessionAlertRows = const [];
    _droneGate.clear();
    _loadedDroneTracks.clear();
    _loadedPilotTracks.clear();
    _loadedFromHistory = false;
    _dedupedByMac.clear();
    _newestFirst = null;
    _track.clear();
    rawDetectionCount = 0;
    rawWifiCount = 0;
    rawBleCount = 0;
    rawZigbeeCount = 0;
    geofenceSuppressed = 0;
    nodeWifiCounts.clear();
    nodeBleCount.clear();
    uniqueMacs.clear();
    _wifiNetworkMacs.clear();
    _flockMacs.clear();
    _flockByMac.clear();
    _cachedFlockDetections = null;
    _detectorMacs.clear();
    _detectorByMac.clear();
    _cachedDetectorDetections = null;
    routePoints.clear();
    distanceKm = 0;    lastGpsForDistance = null;
    foxhuntTarget = null;

    _phoneWatch = !_ble.isConnected && selectedTargets.contains(WardriveTarget.detector)
        ? WatchlistMatcher(_watchlistGetter?.call() ?? const <WatchlistEntry>[], _makerLookup)
        : null;

    // Reload geofence exclusion zones at session start
    await _geofenceFilter.reload();
    _notificationService.resetMilestones();
    _notificationService.resetSeen();

    _db.insertSession(SessionsCompanion(
      id: drift.Value(sessionId),
      name: drift.Value('Wardrive ${DateTime.now().toIso8601String().substring(0, 16)}'),
      nodeId: const drift.Value('default'),
      startedAt: drift.Value(DateTime.now().millisecondsSinceEpoch),
      isWardrive: const drift.Value(true),
    )).catchError((e) => DebugLog.log('WARDRIVE: insertSession failed: $e'));

    final cached = _gps.lastPosition;
    if (cached != null) {
      currentPosition = cached;
    }
    _inExclusion = cached != null &&
        _geofenceFilter.isExcludedNullable(cached.latitude, cached.longitude);
    if (_inExclusion) DebugLog.log('WARDRIVE: started inside exclusion zone — radios held off');

    state = WardriveState.running;
    _userStopped = false;
    _ble.wardriveSessionActive = true;
    _persistSessionOpen(true);
    radioTransition = 'starting';
    notifyListeners();

    _detSub?.cancel();
    _gpsSub?.cancel();
    _statsTimer?.cancel();
    _detSub = _ble.detections.listen(_onDetection);
    _gpsSub = _gps.positionStream.listen(_onGpsUpdate);
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) => notifyListeners());

    try {
      await _enableEnginesSequentially(_fleetEngines).timeout(const Duration(seconds: 8));
    } catch (e) {
      DebugLog.log('WARDRIVE: engine start incomplete (link busy?): $e');
    }

    radioTransition = null;
    WakelockPlus.enable();

    // Start iOS Live Activity (Dynamic Island / Lock Screen)
    _updateLiveActivity(allowStart: true);

    notifyListeners();
    DebugLog.log('WARDRIVE: started $sessionId targets=$activeLabel radio=${radio.label}');
  }

  Future<void> stopSession() async {
    DebugLog.log('WARDRIVE: stop requested (state=$state)');
    radioTransition = 'stopping';
    state = WardriveState.idle;
    _phoneWatch = null;
    _userStopped = true;
    _droppedWhileRunning = false;
    pendingReconnectPrompt = false;
    _ble.wardriveSessionActive = false;
    unawaited(_ble.enowHubRestoreSkipped());
    _persistSessionOpen(false);
    _boardLostTimer?.cancel();
    _boardLostTimer = null;
    _boardLostAt = null;
    _tailSessionId = sessionId.isNotEmpty && _detSub != null ? sessionId : null;
    _tailEngines
      ..clear()
      ..addAll(_tailSessionId == null ? const <Engine>{} : _teardownTargets());
    _tailSeenOff.clear();
    if (_tailSessionId == null) {
      _detSub?.cancel();
      _detSub = null;
    }
    notifyListeners();

    _gpsSub?.cancel();
    _statsTimer?.cancel();
    _gpsSub = null;
    _statsTimer = null;

    try {
      await _teardownEngines().timeout(const Duration(seconds: 4));
    } catch (e) {
      DebugLog.log('WARDRIVE: engine teardown incomplete (link down?): $e');
    } finally {
      WakelockPlus.disable();
      _liveActivity.end();
    }

    radioTransition = null;
    notifyListeners();

    await _finalizeQueued();
  }

  int _preSessionEngineMask = 0;
  bool _sessionOpenPersisted = false;
  static const boardLostWindow = Duration(minutes: 5);
  DateTime? _boardLostAt;
  Timer? _boardLostTimer;

  bool Function()? recordsWithoutBoard;
  bool get _boardNeeded => !(recordsWithoutBoard?.call() ?? false);

  Duration? get boardLostRemaining {
    final at = _boardLostAt;
    if (at == null || state != WardriveState.running || !_boardNeeded) return null;
    final left = boardLostWindow - DateTime.now().difference(at);
    return left.isNegative ? Duration.zero : left;
  }

  Future<void> _endSessionBoardLost() async {
    _boardLostTimer?.cancel();
    _boardLostTimer = null;
    _boardLostAt = null;
    final count = detections.length;
    DebugLog.log('WARDRIVE: board gone ${boardLostWindow.inMinutes} min — ending session');
    await stopSession();
    _notificationService.onWardriveEndedBoardLost(minutes: boardLostWindow.inMinutes, detections: count);
  }

  void _persistSessionOpen(bool open) {
    _sessionOpenPersisted = open;
    SharedPreferences.getInstance().then((p) => p.setBool('wd_session_open', open));
  }

  static const _wardriveEngines = [
    Engine.wardrive,
    Engine.flockWifi,
    Engine.flockBle,
    Engine.skySpy,
    Engine.detector,
    Engine.pcap,
  ];

  bool get _teardownDisablesAll => _ble.board.toLowerCase().contains('c5');

  Set<Engine> _teardownTargets() => {
        for (final e in _wardriveEngines)
          if (_teardownDisablesAll || e == Engine.wardrive || (_preSessionEngineMask & e.bitmask) == 0) e,
      };

  Future<void> _teardownEngines() async {
    final enabling = _enabling;
    if (enabling != null) {
      DebugLog.log('WARDRIVE: waiting for the in-flight engine enable before teardown');
      await enabling.then((_) {}, onError: (_) {});
    }
    const wardriveEngines = _wardriveEngines;
    if (_teardownDisablesAll) {
      await _ble.disableAllEngines();
    } else {
      for (final engine in wardriveEngines) {
        if (engine != Engine.wardrive && (_preSessionEngineMask & engine.bitmask) != 0) {
          DebugLog.log('WARDRIVE: leaving $engine on — it was running before the session');
          continue;
        }
        try {
          await _ble.disableEngine(engine);
        } catch (e) {
          DebugLog.log('WARDRIVE: disable $engine error: $e');
        }
      }
    }
  }

  Future<void> _finalizeSession() async {
    final sid = sessionId;
    await _store.flush();
    await _flushRoute();
    if (sid.isNotEmpty && startTime != null) {
      try {
        await _db.updateSession(SessionsCompanion(
          id: drift.Value(sid),
          endedAt: drift.Value(DateTime.now().millisecondsSinceEpoch),
          detectionCount: drift.Value(detections.length),
          uniqueMacCount: drift.Value(uniqueMacs.length),
          distanceKm: drift.Value(distanceKm),
        ));
      } catch (e) {
        DebugLog.log('WARDRIVE: updateSession finalize failed for $sid: $e');
      }

      await _saveCsv(sid, detections);

      DebugLog.log('WARDRIVE: saved $sid (${detections.length} det, ${uniqueMacs.length} unique, ${_flockMacs.length} flock)');

      final wl = _watchlistGetter?.call() ?? const <WatchlistEntry>[];
      _rescanSessionId = sid;
      _rescanCur = 0;
      _rescanTotal = detections.length;
      _rescanNewDetector = 0;
      _rescanNewFlock = 0;
      notifyListeners();
      unawaited(() async {
        try {
          final res = await WigleCsvRescan.rescanSession(
            _db,
            sid,
            watchlist: wl,
            maker: _makerLookup,
            onProgress: (cur, total, newDet, newFlock) {
              _rescanCur = cur;
              _rescanTotal = total;
              _rescanNewDetector = newDet;
              _rescanNewFlock = newFlock;
              notifyListeners();
            },
          );
          DebugLog.log(
              'WARDRIVE: rescan $sid scanned=${res.rowsScanned} updated=${res.rowsUpdated} det=${res.newDetectorMacs} flock=${res.newFlockMacs}');
        } catch (e) {
          DebugLog.log('WARDRIVE: rescan failed $e');
        }
        _rescanSessionId = null;
        notifyListeners();
      }());
    }

    if (sid.isNotEmpty) {
      _lastCompletedSessionId = sid;
      _uploadable.remove(sid);
    }
    notifyListeners();
  }

  Future<void> finalizeForShutdown() async {
    if (!isActive) return;
    final sid = sessionId;
    if (sid.isEmpty || startTime == null) return;
    _ble.wardriveSessionActive = false;
    try {
      await _db.updateSession(SessionsCompanion(
        id: drift.Value(sid),
        endedAt: drift.Value(DateTime.now().millisecondsSinceEpoch),
        detectionCount: drift.Value(detections.length),
        uniqueMacCount: drift.Value(uniqueMacs.length),
        distanceKm: drift.Value(distanceKm),
      ));
      DebugLog.log('WARDRIVE: finalized on shutdown $sid (${detections.length} det)');
    } catch (e) {
      DebugLog.log('WARDRIVE: shutdown finalize failed for $sid: $e');
    }
  }

  Future<void> continueAfterReconnect() async {
    pendingReconnectPrompt = false;
    _droppedWhileRunning = false;
    notifyListeners();
    await _adoptFirmwareState();
    _pushWifiBand();
  }

  Future<void> stopAfterReconnect() async {
    pendingReconnectPrompt = false;
    await stopSession();
  }

  /// Session ID of the most recently completed or loaded session.
  String? _lastCompletedSessionId;
  String? get lastCompletedSessionId => _lastCompletedSessionId;

  /// ID of the currently loaded (viewed) session on the map.
  String? get loadedSessionId => !isActive ? _lastCompletedSessionId : null;

  final Map<String, bool> _uploadable = {};
  final Set<String> _uploadableChecking = {};

  /// Whether a session has rows WiGLE and WDGWars accept (a real MAC with a position outside
  /// exclusion zones). Null until the check finishes; listeners are notified then.
  bool? hasUploadableRows(String sid) {
    if (sid.isEmpty) return false;
    final known = _uploadable[sid];
    if (known != null) return known;
    if (_uploadableChecking.add(sid)) unawaited(_checkUploadable(sid));
    return null;
  }

  void _onZonesChanged() {
    if (_uploadable.isEmpty) return;
    _uploadable.clear();
    notifyListeners();
  }

  Future<void> _checkUploadable(String sid) async {
    final engines = Engine.values.asNameMap();
    try {
      final rows = await _db.uploadCandidates(sid);
      _uploadable[sid] = rows.any((r) => WigleCsv.isUploadableRow(
            mac: r.mac,
            method: r.method,
            engine: engines[r.engine] ?? Engine.wardrive,
            latitude: r.lat,
            longitude: r.lon,
            geofenceFilter: _geofenceFilter,
          ));
    } catch (e) {
      DebugLog.log('WARDRIVE: upload check failed for $sid, leaving upload on: $e');
      _uploadable[sid] = true;
    } finally {
      _uploadableChecking.remove(sid);
    }
    notifyListeners();
  }

  /// Clear the loaded session from the map (e.g., after deletion).
  void clearLoadedSession() => clearMapData();

  /// Whether we have map data from a completed/loaded session.
  bool get hasSessionData =>
      routePoints.isNotEmpty || detections.isNotEmpty;

  /// Clear map overlay from a completed/loaded session.
  void clearMapData() {
    _dedupedByMac.clear();
    _newestFirst = null;
    routePoints.clear();
    uniqueMacs.clear();
    _flockMacs.clear();
    _flockByMac.clear();
    _cachedFlockDetections = null;
    _detectorMacs.clear();
    _detectorByMac.clear();
    _cachedDetectorDetections = null;
    rawDetectionCount = 0;
    nodeWifiCounts.clear();
    nodeBleCount.clear();
    distanceKm = 0;    flockFilter = false;
    detectorFilter = false;
    droneFilter = false;
    _lastCompletedSessionId = null;
    sessionCenter = null;
    notifyListeners();
  }

  bool isWithinSession(double lat, double lon) {
    final c = sessionCenter;
    if (c == null) return true;
    final d = _haversineKm(c.latitude, c.longitude, lat, lon);
    return d.isFinite && d <= _sessionOutlierKm;
  }

  /// Load a previously saved wardrive session onto the map.
  Future<void> loadSession(String sid) async {
    if (isActive) return;
    await _endTail();

    final dbRows = await _db.getDetectionMapsForSession(sid);
    _dedupedByMac.clear();
    _flockByMac.clear();
    _cachedFlockDetections = null;
    _detectorByMac.clear();
    _cachedDetectorDetections = null;
    _detectorMacs.clear();
    rawDetectionCount = 0;
    rawWifiCount = 0;
    rawBleCount = 0;
    rawZigbeeCount = 0;
    geofenceSuppressed = 0;
    nodeWifiCounts.clear();
    nodeBleCount.clear();
    uniqueMacs.clear();
    _flockMacs.clear();
    routePoints.clear();
    distanceKm = 0;    lastGpsForDistance = null;
    foxhuntTarget = null;
    sessionAlertRows = await _db.getClassAlertsForSession(sid);

    final lats = <double>[];
    final lons = <double>[];
    final rows = [for (final row in dbRows) _detectionFromDb(row)];
    _loadedDroneTracks.clear();
    _loadedPilotTracks.clear();
    _droneGate.clear();
    for (final det in rows) {
      if (_isPlausibleCoord(det.latitude, det.longitude)) {
        lats.add(det.latitude!);
        lons.add(det.longitude!);
      }
      final o = det.odid;
      if (det.engine == Engine.skySpy && o != null) {
        final id = o.uavId;
        final trackKey = (id != null && id.isNotEmpty) ? id : det.macAddress;
        void extend(Map<String, List<LatLng>> tracks, LatLng? p) {
          if (p == null) return;
          final t = tracks.putIfAbsent(trackKey, () => <LatLng>[]);
          if (t.isEmpty || t.last != p) t.add(p);
        }

        extend(_loadedDroneTracks, _ridPoint(o.droneLat, o.droneLon));
        extend(_loadedPilotTracks, _ridPoint(o.pilotLat, o.pilotLon));
      }
    }
    _wifiNetworkMacs.clear();
    for (final entry in foldSessionRows(rows).entries) {
      final det = entry.value;
      rawDetectionCount += det.count;
      if (det.isZigbeeDetection) {
        rawZigbeeCount += det.count;
      } else if (det.isBleDetection) {
        rawBleCount += det.count;
      } else {
        rawWifiCount += det.count;
      }
      final src = det.sourceNodeId;
      if (src.isNotEmpty && !det.isZigbeeDetection) {
        final counts = det.isBleDetection ? nodeBleCount : nodeWifiCounts;
        counts[src] = (counts[src] ?? 0) + det.count;
      }
      uniqueMacs.add(det.macAddress);
      if (det.engine == Engine.wardrive) _wifiNetworkMacs.add(det.macAddress);
      if (det.engine == Engine.flockBle || det.engine == Engine.flockWifi) {
        _flockMacs.add(det.macAddress);
        _flockByMac[det.macAddress] = det;
      }
      if (det.engine == Engine.detector) {
        _detectorMacs.add(det.macAddress);
        _detectorByMac[det.macAddress] = det;
      }
      _dedupedByMac[entry.key] = det;
    }

    LatLng? center;
    if (lats.isNotEmpty) {
      final ls = List<double>.from(lats)..sort();
      final os = List<double>.from(lons)..sort();
      center = LatLng(ls[ls.length ~/ 2], os[os.length ~/ 2]);
    }
    sessionCenter = center;
    const outlierKm = 200.0;
    const minRoutePointSepKm = 0.005; // ~5m
    final anchor = center;
    bool inRange(double lat, double lon) =>
        anchor == null ||
        _haversineKm(anchor.latitude, anchor.longitude, lat, lon) <= outlierKm;

    // Pass 2: build ordered detection list (no shifts) + downsampled route.
    _newestFirst = null;

    double? lastRouteLat;
    double? lastRouteLon;
    for (final det in _dedupedByMac.values) {
      if (!_isPlausibleCoord(det.latitude, det.longitude)) continue;
      final lat = det.latitude!;
      final lon = det.longitude!;
      if (!inRange(lat, lon)) continue;
      if (lastRouteLat == null) {
        routePoints.add(LatLng(lat, lon));
        lastRouteLat = lat;
        lastRouteLon = lon;
      } else {
        final stepKm = _haversineKm(lastRouteLat, lastRouteLon!, lat, lon);
        if (stepKm.isFinite && stepKm >= minRoutePointSepKm) {
          routePoints.add(LatLng(lat, lon));
          distanceKm += stepKm;
          lastRouteLat = lat;
          lastRouteLon = lon;
        }
      }
    }
    _sessionOutlierKm = outlierKm;

    // Load session metadata for start time display.
    final sessionRow = await _db.getSessionById(sid);
    if (sessionRow != null) {
      startTime = DateTime.fromMillisecondsSinceEpoch(sessionRow.startedAt);
    }
    final track = await _db.getSessionTrack(sid);
    if (track.length >= 2) {
      routePoints
        ..clear()
        ..addAll([for (final p in track) LatLng(p.lat, p.lon)]);
      if (sessionRow != null) distanceKm = sessionRow.distanceKm;
    }

    sessionId = sid;
    _loadedFromHistory = true;
    _lastCompletedSessionId = sid;
    sessionLoadEpoch++;
    notifyListeners();
    DebugLog.log('WARDRIVE: loaded session $sid (${detections.length} det, ${routePoints.length} pts)');
  }

  /// Convert a detection map (from `getDetectionMapsForSession`) to our model.
  Detection _detectionFromDb(Map<String, dynamic> row) => detectionFromDbRow(row);

  /// Save WiGLE CSV to persistent storage.
  Future<String?> _saveCsv(String sid, List<Detection> dets) async {
    if (dets.isEmpty) return null;
    try {
      final dir = await _wardriveDir();
      final filename = await _csvFilename(sid);
      final file = File(path.join(dir.path, filename));
      final csv = WigleCsv.generate(dets, geofenceFilter: _geofenceFilter, board: _ble.board);
      await file.writeAsString(csv);
      DebugLog.log('WARDRIVE: CSV saved ${file.path}');
      return file.path;
    } catch (e) {
      DebugLog.log('WARDRIVE: CSV save failed: $e');
      return null;
    }
  }

  Future<File?> getCsvFile(String sid) async {
    final dir = await _wardriveDir();
    final filename = await _csvFilename(sid);
    final file = File(path.join(dir.path, filename));
    final regenerated = await _regenerateCsvFromDb(sid, file);
    if (regenerated != null) return regenerated;
    // Fallback: check old UUID-named file
    final legacyFile = File(path.join(dir.path, '$sid.csv'));
    if (await legacyFile.exists()) return legacyFile;
    return null;
  }

  Future<File?> getFullCsvFile(String sid) async {
    try {
      final dbRows = await _db.getDetectionMapsForSession(sid);
      if (dbRows.isEmpty) return null;
      final dir = await _wardriveDir();
      final name = (await _csvFilename(sid)).replaceFirst('ouispy_wardrive_', 'ouispy_all_');
      final file = File(path.join(dir.path, name));
      await file.writeAsString(DetectionsCsv.generate(dbRows.map(_detectionFromDb)));
      return file;
    } catch (e) {
      DebugLog.log('WARDRIVE: full CSV export failed: $e');
      return null;
    }
  }

  /// Build a human-readable CSV filename from session start time.
  Future<String> _csvFilename(String sid) async {
    final session = await _db.getSessionById(sid);
    if (session != null) {
      final dt = DateTime.fromMillisecondsSinceEpoch(
        (session as dynamic).startedAt as int,
      );
      final stamp = '${dt.year}${_pad(dt.month)}${_pad(dt.day)}_'
          '${_pad(dt.hour)}${_pad(dt.minute)}${_pad(dt.second)}';
      return 'ouispy_wardrive_$stamp.csv';
    }
    return 'ouispy_wardrive_$sid.csv';
  }

  static String _pad(int n) => n.toString().padLeft(2, '0');

  /// Regenerate CSV from database detections when file is missing.
  Future<File?> _regenerateCsvFromDb(String sid, File file) async {
    try {
      final dbRows = await _db.getDetectionMapsForSession(sid);
      if (dbRows.isEmpty) return null;
      final dets = dbRows.map(_detectionFromDb).toList();
      final csv = WigleCsv.generate(dets, geofenceFilter: _geofenceFilter, board: _ble.board);
      await file.writeAsString(csv);
      DebugLog.log('WARDRIVE: CSV regenerated from DB for $sid (${dets.length} det)');
      return file;
    } catch (e) {
      DebugLog.log('WARDRIVE: CSV regeneration failed: $e');
      return null;
    }
  }

  /// List all saved CSV files.
  Future<List<File>> savedCsvFiles() async {
    final dir = await _wardriveDir();
    if (!await dir.exists()) return [];
    return dir
        .listSync()
        .whereType<File>()
        .where((f) => f.path.endsWith('.csv'))
        .toList()
      ..sort((a, b) => b.lastModifiedSync().compareTo(a.lastModifiedSync()));
  }

  static Future<Directory> _wardriveDir() async {
    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(path.join(docs.path, 'wardrives'));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }
    return dir;
  }

  void pauseSession() {
    state = WardriveState.paused;
    notifyListeners();
  }

  void resumeSession() {
    state = WardriveState.running;
    lastGpsForDistance = null;
    notifyListeners();
    _reEnableEngines();
  }

  /// Toggle flock display filter (does NOT control engines).
  void toggleDetectorFilter() {
    detectorFilter = !detectorFilter;
    notifyListeners();
  }

  void toggleFlockFilter() {
    flockFilter = !flockFilter;
    notifyListeners();
  }

  void toggleDroneFilter() {
    droneFilter = !droneFilter;
    notifyListeners();
  }

  void setFoxhuntTarget(String mac, {int channel = 0}) {
    _ble.enableEngine(Engine.foxhunter);
    _ble.setFoxhunterTarget(mac, channel: channel);
    foxhuntTarget = mac;
    _updateLiveActivity();
    notifyListeners();
  }

  /// Radio bitmask for firmware config: 0x01=WiFi, 0x02=BLE, 0x03=both.
  int get radioBitmask => switch (radio) {
    WardriveRadio.wifi => 0x01,
    WardriveRadio.ble => 0x02,
    WardriveRadio.both => 0x03,
  };

  int get wardriveWireRadio => radioBitmask | (zigbeeActive ? zigbeeRadioBit : 0);

  Future<void>? _enabling;

  Future<void> _enableEnginesSequentially(List<Engine> engineList) {
    final run = _enableEnginesInOrder(engineList);
    _enabling = run;
    run.whenComplete(() {
      if (identical(_enabling, run)) _enabling = null;
    }).ignore();
    return run;
  }

  Future<void> _enableEnginesInOrder(List<Engine> engineList) async {
    if (engineList.any((e) => e.isWifi)) {
      await _ble.sendWifiBand(wifiBandMask);
      await Future.delayed(const Duration(milliseconds: 80));
    }
    for (final engine in engineList) {
      if (state == WardriveState.idle || _inExclusion) return;
      if (engine == Engine.wardrive) {
        await _ble.sendEngineConfig(engine, _wardriveConfigPayload);
        await Future.delayed(const Duration(milliseconds: 100));
      }
      if (state == WardriveState.idle || _inExclusion) return;
      await _ble.enableEngine(engine, radio: engine == Engine.wardrive ? wardriveWireRadio : radioBitmask);
      if (engine.isWifi) {
        await _awaitEngineUp(engine, const Duration(milliseconds: 500));
      }
    }
  }

  Future<void> _awaitEngineUp(Engine engine, Duration ceiling) async {
    try {
      await _ble.engineStates
          .firstWhere((s) =>
              engine.index < s.states.length &&
              s.states[engine.index] != EngineState.disabled)
          .timeout(ceiling);
    } on TimeoutException {
      DebugLog.log('WARDRIVE: ${engine.name} state not confirmed in '
          '${ceiling.inMilliseconds}ms, continuing');
    }
  }

  Future<void> _adoptFirmwareState() async {
    await _prefsLoaded;
    if (_ble.offlineScanEnabled && state != WardriveState.running) {
      if (selectedTargets.remove(WardriveTarget.wigle)) {
        DebugLog.log('WARDRIVE: keep-running on — wigle chip deselected (wigle not running)');
        _savePrefs();
        notifyListeners();
      }
      try {
        await _ble.disableEngine(Engine.wardrive);
      } catch (e) {
        DebugLog.log('WARDRIVE: keep-running wardrive-disable error: $e');
      }
    }
    if (state == WardriveState.paused) return;
    if (state == WardriveState.running) {
      _reEnableEngines();
      return;
    }

    if (!_sessionOpenPersisted) {
      DebugLog.log('WARDRIVE: no session was open — board engines belong to Home, not adopted');
      return;
    }

    if (!_ble.offlineScanEnabled || _userStopped) {
      await _disableStaleEngines();
      return;
    }

    var mask = await _ble.readCommandedEngineMask();
    for (var i = 0; mask < 0 && i < 3; i++) {
      await Future.delayed(const Duration(milliseconds: 300));
      mask = await _ble.readCommandedEngineMask();
    }
    if (mask < 0) return;

    const klass = [
      Engine.flockWifi,
      Engine.flockBle,
      Engine.skySpy,
      Engine.detector,
    ];
    if (!klass.any((e) => (mask & e.bitmask) != 0)) {
      DebugLog.log('WARDRIVE: firmware idle — nothing to adopt');
      return;
    }
    final adopted =
        reconciledTargets(mask, selectedTargets, _ble.offlineScanEnabled);
    selectedTargets
      ..clear()
      ..addAll(adopted);
    await _ensureLoggingAttached();
    state = WardriveState.running;
    _ble.wardriveSessionActive = true;
    notifyListeners();
    DebugLog.log('WARDRIVE: adopted firmware mask 0x${mask.toRadixString(16)} -> $activeLabel');
  }

  Future<void> _disableStaleEngines() async {
    const stale = [
      Engine.wardrive,
      Engine.flockWifi,
      Engine.flockBle,
      Engine.skySpy,
      Engine.detector,
      Engine.foxhunter,
    ];
    for (final e in stale) {
      if (state != WardriveState.idle) {
        DebugLog.log('WARDRIVE: stale-disable stopped — session started');
        return;
      }
      try {
        await _ble.disableEngine(e);
      } catch (err) {
        DebugLog.log('WARDRIVE: stale-disable $e error: $err');
      }
    }
    DebugLog.log('WARDRIVE: idle — disabled stale node engines to match UI');
  }

  bool _reEnabling = false;
  void _reEnableEngines() {
    if (_reEnabling) return;
    _reEnabling = true;
    DebugLog.log('WARDRIVE: re-enabling engines after reconnect');
    _enableEnginesSequentially(_fleetEngines).whenComplete(() {
      _reEnabling = false;
      if (foxhuntTarget != null) {
        _ble.enableEngine(Engine.foxhunter);
        _ble.setFoxhunterTarget(foxhuntTarget!);
      }
    });
  }

  Future<void> _ensureLoggingAttached() async {
    await _endTail();
    if (_detSub != null) return;
    sessionId = await _resolveSpoolSessionId();
    startTime ??= DateTime.now();
    _gps.start();
    _detSub = _ble.detections.listen(_onDetection);
    _gpsSub = _gps.positionStream.listen(_onGpsUpdate);
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) => notifyListeners());
    final cached = _gps.lastPosition;
    if (cached != null) currentPosition = cached;
    WakelockPlus.enable();
    _updateLiveActivity(allowStart: true);
  }

  Future<String> _resolveSpoolSessionId() async {
    if (sessionId.isNotEmpty) return sessionId;
    await _reconciled;
    final rows = await _db.getWardriveSessions();
    if (rows.isNotEmpty && rows.first.endedAt == null) return rows.first.id;
    final newId = const Uuid().v4();
    await _db.insertSession(SessionsCompanion(
      id: drift.Value(newId),
      name: drift.Value('Recovered ${DateTime.now().toIso8601String().substring(0, 16)}'),
      nodeId: const drift.Value('default'),
      startedAt: drift.Value(DateTime.now().millisecondsSinceEpoch),
      isWardrive: const drift.Value(true),
    ));
    DebugLog.log('SPOOL: created recovered session $newId');
    return newId;
  }

  static const trackMatchMs = 5000;

  static GpsPosition? trackFixAt(List<GpsPosition> track, int atMs, {int maxGapMs = trackMatchMs}) {
    if (track.isEmpty) return null;
    var lo = 0;
    var hi = track.length - 1;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if (track[mid].timestamp.millisecondsSinceEpoch < atMs) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    var best = track[lo];
    if (lo > 0) {
      final before = track[lo - 1];
      if ((before.timestamp.millisecondsSinceEpoch - atMs).abs() <
          (best.timestamp.millisecondsSinceEpoch - atMs).abs()) {
        best = before;
      }
    }
    return (best.timestamp.millisecondsSinceEpoch - atMs).abs() <= maxGapMs ? best : null;
  }

  ({double? lat, double? lon, double? acc, bool approx}) _tagGps(Detection d, int capturedMs) {
    if (isActive && d.latitude == null) {
      final fix = trackFixAt(_track, capturedMs);
      return fix == null
          ? (lat: null, lon: null, acc: null, approx: false)
          : (lat: fix.latitude, lon: fix.longitude, acc: fix.accuracy, approx: false);
    }
    if (offlineGpsTag && d.latitude == null) {
      final p = _gps.recentPosition();
      if (p != null) {
        return (lat: p.latitude, lon: p.longitude, acc: p.accuracy, approx: true);
      }
    }
    return (lat: d.latitude, lon: d.longitude, acc: d.accuracy, approx: false);
  }

  Future<void> _onImportedDetection(Detection detection) async {
    _spoolSessionId ??= await (_spoolSessionIdFuture ??= _resolveSpoolSessionId());
    final sid = _spoolSessionId!;
    final deviceNow = _ble.importDeviceNowMs;
    final offsetMs = deviceNow - detection.deviceTimestampMs;
    final wallClock = offsetMs < 0
        ? _ble.importHeaderAt
        : _ble.importHeaderAt.subtract(Duration(milliseconds: offsetMs));
    final g = _tagGps(detection, wallClock.millisecondsSinceEpoch);
    final key = '${detection.macAddress}|${detection.engine.name}|${detection.deviceTimestampMs}|'
        '${detection.rssi}|${detection.channel}';
    if (_importedKeys.contains(key)) {
      _spoolInserted++;
      _maybeConfirmSpool();
      return;
    }
    try {
      await _db.insertDetection(detectionCompanion(detection, sid).copyWith(
        appTimestamp: drift.Value(wallClock.millisecondsSinceEpoch),
        latitude: drift.Value(g.lat),
        longitude: drift.Value(g.lon),
        accuracy: drift.Value(g.acc),
        approxGps: drift.Value(g.approx),
      ), ext: detectionExt(detection));
    } catch (e) {
      DebugLog.log('SPOOL: insert failed for ${detection.macAddress}, batch stays on board: $e');
      return;
    }
    _importedKeys.add(key);
    _spoolInserted++;
    if (state == WardriveState.running && g.lat != null) {
      _plotImported(detection.copyWith(
          latitude: g.lat, longitude: g.lon, accuracy: g.acc, appTimestamp: wallClock));
    }
    DebugLog.log('SPOOL: inserted ${detection.macAddress} → session $sid wallClock=${wallClock.toIso8601String()} ($_spoolInserted/$_spoolExpectedTotal)');
    _maybeConfirmSpool();
  }

  void _plotImported(Detection d) {
    final key = '${d.macAddress}|${d.engine.name}';
    if (_dedupedByMac.containsKey(key)) return;
    _dedupedByMac[key] = d;
    _newestFirst = null;
    uniqueMacs.add(d.macAddress);
    if (d.engine == Engine.flockBle || d.engine == Engine.flockWifi) {
      _flockMacs.add(d.macAddress);
      _flockByMac[d.macAddress] = d;
      _cachedFlockDetections = null;
    }
    if (d.engine == Engine.detector) {
      _detectorMacs.add(d.macAddress);
      _detectorByMac[d.macAddress] = d;
      _cachedDetectorDetections = null;
    }
    _scheduleNotify();
  }

  Timer? _notifyTimer;

  void _scheduleNotify() {
    _notifyTimer ??= Timer(const Duration(milliseconds: 250), () {
      _notifyTimer = null;
      if (state == WardriveState.running) _updateLiveActivity();
      notifyListeners();
    });
  }

  Future<void> _onWdLogFrame(WdLogFrame frame) async {
    if (frame.total != null) {
      _wdLogExpected = frame.total!;
      _wdLogInserted = 0;
      _wdLogSessionId = null;
      DebugLog.log('WDLOG: board holds ${frame.total} rows, dropped ${frame.dropped}');
      return;
    }
    final row = frame.row;
    if (row != null) {
      final key = '${row.mac}|${row.seenAt.millisecondsSinceEpoch}';
      if (!_wdLogKeys.contains(key)) {
        final sid = _wdLogSessionId ??= await (_spoolSessionIdFuture ??= _resolveSpoolSessionId());
        try {
          await _db.insertDetection(DetectionsCompanion(
            sessionId: drift.Value(sid),
            nodeId: const drift.Value('default'),
            macAddress: drift.Value(row.mac),
            deviceName: drift.Value(row.isBle ? row.name : ''),
            engine: drift.Value(Engine.wardrive.name),
            detectionMethod: drift.Value(row.isBle ? 'ble_adv' : 'wifi_ap'),
            rssi: drift.Value(row.rssi),
            channel: drift.Value(row.channel),
            deviceTimestampMs: const drift.Value(0),
            appTimestamp: drift.Value(row.seenAt.millisecondsSinceEpoch),
            latitude: drift.Value(row.latitude),
            longitude: drift.Value(row.longitude),
            accuracy: drift.Value(row.accuracy),
            altitude: drift.Value(row.altitude),
            ssid: drift.Value(row.isBle ? '' : row.name),
            authMode: drift.Value(row.authMode),
          ));
        } catch (e) {
          DebugLog.log('WDLOG: insert failed for ${row.mac}, log stays on board: $e');
          return;
        }
        _wdLogKeys.add(key);
      }
      _wdLogInserted++;
      return;
    }
    if (!frame.isEnd) return;
    final complete = _wdLogExpected > 0 && _wdLogInserted == _wdLogExpected;
    DebugLog.log('WDLOG: end inserted=$_wdLogInserted expected=$_wdLogExpected');
    _wdLogExpected = -1;
    _wdLogInserted = 0;
    _wdLogSessionId = null;
    if (!complete) return;
    try {
      if (await _ble.confirmWdLogImported()) _wdLogKeys.clear();
    } on Exception catch (e) {
      DebugLog.log('WDLOG: clear not delivered, board keeps the log: $e');
    }
  }

  Future<void> _onAwayLiveDetection(Detection detection) async {
    if (state == WardriveState.running) return;
    final sid = _spoolSessionId ??= await (_spoolSessionIdFuture ??= _resolveSpoolSessionId());
    final g = _tagGps(detection, detection.appTimestamp.millisecondsSinceEpoch);
    try {
      await _db.insertDetection(detectionCompanion(detection, sid).copyWith(
        latitude: drift.Value(g.lat),
        longitude: drift.Value(g.lon),
        accuracy: drift.Value(g.acc),
        approxGps: drift.Value(g.approx),
      ), ext: detectionExt(detection));
    } catch (e) {
      DebugLog.log('AWAY-LIVE: insert failed for ${detection.macAddress}: $e');
    }
    DebugLog.log('AWAY-LIVE: persisted ${detection.macAddress} → session $sid');
  }

  void _onSpoolProgress(SpoolImportProgress p) {
    if (!p.done && !p.aborted && p.seen == 0) {
      _spoolExpectedTotal = p.total;
      _spoolInserted = 0;
      _spoolDone = false;
      _spoolConfirmed = false;
      _spoolSessionId = null;
      _spoolSessionIdFuture = null;
      DebugLog.log('SPOOL: batch header total=${p.total}');
      return;
    }
    if (p.aborted) {
      DebugLog.log('SPOOL: batch aborted seen=${p.seen} total=${p.total} — retaining spool, no confirm');
      _spoolDone = false;
      _spoolInserted = 0;
      _spoolExpectedTotal = -1;
      _spoolConfirmed = false;
      _spoolSessionId = null;
      _spoolSessionIdFuture = null;
      return;
    }
    if (p.done) {
      DebugLog.log('SPOOL: batch done seen=${p.seen} dropped=${p.dropped} inserted=$_spoolInserted expected=$_spoolExpectedTotal');
      _spoolDone = true;
      _maybeConfirmSpool();
    }
  }

  Future<void> _maybeConfirmSpool() async {
    if (_spoolDone && _spoolExpectedTotal >= 0 && _spoolInserted >= _spoolExpectedTotal && !_spoolConfirmed) {
      _spoolConfirmed = true;
      DebugLog.log('SPOOL: confirming inserted=$_spoolInserted expected=$_spoolExpectedTotal');
      var sent = false;
      for (var attempt = 0; attempt < 3 && !sent; attempt++) {
        if (attempt > 0) await Future<void>.delayed(const Duration(seconds: 1));
        try {
          sent = await _ble.confirmSpoolImported();
        } on Exception catch (e) {
          DebugLog.log('SPOOL: confirm attempt ${attempt + 1} failed: $e');
        }
      }
      if (sent) {
        _importedKeys.clear();
      } else {
        DebugLog.log('SPOOL: confirm not delivered; board keeps the batch, re-sent rows will be skipped');
      }
      _spoolDone = false;
      _spoolInserted = 0;
      _spoolExpectedTotal = -1;
      _spoolConfirmed = false;
      _spoolSessionId = null;
      _spoolSessionIdFuture = null;
    }
  }

  void _updateLiveActivity({bool allowStart = false}) {
    final engineNames = activeEngines.map((e) => e.name).toSet();
    if (foxhuntTarget != null) engineNames.add('foxhunter');
    if (engineNames.isEmpty) {
      if (_liveActivity.isActive) _liveActivity.end();
      return;
    }
    final mode = LiveActivityService.resolvePrimaryMode(
      engineNames,
      foxhuntTarget: foxhuntTarget,
    );
    _liveActivity.update(
      primaryMode: mode,
      allowStart: allowStart || state == WardriveState.running,
      uniqueCount: uniqueMacs.length,
      wifiCount: _wifiNetworkMacs.length,
      bleCount: uniqueMacs.length - _wifiNetworkMacs.length,
      flockCount: _flockMacs.length,
      droneCount: droneCount,
      detectorHits: includesDetector ? detectorCount : 0,
      distanceKm: distanceKm,
      speedKmh: currentPosition?.speedKmh ?? 0,
      targetMac: foxhuntTarget ?? '',
      isImperial: isImperial,
    );
  }

  SessionStats get currentStats {
    final duration = startTime != null
        ? DateTime.now().difference(startTime!)
        : Duration.zero;

    return SessionStats(
      duration: duration,
      distanceKm: distanceKm,
      speedKmh: currentPosition?.speedKmh ?? 0,
      totalDetections: rawDetectionCount,
      uniqueMacs: uniqueMacs.length,
      newMacs: uniqueMacs.length,
      wifiDetections: _dedupedByMac.values.where((d) => d.isWifiDetection).length,
      wifiTotal: rawWifiCount,
      bleDetections: _dedupedByMac.values.where((d) => d.isBleDetection).length,
      bleTotal: rawBleCount,
      zigbeeDetections: _dedupedByMac.values.where((d) => d.isZigbeeDetection).length,
      zigbeeTotal: rawZigbeeCount,
      flockCount: includesFlock ? _flockMacs.length : 0,
      droneCount: droneCount,
      detectorCount: includesDetector ? detectorCount : 0,
      detectionsPerKm: distanceKm >= 0.1 && distanceKm.isFinite
          ? rawDetectionCount / distanceKm
          : 0,
      gpsAccuracy: currentPosition?.accuracy ?? 0,
      satelliteCount: currentPosition?.satelliteCount ?? 0,
    );
  }

  void _onDetection(Detection detection) {
    final tail = state == WardriveState.idle && _ownsTail(detection);
    if (state != WardriveState.running && !tail) return;
    if (tail) _scheduleTailSave();

    final isBle = detection.isBleDetection;
    if (_ignoreList.shouldSuppress(
      mac: detection.macAddress,
      ssid: detection.ssid.isNotEmpty ? detection.ssid : detection.deviceName,
      isBle: isBle,
    )) {
      return;
    }

    // Geofence exclusion: drop detections inside any wardrive-exclusion zone
    if (_geofenceFilter.isExcludedNullable(detection.latitude, detection.longitude)) {
      geofenceSuppressed++;
      if (geofenceSuppressed == 1 || geofenceSuppressed % 50 == 0) {
        DebugLog.log('WARDRIVE: $geofenceSuppressed detections dropped inside '
            'an exclusion zone');
        notifyListeners();
      }
      return;
    }

    if (!tail) _matchPhoneWatchlist(detection);
    rawDetectionCount++;
    final isZigbee = detection.isZigbeeDetection;
    if (isZigbee) {
      rawZigbeeCount++;
    } else if (isBle) {
      rawBleCount++;
    } else {
      rawWifiCount++;
    }

    // Track per-source-node WiFi/BLE counts
    final src = detection.sourceNodeId;
    if (src.isNotEmpty && !isZigbee) {
      if (isBle) {
        nodeBleCount[src] = (nodeBleCount[src] ?? 0) + 1;
      } else {
        nodeWifiCounts[src] = (nodeWifiCounts[src] ?? 0) + 1;
      }
    }
    uniqueMacs.add(detection.macAddress);
    if (detection.engine == Engine.wardrive) {
      _wifiNetworkMacs.add(detection.macAddress);
    }
    _notificationService.onWardriveUpdate(uniqueCount: _wifiNetworkMacs.length);
    final isFlock = detection.engine == Engine.flockBle || detection.engine == Engine.flockWifi;
    if (isFlock) {
      _flockMacs.add(detection.macAddress);
      _flockByMac[detection.macAddress] = detection;
      _cachedFlockDetections = null;
    }
    if (detection.engine == Engine.detector) {
      _detectorMacs.add(detection.macAddress);
      _detectorByMac[detection.macAddress] = detection;
      _cachedDetectorDetections = null;
    }

    final key = '${detection.macAddress}|${detection.engine.name}';
    final existing = _dedupedByMac[key];
    final threshold = detection.isBleDetection ? bleRssiRelogDb : wifiRssiRelogDb;

    if (existing != null) {
      final rssiDelta = (detection.rssi - existing.rssi).abs();
      final shouldRelog = rssiDelta >= threshold ||
          _droneGate.moved(key, detection);
      final updated = mergeWardriveSighting(existing, detection);
      _dedupedByMac.remove(key);
      _dedupedByMac[key] = updated;
      _newestFirst = null;
      if (!shouldRelog) {
        _store.update(key, sessionId, updated);
        _scheduleNotify();
        return;
      }
      _droneGate.note(key, updated);
      _store.insert(key, sessionId, updated);
    } else {
      _dedupedByMac[key] = detection;
      _newestFirst = null;
      _droneGate.note(key, detection);
      _store.insert(key, sessionId, detection);
    }

    _scheduleNotify();
  }

  void _applyExclusionGate(GpsPosition pos) {
    final excluded = _geofenceFilter.isExcludedNullable(pos.latitude, pos.longitude);
    if (excluded == _inExclusion) return;
    _inExclusion = excluded;
    if (excluded) {
      DebugLog.log('WARDRIVE: entered exclusion zone — pausing radios');
      for (final e in _fleetEngines) {
        _ble.disableEngine(e);
      }
    } else {
      DebugLog.log('WARDRIVE: exited exclusion zone — restoring radios');
      _enableEnginesSequentially(_fleetEngines);
    }
    notifyListeners();
  }

  final List<({int ts, double lat, double lon})> _routePending = [];

  Future<void> _flushRoute() async {
    if (_routePending.isEmpty || sessionId.isEmpty) return;
    final batch = List.of(_routePending);
    _routePending.clear();
    try {
      await _db.insertTrackPoints(sessionId, batch);
    } catch (e) {
      _routePending.insertAll(0, batch);
      DebugLog.log('WARDRIVE: route save failed, kept ${batch.length} points: $e');
    }
  }

  void _onGpsUpdate(GpsPosition pos) {
    // Validate GPS position before using
    if (!pos.latitude.isFinite || !pos.longitude.isFinite) {
      DebugLog.log('WARDRIVE: invalid GPS position, skipping');
      return;
    }

    currentPosition = pos;
    final ll = LatLng(pos.latitude, pos.longitude);

    if (isActive && (_track.isEmpty || pos.timestamp.isAfter(_track.last.timestamp))) {
      _track.add(pos);
    }

    if (state == WardriveState.running) {
      _applyExclusionGate(pos);
    }

    if (state == WardriveState.running) {
      final prev = lastGpsForDistance;
      if (prev != null && isImpossibleGpsStep(prev, pos)) {
        DebugLog.log('WARDRIVE: GPS glitch, skipping route point');
        notifyListeners();
        return;
      }

      routePoints.add(ll);
      _routePending.add((ts: pos.timestamp.millisecondsSinceEpoch, lat: pos.latitude, lon: pos.longitude));
      if (_routePending.length >= 10) unawaited(_flushRoute());
      if (lastGpsForDistance != null) {
        final km = _haversineKm(
          lastGpsForDistance!.latitude, lastGpsForDistance!.longitude,
          pos.latitude, pos.longitude,
        );
        if (km.isFinite) {
          distanceKm += km;
        }
      }
      lastGpsForDistance = pos;
    }
    notifyListeners();
  }

  @override
  void dispose() {
    _geofenceFilter.removeListener(_onZonesChanged);
    _connSub?.cancel();
    _detSub?.cancel();
    _gpsSub?.cancel();
    _statsTimer?.cancel();
    _boardLostTimer?.cancel();
    _notifyTimer?.cancel();
    _importedDetSub?.cancel();
    _tailStateSub?.cancel();
    _tailSaveTimer?.cancel();
    _wdLogSub?.cancel();
    _awayLiveSub?.cancel();
    _spoolImportSub?.cancel();
    _store.dispose();
    super.dispose();
  }

  static const maxGroundSpeedMps = 350.0;

  static bool isImpossibleGpsStep(GpsPosition from, GpsPosition to) {
    final km = _haversineKm(from.latitude, from.longitude, to.latitude, to.longitude);
    if (!km.isFinite || km <= 0.5) return false;
    final ms = to.timestamp.difference(from.timestamp).inMilliseconds;
    final seconds = (ms < 1000 ? 1000 : ms) / 1000;
    return km * 1000 / seconds > maxGroundSpeedMps;
  }

  static bool _isPlausibleCoord(double? lat, double? lon) {
    if (lat == null || lon == null) return false;
    if (!lat.isFinite || !lon.isFinite) return false;
    if (lat == 0.0 && lon == 0.0) return false;
    if (lat.abs() > 89.5) return false;
    return true;
  }

  static double _haversineKm(double lat1, double lon1, double lat2, double lon2) {
    const r = 6371.0;
    final dLat = (lat2 - lat1) * math.pi / 180;
    final dLon = (lon2 - lon1) * math.pi / 180;
    final a = math.pow(math.sin(dLat / 2), 2) +
        math.cos(lat1 * math.pi / 180) *
            math.cos(lat2 * math.pi / 180) *
            math.pow(math.sin(dLon / 2), 2);
    final sqrtVal = math.sqrt(a.clamp(0.0, 1.0));
    return r * 2 * math.asin(sqrtVal);
  }
}

final wardriveProvider = ChangeNotifierProvider<WardriveController>((ref) {
  ref.keepAlive();
  final ble = ref.watch(bleManagerProvider);
  final gps = ref.watch(gpsProvider);
  final db = ref.watch(databaseProvider);
  final allowlist = ref.read(ignoreListProvider);
  final geofence = ref.read(geofenceFilterProvider);
  final notif = ref.read(notificationServiceProvider);
  final liveActivity = ref.watch(liveActivityServiceProvider);
  final controller = WardriveController(ble, gps, db, allowlist, geofence, notif, liveActivity);
  controller.setWatchlistGetter(() => ref.read(watchlistProvider).enabledEntries);
  controller.setMakerLookup(ref.read(ouiLookupProvider).lookup);
  ble.sessionFlockWifiOn = () => !ble.isConnected && controller.phoneFlockOn;
  ble.sessionDetectorOn = () => controller.phoneDetectOn;
  controller.meshHas802154 = () => ref.read(appStateProvider).meshHas802154;
  controller.isImperial = ref.read(unitSystemProvider) == UnitSystem.imperial;
  ref.listen<UnitSystem>(unitSystemProvider, (_, next) {
    controller.isImperial = next == UnitSystem.imperial;
  });
  final feed = ref.read(alertsFeedProvider);
  void onAlertsChanged() {
    if (controller.isActive) controller.refreshSessionAlerts();
  }

  feed.addListener(onAlertsChanged);
  ref.onDispose(() => feed.removeListener(onAlertsChanged));
  return controller;
});
