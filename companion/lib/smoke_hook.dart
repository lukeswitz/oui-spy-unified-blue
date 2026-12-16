// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/ble/ble_protocol.dart';
import 'package:oui_spy/core/ble/gatt_uuids.dart';
import 'package:oui_spy/core/link/link_characteristic.dart';
import 'package:flutter_blue_plus/flutter_blue_plus.dart' show Guid;
import 'package:oui_spy/core/gps/gps_provider.dart';
import 'package:oui_spy/core/link/sdr.dart';
import 'package:oui_spy/core/models/engine.dart';
import 'package:oui_spy/core/ota/mesh_firmware.dart';
import 'package:oui_spy/core/ota/mesh_fw_protocol.dart';
import 'package:oui_spy/core/ota/ota_service.dart';
import 'package:oui_spy/core/wardrive_state.dart';
import 'package:oui_spy/core/watch_alert_log.dart';
import 'package:oui_spy/core/wdgwars/wdgwars_api.dart';
import 'package:oui_spy/core/wdgwars/wdgwars_provider.dart';
import 'package:oui_spy/core/wigle/wigle_api.dart';
import 'package:oui_spy/core/wigle/wigle_provider.dart';

const _enabled = bool.fromEnvironment('SMOKE');
const _seconds = int.fromEnvironment('SMOKE_SECS', defaultValue: 40);

List<int> _mac(String mac) => [for (final h in mac.split(':')) int.parse(h, radix: 16)];

List<int> _str(String s, int len) {
  final b = List<int>.filled(len, 0);
  final u = utf8.encode(s);
  for (var i = 0; i < u.length && i < len; i++) {
    b[i] = u[i];
  }
  return b;
}

List<int> smokeFrame(Engine e, String mac, int rssi, int channel, int method, List<int> ext) {
  final ts = DateTime.now().millisecondsSinceEpoch & 0xffffffff;
  return [
    e.index,
    ..._mac(mac),
    rssi & 0xff,
    channel,
    ts & 0xff,
    (ts >> 8) & 0xff,
    (ts >> 16) & 0xff,
    (ts >> 24) & 0xff,
    method,
    ..._str('SMOKE', 5),
    ...ext,
  ];
}

List<int> _wardriveExt(String ssid, int auth, String name) => [
      ..._str(ssid, 33),
      auth,
      ..._str(name, 21),
    ];

List<int> _flockExt({required bool raven, required String fw, required int signals, required String name}) => [
      raven ? 1 : 0,
      ..._str(fw, 16),
      3,
      ..._str(name, 32),
      signals,
    ];

List<int> _detectorExt(String desc, int confidence) => [1, ..._str(desc, 32), confidence];

List<int> smokeOdidExt({
  required String uavId,
  required String opId,
  required double lat,
  required double lon,
  required double? pilotLat,
  required double? pilotLon,
  required int alt,
  required int agl,
  required int speed,
  required int heading,
  required String selfId,
}) {
  final b = ByteData(136);
  void put(int off, List<int> v) {
    for (var i = 0; i < v.length; i++) {
      b.setUint8(off + i, v[i]);
    }
  }

  put(0, _str(uavId, 21));
  put(21, _str(opId, 21));
  b.setFloat64(42, lat, Endian.little);
  b.setFloat64(50, lon, Endian.little);
  b.setInt16(58, alt, Endian.little);
  b.setInt16(60, agl, Endian.little);
  b.setInt16(62, speed, Endian.little);
  b.setInt16(64, heading, Endian.little);
  b.setFloat64(66, pilotLat ?? 0, Endian.little);
  b.setFloat64(74, pilotLon ?? 0, Endian.little);
  put(82, _str(selfId, 24));
  b.setInt16(106, alt - 2, Endian.little);
  b.setInt16(108, 1, Endian.little);
  b.setInt16(110, pilotLat == null ? 0 : alt - agl, Endian.little);
  b.setUint16(112, 1, Endian.little);
  b.setUint16(114, 50, Endian.little);
  b.setInt16(116, 120, Endian.little);
  b.setInt16(118, 0, Endian.little);
  b.setUint16(120, 1234, Endian.little);
  put(122, [2, 1, 1, pilotLat == null ? 0 : 1, 1, 1, 2, 0, 2, 10, 4, 3, 2, 1]);
  return b.buffer.asUint8List();
}

