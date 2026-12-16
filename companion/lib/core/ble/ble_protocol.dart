// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:convert';
import 'dart:typed_data';

import 'package:oui_spy/core/models/detection.dart';
import 'package:oui_spy/core/models/engine.dart';

typedef GpsStatus = ({
  bool hwActive,
  double latitude,
  double longitude,
  double altitude,
  double speed,
  double heading,
  double accuracy,
  int satellites,
});

typedef MeshLiveEntry = ({
  String id,
  int role,
  int activeEngines,
  int fwVersion,
  String board,
  int? tempC,
});

/// A node's answer to a status request: its build, filter counts, uptime and peer count.
typedef MeshNodeDetail = ({
  String id,
  int fwVersion,
  String board,
  int uptimeS,
  int filterMacs,
  int filterUuids,
  int peerCount,
  int ageS,
});

/// One node's answer to a detector-list push: status 0 is accepted, anything else is refused.
typedef MeshFilterResult = ({String id, int status, int filterMacs, int filterUuids});

/// The manager's latest detector-list push and which nodes have answered it.
typedef MeshFilterPush = ({int seq, int macs, int uuids, int expected, List<MeshFilterResult> results});

/// One node's answer to a filter edit: status 0 is accepted, anything else is refused. [changed] counts
/// rows added or removed, [skipped] rows it could not match or hold.
typedef NodeFilterResult = ({
  String id,
  int status,
  int filterMacs,
  int filterUuids,
  int filterRules,
  int changed,
  int skipped,
});

/// The manager's latest filter edit (read, add, remove, clear or preset) and which nodes have answered it.
typedef MeshFilterOp = ({int seq, int op, int expected, List<NodeFilterResult> results});

/// One page of a node's filter list as the manager relays it to the phone.
typedef NodeFilterFrame = ({String id, int seq, int page, int pages, Uint8List data});

/// One peer a node hears; rssi is null when the node hears it but cannot measure the strength.
typedef MeshHeard = ({String id, int? rssi});

/// What one node hears: the grid row for [id].
typedef MeshSignalRow = ({String id, List<MeshHeard> hears});

/// One node in a channel change: whether it confirmed the order and whether it was heard on the new channel since.
typedef MeshChannelRow = ({String id, bool confirmed, bool followed});

/// The manager's channel and its latest channel change. [state] is one of the [MeshChannelState] values.
typedef MeshChannelStatus = ({int current, int state, int target, int epoch, List<MeshChannelRow> rows});

enum MeshChannelState { idle, confirming, switching, done, failed }

/// A remote mesh node's live hardware GPS fix.
typedef MeshNodeGps = ({
  String id,
  double latitude,
  double longitude,
  double altitude,
  double accuracy,
  int satellites,
  int ageS,
});

typedef MeshStatusData = ({
  bool enabled,
  int peerCount,
  int connectedPeers,
  int rxCount,
  int txCount,
  List<MeshLiveEntry> liveNodes,
  int? keyFailures,
  List<MeshNodeDetail> details,
  MeshFilterPush? filterPush,
  MeshFilterOp? filterOp,
  List<MeshSignalRow> signal,
  MeshChannelStatus? channel,
  List<MeshNodeGps> nodeGps,
});

/// Binary encode/decode for GATT characteristic payloads.
class BleProtocol {
  const BleProtocol._();

  static const wardriveMethods = ['wifi_ap', 'ble_adv', 'wifi_client', 'ieee802154'];
  static final wardriveClientMethod = wardriveMethods.indexOf('wifi_client');

  // -- Detection event decoding --

  static Detection decodeDetection(List<int> data, {
    required String sessionId,
    required String nodeId,
    required DateTime appTimestamp,
    double? latitude,
    double? longitude,
    double? altitude,
    double? accuracy,
    int? satelliteCount,
  }) {
    final bytes = Uint8List.fromList(data);
    final view = ByteData.sublistView(bytes);

    final engineIndex = bytes[0] & 0x7F;
    final engine = Engine.values[engineIndex.clamp(0, Engine.values.length - 1)];

    final mac = _decodeMac(bytes, 1);
    final rssi = view.getInt8(7);
    final channel = bytes[8];
    final timestampMs = view.getUint32(9, Endian.little);
    final method = bytes[13];

    const v31Sizes = {31: false, 36: true, 37: true, 69: true, 70: true, 96: false, 101: true, 23: false, 28: true, 47: false, 52: true, 74: true, 155: true};
    final isV31 = v31Sizes[bytes.length] ?? (bytes.length >= 19);

    final headerLen = isV31 ? 19 : 14;
    final sourceNodeId = isV31 ? _extractString(bytes, 14, 5) : '';

    final methodStr = _decodeMethod(engine, method);

    FlockExtension? flock;
    OdidExtension? odid;
    UnipwnExtension? unipwn;
    DetectorExtension? detector;
    WardriveExtension? wardrive;
    String deviceName = '';

    if (bytes.length > headerLen) {
      final ext = bytes.sublist(headerLen);
      switch (engine) {
        case Engine.flockBle:
        case Engine.flockWifi:
          flock = _decodeFlockExtension(ext);
          if (engine == Engine.flockWifi && ext.length >= 18) {
            final auth = ext[17];
            if (auth > 0) {
              wardrive = WardriveExtension(authMode: auth);
            }
          }
          if (ext.length > 18) deviceName = _extractString(ext, 18, 32);
        case Engine.skySpy:
          odid = _decodeOdidExtension(ext);
        case Engine.uniPwn:
          unipwn = _decodeUnipwnExtension(ext);
        case Engine.detector:
          detector = _decodeDetectorExtension(ext);
        case Engine.wardrive:
          wardrive = _decodeWardriveExtension(
              method == wardriveClientMethod && ext.length > 55 ? ext.sublist(0, 55) : ext);
          deviceName = wardrive.deviceName.isNotEmpty
              ? wardrive.deviceName
              : wardrive.ssid;
        case Engine.foxhunter:
        case Engine.pcap:
        case Engine.axeoff:
        case Engine.bleSniff:
        case Engine.sdr:
          break;
      }
    }

    return Detection(
      id: '${mac}_$timestampMs',
      sessionId: sessionId,
      nodeId: nodeId,
      macAddress: mac,
      engine: engine,
      method: methodStr,
      rssi: rssi,
      channel: channel,
      deviceTimestampMs: timestampMs,
      appTimestamp: appTimestamp,
      deviceName: deviceName,
      ssid: wardrive?.ssid ?? '',
      sourceNodeId: sourceNodeId,
      latitude: latitude,
      longitude: longitude,
      altitude: altitude,
      accuracy: accuracy,
      satelliteCount: satelliteCount,
      flock: flock,
      odid: odid,
      unipwn: unipwn,
      detector: detector,
      wardrive: wardrive,
    );
  }

