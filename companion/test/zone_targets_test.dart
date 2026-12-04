// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

import 'package:drift/drift.dart' as drift;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:oui_spy/core/db/app_database.dart';
import 'package:oui_spy/core/geofence/geofence_filter.dart';

void main() {
  late AppDatabase db;

  setUp(() => db = AppDatabase.forTesting(NativeDatabase.memory()));
  tearDown(() => db.close());

  Future<void> zone(String id, {bool hide = false, bool drone = true, bool pilot = true, bool aircraft = true}) =>
      db.upsertGeofence(GeofencesCompanion(
        id: drift.Value(id),
        name: drift.Value(id),
        zoneType: const drift.Value('circle'),
        centerLat: const drift.Value(10.0),
        centerLon: const drift.Value(20.0),
        radiusM: const drift.Value(500),
        excludeFromWardrive: drift.Value(hide),
        alertOnDrone: drift.Value(drone),
        alertOnPilot: drift.Value(pilot),
        alertOnAircraft: drift.Value(aircraft),
        createdAt: const drift.Value(0),
      ));

  test('new zones alert on drones, pilots and aircraft by default', () async {
    await db.upsertGeofence(const GeofencesCompanion(
      id: drift.Value('d'),
      name: drift.Value('d'),
      zoneType: drift.Value('circle'),
      centerLat: drift.Value(10.0),
      centerLon: drift.Value(20.0),
      radiusM: drift.Value(500),
      createdAt: drift.Value(0),
    ));
    final g = (await db.getAlertGeofences()).single;
    expect(zoneTargetsOf(g), {ZoneTarget.drone, ZoneTarget.pilot, ZoneTarget.aircraft});
  });

  test('each zone alerts only on what it is set to, and only inside', () async {
    await zone('drones', pilot: false, aircraft: false);
    await zone('planes', drone: false, pilot: false);
    await zone('home', hide: true);
    final f = GeofenceFilter(db);
    await f.reload();
    expect(f.alertZonesAt(ZoneTarget.drone, 10.0, 20.0).map((z) => z.id), ['drones']);
    expect(f.alertZonesAt(ZoneTarget.aircraft, 10.0, 20.0).map((z) => z.id), ['planes']);
    expect(f.alertZonesAt(ZoneTarget.pilot, 10.0, 20.0), isEmpty);
    expect(f.watches(ZoneTarget.pilot), isFalse);
    expect(f.alertZonesAt(ZoneTarget.drone, 11.0, 20.0), isEmpty);
    expect(f.isExcluded(10.0, 20.0), isTrue);
  });

  test('a turned-off zone alerts on nothing', () async {
    await zone('off');
    await (db.update(db.geofences)..where((t) => t.id.equals('off')))
        .write(const GeofencesCompanion(enabled: drift.Value(false)));
    final f = GeofenceFilter(db);
    await f.reload();
    expect(f.watches(ZoneTarget.drone), isFalse);
  });
}