List<int> smokePhoneOdidAdv(double lat, double lon, int counter) {
  List<int> le(int v, int n) => [for (var i = 0; i < n; i++) (v >> (8 * i)) & 0xff];
  final basic = [0x02, (1 << 4) | 2, ..._str('DEMO5K6L7M8N9P', 20), 0, 0, 0];
  final loc = [
    0x12, 2 << 4, 45, 20, 0,
    ...le((lat * 1e7).round(), 4), ...le((lon * 1e7).round(), 4),
    ...le((1120 * 2), 2), ...le((1120 * 2), 2), ...le((1030 * 2), 2),
    0, 0, ...le(1234, 2), 0, 0,
  ];
  final op = [0x52, 0, ..._str('GBR-OP-DEMO0002', 20), 0, 0, 0];
  final pack = [0xF2, 0x19, 3, ...basic, ...loc, ...op];
  final data = [0x16, 0xFA, 0xFF, 0x0D, counter & 0xff, ...pack];
  return [data.length, ...data];
}

void runSmokeIfEnabled(ProviderContainer container) {
  if (!_enabled) return;
  container.read(wigleProvider).showDemoAccount('DemoDriver', WigleUserStats(
        userName: 'DemoDriver',
        rank: 18342,
        monthRank: 2210,
        discoveredWiFi: 48210,
        discoveredWiFiGps: 47995,
        discoveredBt: 12880,
        discoveredBtGps: 12604,
        discoveredCell: 312,
        totalWiFi: 61450,
        totalBt: 15320,
        totalCell: 498,
        last: '20261126-18:42:10',
        first: '20250314-09:05:51',
      ));
  container.read(wdgwarsProvider).showDemoAccount(WdgwarsUserStats(
        username: 'DemoDriver',
        wifi: 39120,
        ble: 9840,
        aircraft: 612,
        mesh: 87,
        total: 49659,
        badges: const ['First Upload', 'Night Owl', '10k Club'],
        gang: 'Demo Crew',
        rank: 412,
        dailyUsed: 1830,
        dailyRemaining: 498170,
        dailyCap: 500000,
        gangRole: 'member',
        country: 'GB',
        joined: '2025-03-14',
        recentToday: 214,
        recent7d: 3120,
        credits: 1450,
        creditsLifetime: 6200,
      ));
  _showDemoMesh(container);
  final wd = container.read(wardriveProvider);
  var started = false;
  void onWd() {
    if (started || wd.state != WardriveState.running) return;
    started = true;
    wd.removeListener(onWd);
    _inject(container);
  }

  wd.addListener(onWd);
  debugPrint('SMOKE: armed, waiting for a running session');
}

