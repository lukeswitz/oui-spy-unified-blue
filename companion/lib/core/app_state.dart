// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/ble/ble_protocol.dart';
import 'package:oui_spy/core/debug_log.dart';
import 'package:oui_spy/core/drone_flights.dart';
import 'package:oui_spy/core/drone_log.dart';
import 'package:oui_spy/core/find_it.dart';
import 'package:oui_spy/core/geofence/geofence_filter.dart';
import 'package:latlong2/latlong.dart';
import 'package:oui_spy/core/gps/gps_provider.dart';
import 'package:oui_spy/core/ignore_list_state.dart';
import 'package:oui_spy/core/node_filters.dart';
import 'package:oui_spy/core/models/detection.dart';
import 'package:oui_spy/core/node_watch.dart';
import 'package:oui_spy/core/atak/atak_connector.dart';
import 'package:oui_spy/core/models/engine.dart';
import 'package:oui_spy/core/radio_classifier.dart';
import 'package:oui_spy/core/zigbee.dart';
import 'package:oui_spy/core/notifications/live_activity_service.dart';
import 'package:oui_spy/core/notifications/notification_service.dart';
import 'package:oui_spy/core/node_channel_plan.dart';

class AppState extends ChangeNotifier {
  AppState(this._ble, this._gps, this._ignoreList, this._geofenceFilter, this._notificationService, this._liveActivity) {
    _init();
  }

  final BleManager _ble;
  final GpsProvider _gps;
  final IgnoreListState _ignoreList;
  final GeofenceFilter _geofenceFilter;
  final NotificationService _notificationService;
  final LiveActivityService _liveActivity;
  final List<StreamSubscription<dynamic>> _subs = [];

  Timer? _notifyTimer;
  bool _notifyPending = false;

  void _scheduleNotify() {
    if (_notifyPending) return;
    _notifyPending = true;
    _notifyTimer = Timer(const Duration(milliseconds: 16), () {
      _notifyPending = false;
      notifyListeners();
    });
  }

  // Connection
  NodeConnectionState connectionState = NodeConnectionState.disconnected;
  bool get isConnected => connectionState == NodeConnectionState.ready;
  bool get isManagerConnected => isConnected && _ble.isManagerConnected;
  String nodeId = '';

  // Engine states
  int availableEngines = 0;
  int activeEngines = 0;
  List<EngineState> engineStates = List.filled(Engine.values.length, EngineState.disabled);

  // Per-engine radio config: 0x01=WiFi, 0x02=BLE, 0x03=both
  final Map<Engine, int> engineRadio = {
    Engine.detector: 0x03,
    Engine.foxhunter: 0x03,
    Engine.wardrive: 0x03,
    Engine.skySpy: 0x03,
  };

  void setEngineRadio(Engine engine, int radio) {
    engineRadio[engine] = radio;
    if (isEngineActive(engine)) {
      _ble.sendEngineConfig(engine, Uint8List.fromList([radio]));
    }
    notifyListeners();
  }

  // Session timing
  DateTime? sessionStartTime;
  Duration get sessionUptime =>
      sessionStartTime != null ? DateTime.now().difference(sessionStartTime!) : Duration.zero;

  // Detection counts per engine — unique MACs, not raw event count
  final Map<Engine, Set<String>> _uniqueMacsPerEngine = {};
  int get totalDetections => Engine.values.fold(0, (a, e) => a + countForEngine(e));

  bool _recordUniqueMac(Engine engine, String mac) =>
      _uniqueMacsPerEngine.putIfAbsent(engine, () => <String>{}).add(mac);

  // Per-engine last detection time
  final Map<Engine, DateTime> lastDetectionTime = {};

  // Per-engine detection rate (unique devices seen in last 60s)
  final Map<Engine, Map<String, DateTime>> _recentSeen = {};
  int detectionRate(Engine engine) {
    final seen = _recentSeen[engine];
    if (seen == null || seen.isEmpty) return 0;
    final cutoff = DateTime.now().subtract(const Duration(seconds: 60));
    seen.removeWhere((_, t) => t.isBefore(cutoff));
    return seen.length;
  }

  int get totalRate {
    int sum = 0;
    for (final engine in Engine.values) {
      sum += detectionRate(engine);
    }
    return sum;
  }

  // Recent detections ring buffer (feed), deduped by MAC+engine
  final List<Detection> recentDetections = [];

  static const int _maxTrackPoints = 500;
  final Map<String, List<LatLng>> _droneTracks = {};
  final Map<String, List<LatLng>> _pilotTracks = {};
  List<LatLng>? droneTrack(String mac) => _droneTracks[mac];
  List<LatLng>? pilotTrack(String mac) => _pilotTracks[mac];

  final Map<String, ({LatLng point, DateTime first, DateTime last, bool up})> _droneHomes = {};
  void Function(DroneReport report)? onDroneReport;

  /// Where this phone was when the current flight of [key] was first heard.
  LatLng? droneHome(String key) => _droneHomes[key]?.point;
  final Map<String, int> _dedupeIndex = {}; // "mac|engine" → index in list
  static const int maxRecentDetections = 500;

  // Foxhunter
  int foxhunterRssi = -100;
  int foxhunterIntervalMs = 3000;
  DateTime? foxhunterRssiAt;
  String? foxhunterTarget;
  String? foxhunterTargetNodeId;

  int foxhunterChannel = 0;

  final Map<String, FindItHeard> _targetHeard = {};

  /// Each node's latest signal from the hunted device, by node id.
  Map<String, FindItHeard> get foxhunterHeardBy => _targetHeard;

  void _noteTargetHeard(Detection det) {
    final target = foxhunterTarget;
    if (target == null || det.macAddress.toUpperCase() != target.toUpperCase()) return;
    final node = det.sourceNodeId.isNotEmpty ? det.sourceNodeId : det.nodeId;
    _targetHeard[node] = (rssi: det.rssi, at: DateTime.now());
  }

  /// The hunted device's strongest fresh signal and the node that hears it best.
  FindItReading? foxhunterReading([DateTime? now]) => pickFindItReading(
        boardRssi: foxhunterRssi,
        boardIntervalMs: foxhunterIntervalMs,
        boardAt: foxhunterRssiAt,
        boardNodeId: foxhuntViaPhone
            ? BleManager.phoneNodeId
            : (foxhunterTargetNodeId ?? nodeId),
        heard: _targetHeard,
        now: now ?? DateTime.now(),
      );

