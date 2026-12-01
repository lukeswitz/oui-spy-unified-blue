// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'dart:async';

import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:geolocator/geolocator.dart';
import 'package:oui_spy/core/ble/ble_manager.dart';
import 'package:oui_spy/core/db/app_database.dart';
import 'package:oui_spy/core/geofence/geofence_filter.dart';
import 'package:oui_spy/core/gps/gps_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeGeolocator extends GeolocatorPlatform {
  _FakeGeolocator(this.lastKnown);

  final Position? lastKnown;
  int streams = 0;
  final controller = StreamController<Position>.broadcast();

  @override
  Future<bool> isLocationServiceEnabled() async => true;

  @override
  Future<LocationPermission> checkPermission() async => LocationPermission.always;

  @override
  Future<Position?> getLastKnownPosition({bool forceLocationManager = false}) async => lastKnown;

  @override
  Stream<Position> getPositionStream({LocationSettings? locationSettings}) {
    streams++;
    return controller.stream;
  }
}

Position _pos(DateTime at) => Position(
      latitude: 40.0,
      longitude: -105.0,
      timestamp: at,
      accuracy: 8,
      altitude: 1600,
      altitudeAccuracy: 3,
      heading: 0,
      headingAccuracy: 0,
      speed: 0,
      speedAccuracy: 0,
    );

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppDatabase db;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    db = AppDatabase.forTesting(NativeDatabase.memory());
  });
  GpsProvider newGps() => GpsProvider(BleManager(), GeofenceFilter(db));

  test('a second start keeps the running stream instead of restarting it', () async {
    final geo = _FakeGeolocator(null);
    GeolocatorPlatform.instance = geo;
    final gps = newGps();
    expect(await gps.start(), isTrue);
    expect(await gps.start(), isTrue);
    expect(await gps.start(), isTrue);
    expect(geo.streams, 1);
    gps.stop();
    expect(await gps.start(), isTrue);
    expect(geo.streams, 2);
    gps.stop();
  });

  test('a recent OS fix is the position at once, before the stream sends one', () async {
    GeolocatorPlatform.instance = _FakeGeolocator(_pos(DateTime.now().subtract(const Duration(seconds: 20))));
    final gps = newGps();
    await gps.start();
    expect(gps.recentPosition()?.latitude, 40.0);
    gps.stop();
  });

  test('an old OS fix is not used', () async {
    GeolocatorPlatform.instance = _FakeGeolocator(_pos(DateTime.now().subtract(const Duration(minutes: 10))));
    final gps = newGps();
    await gps.start();
    expect(gps.recentPosition(), isNull);
    gps.stop();
  });
}