void _showDemoMesh(ProviderContainer container) {
  const fw = 0x000700;
  const nodes = [
    (id: 'A1B2', board: 'xiao_s3', temp: 41, up: 86400, macs: 12, peers: 3, fw: fw),
    (id: 'C3D4', board: 'xiao_c5', temp: 44, up: 52300, macs: 12, peers: 3, fw: fw),
    (id: 'E5F6', board: 'xiao_s3', temp: 39, up: 7200, macs: 8, peers: 2, fw: 0x000609),
  ];
  final ble = container.read(bleManagerProvider);
  final here = container.read(gpsProvider).lastPosition;
  container.read(otaServiceProvider).demoLatest = {
    'tag_name': 'v0.7.1',
    'published_at': '2026-11-30T12:00:00Z',
    'body': '',
    'assets': [
      for (final role in ['mgr', 'node'])
        {
          'name': 'oui-spy-$role-xiao_s3-v0.7.1.bin',
          'browser_download_url': 'https://example.invalid/oui-spy-$role-xiao_s3-v0.7.1.bin',
        },
    ],
  };
  ble.showDemoBoard(
    nodeId: 'OUISPY-0A0B',
    board: 'xiao_s3',
    role: 'mgr',
    hardwareConfig: _DemoCharacteristic(GattUuids.hardwareConfig, const [1, 1, 50, 100, 0, 1, 0, 0]),
    meshConfig: _DemoCharacteristic(GattUuids.meshConfig, const [1, 0]),
    deviceInfo: _DemoCharacteristic(GattUuids.deviceInfo, utf8.encode('0.7.0\x00OUISPY-0A0B\x00xiao_s3\x00mgr\x00187392\x0042')),
    wifiConfig: _DemoCharacteristic(GattUuids.wifiConfig, [1, 1, 192, 0, 2, 10, 256 - 58, 9, ...utf8.encode('MyNetwork'), 1]),
    systemControl: _DemoCharacteristic(GattUuids.systemControl, const [], onWrite: (v) => _demoSystemWrite(ble, v)),
    engineControl: smokeEngineControl(),
    detectorConfig: _DemoCharacteristic(GattUuids.detectorConfig, const []),
    gpsReceive: _DemoCharacteristic(GattUuids.gpsReceive, _demoGpsStatus(here?.latitude ?? 51.4779, here?.longitude ?? -0.0015)),
  );
  _demoHub(ble);
  final MeshStatusData status = (
      enabled: true,
      peerCount: nodes.length,
      connectedPeers: nodes.length,
      rxCount: 18240,
      txCount: 6115,
      liveNodes: [
        for (final n in nodes)
          (id: n.id, role: 0, activeEngines: 0x07, fwVersion: n.fw, board: n.board, tempC: n.temp),
      ],
      keyFailures: 0,
      details: [
        for (final n in nodes)
          (id: n.id, fwVersion: n.fw, board: n.board, uptimeS: n.up, filterMacs: n.macs, filterUuids: 4,
              peerCount: n.peers, ageS: 20),
      ],
      filterPush: null,
      filterOp: null,
      signal: [
        (id: 'A1B2', hears: [(id: 'C3D4', rssi: -61), (id: 'E5F6', rssi: -74)]),
        (id: 'C3D4', hears: [(id: 'A1B2', rssi: -59), (id: 'E5F6', rssi: -70)]),
        (id: 'E5F6', hears: [(id: 'A1B2', rssi: -76), (id: 'C3D4', rssi: -68)]),
      ],
      channel: (current: 1, state: 0, target: 1, epoch: 0, rows: const <MeshChannelRow>[]),
      nodeGps: smokeNodeGps(here?.latitude ?? 51.4779, here?.longitude ?? -0.0015),
  );
  ble.showDemoMeshStatus(status);
  Timer.periodic(const Duration(seconds: 3), (_) => ble.showDemoMeshStatus(status));
}

List<int> smokeNodeGpsEntry(String id, double lat, double lon, {int altM = 0, int accDm = 0, int sats = 0, int age10 = 0}) {
  final b = ByteData(16)
    ..setUint8(0, int.parse(id.substring(0, 2), radix: 16))
    ..setUint8(1, int.parse(id.substring(2, 4), radix: 16))
    ..setInt32(2, (lat * 1e7).round(), Endian.little)
    ..setInt32(6, (lon * 1e7).round(), Endian.little)
    ..setInt16(10, altM, Endian.little)
    ..setUint16(12, accDm, Endian.little)
    ..setUint8(14, sats)
    ..setUint8(15, age10);
  return b.buffer.asUint8List();
}

List<MeshNodeGps> smokeNodeGps(double lat, double lon) {
  final body = [
    ...smokeNodeGpsEntry('A1B2', lat + 0.0012, lon + 0.0009, altM: 31, accDm: 25, sats: 11),
    ...smokeNodeGpsEntry('C3D4', lat - 0.0008, lon + 0.0015, altM: 28, accDm: 40, sats: 8, age10: 1),
  ];
  final raw = <int>[1, 3, 3, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, BleProtocol.meshTlvNodeGps, body.length, ...body];
  return BleProtocol.decodeMeshStatus(raw).nodeGps;
}

List<Override> smokeOverrides() => _enabled
    ? [meshFirmwareProvider.overrideWith((ref) => MeshFirmwareController(_DemoMeshFwLink()))]
    : const [];

void _demoSystemWrite(BleManager ble, List<int> v) {
  if (v.isEmpty) return;
  List<int> le32(int n) => [n & 0xff, (n >> 8) & 0xff, (n >> 16) & 0xff, (n >> 24) & 0xff];
  void at(int ms, List<int> frame) => Timer(Duration(milliseconds: ms), () => ble.injectSystemNotify(frame));
  switch (v[0]) {
    case 0x04:
      at(500, [0x06, 1, ...le32(0)]);
      at(3000, [0x06, 2, ...le32(0)]);
      for (var i = 1; i <= 40; i++) {
        at(4000 + i * 1000, [0x06, 3, ...le32(i * 31 * 1024)]);
      }
      at(46000, [0x06, 4, ...le32(1240 * 1024)]);
    case 0x0A:
      at(2000, [0x08, 2, 100, 3, 3]);
    case 0x0F when v.length >= 4:
      switch (v[3]) {
        case 0:
          _demoHubOn = false;
        case 1:
          _demoHubOn = true;
        case 3 || 4 when v.length >= 10:
          _demoHubPaired = v[3] == 3;
      }
      Timer(const Duration(milliseconds: 300), () => _demoHub(ble));
  }
}