  // -- GPS encoding --

  static Uint8List encodeGps({
    required double latitude,
    required double longitude,
    double altitude = 0,
    double speed = 0,
    double heading = 0,
    double accuracy = 0,
    int satelliteCount = 0,
    required int timestampMs,
    bool suppressAlerts = false,
  }) {
    final bytes = ByteData(42);
    bytes.setFloat64(0, latitude, Endian.little);
    bytes.setFloat64(8, longitude, Endian.little);
    bytes.setFloat32(16, altitude, Endian.little);
    bytes.setFloat32(20, speed, Endian.little);
    bytes.setFloat32(24, heading, Endian.little);
    bytes.setFloat32(28, accuracy, Endian.little);
    bytes.setUint8(32, satelliteCount);
    bytes.setInt64(33, timestampMs, Endian.little);
    bytes.setUint8(41, suppressAlerts ? 1 : 0);
    return bytes.buffer.asUint8List();
  }

  /// Decode GPS Receive read-back: hw_active[1] then the device's live GpsData.
  static GpsStatus? decodeGpsStatus(List<int> data) {
    if (data.length < 42) return null;
    final view = ByteData.sublistView(Uint8List.fromList(data));
    return (
      hwActive: data[0] != 0,
      latitude: view.getFloat64(1, Endian.little),
      longitude: view.getFloat64(9, Endian.little),
      altitude: view.getFloat32(17, Endian.little),
      speed: view.getFloat32(21, Endian.little),
      heading: view.getFloat32(25, Endian.little),
      accuracy: view.getFloat32(29, Endian.little),
      satellites: data[33],
    );
  }

  // -- Engine control --

  static List<int> targetEnvelope(String nodeId) {
    if (nodeId.length != 4) {
      throw ArgumentError('nodeId must be 4-hex canonical form, got "$nodeId"');
    }
    return [0xFE, ...nodeId.codeUnits, 0x00];
  }

  static const nodeCtlIdentify = 0x20;
  static const nodeCtlLocate = 0x21;
  static const nodeCtlReboot = 0x22;
  static const nodeCtlStatus = 0x23;
  static const nodeCtlSetChannel = 0x24;
  static const meshChannelMin = 1;
  static const meshChannelMax = 11;

  /// Asks the manager to move the whole mesh to [channel] (1 to 11). With [force] it moves even if some nodes do not confirm.
  static Uint8List encodeSetMeshChannel(int channel, {bool force = false}) {
    if (channel < meshChannelMin || channel > meshChannelMax) {
      throw ArgumentError('channel must be $meshChannelMin-$meshChannelMax, got $channel');
    }
    return Uint8List.fromList([nodeCtlSetChannel, 0x00, channel, force ? 0x01 : 0x00]);
  }

  /// Asks one node (or, with a null id, every node) to report its build, filters, uptime and peers.
  static Uint8List encodeNodeStatusRequest(String? nodeId) => Uint8List.fromList([
        nodeCtlStatus, 0x00,
        if (nodeId != null) ...targetEnvelope(nodeId),
      ]);

  static Uint8List encodeNodeIdentify(String? nodeId, {int seconds = 10, bool beep = true, bool light = true}) =>
      Uint8List.fromList([
        nodeCtlIdentify, 0x00,
        if (nodeId != null) ...targetEnvelope(nodeId),
        seconds.clamp(1, 255), (beep ? 0x01 : 0) | (light ? 0x02 : 0),
      ]);

  static Uint8List encodeNodeLocate(String? nodeId, {required bool on}) => Uint8List.fromList([
        nodeCtlLocate, 0x00,
        if (nodeId != null) ...targetEnvelope(nodeId),
        on ? 1 : 0,
      ]);