  bool _foxFromPhone = false;

  void setFoxhunterTarget(String mac, {int channel = 0, String? nodeId, bool fromPhone = false}) {
    _foxFromPhone = fromPhone;
    if (foxhunterTarget?.toUpperCase() != mac.toUpperCase()) {
      _targetHeard.clear();
      foxhunterRssiAt = null;
    }
    final effective = nodeId
        ?? foxhunterTargetNodeId
        ?? (isManagerConnected && knownNodes.isNotEmpty
            ? knownNodes.first
            : null);
    foxhunterTarget = mac;
    foxhunterChannel = channel;
    foxhunterTargetNodeId = effective;
    if (!foxhuntViaPhone) {
      if (!isEngineActive(Engine.foxhunter)) {
        _ble.enableEngine(
          Engine.foxhunter,
          radio: engineRadio[Engine.foxhunter] ?? 0x03,
          targetNodeId: effective,
        );
      }
      _ble.setFoxhunterTarget(mac, channel: channel, nodeId: effective);
    }
    _liveActivity.update(
      primaryMode: 'foxhunter',
      allowStart: true,
      uniqueCount: totalDetections,
      targetMac: mac,
      rssi: foxhunterRssi,
      intervalMs: foxhunterIntervalMs,
    );
    notifyListeners();
  }

  void setFoxhunterTargetNode(String? nodeId) {
    if (foxhunterTargetNodeId == nodeId) return;
    if (foxhuntViaPhone) {
      foxhunterTargetNodeId = nodeId;
      notifyListeners();
      return;
    }
    final wasActive = foxhunterTarget != null && isEngineActive(Engine.foxhunter);
    if (wasActive && foxhunterTargetNodeId != null) {
      _ble.disableEngine(Engine.foxhunter, targetNodeId: foxhunterTargetNodeId);
    }
    foxhunterTargetNodeId = nodeId;
    if (wasActive && foxhunterTarget != null) {
      _ble.enableEngine(
        Engine.foxhunter,
        radio: engineRadio[Engine.foxhunter] ?? 0x03,
        targetNodeId: nodeId,
      );
      _ble.setFoxhunterTarget(foxhunterTarget!,
          channel: foxhunterChannel, nodeId: nodeId);
    }
    notifyListeners();
  }

  void endFoxhuntLiveActivity() {
    if (_liveActivity.isActive && _liveActivity.activeMode == 'foxhunter') {
      _liveActivity.end();
    }
  }

  void clearFoxhunterTarget() {
    final nodeId = foxhunterTargetNodeId;
    _foxFromPhone = false;
    foxhunterTarget = null;
    foxhunterChannel = 0;
    foxhunterTargetNodeId = null;
    foxhunterRssi = -100;
    foxhunterIntervalMs = 3000;
    foxhunterRssiAt = null;
    _targetHeard.clear();
    _ble.disableEngine(Engine.foxhunter, targetNodeId: nodeId);
    endFoxhuntLiveActivity();
    notifyListeners();
  }

  // Mesh
  bool meshEnabled = false;
  bool meshEncryption = true;
  int meshPeerCount = 0;
  int meshConnectedPeers = 0;
  int meshRxCount = 0;
  int meshTxCount = 0;
  int? meshKeyFailures;
  Future<int> Function(Detection det)? onAccepted;
  Uint8List? _meshKey;
  Uint8List? get meshKey => _meshKey;
  String get meshKeyFingerprint {
    final k = _meshKey;
    if (k == null || k.length < 4) return '';
    return k
        .take(4)
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join()
        .toUpperCase();
  }

  Set<String> get meshSourceNodes {
    final nodes = <String>{};
    for (final d in recentDetections) {
      if (d.sourceNodeId.isNotEmpty) nodes.add(d.sourceNodeId);
    }
    return nodes;
  }

  Map<String, int> get detectionsPerSourceNode {
    final m = <String, int>{};
    final selfBucket = nodeId.isNotEmpty ? nodeId : 'LOCAL';
    for (final d in recentDetections) {
      final k = d.sourceNodeId.isEmpty ? selfBucket : d.sourceNodeId;
      m[k] = (m[k] ?? 0) + 1;
    }
    return m;
  }

  static String canonicalNodeId(String raw) {
    if (raw.isEmpty) return '';
    if (raw == 'LOCAL') return 'LOCAL';
    var s = raw.toUpperCase();
    const pfx = 'OUISPY-';
    if (s.startsWith(pfx)) s = s.substring(pfx.length);
    if (s.length < 4) return '';
    s = s.substring(s.length - 4);
    final ok = RegExp(r'^[0-9A-F]{4}$').hasMatch(s);
    return ok ? s : '';
  }

  String labelForNode(String id) {
    if (id == BleManager.phoneNodeId) return 'PHONE';
    if (BleManager.isUsbWifiNode(id)) {
      return id == BleManager.usbWifiNodeId ? 'USB WIFI' : 'USB ${id.substring(BleManager.usbWifiNodeId.length + 1)}';
    }
    if (BleManager.isUsbBleNode(id)) {
      return id == BleManager.usbBleNodeId ? 'USB-BLE' : 'USB-BLE ${id.substring(BleManager.usbBleNodeId.length + 1)}';
    }
    final canon = canonicalNodeId(id);
    final stored = _nodeLabels[canon];
    if (stored != null && stored.isNotEmpty) return stored;
    if (canon.isEmpty || id == 'LOCAL') return 'LOCAL';
    final auto = _nodeAutoNames[canon];
    if (auto != null) return 'OUISPY-$auto';
    return 'OUISPY-$canon';
  }

  static String? chipCode(String board) => switch (board) {
        'xiao_c5' || 'tdongle_c5' => 'C5',
        'xiao_c3' => 'C3',
        'xiao_s3' || 's3_devkitc' || 'tdongle_s3' => 'S3',
        'stickc' || 'stickc_plus' || 'stickc_plus2' || 'wroom' => '32',
        _ => null,
      };

  static String nextAutoName(String code, Iterable<String> taken) {
    var n = 0;
    for (final v in taken) {
      if (v.length != code.length + 2 || !v.startsWith(code)) continue;
      final k = int.tryParse(v.substring(code.length));
      if (k != null && k > n) n = k;
    }
    return '$code${(n + 1).toString().padLeft(2, '0')}';
  }