bool _demoHubOn = false;
bool _demoHubPaired = true;

List<int> _demoGpsStatus(double lat, double lon) {
  final b = ByteData(42);
  b.setUint8(0, 1);
  b.setFloat64(1, lat, Endian.little);
  b.setFloat64(9, lon, Endian.little);
  b.setFloat32(17, 12, Endian.little);
  b.setFloat32(29, 2.5, Endian.little);
  b.setUint8(33, 9);
  return b.buffer.asUint8List();
}

void _demoHub(BleManager ble) {
  List<int> node(int last, int rssi, int flags, int records, String name) => [
        0x10, 0x02, 0x00, 0x00, 0x00, 0x0E, last, rssi & 0xff, flags,
        records & 0xff, (records >> 8) & 0xff, 0, 0, name.length, ...utf8.encode(name),
      ];
  if (!_demoHubOn) {
    ble.injectSystemNotify(const [0x0F, 0, 0, 0, 0, 0, 0, 0]);
    return;
  }
  ble.injectSystemNotify(const [0x0F, 1, 1, 0, 0x2A, 0x01, 0, 0]);
  ble.injectSystemNotify(node(1, -61, _demoHubPaired ? 0x03 : 0x02, 214, 'Piglet:01'));
  ble.injectSystemNotify(node(2, -77, 0x00, 0, 'Piglet:02'));
}

class _DemoMeshFwLink implements MeshFwLink {
  final _events = StreamController<MeshFwEvent>.broadcast();
  final _stage = StreamController<OtaProgress>.broadcast();
  final _ready = StreamController<bool>.broadcast();
  bool _stopped = false;

  @override
  Stream<MeshFwEvent> get events => _events.stream;
  @override
  Stream<OtaProgress> get stageProgress => _stage.stream;
  @override
  Stream<bool> get linkReady => _ready.stream;
  @override
  String? get stageError => null;

  MeshFwEvent _ev(MeshFwKind kind, String id, {int recv = 0, int total = 0, int count = 0, int aux = 0}) =>
      MeshFwEvent(kind: kind, index: 0, count: count, nodeId: id, aux: aux, recv: recv, total: total, imageSize: 0, imageCrc: 0);

  @override
  Future<bool> stage(Uint8List image) async {
    _stopped = false;
    for (var i = 1; i <= 20 && !_stopped; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      _stage.add(OtaProgress(
          phase: i < 20 ? OtaPhase.uploading : OtaPhase.verifying, bytesSent: image.length * i ~/ 20, bytesTotal: image.length));
    }
    return !_stopped;
  }

  @override
  Future<void> send(int version, List<String> ids) async {
    const chunks = 1209;
    for (final id in ids) {
      if (_stopped) break;
      _events.add(_ev(MeshFwKind.nodeBegin, id, total: chunks));
      for (var r = 40; r <= chunks && !_stopped; r += 40) {
        await Future<void>.delayed(const Duration(seconds: 1));
        _events.add(_ev(MeshFwKind.nodeProgress, id, recv: r, total: chunks));
      }
      if (_stopped) {
        _events.add(_ev(MeshFwKind.nodeFail, id, aux: MeshFwFail.stopped.index));
        break;
      }
      _events.add(_ev(MeshFwKind.nodeDone, id, recv: chunks, total: chunks));
    }
    _events.add(_ev(MeshFwKind.runEnd, '', count: _stopped ? 0 : ids.length, aux: _stopped ? MeshFwFail.stopped.index : 0));
  }

  @override
  Future<void> stop() async => _stopped = true;
  @override
  Future<void> abortStage() async => _stopped = true;
  @override
  Future<void> status() async {}
}