  static Uint8List encodeNodeReboot(String? nodeId) => Uint8List.fromList([
        nodeCtlReboot, 0x00,
        if (nodeId != null) ...targetEnvelope(nodeId),
        0xC0, 0xDE,
      ]);

  static Uint8List encodeEngineControl({
    required Engine engine,
    required bool enable,
    String? targetNodeId,
  }) {
    final base = <int>[enable ? 0x01 : 0x00, engine.index];
    if (targetNodeId != null) {
      if (targetNodeId.length != 4) {
        throw ArgumentError('targetNodeId must be 4-hex canonical form, got "$targetNodeId"');
      }
      base.addAll(targetNodeId.codeUnits);
      base.add(0x00);
    }
    return Uint8List.fromList(base);
  }

  static Uint8List encodeDisableAll() {
    return Uint8List.fromList([0x0F, 0x00]);
  }

  static Uint8List encodeEngineConfig({
    required Engine engine,
    required Uint8List payload,
  }) {
    return Uint8List.fromList([0x10, engine.index, ...payload]);
  }

  static Uint8List encodeWifiBand(int mask) {
    return Uint8List.fromList([0x1A, 0x00, mask & 0x03]);
  }

  static ({int available, int active, List<EngineState> states}) decodeEngineStatus(
      List<int> data) {
    var available = data[0];
    var active = data[1];
    final states = <EngineState>[];
    for (int i = 0; i < Engine.firmwareCount && i + 2 < data.length; i++) {
      final stateIndex = data[i + 2];
      states.add(EngineState.values[stateIndex.clamp(0, EngineState.values.length - 1)]);
    }
    // Firmware with engines 8+ appends [available ext][active ext] after the states.
    final extAt = 2 + Engine.firmwareCount;
    if (data.length >= extAt + 2) {
      available |= data[extAt] << 8;
      active |= data[extAt + 1] << 8;
    }
    return (available: available, active: active, states: states);
  }

  // -- Hardware config --

  /// Encode hardware config: buzzer[1] led[1] neopixel_brightness[1] buzzer_volume[1]
  static Uint8List encodeHardwareConfig({
    required bool buzzer,
    required bool led,
    required int neopixelBrightness,
    required int buzzerVolume,
    bool extendedOui = false,
    bool offlineScan = false,
    bool allowOuiOnly = false,
    int? radioPolicy,
  }) {
    return Uint8List.fromList([
      buzzer ? 1 : 0,
      led ? 1 : 0,
      neopixelBrightness.clamp(0, 255),
      buzzerVolume.clamp(0, 255),
      extendedOui ? 1 : 0,
      offlineScan ? 1 : 0,
      allowOuiOnly ? 1 : 0,
      if (radioPolicy != null) radioPolicy & 0xFF,
    ]);
  }

  static const int radioPolicyActiveProbe = 0x01;
  static const int radioPolicyPassiveBle = 0x02;

  static Uint8List get flushSpoolCmd => Uint8List.fromList([0x0B]);
  static Uint8List get spoolClearCmd => Uint8List.fromList([0x0C]);
  static Uint8List get wdLogSendCmd => Uint8List.fromList([0x12]);
  static Uint8List get wdLogClearCmd => Uint8List.fromList([0x13]);

  static const blePinCmd = 0x14;
  static const blePinDefault = 123456;

  static bool blePinValid(String pin) => RegExp(r'^[1-9][0-9]{5}$').hasMatch(pin);

  static bool blePinChosen(String pin) => blePinValid(pin) && pin != '$blePinDefault';

  static Uint8List encodeBlePin(int pin) => Uint8List.fromList([
        blePinCmd, 0xC0, 0xDE,
        pin & 0xFF, (pin >> 8) & 0xFF, (pin >> 16) & 0xFF, (pin >> 24) & 0xFF,
      ]);

  static WdLogFrame? decodeWdLogFrame(List<int> data) {
    if (data.length < 2 || data[0] != 0x12) return null;
    final bytes = Uint8List.fromList(data);
    final view = ByteData.sublistView(bytes);
    switch (data[1]) {
      case 0x00:
        if (data.length < 10) return null;
        return WdLogFrame.header(
          view.getUint32(2, Endian.little),
          view.getUint32(6, Endian.little),
        );
      case 0x01:
        if (data.length < 61) return null;
        final nameBytes = bytes.sublist(12, 45);
        final nul = nameBytes.indexOf(0);
        return WdLogFrame.row(WdLogRow(
          mac: _decodeMac(bytes, 2),
          rssi: view.getInt8(8),
          channel: bytes[9],
          authMode: bytes[10],
          isBle: bytes[11] != 0,
          name: utf8.decode(nul < 0 ? nameBytes : nameBytes.sublist(0, nul), allowMalformed: true),
          latitude: view.getInt32(45, Endian.little) / 1e7,
          longitude: view.getInt32(49, Endian.little) / 1e7,
          altitude: view.getInt16(53, Endian.little).toDouble(),
          accuracy: view.getUint16(55, Endian.little) / 10.0,
          seenAt: DateTime.fromMillisecondsSinceEpoch(view.getUint32(57, Endian.little) * 1000, isUtc: true),
        ));
      case 0x02:
        return const WdLogFrame.end();
      default:
        return null;
    }
  }

