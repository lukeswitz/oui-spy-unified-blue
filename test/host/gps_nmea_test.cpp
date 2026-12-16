// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#include <stdio.h>
#include <stdlib.h>
#include "hw_gps_fix.h"
#include "mesh_gps.h"

static int g_fail = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); g_fail++; } } while (0)

static const char kNode[MESH_NODE_ID_LEN] = {'A', 'B', '1', '2', 0};
static const char kMgr[MESH_NODE_ID_LEN] = {'0', 'A', '0', 'B', 0};

static void feed(TinyGPSPlus& gps, const char* s) {
    while (*s) gps.encode(*s++);
}

static int32_t le32(const uint8_t* p) {
    return (int32_t)((uint32_t)p[0] | ((uint32_t)p[1] << 8) | ((uint32_t)p[2] << 16) | ((uint32_t)p[3] << 24));
}

static bool near1(int32_t a, int32_t b) { return labs((long)a - (long)b) <= 1; }

static void fixToStatus(const char* nmea, int32_t wantLat, int32_t wantLon, int16_t wantAlt,
                        uint16_t wantAccDm, uint8_t wantSats) {
    TinyGPSPlus gps;
    feed(gps, nmea);
    GpsData g;
    CHECK(hwGpsTakeFix(gps, 1000, &g));

    MeshNodeGpsPacket p;
    CHECK(meshGpsPack(kNode, g.latitude, g.longitude, g.altitude, g.accuracy, g.satellite_count, 0, &p));
    printf("[NMEA] lat_e7=%d lon_e7=%d alt_m=%d acc_dm=%u sats=%u\n", p.lat_e7, p.lon_e7, p.alt_m, p.accuracy_dm, p.satellites);
    CHECK(near1(p.lat_e7, wantLat));
    CHECK(near1(p.lon_e7, wantLon));
    CHECK(p.alt_m == wantAlt);
    CHECK(p.accuracy_dm == wantAccDm);
    CHECK(p.satellites == wantSats);

    CHECK(meshGpsValid(&p, kMgr));
    MeshGpsTable t;
    memset(&t, 0, sizeof(t));
    meshGpsStore(&t, &p, 20000);
    MeshNodeGps got[MESH_GPS_SLOTS];
    size_t n = meshGpsCollect(&t, got, MESH_GPS_SLOTS, 20000, MESH_GPS_TTL_MS);
    CHECK(n == 1);
    uint8_t buf[64];
    size_t end = meshGpsAppendTlv(buf, 0, sizeof(buf), got, n, 20000);
    CHECK(end == 2 + MESH_GPS_TLV_ENTRY);
    CHECK(buf[0] == MESH_GPS_TLV_TYPE && buf[1] == MESH_GPS_TLV_ENTRY);
    CHECK(buf[2] == 0xAB && buf[3] == 0x12);
    CHECK(le32(buf + 4) == p.lat_e7);
    CHECK(le32(buf + 8) == p.lon_e7);
    CHECK((int16_t)(buf[12] | (buf[13] << 8)) == p.alt_m);
    CHECK((uint16_t)(buf[14] | (buf[15] << 8)) == p.accuracy_dm);
    CHECK(buf[16] == p.satellites && buf[17] == 0);
}

int main(void) {
    fixToStatus("$GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*47\r\n"
                "$GPRMC,123519,A,4807.038,N,01131.000,E,022.4,084.4,230394,003.1,W*6A\r\n",
                481173000, 115166667, 545, 45, 8);
    fixToStatus("$GPGGA,123520,3352.129,S,15112.558,W,1,06,1.2,-12.6,M,0.0,M,,*64\r\n",
                -338688167, -1512093000, -13, 60, 6);

    {
        TinyGPSPlus gps;
        GpsData g;
        feed(gps, "$GPGGA,123521,,,,,0,00,99.9,,M,,M,,*77\r\n");
        CHECK(!hwGpsTakeFix(gps, 1000, &g));
        feed(gps, "$GPGGA,123522,4807.038,N,01131.000,E,1,03,25.0,545.4,M,46.9,M,,*7A\r\n");
        CHECK(!hwGpsTakeFix(gps, 1000, &g));
        feed(gps, "$GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*48\r\n");
        CHECK(!hwGpsTakeFix(gps, 1000, &g));
        CHECK(gps.failedChecksum() == 1);
        feed(gps, "$GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*47\r\n");
        CHECK(hwGpsTakeFix(gps, 1000, &g));
        CHECK(!hwGpsTakeFix(gps, 1000, &g));
        CHECK(g.timestamp_ms == 1000);
    }

    {
        MeshNodeGpsPacket p;
        CHECK(meshGpsPack(kNode, 48.1173, 11.5, 0, 0, 8, MESH_GPS_FIX_MAX_AGE_MS, &p));
        CHECK(!meshGpsPack(kNode, 48.1173, 11.5, 0, 0, 8, MESH_GPS_FIX_MAX_AGE_MS + 1, &p));
    }

    if (g_fail) { printf("gps_nmea: %d FAIL\n", g_fail); return 1; }
    printf("gps_nmea: all PASS\n");
    return 0;
}