LinkCharacteristic smokeEngineControl() {
  const n = Engine.firmwareCount;
  final s = List<int>.filled(2 + n + 2, 0);
  s[0] = 0xff;
  s[2 + n] = (1 << (n - 8)) - 1;
  void set(int i, bool on) {
    s[2 + i] = (on ? EngineState.scanning : EngineState.disabled).index;
    final (at, bit) = i < 8 ? (1, i) : (3 + n, i - 8);
    s[at] = on ? s[at] | (1 << bit) : s[at] & ~(1 << bit);
  }

  return _DemoCharacteristic(GattUuids.engineControl, s, onWrite: (v) {
    if (v.length < 2) return;
    if (v[0] == 0x0F) {
      for (var i = 0; i < n; i++) {
        set(i, false);
      }
    } else if (v[0] <= 1 && v[1] < n) {
      set(v[1], v[0] == 1);
    }
  });
}

class _DemoCharacteristic implements LinkCharacteristic {
  _DemoCharacteristic(this.uuid, this._value, {this.onWrite});

  @override
  final Guid uuid;
  final List<int> _value;
  final void Function(List<int> value)? onWrite;

  @override
  Future<List<int>> read({int timeout = 15}) async => _value;

  @override
  Future<void> write(List<int> value, {bool withoutResponse = false, bool allowLongWrite = false, int timeout = 15}) async =>
      onWrite?.call(value);

  @override
  Future<bool> setNotifyValue(bool notify, {int timeout = 15, bool forceIndications = false}) async => true;

  @override
  Stream<List<int>> get onValueReceived => const Stream.empty();
}