  static bool isSpoolHeader(List<int> d) => d.length == 9 && d[0] == 0xFF;
  static bool isSpoolDone(List<int> d) => d.length == 1 && d[0] == 0xFE;

  static SpoolHeader decodeSpoolHeader(List<int> d) => SpoolHeader(
        count: d[1] | (d[2] << 8),
        dropped: d[3] | (d[4] << 8),
        deviceNowMs: d[5] | (d[6] << 8) | (d[7] << 16) | (d[8] << 24),
      );

  /// Encode alert config: cooldown[2] heartbeat[2] rediscover[2] hb_active[2]
  static Uint8List encodeAlertConfig({
    required int cooldownMs,
    required int heartbeatMs,
    required int rediscoverMs,
    required int hbActiveMs,
  }) {
    final bytes = ByteData(8);
    bytes.setUint16(0, cooldownMs, Endian.little);
    bytes.setUint16(2, heartbeatMs, Endian.little);
    bytes.setUint16(4, rediscoverMs, Endian.little);
    bytes.setUint16(6, hbActiveMs, Endian.little);
    return bytes.buffer.asUint8List();
  }

  // -- Foxhunter --

  static Uint8List encodeFoxhunterTarget(String mac, {int channel = 0}) {
    final macBytes = _encodeMac(mac);
    final result = Uint8List(7);
    result.setRange(0, 6, macBytes);
    result[6] = channel.clamp(0, 14);
    return result;
  }

  /// Decode foxhunter RSSI notification: rssi[1] interval_ms[2]
  static ({int rssi, int intervalMs}) decodeFoxhunterRssi(List<int> data) {
    final view = ByteData.sublistView(Uint8List.fromList(data));
    return (rssi: view.getInt8(0), intervalMs: view.getUint16(1, Endian.little));
  }

  // -- UniPwn --

  /// Encode UniPwn exploit command: target_mac[6] command_type[1] payload_len[1] payload[N]
  static Uint8List encodeUnipwnCommand({
    required String targetMac,
    required int commandType,
    String payload = '',
  }) {
    final mac = _encodeMac(targetMac);
    final payloadBytes = Uint8List.fromList(payload.codeUnits);
    final result = Uint8List(8 + payloadBytes.length);
    result.setRange(0, 6, mac);
    result[6] = commandType;
    result[7] = payloadBytes.length;
    result.setRange(8, 8 + payloadBytes.length, payloadBytes);
    return result;
  }

  // -- Mesh config --

  /// Encode mesh config: enabled[1] encryption[1] key[32] peer_count[1] peers[N*6]
  static Uint8List encodeMeshConfig({
    required bool enabled,
    required bool encryption,
    required Uint8List key,
    required List<Uint8List> peerMacs,
  }) {
    final peerCount = peerMacs.length.clamp(0, 6);
    final size = 2 + (encryption ? 32 : 0) + 1 + (peerCount * 6);
    final buf = ByteData(size);
    var offset = 0;

    buf.setUint8(offset++, enabled ? 1 : 0);
    buf.setUint8(offset++, encryption ? 1 : 0);

    if (encryption) {
      final keyBytes = buf.buffer.asUint8List();
      keyBytes.setRange(offset, offset + 32, key);
      offset += 32;
    }

    buf.setUint8(offset++, peerCount);
    for (var i = 0; i < peerCount; i++) {
      final macBytes = buf.buffer.asUint8List();
      macBytes.setRange(offset, offset + 6, peerMacs[i]);
      offset += 6;
    }

    return buf.buffer.asUint8List();
  }

  static const meshBoardCodes = [
    '', 'xiao_s3', 's3_devkitc', 'xiao_c5', 'tdongle_s3', 'tdongle_c5',
    'stickc', 'stickc_plus', 'stickc_plus2', 'xiao_c3', 'wroom',
  ];

  static const meshTlvNodeDetail = 0x01;
  static const meshTlvFilterPush = 0x02;
  static const meshTlvNeighbors = 0x03;
  static const meshTlvFilterOp = 0x04;
  static const meshTlvEngineExt = 0x05;
  static const meshTlvChannel = 0x06;
  static const meshTlvNodeGps = 0x07;

  /// DetectorConfig op that edits one node's filter list: [0x06][op][target:4][data].
  static const detCfgOpNodeFilter = 0x06;
  static const filterOpAdd = 1;
  static const filterOpDel = 2;
  static const filterOpClear = 3;
  static const filterOpPreset = 4;
  static const filterOpGet = 5;

  /// Notify op on the system control characteristic carrying a node's filter list.
  static const sysOpNodeFilters = 0x16;

  static const sysOpDeviceModel = 0x17;

  static ({String mac, String model})? decodeDeviceModel(List<int> d) {
    if (d.length < 9 || d[0] != sysOpDeviceModel) return null;
    final n = d[7];
    if (n == 0 || d.length != 8 + n) return null;
    final model = String.fromCharCodes(d.sublist(8).where((c) => c >= 0x20 && c < 0x7F)).trim();
    if (model.isEmpty) return null;
    final mac = [for (final b in d.sublist(1, 7)) b.toRadixString(16).padLeft(2, '0')].join(':').toUpperCase();
    return (mac: mac, model: model);
  }

