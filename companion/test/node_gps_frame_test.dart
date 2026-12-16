// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/ble/ble_protocol.dart';

List<int> _entry(int idHi, int idLo, int latE7, int lonE7, {int altM = 0, int accDm = 0, int sats = 0, int age10 = 0}) {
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
  test('node GPS frame decodes the exact bytes the firmware sends (test/host/mesh_gps_test.cpp kGolden)', () {
    const golden = [
      0x18, 0x00, 0x01,
      0xAB, 0x12, 0xD0, 0x67, 0xB3, 0x1E, 0xD0, 0x7F, 0xEC, 0xFF, 0x2A, 0x00, 0x19, 0x00, 0x0B, 0x00,
      0xCD, 0x34, 0x3B, 0x07, 0xD0, 0xEB, 0x1B, 0xB5, 0x20, 0x5A, 0xFB, 0xFF, 0x00, 0x00, 0x06, 0x03,
    ];
    final g = BleProtocol.decodeNodeGpsFrame(golden)!;
    expect(g, hasLength(2));
    expect(g[0].id, 'AB12');
    expect(g[0].latitude, closeTo(51.5074, 1e-9));
    expect(g[0].longitude, closeTo(-0.1278, 1e-9));
    expect(g[0].altitudeM, 42);
    expect(g[0].accuracyM, closeTo(2.5, 1e-9));
    expect(g[0].satellites, 11);
    expect(g[0].ageS, 0);
    expect(g[1].id, 'CD34');
    expect(g[1].latitude, closeTo(-33.8688197, 1e-9));
    expect(g[1].longitude, closeTo(151.2092955, 1e-9));
    expect(g[1].altitudeM, -5);
    expect(g[1].accuracyM, 0);
    expect(g[1].satellites, 6);
    expect(g[1].ageS, 30);
  });

  test('node GPS frame drops 0,0 and out-of-range entries', () {
    final g = BleProtocol.decodeNodeGpsFrame([
      BleProtocol.sysOpNodeGps, 1, 3,
      ..._entry(0x01, 0x01, 0, 0),
      ..._entry(0xAB, 0x12, 100000000, 200000000),
      ..._entry(0x02, 0x02, 950000000, 0),
      ..._entry(0x03, 0x03, 0, 1810000000),
    ])!;
    expect(g.map((e) => e.id), ['AB12']);
  });

  test('a malformed node GPS frame is refused', () {
    final one = _entry(0xAB, 0x12, 100000000, 200000000);
    expect(BleProtocol.decodeNodeGpsFrame([BleProtocol.sysOpNodeGps, 0, 1, ...one, 0x11]), isNull);
    expect(BleProtocol.decodeNodeGpsFrame([BleProtocol.sysOpNodeGps, 1, 1, ...one]), isNull);
    expect(BleProtocol.decodeNodeGpsFrame([BleProtocol.sysOpNodeFilters, 0, 1, ...one]), isNull);
    expect(BleProtocol.decodeNodeGpsFrame([BleProtocol.sysOpNodeGps, 0]), isNull);
    expect(BleProtocol.decodeNodeGpsFrame([BleProtocol.sysOpNodeGps, 0, 1]), isEmpty);
  });
}