void _inject(ProviderContainer container) {
  final ble = container.read(bleManagerProvider);
  final log = container.read(watchAlertLogProvider);
  final here = container.read(gpsProvider).lastPosition;
  final lat0 = here?.latitude ?? 51.4779;
  final lon0 = here?.longitude ?? -0.0015;
  var tick = 0;
  final counts = <String, int>{};
  final heardAt = <String, (double, double)>{};
  (double, double) fixNow() {
    final fix = container.read(gpsProvider).lastPosition;
    return (fix?.latitude ?? lat0, fix?.longitude ?? lon0);
  }

  (double, double) placeOf(String mac) => heardAt.putIfAbsent(mac, fixNow);
  void send(String label, List<int> frame) {
    final (lat, lon) = fixNow();
    ble.updateGps(latitude: lat, longitude: lon, accuracy: 5);
    ble.injectDetectionFrame(frame);
    counts[label] = (counts[label] ?? 0) + 1;
  }

  final win = math.max(8, (_seconds * 0.08).round());
  debugPrint('SMOKE: injecting for ${_seconds}s, each device heard for ${win}s at the current fix');
  var waitedForFix = 0;
  Timer.periodic(const Duration(seconds: 1), (t) {
    if (tick == 0 && container.read(gpsProvider).lastPosition == null && waitedForFix++ < 20) return;
    final r = (10 + 8 * math.sin(tick * 0.8) + 4 * math.sin(tick * 2.1)).round().clamp(0, 22);
    final block = tick ~/ 6;
    const ssids = [
      'Harbor Cafe', 'Library_Guest', 'Riverside Flats', 'PrintShop-5G', 'Bakery WiFi', 'Studio 4B',
      'Corner Deli', 'Hotel Lobby', 'Gym-Members', 'Dental Office', 'Bus Shelter Free', 'Florist',
      'Flat 12', 'Kings Arms Guest', 'Museum Visitors', 'Market Stall 3', 'Bike Shop', 'Pharmacy',
      'Bookshop WiFi', 'School Office', 'Taxi Rank', 'Hair Studio', 'Pizza Place', 'Laundrette',
    ];
    for (var i = 0; i < 6; i++) {
      final mac = block == 0
          ? '02:00:00:00:01:0$i'
          : '02:00:00:01:${(block & 0xff).toRadixString(16).padLeft(2, '0')}:0$i';
      send('wifi_ap', smokeFrame(Engine.wardrive, mac, -60 - i - r, 1 + (block + i) % 11, 0,
          _wardriveExt(ssids[(block * 6 + i) % ssids.length], 3 + ((block + i) % 3), '')));
    }
    int at(double share) => (_seconds * share).round();
    bool inRange(double share) => tick >= at(share) && tick < at(share) + win;
    int passBy(double share) => (-88 + 38 * math.sin(math.pi * (tick - at(share)) / win)).round() - r ~/ 5;
    if (inRange(0)) {
      for (var i = 0; i < 2; i++) {
        send('wifi_client', smokeFrame(Engine.wardrive, '02:00:00:00:02:0$i', -70 - r, 1, 2,
            [..._wardriveExt('', 0, ''), ..._mac('02:00:00:00:01:00')]));
      }
      for (var i = 0; i < 3; i++) {
        send('wifi_mesh', smokeFrame(Engine.wardrive, '02:00:00:00:0a:0$i', -66 - i - r, 11, 0,
            _wardriveExt('Parkside Mesh', 3, '')));
      }
    }
    const bleNames = [
      'Galaxy Buds2', 'Test Band 1', 'JBL Flip 6', 'Test Watch 1', 'Tile', 'Bose QC45',
      'Pixel Buds', 'Mi Band 8', 'Kindle', 'Sonos Roam', 'Garmin Fenix', 'LE-Bose',
    ];
    for (var i = 0; i < 3; i++) {
      final mac = block == 0
          ? '02:00:00:00:03:0$i'
          : '02:00:00:03:${(block & 0xff).toRadixString(16).padLeft(2, '0')}:0$i';
      send('ble_adv', smokeFrame(Engine.wardrive, mac, -65 - r, 37, 1,
          _wardriveExt('', 0, bleNames[(block * 3 + i) % bleNames.length])));
    }
    send('ble_carried', smokeFrame(Engine.wardrive, '02:00:00:00:09:00', -52 - r ~/ 3, 37, 1,
        _wardriveExt('', 0, 'Pixel Buds')));
    if (inRange(0.25)) {
      send('flockBle', smokeFrame(Engine.flockBle, '02:00:00:00:04:00', passBy(0.25), 37, 1,
          _flockExt(raven: true, fw: '1.3.2', signals: 0x47, name: 'Penguin-1234567890')));
    }
    if (inRange(0.55)) {
      send('flockWifi', smokeFrame(Engine.flockWifi, '02:00:00:00:04:01', passBy(0.55), 6, 4,
          _flockExt(raven: false, fw: '', signals: 0x05, name: 'Flock-A1B2C3')));
    }
    const detectors = {
      'deauth_storm': (4, 6, 'Deauth flood'),
      'flipper': (3, 0, 'Flipper Zero'),
      'glasses': (7, 0, 'Ray-Ban Meta'),
      'probe_ssid': (5, 6, 'Directed probe'),
      'camera': (9, 6, 'Ring Doorbell'),
      'tracker': (2, 0, 'AirTag'),
    };
    var k = 0;
    for (final e in detectors.entries) {
      final (method, ch, desc) = e.value;
      if (inRange(0.08 + k * 0.13)) {
        send('detector:${e.key}', smokeFrame(Engine.detector, '02:00:00:00:05:0$k', -50 - k - r, ch, method,
            _detectorExt(desc, 1 + k % 3)));
      }
      k++;
    }
    final orbit = tick * 2 * math.pi / 90;
    send('drone_full', smokeFrame(Engine.skySpy, '02:00:00:00:06:00', -62 - r, 6, 0, smokeOdidExt(
      uavId: 'DEMO1A2B3C4D5E',
      opId: 'GBR-OP-DEMO0001',
      lat: lat0 + 0.0012 + 0.0010 * math.sin(orbit),
      lon: lon0 - 0.0004 + 0.0016 * math.cos(orbit),
      pilotLat: lat0 + 0.0004,
      pilotLon: lon0 + 0.0010,
      alt: 1700 + (tick % 20),
      agl: 60,
      speed: 5,
      heading: ((orbit * 180 / math.pi + 90) % 360).round(),
      selfId: 'Survey flight',
    )));
    if (inRange(0.35)) {
      final hover = placeOf('02:00:00:00:06:01');
      send('drone_partial', smokeFrame(Engine.skySpy, '02:00:00:00:06:01', -75 - r, 6, 0, smokeOdidExt(
        uavId: 'DEMO9Z8Y7X6W5V',
        opId: '',
        lat: hover.$1,
        lon: hover.$2,
        pilotLat: null,
        pilotLon: null,
        alt: 1650,
        agl: 30,
        speed: 0,
        heading: 270,
        selfId: '',
      )));
    }
    if (inRange(0.85)) {
      send('uniPwn', smokeFrame(Engine.uniPwn, '02:00:00:00:07:00', -68 - r, 37, 0,
          [..._str('Go2', 8), 0]));
      send('foxhunter', smokeFrame(Engine.foxhunter, '02:00:00:00:08:00', -45 - r, 37, 0, const []));
    }
    if (inRange(0.65)) {
      final hover = placeOf('02:00:00:00:06:02');
      ble.addPhoneOdid('02:00:00:00:06:02', -70 - r, smokePhoneOdidAdv(hover.$1, hover.$2, tick));
      counts['phone_odid'] = (counts['phone_odid'] ?? 0) + 1;
    }

    final (hLat, hLon) = fixNow();
    if (tick == at(0.1)) {
      log(kind: 'drone_loiter', title: 'Drone near you', reason: 'Hovering 180 m away for 6 min',
          subject: '02:00:00:00:06:00', lat: hLat, lon: hLon);
    }
    if (tick == at(0.3)) {
      log(kind: 'beacon_flood', title: 'Wi-Fi beacon flood', reason: '24 networks from one radio',
          subject: '02:00:00:00:09:00', lat: hLat, lon: hLon);
      log(kind: 'car_follow', title: 'Car following you', reason: 'Same tire sensors over 3 km and 14 min',
          subject: '02:00:00:00:03:00');
    }
    if (tick == at(0.5)) {
      log(kind: 'trusted_network', title: 'Possible evil twin of "Harbor Cafe"', reason: 'Weaker security',
          subject: '02:00:00:00:01:01', lat: hLat, lon: hLon);
    }
    if (tick == at(0.7)) {
      log(kind: 'cell_watch', title: 'Cell network warning', reason: 'Dropped to 2G', subject: 'CELL',
          lat: hLat, lon: hLon);
      log(kind: 'gps_watch', title: 'GPS warning', reason: 'Position jumped 4 km', subject: 'GPS');
    }
    if (tick == at(0.9)) {
      log(kind: 'aircraft_circle', title: 'Aircraft circling you', reason: 'DEM123 (ABC123) circled twice',
          subject: 'ABC123', lat: hLat, lon: hLon);
      counts['alerts'] = 7;
    }
    final sdr = container.read(sdrControllerProvider);
    final rnd = math.Random(tick);
    sdr.injectFrame(SdrFrame(
      centerHz: 100100000,
      rate: 2400000,
      power: [
        for (var i = 0; i < 512; i++)
          () {
            final edge = math.pow((i - 255.5).abs() / 256, 6).toDouble();
            final floor = -80 - 9 * edge + 1.6 * (rnd.nextDouble() + rnd.nextDouble() - 1);
            var sig = 0.0;
            for (final (bin, height) in const [(43, 24.0), (128, 37.0), (299, 30.0), (427, 17.0)]) {
              final x = (i - bin) / 21;
              sig = math.max(sig, height * math.exp(-x * x * x * x) * (0.93 + 0.07 * math.sin(i * 1.7 + tick)));
            }
            final dc = i == 256 ? 9.0 : 0.0;
            return floor + sig + dc + (sig > 3 ? 2.2 * (rnd.nextDouble() - 0.5) : 0);
          }(),
      ],
    ));
    for (final d in [
      SdrDetection(kind: 'rtl433', fields: {
        'model': 'ERT-SCM', 'id': 10001, 'consumption_data': 12000 + tick * 3, 'rssi': -20,
      }),
      SdrDetection(kind: 'rtl433', fields: {
        'model': 'Acurite-Tower', 'id': 2002, 'temperature_C': 21.5, 'humidity': 40, 'rssi': -25,
      }),
      SdrDetection(kind: 'tpms', fields: {'model': 'Schrader', 'id': '0000ABCD', 'pressure_kPa': 230, 'rssi': -30}),
      SdrDetection(kind: 'adsb', fields: {
        'icao': 'A835AF', 'callsign': 'UAL88', 'lat': lat0 + 0.01 + tick * 0.0004, 'lon': lon0 - 0.02 + tick * 0.0006,
        'altitude': 37000, 'velocity': 478, 'heading': 95,
      }),
      SdrDetection(kind: 'adsb', fields: {
        'icao': '4CA853', 'callsign': 'RYR1234', 'lat': lat0 - 0.015 + tick * 0.0003, 'lon': lon0 + 0.01 - tick * 0.0005,
        'altitude': 35000, 'velocity': 452, 'heading': 270,
      }),
    ]) {
      sdr.injectFrame(SdrFrame(detection: d));
      counts['sdr:${d.kind}'] = (counts['sdr:${d.kind}'] ?? 0) + 1;
    }
    if (++tick < _seconds) return;
    t.cancel();
    debugPrint('SMOKE: done ${jsonEncode(counts)}');
  });
}