  /// Bytes of record data one filter edit carries; larger edits go out as several.
  static const filterOpDataMax = 100;

  /// A filter edit for one node, or for every node when [nodeId] is null.
  static Uint8List encodeNodeFilterOp(String? nodeId, int op, [List<int> data = const []]) {
    if (nodeId != null && nodeId.length != 4) {
      throw ArgumentError('nodeId must be 4-hex canonical form, got "$nodeId"');
    }
    if (data.length > filterOpDataMax) throw ArgumentError('filter edit data over $filterOpDataMax bytes');
    return Uint8List.fromList([detCfgOpNodeFilter, op, ...(nodeId?.codeUnits ?? const [0, 0, 0, 0]), ...data]);
  }

  static NodeFilterFrame? decodeNodeFilterFrame(List<int> d) {
    if (d.length < 6 || d[0] != sysOpNodeFilters) return null;
    final bytes = Uint8List.fromList(d);
    return (id: _nodeIdFromBytes(bytes, 1), seq: d[3], page: d[4], pages: d[5], data: Uint8List.fromList(d.sublist(6)));
  }

  static String _nodeIdFromBytes(Uint8List b, int off) =>
      (b[off].toRadixString(16).padLeft(2, '0') + b[off + 1].toRadixString(16).padLeft(2, '0')).toUpperCase();

  static MeshStatusData decodeMeshStatus(List<int> data) {
    if (data.length < 11) {
      return (
        enabled: false,
        peerCount: 0,
        connectedPeers: 0,
        rxCount: 0,
        txCount: 0,
        liveNodes: const [],
        keyFailures: null,
        details: const [],
        filterPush: null,
        filterOp: null,
        signal: const [],
        channel: null,
        nodeGps: const [],
      );
    }
    int? keyFailures;
    var details = <MeshNodeDetail>[];
    MeshFilterPush? filterPush;
    MeshFilterOp? filterOp;
    var signal = <MeshSignalRow>[];
    MeshChannelStatus? channel;
    var nodeGps = <MeshNodeGps>[];
    final bytes = Uint8List.fromList(data);
    final view = ByteData.sublistView(bytes);
    final live = <MeshLiveEntry>[];
    if (data.length >= 12) {
      final n = data[11];
      const entryLen = 11;
      final boardsAt = 12 + n * entryLen;
      final tempsAt = boardsAt + n;
      for (int i = 0; i < n && 12 + (i + 1) * entryLen <= data.length; i++) {
        final off = 12 + i * entryLen;
        final idBytes = bytes.sublist(off, off + 4);
        final id = String.fromCharCodes(idBytes);
        final code = boardsAt + i < data.length ? data[boardsAt + i] : 0;
        final temp = tempsAt + i < data.length ? view.getInt8(tempsAt + i) : -128;
        live.add((
          id: id,
          role: data[off + 5],
          activeEngines: data[off + 6],
          fwVersion: view.getUint32(off + 7, Endian.little),
          board: code < meshBoardCodes.length ? meshBoardCodes[code] : '',
          tempC: temp == -128 ? null : temp,
        ));
      }
      final failuresAt = tempsAt + n;
      if (data.length >= failuresAt + 4) {
        keyFailures = view.getUint32(failuresAt, Endian.little);
        var pos = failuresAt + 4;
        while (pos + 2 <= data.length) {
          final type = data[pos];
          final len = data[pos + 1];
          if (pos + 2 + len > data.length) break;
          final body = pos + 2;
          if (type == meshTlvNodeDetail) details = _decodeNodeDetails(bytes, view, body, len);
          if (type == meshTlvFilterPush) filterPush = _decodeFilterPush(bytes, body, len);
          if (type == meshTlvNeighbors) signal = _decodeSignal(bytes, body, len);
          if (type == meshTlvFilterOp) filterOp = _decodeFilterOp(bytes, body, len);
          if (type == meshTlvEngineExt) {
            // [id:2][active ext:1] per node running engines 8+; ext bits sit above the 8-bit mask.
            for (var o = body; o + 3 <= body + len; o += 3) {
              final id = _nodeIdFromBytes(bytes, o);
              for (var i = 0; i < live.length; i++) {
                if (live[i].id == id) {
                  live[i] = (
                    id: live[i].id,
                    role: live[i].role,
                    activeEngines: live[i].activeEngines | (bytes[o + 2] << 8),
                    fwVersion: live[i].fwVersion,
                    board: live[i].board,
                    tempC: live[i].tempC,
                  );
                }
              }
            }
          }
          if (type == meshTlvChannel) channel = _decodeChannel(bytes, body, len);
          if (type == meshTlvNodeGps) nodeGps = _decodeNodeGps(bytes, view, body, len);
          pos = body + len;
        }
      }
    }
    return (
      enabled: data[0] != 0,
      peerCount: data[1],
      connectedPeers: data[2],
      rxCount: view.getUint32(3, Endian.little),
      txCount: view.getUint32(7, Endian.little),
      liveNodes: live,
      keyFailures: keyFailures,
      details: details,
      filterPush: filterPush,
      filterOp: filterOp,
      signal: signal,
      channel: channel,
      nodeGps: nodeGps,
    );
  }

