// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/ble/ble_protocol.dart';
import 'package:oui_spy/core/mesh_node_info.dart';

List<int> _base(int nodes) {
  final out = <int>[1, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, nodes];
  for (var i = 0; i < nodes; i++) {
    out.addAll([...'AB1${i + 2}'.codeUnits, 0, 0, 0x05, 0x01, 0x07, 0x00, 0x00]);
  }
  out.addAll(List.filled(nodes, 1));
  out.addAll(List.filled(nodes, 30));
  out.addAll([0, 0, 0, 0]);
  return out;
}

List<int> _detail(int idHi, int idLo,
        {int fw = 0x000702, int board = 1, int up = 3700, int macs = 5, int uuids = 2, int peers = 3, int age10 = 1}) =>
    [
      idHi, idLo,
      fw & 0xFF, (fw >> 8) & 0xFF, (fw >> 16) & 0xFF, (fw >> 24) & 0xFF,
      board,
      up & 0xFF, (up >> 8) & 0xFF, (up >> 16) & 0xFF, (up >> 24) & 0xFF,
      macs, uuids, peers, age10,
    ];

void main() {
  test('node detail block decodes after the key failure count', () {
    final d = _detail(0xAB, 0x12);
    final s = BleProtocol.decodeMeshStatus([..._base(1), BleProtocol.meshTlvNodeDetail, d.length, ...d]);
    final one = s.details.single;
    expect(one.id, 'AB12');
    expect(one.fwVersion, 0x000702);
    expect(one.board, 'xiao_s3');
    expect(one.uptimeS, 3700);
    expect(one.filterMacs, 5);
    expect(one.filterUuids, 2);
    expect(one.peerCount, 3);
    expect(one.ageS, 10);
  });

  test('two nodes decode in order', () {
    final d = [..._detail(0xAB, 0x12), ..._detail(0xCD, 0x34, macs: 9)];
    final s = BleProtocol.decodeMeshStatus([..._base(2), BleProtocol.meshTlvNodeDetail, d.length, ...d]);
    expect(s.details.map((e) => e.id).toList(), ['AB12', 'CD34']);
    expect(s.details.last.filterMacs, 9);
  });

  test('payload from older firmware has no details', () {
    expect(BleProtocol.decodeMeshStatus(_base(1)).details, isEmpty);
  });

  test('a block cut short by the link MTU is ignored', () {
    final d = _detail(0xAB, 0x12);
    final cut = [..._base(1), BleProtocol.meshTlvNodeDetail, d.length, ...d.take(8)];
    expect(BleProtocol.decodeMeshStatus(cut).details, isEmpty);
  });

  test('unknown blocks are skipped', () {
    final d = _detail(0xAB, 0x12);
    final s = BleProtocol.decodeMeshStatus([
      ..._base(1),
      0x7E, 2, 9, 9,
      BleProtocol.meshTlvNodeDetail, d.length, ...d,
    ]);
    expect(s.details.single.id, 'AB12');
  });

  test('status request encodes with and without a target', () {
    expect(BleProtocol.encodeNodeStatusRequest(null), [0x23, 0x00]);
    expect(BleProtocol.encodeNodeStatusRequest('AB12'), [0x23, 0x00, 0xFE, ...'AB12'.codeUnits, 0x00]);
  });

  List<int> push({int seq = 7, int macs = 6, int uuids = 1, int expected = 4, List<List<int>> results = const []}) {
    final body = [seq, macs, uuids, expected, results.length, for (final r in results) ...r];
    return [BleProtocol.meshTlvFilterPush, body.length, ...body];
  }

  test('filter push block decodes with per-node results', () {
    final s = BleProtocol.decodeMeshStatus([
      ..._base(1),
      ...push(results: [
        [0xAB, 0x12, 0, 6, 1],
        [0xCD, 0x34, 3, 5, 0],
      ]),
    ]);
    final p = s.filterPush!;
    expect(p.seq, 7);
    expect(p.macs, 6);
    expect(p.uuids, 1);
    expect(p.expected, 4);
    expect(p.results.map((r) => (r.id, r.status, r.filterMacs, r.filterUuids)).toList(),
        [('AB12', 0, 6, 1), ('CD34', 3, 5, 0)]);
  });

  test('filter push and node detail blocks decode together', () {
    final d = _detail(0xAB, 0x12);
    final s = BleProtocol.decodeMeshStatus([
      ..._base(1),
      ...push(results: [
        [0xAB, 0x12, 0, 6, 1]
      ]),
      BleProtocol.meshTlvNodeDetail, d.length, ...d,
    ]);
    expect(s.filterPush!.results.single.id, 'AB12');
    expect(s.details.single.id, 'AB12');
  });

  test('no filter push block means null', () {
    expect(BleProtocol.decodeMeshStatus(_base(1)).filterPush, isNull);
  });

  test('summary names refusals and silent nodes', () {
    String label(String id) => 'NODE-$id';
    final all = (seq: 1, macs: 2, uuids: 0, expected: 3, results: <MeshFilterResult>[
      (id: 'AB12', status: 0, filterMacs: 2, filterUuids: 0),
      (id: 'CD34', status: 0, filterMacs: 2, filterUuids: 0),
      (id: 'EF56', status: 0, filterMacs: 2, filterUuids: 0),
    ]);
    expect(filterPushSummary(all, label), 'On 3 of 3 nodes');
    final mixed = (seq: 1, macs: 2, uuids: 0, expected: 4, results: <MeshFilterResult>[
      (id: 'AB12', status: 0, filterMacs: 2, filterUuids: 0),
      (id: 'CD34', status: 3, filterMacs: 1, filterUuids: 0),
      (id: 'EF56', status: 0, filterMacs: 2, filterUuids: 0),
    ]);
    expect(filterPushSummary(mixed, label),
        'On 2 of 4 nodes; NODE-CD34 refused (list too long for it); 1 did not answer');
    final one = (seq: 1, macs: 2, uuids: 0, expected: 1, results: <MeshFilterResult>[
      (id: 'AB12', status: 1, filterMacs: 0, filterUuids: 0),
    ]);
    expect(filterPushSummary(one, label), 'On 0 of 1 node; NODE-AB12 refused (detector not on this build)');
    expect(filterPushSummary((seq: 1, macs: 0, uuids: 0, expected: 0, results: <MeshFilterResult>[]), label), isNull);
  });

  test('node result text', () {
    expect(nodeFilterResultText((id: 'AB12', status: 0, filterMacs: 5, filterUuids: 1)), 'Watchlist: 6 filters');
    expect(nodeFilterResultText((id: 'AB12', status: 2, filterMacs: 5, filterUuids: 1)),
        'Watchlist refused: detector turned off for it');
  });

  List<int> neighbors(List<(List<int>, List<(List<int>, int)>)> rows) {
    final body = <int>[];
    for (final (id, hears) in rows) {
      body.addAll([...id, hears.length]);
      for (final (pid, r) in hears) {
        body.addAll([...pid, r & 0xFF]);
      }
    }
    return [BleProtocol.meshTlvNeighbors, body.length, ...body];
  }

  test('neighbor block decodes rows, negative dBm and unknown strength', () {
    final s = BleProtocol.decodeMeshStatus([
      ..._base(1),
      ...neighbors([
        ([0xAB, 0x12], [([0xCD, 0x34], -60), ([0xEF, 0x56], -84)]),
        ([0xCD, 0x34], [([0xAB, 0x12], -128)]),
      ]),
    ]);
    expect(s.signal.map((r) => r.id).toList(), ['AB12', 'CD34']);
    expect(s.signal[0].hears.map((h) => (h.id, h.rssi)).toList(), [('CD34', -60), ('EF56', -84)]);
    expect(s.signal[1].hears.single.rssi, isNull);
  });

  test('neighbor block cut short drops the incomplete row', () {
    final full = neighbors([
      ([0xAB, 0x12], [([0xCD, 0x34], -60)]),
      ([0xCD, 0x34], [([0xAB, 0x12], -70), ([0xEF, 0x56], -72)]),
    ]);
    final cut = [..._base(1), ...full.sublist(0, full.length - 3)];
    cut[_base(1).length + 1] = full[1] - 3;
    final s = BleProtocol.decodeMeshStatus(cut);
    expect(s.signal.map((r) => r.id).toList(), ['AB12']);
  });

  test('older firmware has no signal rows', () {
    expect(BleProtocol.decodeMeshStatus(_base(1)).signal, isEmpty);
  });

  test('signal levels use the strong, good, weak, poor bands', () {
    expect(signalLevel(-45), SignalLevel.strong);
    expect(signalLevel(-60), SignalLevel.strong);
    expect(signalLevel(-61), SignalLevel.good);
    expect(signalLevel(-70), SignalLevel.good);
    expect(signalLevel(-71), SignalLevel.weak);
    expect(signalLevel(-80), SignalLevel.weak);
    expect(signalLevel(-81), SignalLevel.poor);
    expect(signalLevel(null), SignalLevel.heard);
  });

  test('signal links list each heard peer once per listener, in both directions', () {
    final rows = <MeshSignalRow>[
      (id: 'AB12', hears: [(id: 'CD34', rssi: -55), (id: 'EF56', rssi: null)]),
      (id: 'CD34', hears: [(id: 'AB12', rssi: -75), (id: 'CD34', rssi: -10)]),
    ];
    expect(signalLinks(rows), [
      (from: 'AB12', to: 'CD34', rssi: -55),
      (from: 'AB12', to: 'EF56', rssi: null),
      (from: 'CD34', to: 'AB12', rssi: -75),
    ]);
    expect(signalLinkValue(-55), '-55 dBm');
    expect(signalLinkValue(null), 'Heard');
  });

  test('formatters', () {
    expect(formatFwVersion(0x000702), '0.7.2');
    expect(formatUptime(45), '45s');
    expect(formatUptime(3700), '1h 1m');
    expect(formatUptime(200000), '2d 7h');
    expect(formatAge(4), 'just now');
    expect(formatAge(125), '2m ago');
    final d = (
      id: 'AB12',
      fwVersion: 0x000702,
      board: 'xiao_s3',
      uptimeS: 3700,
      filterMacs: 5,
      filterUuids: 1,
      peerCount: 1,
      ageS: 0,
    );
    expect(nodeDetailSummary(d), '6 filters  ·  up 1h 1m');
    expect(nodeDetailLines(d, 30)[3], 'Hears 1 peer');
  });

  List<int> gpsEntry(int idHi, int idLo,
      {required double lat, required double lon, int altM = 120, int accDm = 35, int sats = 8, int ageS = 4}) {
    final b = ByteData(16);
    b.setUint8(0, idHi);
    b.setUint8(1, idLo);
    b.setInt32(2, (lat * 1e7).round(), Endian.little);
    b.setInt32(6, (lon * 1e7).round(), Endian.little);
    b.setInt16(10, altM, Endian.little);
    b.setUint16(12, accDm, Endian.little);
    b.setUint8(14, sats);
    b.setUint8(15, ageS);
    return b.buffer.asUint8List();
  }

  test('node GPS TLV decodes coordinates, altitude, accuracy, satellites and age', () {
    final body = [
      ...gpsEntry(0xAB, 0x12, lat: 37.7749295, lon: -122.4194155, altM: 42, accDm: 25, sats: 11, ageS: 3),
      ...gpsEntry(0xCD, 0x34, lat: -33.8688197, lon: 151.2092955, altM: -5, accDm: 100, sats: 6, ageS: 19),
    ];
    final s = BleProtocol.decodeMeshStatus([..._base(2), BleProtocol.meshTlvNodeGps, body.length, ...body]);
    expect(s.nodeGps.length, 2);
    expect(s.nodeGps[0].id, 'AB12');
    expect(s.nodeGps[0].latitude, closeTo(37.7749295, 1e-6));
    expect(s.nodeGps[0].longitude, closeTo(-122.4194155, 1e-6));
    expect(s.nodeGps[0].altitude, 42.0);
    expect(s.nodeGps[0].accuracy, closeTo(2.5, 1e-6));
    expect(s.nodeGps[0].satellites, 11);
    expect(s.nodeGps[0].ageS, 3);
    expect(s.nodeGps[1].id, 'CD34');
    expect(s.nodeGps[1].latitude, closeTo(-33.8688197, 1e-6));
    expect(s.nodeGps[1].longitude, closeTo(151.2092955, 1e-6));
    expect(s.nodeGps[1].altitude, -5.0);
    expect(s.nodeGps[1].accuracy, closeTo(10.0, 1e-6));
    expect(s.nodeGps[1].satellites, 6);
    expect(s.nodeGps[1].ageS, 19);
  });

  test('node GPS TLV skips invalid coordinates and truncated entries', () {
    final valid = gpsEntry(0xAB, 0x12, lat: 51.5074, lon: -0.1278);
    final zero = gpsEntry(0xCD, 0x34, lat: 0.0, lon: 0.0);
    final outOfRange = gpsEntry(0xEF, 0x56, lat: 95.0, lon: 10.0);
    final body = [...zero, ...valid, ...outOfRange, 0x11, 0x22, 0x33];
    final s = BleProtocol.decodeMeshStatus([..._base(1), BleProtocol.meshTlvNodeGps, body.length, ...body]);
    expect(s.nodeGps.map((g) => g.id).toList(), ['AB12']);
    expect(BleProtocol.decodeMeshStatus(_base(1)).nodeGps, isEmpty);
  });
}