  void _assignAutoName(String canon, String board) {
    if (!_autoNamesLoaded || canon.isEmpty || canon == 'LOCAL' || _nodeAutoNames.containsKey(canon)) return;
    final code = chipCode(board);
    if (code == null) return;
    _nodeAutoNames[canon] = nextAutoName(code, _nodeAutoNames.values);
    SharedPreferences.getInstance().then((p) => p.setStringList(
          'nodeAutoNames',
          _nodeAutoNames.entries.map((e) => '${e.key}=${e.value}').toList(),
        ));
  }

  final Map<String, String> _nodeAutoNames = {};
  bool _autoNamesLoaded = false;
  final Map<String, String> _nodeLabels = {};
  final Set<String> _seenNodes = {};
  final Map<String, int> _nodeLastSeenMs = {};
  final Map<String, int> _nodeFwVersion = {};
  final Map<String, String> _nodeBoard = {};
  String? nodeBoard(String id) => _nodeBoard[canonicalNodeId(id)];
  final Map<String, int> _nodeTempC = {};
  int? nodeTempC(String id) => _nodeTempC[canonicalNodeId(id)];
  List<MeshSignalRow> _meshSignal = const [];
  List<MeshSignalRow> get meshSignal => _meshSignal;
  MeshChannelStatus? _meshChannel;

  /// The manager's channel and latest channel change; null until a manager that reports it is connected.
  MeshChannelStatus? get meshChannelStatus => _meshChannel;

  /// The channel the mesh is on, 1 until the manager reports it.
  int get meshChannel => _meshChannel?.current ?? 1;
  MeshFilterPush? _filterPush;
  MeshFilterPush? get filterPush => _filterPush;
  int get filterPushSeq => _filterPush?.seq ?? 0;

  MeshFilterOp? _filterOp;
  MeshFilterOp? get filterOp => _filterOp;
  int get filterOpSeq => _filterOp?.seq ?? 0;
  final Map<String, NodeFilterReport> _nodeFilterReports = {};

  /// The newest filter list a node sent; null before a read.
  NodeFilterReport? nodeFilterReport(String id) => _nodeFilterReports[canonicalNodeId(id)];

  void ingestNodeFilterFrame(NodeFilterFrame f) {
    final id = canonicalNodeId(f.id);
    if (id.isEmpty) return;
    var r = _nodeFilterReports[id];
    if (r == null || r.seq != f.seq || r.pages != f.pages) {
      r = NodeFilterReport(id, f.seq, f.pages);
      _nodeFilterReports[id] = r;
    }
    if (r.add(f)) notifyListeners();
  }

  /// Completes with the first filter edit newer than [afterSeq] once every expected node has answered,
  /// or with whatever has answered when [timeout] passes; null if none arrived.
  Future<MeshFilterOp?> waitForFilterOp(int afterSeq, {Duration timeout = const Duration(seconds: 10)}) {
    final done = Completer<MeshFilterOp?>();
    Timer? timer;
    late void Function() check;
    void finish(MeshFilterOp? v) {
      if (done.isCompleted) return;
      removeListener(check);
      timer?.cancel();
      done.complete(v);
    }

    MeshFilterOp? newer() => _filterOp != null && _filterOp!.seq != afterSeq ? _filterOp : null;
    check = () {
      final p = newer();
      if (p != null && p.results.length >= p.expected) finish(p);
    };
    addListener(check);
    timer = Timer(timeout, () => finish(newer()));
    check();
    return done.future;
  }

  /// Completes once [id]'s filter list for edit [seq] has every page, or with what arrived when [timeout] passes.
  Future<NodeFilterReport?> waitForNodeFilterReport(String id, int seq,
      {Duration timeout = const Duration(seconds: 8)}) {
    final done = Completer<NodeFilterReport?>();
    Timer? timer;
    late void Function() check;
    NodeFilterReport? have() {
      final r = nodeFilterReport(id);
      return r != null && r.seq == seq ? r : null;
    }

    void finish(NodeFilterReport? v) {
      if (done.isCompleted) return;
      removeListener(check);
      timer?.cancel();
      done.complete(v);
    }

    check = () {
      final r = have();
      if (r != null && r.complete) finish(r);
    };
    addListener(check);
    timer = Timer(timeout, () => finish(have()));
    check();
    return done.future;
  }

  /// A node's answer to the latest filter edit; null when it has not answered it.
  NodeFilterResult? nodeFilterOpResult(String id) {
    final canon = canonicalNodeId(id);
    for (final r in _filterOp?.results ?? const <NodeFilterResult>[]) {
      if (canonicalNodeId(r.id) == canon) return r;
    }
    return null;
  }

  MeshFilterResult? nodeFilterResult(String id) {
    final canon = canonicalNodeId(id);
    for (final r in _filterPush?.results ?? const <MeshFilterResult>[]) {
      if (canonicalNodeId(r.id) == canon) return r;
    }
    return null;
  }

  /// Completes with the first detector-list push newer than [afterSeq] once every expected node has
  /// answered, or with whatever has answered when [timeout] passes; null if none arrived.
  Future<MeshFilterPush?> waitForFilterPush(int afterSeq, {Duration timeout = const Duration(seconds: 10)}) {
    final done = Completer<MeshFilterPush?>();
    Timer? timer;
    late void Function() check;
    void finish(MeshFilterPush? v) {
      if (done.isCompleted) return;
      removeListener(check);
      timer?.cancel();
      done.complete(v);
    }

    MeshFilterPush? newer() => _filterPush != null && _filterPush!.seq != afterSeq ? _filterPush : null;
    check = () {
      final p = newer();
      if (p != null && p.results.length >= p.expected) finish(p);
    };
    addListener(check);
    timer = Timer(timeout, () => finish(newer()));
    check();
    return done.future;
  }

  final Map<String, ({MeshNodeDetail detail, int readAtMs})> _nodeDetail = {};
  final Map<String, ({MeshNodeGps gps, int fixAtMs})> _nodeGps = {};

  /// The node's latest hardware GPS fix reported over the mesh, with age brought up to now; null if none.
  MeshNodeGps? nodeGps(String id) {
    final e = _nodeGps[canonicalNodeId(id)];
    if (e == null) return null;
    final age = (DateTime.now().millisecondsSinceEpoch - e.fixAtMs) ~/ 1000;
    final g = e.gps;
    return (
      id: g.id,
      latitude: g.latitude,
      longitude: g.longitude,
      altitude: g.altitude,
      accuracy: g.accuracy,
      satellites: g.satellites,
      ageS: age < 0 ? 0 : age,
    );
  }