  static List<MeshNodeGps> _decodeNodeGps(Uint8List b, ByteData view, int at, int len) {
    const entry = 16;
    final out = <MeshNodeGps>[];
    for (var o = at; o + entry <= at + len; o += entry) {
      final lat = view.getInt32(o + 2, Endian.little) / 1e7;
      final lon = view.getInt32(o + 6, Endian.little) / 1e7;
      if (lat < -90 || lat > 90 || lon < -180 || lon > 180 || (lat == 0 && lon == 0)) continue;
      out.add((
        id: _nodeIdFromBytes(b, o),
        latitude: lat,
        longitude: lon,
        altitude: view.getInt16(o + 10, Endian.little).toDouble(),
        accuracy: view.getUint16(o + 12, Endian.little) / 10.0,
        satellites: b[o + 14],
        ageS: b[o + 15],
      ));
    }
    return out;
  }

  static MeshChannelStatus? _decodeChannel(Uint8List b, int at, int len) {
    const header = 5;
    const entry = 3;
    if (len < header) return null;
    final n = b[at + 4];
    final rows = <MeshChannelRow>[];
    for (var i = 0; i < n; i++) {
      final o = at + header + i * entry;
      if (o + entry > at + len) break;
      rows.add((id: _nodeIdFromBytes(b, o), confirmed: b[o + 2] & 0x01 != 0, followed: b[o + 2] & 0x02 != 0));
    }
    final state = b[at + 1];
    return (
      current: b[at],
      state: state < MeshChannelState.values.length ? state : 0,
      target: b[at + 2],
      epoch: b[at + 3],
      rows: rows,
    );
  }

  static MeshFilterOp? _decodeFilterOp(Uint8List b, int at, int len) {
    const header = 4;
    const entry = 8;
    if (len < header) return null;
    final n = b[at + 3];
    final results = <NodeFilterResult>[];
    for (var i = 0; i < n; i++) {
      final o = at + header + i * entry;
      if (o + entry > at + len) break;
      results.add((
        id: _nodeIdFromBytes(b, o),
        status: b[o + 2],
        filterMacs: b[o + 3],
        filterUuids: b[o + 4],
        filterRules: b[o + 5],
        changed: b[o + 6],
        skipped: b[o + 7],
      ));
    }
    return (seq: b[at], op: b[at + 1], expected: b[at + 2], results: results);
  }

  static List<MeshSignalRow> _decodeSignal(Uint8List b, int at, int len) {
    final rows = <MeshSignalRow>[];
    var o = at;
    final end = at + len;
    while (o + 3 <= end) {
      final id = _nodeIdFromBytes(b, o);
      final k = b[o + 2];
      o += 3;
      if (o + k * 3 > end) break;
      final hears = <MeshHeard>[];
      for (var i = 0; i < k; i++, o += 3) {
        final r = b[o + 2];
        hears.add((id: _nodeIdFromBytes(b, o), rssi: r == 0x80 ? null : r - (r >= 128 ? 256 : 0)));
      }
      rows.add((id: id, hears: hears));
    }
    return rows;
  }

  static MeshFilterPush? _decodeFilterPush(Uint8List b, int at, int len) {
    const header = 5;
    const entry = 5;
    if (len < header) return null;
    final n = b[at + 4];
    final results = <MeshFilterResult>[];
    for (var i = 0; i < n; i++) {
      final o = at + header + i * entry;
      if (o + entry > at + len) break;
      results.add((id: _nodeIdFromBytes(b, o), status: b[o + 2], filterMacs: b[o + 3], filterUuids: b[o + 4]));
    }
    return (seq: b[at], macs: b[at + 1], uuids: b[at + 2], expected: b[at + 3], results: results);
  }

  static List<MeshNodeDetail> _decodeNodeDetails(Uint8List b, ByteData v, int at, int len) {
    const entry = 15;
    final out = <MeshNodeDetail>[];
    for (var o = at; o + entry <= at + len; o += entry) {
      final code = b[o + 6];
      out.add((
        id: _nodeIdFromBytes(b, o),
        fwVersion: v.getUint32(o + 2, Endian.little),
        board: code < meshBoardCodes.length ? meshBoardCodes[code] : '',
        uptimeS: v.getUint32(o + 7, Endian.little),
        filterMacs: b[o + 11],
        filterUuids: b[o + 12],
        peerCount: b[o + 13],
        ageS: b[o + 14] * 10,
      ));
    }
    return out;
  }

  // -- Private helpers --

  static String? clientApOf(List<int> data) {
    if (data.length < 80 || (data[0] & 0x7F) != Engine.wardrive.index || data[13] != wardriveClientMethod) return null;
    if (data.sublist(74, 80).every((b) => b == 0)) return null;
    return _decodeMac(Uint8List.fromList(data), 74);
  }

  static String _decodeMac(Uint8List bytes, int offset) {
    return List.generate(
      6,
      (i) => bytes[offset + i].toRadixString(16).padLeft(2, '0'),
    ).join(':');
  }

  static Uint8List _encodeMac(String mac) {
    return parseMacToBytes(mac);
  }

