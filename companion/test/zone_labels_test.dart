// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:latlong2/latlong.dart';
import 'package:oui_spy/core/db/app_database.dart';
import 'package:oui_spy/features/geofence/geofence_screen.dart';

Geofence _zone(String id, {double? radiusM, List<(double, double)>? shape}) => Geofence(
      id: id,
      name: id,
      zoneType: shape == null ? 'circle' : 'polygon',
      centerLat: 1,
      centerLon: 1,
      radiusM: radiusM,
      polygonJson: shape == null ? null : jsonEncode([for (final (la, lo) in shape) {'lat': la, 'lon': lo}]),
      alertOnFlock: false,
      alertOnDrone: true,
      alertOnPilot: false,
      alertOnAircraft: false,
      alertOnNew: false,
      alertOnStalking: false,
      alertMode: 'notify',
      enabled: true,
      excludeFromWardrive: false,
      createdAt: 0,
    );

void main() {
  Point<double> project(LatLng p) => Point(p.longitude, p.latitude);
  LatLng unproject(Point<double> p) => LatLng(p.y, p.x);

  test('labels on the same spot stack apart', () {
    final out = spreadZoneLabels(
      [const LatLng(100, 100), const LatLng(100, 100), const LatLng(105, 110)],
      project: project,
      unproject: unproject,
    );
    expect(out[0], const LatLng(100, 100));
    expect(out[1], const LatLng(100 + zoneLabelStep, 100));
    expect(out[2], const LatLng(100 + zoneLabelStep * 2, 110));
  });

  test('labels far apart stay where they are', () {
    final a = [const LatLng(0, 0), const LatLng(0, 500), const LatLng(300, 0)];
    expect(spreadZoneLabels(a, project: project, unproject: unproject), a);
  });

  test('smaller zone has smaller area', () {
    final small = _zone('s', radiusM: 400);
    final big = _zone('b', radiusM: 631);
    expect(zoneAreaM2(small), lessThan(zoneAreaM2(big)));
    final square = _zone('p', shape: [(0, 0), (0, 0.001), (0.001, 0.001), (0.001, 0)]);
    expect(zoneAreaM2(square), closeTo(111320.0 * 110540.0 * 1e-6, 500));
  });
}