  /// All remote mesh nodes currently reporting a live hardware GPS fix, keyed by canonical node ID.
  Map<String, MeshNodeGps> get nodeGpsPositions {
    if (_nodeGps.isEmpty) return const {};
    final now = DateTime.now().millisecondsSinceEpoch;
    return {
      for (final e in _nodeGps.entries)
        e.key: (
          id: e.value.gps.id,
          latitude: e.value.gps.latitude,
          longitude: e.value.gps.longitude,
          altitude: e.value.gps.altitude,
          accuracy: e.value.gps.accuracy,
          satellites: e.value.gps.satellites,
          ageS: ((now - e.value.fixAtMs) ~/ 1000).clamp(0, 86400),
        ),
    };
  }

  /// The node's last status answer, with its uptime and age brought up to now; null before a read.
  MeshNodeDetail? nodeDetail(String id) {
    final e = _nodeDetail[canonicalNodeId(id)];
    if (e == null) return null;
    final age = (DateTime.now().millisecondsSinceEpoch - e.readAtMs) ~/ 1000;
    final d = e.detail;
    return (
      id: d.id,
      fwVersion: d.fwVersion,
      board: d.board,
      uptimeS: d.uptimeS + age,
      filterMacs: d.filterMacs,
      filterUuids: d.filterUuids,
      peerCount: d.peerCount,
      ageS: age < 0 ? 0 : age,
    );
  }
  Set<String> get liveNodeBoards => {
        for (final id in _meshLiveNodeIds)
          if (!_meshManagerNodeIds.contains(id)) _nodeBoard[id] ?? '',
      };
  bool get meshHas802154 =>
      isManagerConnected &&
      liveKnownNodes.any((id) => !_meshManagerNodeIds.contains(id) && boardHas802154(_nodeBoard[id] ?? ''));
  late final NodeWatch _nodeWatch = NodeWatch(
    onDown: (id) => _notificationService.onNodeDown(labelForNode(id)),
    onUp: (id) => _notificationService.onNodeUp(labelForNode(id)),
  );
  Set<String> get meshLiveNodes => Set.unmodifiable(_meshLiveNodeIds);
  final Set<String> _meshLiveNodeIds = {};
  final Set<String> _meshManagerNodeIds = {};
  bool isManagerNode(String id) =>
      _meshManagerNodeIds.contains(canonicalNodeId(id));

  String? nodeFwVersion(String id) {
    final v = _nodeFwVersion[canonicalNodeId(id)];
    if (v == null || v == 0) return null;
    return '${(v >> 16) & 0xFF}.${(v >> 8) & 0xFF}.${v & 0xFF}';
  }
  static const int _seenNodeTtlMs = 7 * 24 * 60 * 60 * 1000;
  static const int _liveNodeTtlMs = 30 * 1000;
  final Map<String, int> _nodeWardriveRadio = {};
  Map<String, String> get nodeLabels => Map.unmodifiable(_nodeLabels);
  Map<String, int> get nodeWardriveRadio => Map.unmodifiable(_nodeWardriveRadio);
  int wardriveRadioForNode(String id) =>
      _nodeWardriveRadio[canonicalNodeId(id)] ?? 0x03;

  Future<void> _persistNodeWardriveRadio() async {
    final p = await SharedPreferences.getInstance();
    await p.setStringList(
      'nodeWardriveRadio',
      _nodeWardriveRadio.entries.map((e) => '${e.key}=${e.value}').toList(),
    );
  }

  Future<void> _pushNodeRadioRoles() async {
    try {
      await _ble.setNodeRadioRoles(_nodeWardriveRadio);
    } on Exception catch (e) {
      DebugLog.log('AppState: setNodeRadioRoles error: $e');
    }
  }

  Future<void> setWardriveRadioForNode(String id, int mask) async {
    final canon = canonicalNodeId(id);
    final m = (mask & 0x03) == 0 ? 0x03 : (mask & 0x03);
    _nodeWardriveRadio[canon] = m;
    await _persistNodeWardriveRadio();
    await _pushNodeRadioRoles();
    notifyListeners();
  }

  bool _meshChannelSplit = false;
  final Map<String, NodeChannelPlan> _nodeChannelPlan = {};
  bool get meshChannelSplit => _meshChannelSplit;
  Map<String, NodeChannelPlan> get nodeChannelPlan => Map.unmodifiable(_nodeChannelPlan);

  Future<void> _pushNodeChannelPlan() async {
    try {
      await _ble.setNodeChannelPlan(_meshChannelSplit, _nodeChannelPlan);
    } on Exception catch (e) {
      DebugLog.log('AppState: setNodeChannelPlan error: $e');
    }
  }

  Future<void> setNodeChannelPlan({required bool split, required Map<String, NodeChannelPlan> plan}) async {
    _meshChannelSplit = split;
    _nodeChannelPlan
      ..clear()
      ..addAll({
        for (final e in plan.entries)
          if (canonicalNodeId(e.key).isNotEmpty) canonicalNodeId(e.key): e.value,
      });
    final p = await SharedPreferences.getInstance();
    await p.setBool('meshChannelSplit', split);
    await p.setStringList('nodeChannelPlan',
        _nodeChannelPlan.entries.map((e) => '${e.key}=${e.value.encode()}').toList());
    await _pushNodeChannelPlan();
    notifyListeners();
  }

  Future<void> applyNodeRadioRoles(Map<String, int> roles) async {
    roles.forEach((id, mask) {
      final canon = canonicalNodeId(id);
      if (canon.isEmpty) return;
      _nodeWardriveRadio[canon] = (mask & 0x03) == 0 ? 0x03 : (mask & 0x03);
    });
    await _persistNodeWardriveRadio();
    await _pushNodeRadioRoles();
    notifyListeners();
  }
  Set<String> get liveKnownNodes {
    final s = <String>{};
    final now = DateTime.now().millisecondsSinceEpoch;
    for (final id in _meshLiveNodeIds) {
      final last = _nodeLastSeenMs[id] ?? 0;
      if ((now - last) <= _liveNodeTtlMs) s.add(id);
    }
    final selfCanon = canonicalNodeId(nodeId);
    if (isConnected && selfCanon.isNotEmpty && selfCanon != 'LOCAL') {
      s.add(selfCanon);
    }
    return s;
  }