  static Uint8List parseMacToBytes(String mac) {
    final cleaned = mac.replaceAll(RegExp(r'[^0-9a-fA-F]'), '');
    // Standard 6-byte MAC (12 hex chars)
    if (cleaned.length == 12) {
      return Uint8List.fromList(
        List.generate(6, (i) => int.parse(cleaned.substring(i * 2, i * 2 + 2), radix: 16)),
      );
    }
    // Colon-separated MAC (AA:BB:CC:DD:EE:FF)
    final parts = mac.split(':');
    if (parts.length == 6) {
      return Uint8List.fromList(
        parts.map((p) => int.parse(p, radix: 16)).toList(),
      );
    }
    if (cleaned.length >= 12) {
      final tail = cleaned.substring(cleaned.length - 12);
      return Uint8List.fromList(
        List.generate(6, (i) => int.parse(tail.substring(i * 2, i * 2 + 2), radix: 16)),
      );
    }
    // Fallback: zero MAC
    return Uint8List(6);
  }

  static String _decodeMethod(Engine engine, int method) {
    return switch (engine) {
      Engine.flockWifi => const [
          'oui_addr1',
          'oui_addr2',
          'oui_addr3',
          'ssid',
          'wildcard_probe',
          'wildcard_probe_ie_sig',
        ][method.clamp(0, 5)],
      Engine.flockBle => const [
          'oui_match',
          'name_match',
          'mfg_id',
          'raven_uuid',
          'gatt_uuid',
          'nordic_dfu',
        ][method.clamp(0, 5)],
      Engine.skySpy => const [
          'odid_ble',
          'odid_nan',
          'odid_beacon',
          'drone_vendor',
          'odid_fpv',
        ][method.clamp(0, 4)],
      Engine.detector => const [
          'ble_watchlist',
          'wifi_watchlist',
          'tracker',
          'flipper',
          'deauth_storm',
          'probe_ssid',
          'pwnagotchi',
          'glasses',
          'axon',
          'camera',
          'amazon',
          'evil_twin',
          'karma',
          'mesh',
          'join_flood',
          'tag_flood',
          'beacon_flood',
          'wearable_cam',
          'vehicle',
          'drone_ble',
        ][method.clamp(0, 19)],
      Engine.foxhunter => const ['ble_proximity', 'wifi_proximity'][method.clamp(0, 1)],
      Engine.uniPwn => 'unitree_ble',
      Engine.wardrive => wardriveMethods[method.clamp(0, wardriveMethods.length - 1)],
      Engine.pcap => 'pcap',
      Engine.axeoff => 'axon',
      Engine.bleSniff => 'ble_sniff',
      Engine.sdr => 'sdr',
    };
  }

  static FlockExtension _decodeFlockExtension(Uint8List ext) {
    final isRaven = ext.isNotEmpty && ext[0] == 1;
    String? ravenFw;
    if (ext.length > 1) {
      ravenFw = _extractString(ext, 1, 16);
    }
    final signals = ext.length > 50 ? ext[50] : 0;
    return FlockExtension(
      isRaven: isRaven,
      ravenFirmware: ravenFw,
      signals: signals,
    );
  }

  static const odidInvalidAltitude = -1000;
  static const odidInvalidSpeed = 255;
  static const odidInvalidVertSpeed = 63;
  static const odidInvalidDirection = 361;
  static const odidInvalidTimestamp = 0xFFFF;
  static const odidMaxTimestampTenths = 36000;

  static int? _odidAlt(int v) => v == odidInvalidAltitude ? null : v;

  static OdidExtension _decodeOdidExtension(Uint8List ext) {
    if (ext.length < 88) return const OdidExtension();
    final view = ByteData.sublistView(ext);
    final speed = view.getInt16(62, Endian.little);
    final heading = view.getInt16(64, Endian.little);
    final vSpeed = ext.length >= 110 ? view.getInt16(108, Endian.little) : null;
    final ts = ext.length >= 122 ? view.getUint16(120, Endian.little) : null;
    return OdidExtension(
      uavId: _extractString(ext, 0, 21),
      operatorId: _extractString(ext, 21, 21),
      droneLat: view.getFloat64(42, Endian.little),
      droneLon: view.getFloat64(50, Endian.little),
      altitudeMsl: _odidAlt(view.getInt16(58, Endian.little)),
      heightAgl: _odidAlt(view.getInt16(60, Endian.little)),
      droneSpeed: speed >= odidInvalidSpeed ? null : speed,
      droneHeading: heading >= odidInvalidDirection ? null : heading,
      pilotLat: view.getFloat64(66, Endian.little),
      pilotLon: view.getFloat64(74, Endian.little),
      selfId: ext.length >= 106 ? _extractString(ext, 82, 24) : null,
      altitudeBaro: ext.length >= 108 ? _odidAlt(view.getInt16(106, Endian.little)) : null,
      vertSpeed: vSpeed == null || vSpeed.abs() >= odidInvalidVertSpeed ? null : vSpeed,
      operatorAlt: ext.length >= 112 ? _odidAlt(view.getInt16(110, Endian.little)) : null,
      areaCount: ext.length >= 114 ? view.getUint16(112, Endian.little) : null,
      areaRadius: ext.length >= 116 ? view.getUint16(114, Endian.little) : null,
      areaCeiling: ext.length >= 118 ? _odidAlt(view.getInt16(116, Endian.little)) : null,
      areaFloor: ext.length >= 120 ? _odidAlt(view.getInt16(118, Endian.little)) : null,
      locTimestamp: ts == null || ts > odidMaxTimestampTenths ? null : ts,
      uaType: ext.length >= 123 ? ext[122] : null,
      idType: ext.length >= 124 ? ext[123] : null,
      opIdType: ext.length >= 125 ? ext[124] : null,
      opLocationType: ext.length >= 126 ? ext[125] : null,
      classification: ext.length >= 127 ? ext[126] : null,
      categoryEu: ext.length >= 128 ? ext[127] : null,
      classEu: ext.length >= 129 ? ext[128] : null,
      heightType: ext.length >= 130 ? ext[129] : null,
      status: ext.length >= 131 ? ext[130] : null,
      horizAcc: ext.length >= 132 ? ext[131] : null,
      vertAcc: ext.length >= 133 ? ext[132] : null,
      baroAcc: ext.length >= 134 ? ext[133] : null,
      speedAcc: ext.length >= 135 ? ext[134] : null,
      selfIdType: ext.length >= 136 ? ext[135] : null,
    );
  }

