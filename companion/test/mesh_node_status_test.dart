// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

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

List<int> _gps(int idHi, int idLo, int latE7, int lonE7, {int altM = 0, int accDm = 0, int sats = 0, int age10 = 0}) {
  int b(int v, int s) => (v >> s) & 0xFF;
  return [
    idHi, idLo,
    b(latE7, 0), b(latE7, 8), b(latE7, 16), b(latE7, 24),
    b(lonE7, 0), b(lonE7, 8), b(lonE7, 16), b(lonE7, 24),
    b(altM, 0), b(altM, 8),
    b(accDm, 0), b(accDm, 8),
    sats, age10,
  ];
}

void main() {
  test('node GPS block decodes position, altitude, accuracy, satellites and age', () {
    final body = [
      ..._gps(0xAB, 0x12, 515074000, -1278000, altM: 42, accDm: 25, sats: 11, age10: 0),
      ..._gps(0xCD, 0x34, -338688197, 1512092955, altM: -5, accDm: 0, sats: 6, age10: 3),
    ];
    final s = BleProtocol.decodeMeshStatus([..._base(2), BleProtocol.meshTlvNodeGps, body.length, ...body]);
    expect(s.nodeGps, hasLength(2));
    final a = s.nodeGps[0];
    expect(a.id, 'AB12');
    expect(a.latitude, closeTo(51.5074, 1e-7));
    expect(a.longitude, closeTo(-0.1278, 1e-7));
    expect(a.altitudeM, 42);
    expect(a.accuracyM, closeTo(2.5, 1e-9));
    expect(a.satellites, 11);
    expect(a.ageS, 0);
    final c = s.nodeGps[1];
    expect(c.id, 'CD34');
    expect(c.latitude, closeTo(-33.8688197, 1e-7));
    expect(c.longitude, closeTo(151.2092955, 1e-7));
    expect(c.altitudeM, -5);
    expect(c.accuracyM, 0);
    expect(c.ageS, 30);
  });

  test('node GPS block decodes the exact bytes the firmware encoder produces (test/host/mesh_gps_test.cpp kGolden)', () {
    const golden = [
      0x07, 0x20,
      0xAB, 0x12, 0xD0, 0x67, 0xB3, 0x1E, 0xD0, 0x7F, 0xEC, 0xFF, 0x2A, 0x00, 0x19, 0x00, 0x0B, 0x00,
      0xCD, 0x34, 0x3B, 0x07, 0xD0, 0xEB, 0x1B, 0xB5, 0x20, 0x5A, 0xFB, 0xFF, 0x00, 0x00, 0x06, 0x03,
    ];
    final s = BleProtocol.decodeMeshStatus([..._base(2), ...golden]);
    expect(s.nodeGps, hasLength(2));
    final a = s.nodeGps[0];
    expect(a.id, 'AB12');
    expect(a.latitude, closeTo(51.5074, 1e-9));
    expect(a.longitude, closeTo(-0.1278, 1e-9));
    expect(a.altitudeM, 42);
    expect(a.accuracyM, closeTo(2.5, 1e-9));
    expect(a.satellites, 11);
    expect(a.ageS, 0);
    final b = s.nodeGps[1];
    expect(b.id, 'CD34');
    expect(b.latitude, closeTo(-33.8688197, 1e-9));
    expect(b.longitude, closeTo(151.2092955, 1e-9));
    expect(b.altitudeM, -5);
    expect(b.accuracyM, 0);
    expect(b.satellites, 6);
    expect(b.ageS, 30);
  });

  test('node GPS entries from two GPS blocks in one status are all kept', () {
    final a = _gps(0xAB, 0x12, 100000000, 200000000, sats: 7);
    final b = _gps(0xCD, 0x34, 110000000, 210000000, sats: 5);
    final s = BleProtocol.decodeMeshStatus([
      ..._base(1),
      BleProtocol.meshTlvNodeGps, a.length, ...a,
      BleProtocol.meshTlvEngineExt, 3, 0xAB, 0x12, 0x01,
      BleProtocol.meshTlvNodeGps, b.length, ...b,
    ]);
    expect(s.nodeGps.map((g) => g.id), ['AB12', 'CD34']);
  });

  test('node GPS block drops 0,0 and out-of-range entries and a cut-off tail', () {
    final body = [
      ..._gps(0x01, 0x01, 0, 0),
      ..._gps(0xAB, 0x12, 100000000, 200000000),
      ..._gps(0x02, 0x02, 950000000, 0),
      0x11, 0x22, 0x33,
    ];
    final s = BleProtocol.decodeMeshStatus([..._base(1), BleProtocol.meshTlvNodeGps, body.length, ...body]);
    expect(s.nodeGps.map((g) => g.id), ['AB12']);
    expect(BleProtocol.decodeMeshStatus(_base(1)).nodeGps, isEmpty);
  });

  test('node GPS block after other blocks still decodes', () {
    final d = _detail(0xAB, 0x12);
    final g = _gps(0xAB, 0x12, 100000000, 200000000, sats: 7);
    final s = BleProtocol.decodeMeshStatus([
      ..._base(1),
      BleProtocol.meshTlvNodeDetail, d.length, ...d,
      BleProtocol.meshTlvEngineExt, 3, 0xAB, 0x12, 0x01,
      BleProtocol.meshTlvNodeGps, g.length, ...g,
    ]);
    expect(s.details.single.id, 'AB12');
    expect(s.nodeGps.single.satellites, 7);
  });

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
}