  Set<String> get knownNodes {
    final s = <String>{};
    for (final k in detectionsPerSourceNode.keys) {
      final c = canonicalNodeId(k);
      if (c.isNotEmpty && c != 'LOCAL') s.add(c);
    }
    for (final k in _nodeLabels.keys) {
      if (k.isNotEmpty && k != 'LOCAL') s.add(k);
    }
    s.addAll(_seenNodes);
    final selfCanon = canonicalNodeId(nodeId);
    if (selfCanon.isNotEmpty && selfCanon != 'LOCAL') s.add(selfCanon);
    s.remove('LOCAL');
    return s;
  }
  void _recordSeenNode(String id) {
    final canon = canonicalNodeId(id);
    if (canon.isEmpty || canon == 'LOCAL') return;
    final added = _seenNodes.add(canon);
    _nodeLastSeenMs[canon] = DateTime.now().millisecondsSinceEpoch;
    if (added) {
      _persistSeenNodes();
      notifyListeners();
    }
  }

  void _persistSeenNodes() {
    SharedPreferences.getInstance().then((p) {
      p.setStringList('seenNodes', _seenNodes.toList());
      p.setStringList('nodeLastSeenMs',
          _nodeLastSeenMs.entries.map((e) => '${e.key}=${e.value}').toList());
    });
  }