  static UnipwnExtension _decodeUnipwnExtension(Uint8List ext) {
    if (ext.isEmpty) {
      return const UnipwnExtension(robotType: 'unknown');
    }
    final robotType = _extractString(ext, 0, 8);
    final exploited = ext.length > 8 && ext[8] == 1;
    return UnipwnExtension(robotType: robotType, exploited: exploited);
  }

  static DetectorExtension _decodeDetectorExtension(Uint8List ext) {
    if (ext.isEmpty) return const DetectorExtension();
    final isFullMac = ext[0] == 1;
    String? desc;
    if (ext.length > 1) {
      desc = _extractString(ext, 1, 32);
    }
    final confidence = ext.length > 33 ? ext[33] : 0;
    final evidence = ext.length > 34 ? ext[34] : 0;
    return DetectorExtension(
        isFullMac: isFullMac, filterDescription: desc, confidence: confidence, evidence: evidence);
  }

  static WardriveExtension _decodeWardriveExtension(Uint8List ext) {
    if (ext.isEmpty) return const WardriveExtension();
    final ssid = _extractString(ext, 0, 33);
    final authMode = ext.length > 33 ? ext[33] : 0;
    final deviceName = ext.length > 34 ? _extractString(ext, 34, 21) : '';
    var advRaw = const <int>[];
    if (ext.length > 55) {
      final n = ext[55];
      if (n > 0 && ext.length >= 56 + n) advRaw = List<int>.unmodifiable(ext.sublist(56, 56 + n));
    }
    final out = WardriveExtension(
      ssid: ssid,
      authMode: authMode,
      deviceName: deviceName,
    );
    if (advRaw.isNotEmpty) wardriveAdvRaw[out] = advRaw;
    return out;
  }

  static String _extractString(Uint8List data, int offset, int maxLen) {
    final end = (offset + maxLen).clamp(0, data.length);
    final slice = data.sublist(offset, end);
    final nullIndex = slice.indexOf(0);
    final trimmed = nullIndex >= 0 ? slice.sublist(0, nullIndex) : slice;
    final text = utf8.decode(trimmed, allowMalformed: true);
    return String.fromCharCodes(
        text.runes.where((r) => r >= 0x20 && (r < 0x7f || r > 0x9f)));
  }

  // -- Orchestration --

  /// Encode orchestration command: command[1] engineId[1] payloadLen[1] payload[N]
  static Uint8List encodeOrchestrationCommand({
    required int command,
    required int engineId,
    Uint8List? payload,
  }) {
    final payloadLen = payload?.length ?? 0;
    final buf = Uint8List(3 + payloadLen);
    buf[0] = command;
    buf[1] = engineId;
    buf[2] = payloadLen;
    if (payload != null && payloadLen > 0) {
      buf.setRange(3, 3 + payloadLen, payload);
    }
    return buf;
  }

}

class WdLogRow {
  const WdLogRow({
    required this.mac,
    required this.rssi,
    required this.channel,
    required this.authMode,
    required this.isBle,
    required this.name,
    required this.latitude,
    required this.longitude,
    required this.altitude,
    required this.accuracy,
    required this.seenAt,
  });

  final String mac;
  final int rssi;
  final int channel;
  final int authMode;
  final bool isBle;
  final String name;
  final double latitude;
  final double longitude;
  final double altitude;
  final double accuracy;
  final DateTime seenAt;
}

class WdLogFrame {
  const WdLogFrame.header(int this.total, int this.dropped) : row = null, isEnd = false;
  const WdLogFrame.row(WdLogRow this.row) : total = null, dropped = null, isEnd = false;
  const WdLogFrame.end() : row = null, total = null, dropped = null, isEnd = true;

  final int? total;
  final int? dropped;
  final WdLogRow? row;
  final bool isEnd;
}

class SpoolHeader {
  final int count;
  final int dropped;
  final int deviceNowMs;
  const SpoolHeader({required this.count, required this.dropped, required this.deviceNowMs});
}