  void _evictStaleSeenNodes() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final stale = <String>[];
    for (final id in _seenNodes) {
      final last = _nodeLastSeenMs[id] ?? 0;
      if (last == 0 || (now - last) > _seenNodeTtlMs) stale.add(id);
    }
    if (stale.isEmpty) return;
    for (final id in stale) {
      if (_nodeLabels.containsKey(id)) continue;
      _seenNodes.remove(id);
      _nodeLastSeenMs.remove(id);
    }
    _persistSeenNodes();
  }
  void forgetNode(String id) {
    final canon = canonicalNodeId(id);
    if (canon.isEmpty) return;
    var changed = false;
    if (_seenNodes.remove(canon)) changed = true;
    if (_nodeLabels.remove(canon) != null) changed = true;
    if (!changed) return;
    SharedPreferences.getInstance().then((p) {
      p.setStringList('seenNodes', _seenNodes.toList());
      p.setStringList(
        'nodeLabels',
        _nodeLabels.entries.map((e) => '${e.key}=${e.value}').toList(),
      );
    });
    notifyListeners();
  }
  void setNodeLabel(String id, String label) {
    final canon = canonicalNodeId(id);
    if (canon.isEmpty) return;
    if (label.isEmpty) {
      _nodeLabels.remove(canon);
    } else {
      _nodeLabels[canon] = label;
    }
    SharedPreferences.getInstance().then((p) {
      final entries = _nodeLabels.entries
          .map((e) => '${e.key}=${e.value}')
          .toList();
      p.setStringList('nodeLabels', entries);
    });
    notifyListeners();
  }

  void _loadNodeLabels(SharedPreferences p) {
    bool migrated = false;
    final entries = p.getStringList('nodeLabels') ?? const [];
    for (final e in entries) {
      final i = e.indexOf('=');
      if (i <= 0) continue;
      final rawKey = e.substring(0, i);
      final label = e.substring(i + 1);
      final canon = canonicalNodeId(rawKey);
      if (canon.isEmpty) { migrated = true; continue; }
      if (canon != rawKey) migrated = true;
      _nodeLabels[canon] = label;
    }
    for (final e in p.getStringList('nodeAutoNames') ?? const []) {
      final i = e.indexOf('=');
      if (i <= 0) continue;
      final canon = canonicalNodeId(e.substring(0, i));
      if (canon.isNotEmpty) _nodeAutoNames[canon] = e.substring(i + 1);
    }
    _autoNamesLoaded = true;
    _nodeBoard.forEach(_assignAutoName);
    if (connectionState == NodeConnectionState.ready) _assignAutoName(nodeId, _ble.board);
    for (final raw in p.getStringList('seenNodes') ?? const []) {
      final canon = canonicalNodeId(raw);
      if (canon.isEmpty || canon == 'LOCAL') { migrated = true; continue; }
      if (canon != raw) migrated = true;
      _seenNodes.add(canon);
    }
    for (final e in p.getStringList('nodeLastSeenMs') ?? const []) {
      final i = e.indexOf('=');
      if (i <= 0) continue;
      final canon = canonicalNodeId(e.substring(0, i));
      final ts = int.tryParse(e.substring(i + 1));
      if (canon.isEmpty || ts == null) continue;
      _nodeLastSeenMs[canon] = ts;
    }
    _evictStaleSeenNodes();
    for (final e in p.getStringList('nodeWardriveRadio') ?? const []) {
      final i = e.indexOf('=');
      if (i <= 0) continue;
      final rawKey = e.substring(0, i);
      final canon = canonicalNodeId(rawKey);
      if (canon.isEmpty) { migrated = true; continue; }
      if (canon != rawKey) migrated = true;
      final v = int.tryParse(e.substring(i + 1));
      if (v != null) _nodeWardriveRadio[canon] = v;
    }
    _meshChannelSplit = p.getBool('meshChannelSplit') ?? false;
    for (final e in p.getStringList('nodeChannelPlan') ?? const []) {
      final i = e.indexOf('=');
      if (i <= 0) continue;
      final canon = canonicalNodeId(e.substring(0, i));
      final plan = NodeChannelPlan.decode(e.substring(i + 1));
      if (canon.isNotEmpty && plan != null) _nodeChannelPlan[canon] = plan;
    }
    if (migrated) {
      p.setStringList('seenNodes', _seenNodes.toList());
      p.setStringList('nodeLabels',
          _nodeLabels.entries.map((e) => '${e.key}=${e.value}').toList());
      p.setStringList('nodeWardriveRadio',
          _nodeWardriveRadio.entries.map((e) => '${e.key}=${e.value}').toList());
      DebugLog.log('AppState: migrated node-id storage to canonical form');
    }
  }

  void _init() {
    SharedPreferences.getInstance().then((p) {
      _loadNodeLabels(p);
      notifyListeners();
    });
    loadMeshKey().then((_) {
      if (_meshKey != null) notifyListeners();
    });
    // Connection state
    connectionState = _ble.currentConnectionState;

    _subs.add(_ble.connectionState.listen((state) {
      connectionState = state;
      if (state == NodeConnectionState.ready) {
        if (_phoneEngines.isNotEmpty) {
          DebugLog.log('ENGINE: board connected, phone engines handed back: ${_phoneEngines.map((e) => e.name).join(',')}');
          _phoneEngines.clear();
        }
        nodeId = canonicalNodeId(_ble.nodeId);
        _assignAutoName(nodeId, _ble.board);
        if (nodeId.isNotEmpty) _recordSeenNode(nodeId);
        sessionStartTime = DateTime.now();
        _ble.setIgnoreList(_ignoreList.serializeForFirmware());
        _readBoardMeshMode();
        _gps.start().catchError((e) {
          DebugLog.log('GPS: start failed from BLE connect: $e');
          return false;
        });
        if (_nodeWardriveRadio.isNotEmpty) {
          DebugLog.log('AppState: connection ready — pushing saved node radio roles');
          _pushNodeRadioRoles();
        }
        if (_ble.isManagerConnected) _pushNodeChannelPlan();
      }
      if (state == NodeConnectionState.disconnected ||
          state == NodeConnectionState.reconnecting) {
        _nodeWatch.reset();
        // Reset engine UI to all-disabled — firmware state unknown until next read
        activeEngines = 0;
        engineStates = List.filled(Engine.values.length, EngineState.disabled);
        sessionStartTime = null;
      }
      if (state == NodeConnectionState.disconnected) {
        _filterPush = null;
        _filterOp = null;
        _nodeFilterReports.clear();
        _meshSignal = const [];
        _meshChannel = null;
        _nodeDetail.clear();
        _nodeGps.clear();
      }
      notifyListeners();
    }));

    // Engine states
    _subs.add(_ble.engineStates.listen((status) {
      availableEngines = status.available;
      activeEngines = status.active;
      engineStates = List.from(status.states);
      while (engineStates.length < Engine.values.length) {
        engineStates.add(EngineState.disabled);
      }
      notifyListeners();
    }));

    // Detections — track unique MACs per engine + deduplicated ring buffer
    _subs.add(_ble.detections.listen((det) {
      final isBle = det.isBleDetection;
      if (_ignoreList.shouldSuppress(
        mac: det.macAddress,
        ssid: det.ssid.isNotEmpty ? det.ssid : det.deviceName,
        isBle: isBle,
      )) {
        return;
      }
      if (det.sourceNodeId.isNotEmpty) _recordSeenNode(det.sourceNodeId);
      if (_geofenceFilter.isExcludedNullable(det.latitude, det.longitude)) {
        return;
      }
      _recordUniqueMac(det.engine, det.macAddress);
      lastDetectionTime[det.engine] = DateTime.now();
      (_recentSeen[det.engine] ??= {})[det.macAddress] = DateTime.now();
      _noteTargetHeard(det);
      _upsertDetection(det);
      _recordDroneTrack(det);
      onAccepted?.call(det);

      _notificationService.onDetection(det);

      _scheduleNotify();
    }));

    _subs.add(_ble.importedDetections.listen(_ingestOfflineDetection));
    _subs.add(_ble.awayLiveDetections.listen(_ingestOfflineDetection));

    // Foxhunter RSSI
    _subs.add(_ble.foxhunterRssi.listen((data) {
      final previousRssi = foxhunterRssi;
      foxhunterRssi = data.rssi;
      foxhunterIntervalMs = data.intervalMs;
      foxhunterRssiAt = DateTime.now();

      if (foxhunterTarget != null) {
        _notificationService.onFoxhuntProximity(
          mac: foxhunterTarget!,
          rssi: data.rssi,
          previousRssi: previousRssi,
        );
        _liveActivity.update(
          primaryMode: 'foxhunter',
          allowStart: true,
          uniqueCount: totalDetections,
          targetMac: foxhunterTarget!,
          rssi: data.rssi,
          intervalMs: data.intervalMs,
        );
      }

      notifyListeners();
    }));

    _subs.add(_ble.nodeFilterFrames.listen(ingestNodeFilterFrame));

    _subs.add(_ble.meshStatusUpdates.listen((data) {
      meshEnabled = data.enabled;
      meshPeerCount = data.peerCount;
      meshConnectedPeers = data.connectedPeers;
      meshRxCount = data.rxCount;
      meshTxCount = data.txCount;
      meshKeyFailures = data.keyFailures;
      final now = DateTime.now().millisecondsSinceEpoch;
      final live = <String>{};
      final managers = <String>{};
      for (final entry in data.liveNodes) {
        final canon = canonicalNodeId(entry.id);
        if (canon.isEmpty) continue;
        live.add(canon);
        if (entry.role == 1) managers.add(canon);
        _nodeLastSeenMs[canon] = now;
        if (entry.fwVersion != 0) _nodeFwVersion[canon] = entry.fwVersion;
        if (entry.board.isNotEmpty) {
          _nodeBoard[canon] = entry.board;
          _assignAutoName(canon, entry.board);
        }
        final tempC = entry.tempC;
        if (tempC != null) _nodeTempC[canon] = tempC;
      }
      if (data.filterPush != null) _filterPush = data.filterPush;
      if (data.filterOp != null) _filterOp = data.filterOp;
      _meshSignal = data.signal;
      if (data.channel != null) _meshChannel = data.channel;
      for (final d in data.details) {
        final canon = canonicalNodeId(d.id);
        if (canon.isEmpty) continue;
        final readAt = now - d.ageS * 1000;
        final prev = _nodeDetail[canon];
        _nodeDetail[canon] = (
          detail: d,
          readAtMs: prev != null && prev.detail.uptimeS == d.uptimeS && prev.readAtMs < readAt ? prev.readAtMs : readAt,
        );
      }
      _nodeGps.clear();
      for (final g in data.nodeGps) {
        final canon = canonicalNodeId(g.id);
        if (canon.isEmpty) continue;
        _nodeGps[canon] = (gps: g, fixAtMs: now - g.ageS * 1000);
      }
      _meshLiveNodeIds
        ..clear()
        ..addAll(live);
      _nodeWatch.update(live);
      _meshManagerNodeIds
        ..clear()
        ..addAll(managers);
      notifyListeners();
    }));

    DebugLog.log('AppState: initialized');
  }

  final Set<Engine> _phoneEngines = {};
  Set<Engine> get phoneEngines => isConnected ? const {} : Set.unmodifiable(_phoneEngines);

  void setPhoneEngine(Engine engine, bool on) {
    final changed = on ? _phoneEngines.add(engine) : _phoneEngines.remove(engine);
    if (!changed) return;
    DebugLog.log('ENGINE: phone ${engine.name} -> $on (phone engines: ${_phoneEngines.map((e) => e.name).join(',')})');
    notifyListeners();
  }

  bool isEngineActive(Engine engine) {
    if (engine == Engine.foxhunter && foxhuntViaPhone) return true;
    if (phoneEngines.contains(engine)) return true;
    return (activeEngines & engine.bitmask) != 0;
  }

  static final _macPattern = RegExp(r'^([0-9A-Fa-f]{2}[:-]){5}[0-9A-Fa-f]{2}$');

  bool get foxhuntViaPhone {
    final target = foxhunterTarget;
    if (target == null) return false;
    return !isConnected || _foxFromPhone || !_macPattern.hasMatch(target);
  }

  EngineState getEngineState(Engine engine) {
    return engine.index < engineStates.length
        ? engineStates[engine.index]
        : EngineState.disabled;
  }

  int countForEngine(Engine engine) => _uniqueMacsPerEngine[engine]?.length ?? 0;

  List<Detection> detectionsForEngine(Engine engine) {
    final cutoff = DateTime.now().subtract(const Duration(minutes: 5));
    return recentDetections
        .where((d) => d.engine == engine && d.appTimestamp.isAfter(cutoff))
        .toList();
  }

  void clearDetectionsForEngine(Engine engine) {
    recentDetections.removeWhere((d) => d.engine == engine);
    _rebuildDedupeIndex();
    notifyListeners();
  }

  String dedupeKey(Detection d) => '${d.macAddress}|${d.engine.name}';

  String? apKeyFor(Detection d) {
    if (d.method != 'wifi_client') return null;
    final ap = _ble.clientAp[d.macAddress];
    return ap == null ? null : '$ap|${d.engine.name}';
  }

  void _ingestOfflineDetection(Detection det) {
    if (det.sourceNodeId.isNotEmpty) _recordSeenNode(det.sourceNodeId);
    _recordUniqueMac(det.engine, det.macAddress);
    lastDetectionTime[det.engine] = DateTime.now();
    _upsertDetection(det);
    _recordDroneTrack(det);
    _scheduleNotify();
  }

  void _upsertDetection(Detection det) {
    final key = dedupeKey(det);
    final existingIdx = _dedupeIndex[key];

    if (existingIdx != null && existingIdx < recentDetections.length) {
      final existing = recentDetections[existingIdx];
      WardriveExtension? mergedWardrive = det.wardrive ?? existing.wardrive;
      if (det.wardrive != null && existing.wardrive != null) {
        final newAuth = det.wardrive!.authMode;
        final oldAuth = existing.wardrive!.authMode;
        mergedWardrive = det.wardrive!.copyWith(
          authMode: newAuth > 0 ? newAuth : oldAuth,
          ssid: det.wardrive!.ssid.isNotEmpty
              ? det.wardrive!.ssid
              : existing.wardrive!.ssid,
          deviceName: det.wardrive!.deviceName.isNotEmpty
              ? det.wardrive!.deviceName
              : existing.wardrive!.deviceName,
        );
      }
      final merged = det.copyWith(
        ssid: det.ssid.isNotEmpty ? det.ssid : existing.ssid,
        count: existing.count + 1,
        rssi: det.rssi > existing.rssi ? det.rssi : existing.rssi,
        wardrive: mergedWardrive,
      );
      recentDetections.removeAt(existingIdx);
      for (final entry in _dedupeIndex.entries) {
        if (entry.value > existingIdx) {
          _dedupeIndex[entry.key] = entry.value - 1;
        }
      }
      // Insert at front
      recentDetections.insert(0, merged);
      // Update all indices (shifted right by 1)
      for (final entry in _dedupeIndex.entries) {
        if (entry.key != key) {
          _dedupeIndex[entry.key] = entry.value + 1;
        }
      }
      _dedupeIndex[key] = 0;
    } else {
      // New entry
      recentDetections.insert(0, det);
      // Shift all existing indices
      for (final entry in _dedupeIndex.entries) {
        _dedupeIndex[entry.key] = entry.value + 1;
      }
      _dedupeIndex[key] = 0;

      if (recentDetections.length > maxRecentDetections) {
        int evictIdx = recentDetections.length - 1;
        // Scan backwards for a wardrive entry to evict first
        for (int i = recentDetections.length - 1; i >= maxRecentDetections ~/ 2; i--) {
          if (recentDetections[i].engine == Engine.wardrive) {
            evictIdx = i;
            break;
          }
        }
        final removed = recentDetections.removeAt(evictIdx);
        final removedKey = dedupeKey(removed);
        _dedupeIndex.remove(removedKey);
        // Fix indices after removal
        for (final entry in _dedupeIndex.entries) {
          if (entry.value > evictIdx) {
            _dedupeIndex[entry.key] = entry.value - 1;
          }
        }
      }
    }
  }

  /// Remove a detection from the feed by its ID.
  void removeDetection(String id) {
    final idx = recentDetections.indexWhere((d) => d.id == id);
    if (idx == -1) return;
    final removed = recentDetections.removeAt(idx);
    final key = dedupeKey(removed);
    _dedupeIndex.remove(key);
    // Fix indices after removal
    for (final entry in _dedupeIndex.entries) {
      if (entry.value > idx) {
        _dedupeIndex[entry.key] = entry.value - 1;
      }
    }
    notifyListeners();
  }

  void removeDetectionGroup(Detection d) {
    final uav = d.odid?.uavId;
    final byUav = uav != null && uav.isNotEmpty;
    final macs = <String>{};
    recentDetections.removeWhere((x) {
      final match =
          byUav ? (x.odid?.uavId == uav) : (x.macAddress == d.macAddress);
      if (match) macs.add(x.macAddress);
      return match;
    });
    if (byUav) {
      _droneTracks.remove(uav);
      _pilotTracks.remove(uav);
      _droneHomes.remove(uav);
    }
    for (final m in macs) {
      _droneTracks.remove(m);
      _pilotTracks.remove(m);
      _droneHomes.remove(m);
      for (final s in _uniqueMacsPerEngine.values) {
        s.remove(m);
      }
    }
    _rebuildDedupeIndex();
    notifyListeners();
  }

  void _rebuildDedupeIndex() {
    _dedupeIndex.clear();
    for (var i = 0; i < recentDetections.length; i++) {
      _dedupeIndex[dedupeKey(recentDetections[i])] = i;
    }
  }

  Future<void> _readBoardMeshMode() async {
    try {
      final m = await _ble.readMeshConfig();
      if (m == null) return;
      meshEnabled = m.enabled;
      meshEncryption = m.encryption;
      DebugLog.log('AppState: board mesh enabled=${m.enabled} encryption=${m.encryption}');
      notifyListeners();
    } on Exception catch (e) {
      DebugLog.log('AppState: mesh config read failed: $e');
    }
  }

  Future<void> enableMesh({
    required bool encryption,
    required List<Uint8List> peerMacs,
  }) async {
    if (_meshKey == null || _meshKey!.length != 32) {
      await generateMeshKey();
    }
    meshEncryption = encryption;
    meshEnabled = true;
    await _ble.writeMeshConfig(
      enabled: true,
      encryption: encryption,
      key: _meshKey!,
      peerMacs: peerMacs,
    );
    notifyListeners();
    SharedPreferences.getInstance().then((p) => p.setBool('meshAutoEnable', true));
    DebugLog.log('AppState: mesh enabled, peers=${peerMacs.length}');
  }

  Future<void> disableMesh() async {
    meshEnabled = false;
    SharedPreferences.getInstance().then((p) => p.setBool('meshAutoEnable', false));
    await _ble.writeMeshConfig(
      enabled: false,
      encryption: false,
      key: Uint8List(32),
      peerMacs: [],
    );
    notifyListeners();
    DebugLog.log('AppState: mesh disabled');
  }

  Future<void> generateMeshKey() async {
    final rng = Random.secure();
    _meshKey = Uint8List.fromList(
      List.generate(32, (_) => rng.nextInt(256)),
    );
    const storage = FlutterSecureStorage();
    await storage.write(
      key: 'mesh_encryption_key',
      value: _meshKey!.map((b) => b.toRadixString(16).padLeft(2, '0')).join(),
    );
    DebugLog.log('AppState: new mesh key generated');
    notifyListeners();
  }

  Future<void> loadMeshKey() async {
    const storage = FlutterSecureStorage();
    final hex = await storage.read(key: 'mesh_encryption_key');
    if (hex != null && hex.length == 64) {
      _meshKey = Uint8List.fromList(
        List.generate(32, (i) => int.parse(hex.substring(i * 2, i * 2 + 2), radix: 16)),
      );
    }
  }

  List<Detection> detectionsForNode(String sourceNodeId) {
    return recentDetections.where((d) => d.sourceNodeId == sourceNodeId).toList();
  }

  void resetCounts() {
    _uniqueMacsPerEngine.clear();
    recentDetections.clear();
    _dedupeIndex.clear();
    _droneTracks.clear();
    _pilotTracks.clear();
    _droneHomes.clear();
    notifyListeners();
  }

  static String droneTrackKey(Detection d) {
    final id = d.odid?.uavId;
    return (id != null && id.isNotEmpty) ? id : d.macAddress;
  }

  void _recordDroneTrack(Detection det) {
    if (det.engine != Engine.skySpy) return;
    final o = det.odid;
    if (o == null) return;
    final key = droneTrackKey(det);
    _appendTrack(_droneTracks, key, o.droneLat, o.droneLon);
    _appendTrack(_pilotTracks, key, o.pilotLat, o.pilotLon);
    _recordDroneHome(key, det);
    onDroneReport?.call(DroneReport.fromDetection(det));
  }

  void _recordDroneHome(String key, Detection det) {
    if (!validCoord(det.latitude, det.longitude)) return;
    final prev = _droneHomes[key];
    final at = det.appTimestamp;
    final here = LatLng(det.latitude!, det.longitude!);
    final up = (det.odid?.heightAgl ?? 0) >= 10;
    final sameFlight = prev != null &&
        at.difference(prev.last).abs() <=
            (up && prev.up ? const Duration(seconds: 1500) : const Duration(seconds: 300));
    _droneHomes[key] = (
      point: sameFlight ? prev.point : here,
      first: sameFlight ? prev.first : at,
      last: at,
      up: up,
    );
  }

  void _appendTrack(
      Map<String, List<LatLng>> tracks, String mac, double? lat, double? lon) {
    if (lat == null || lon == null) return;
    if (lat == 0 && lon == 0) return;
    if (lat.isNaN || lon.isNaN) return;
    if (lat.abs() > 90 || lon.abs() > 180) return;
    final track = tracks.putIfAbsent(mac, () => <LatLng>[]);
    if (track.isNotEmpty) {
      final last = track.last;
      if ((last.latitude - lat).abs() < 1e-6 &&
          (last.longitude - lon).abs() < 1e-6) {
        return;
      }
    }
    track.add(LatLng(lat, lon));
    if (track.length > _maxTrackPoints) {
      track.removeRange(0, track.length - _maxTrackPoints);
    }
  }

  @override
  void dispose() {
    _nodeWatch.reset();
    _notifyTimer?.cancel();
    for (final sub in _subs) {
      sub.cancel();
    }
    super.dispose();
  }
}

final appStateProvider = ChangeNotifierProvider<AppState>((ref) {
  final ble = ref.watch(bleManagerProvider);
  final gps = ref.watch(gpsProvider);
  final allowlist = ref.read(ignoreListProvider);
  final geofence = ref.read(geofenceFilterProvider);
  final notif = ref.read(notificationServiceProvider);
  final liveActivity = ref.watch(liveActivityServiceProvider);
  final atak = ref.read(atakConnectorProvider.notifier);
  final droneLog = ref.read(droneLogProvider);
  final app = AppState(ble, gps, allowlist, geofence, notif, liveActivity)
    ..onAccepted = atak.send
    ..onDroneReport = droneLog.add;
  ble.phoneFlockWifiOn = () => app.phoneEngines.contains(Engine.flockWifi);
  ble.phoneDetectorOn = () => app.phoneEngines.contains(Engine.detector);
  return app;
});
