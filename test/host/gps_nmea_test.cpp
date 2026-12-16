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

static uint8_t s_frame[MESH_GPS_FRAME_MAX];
static size_t s_frameLen = 0;

static void keepFrame(const uint8_t* frame, size_t len, void*) {
    memcpy(s_frame, frame, len);
    s_frameLen = len;
}

static bool near1(int32_t a, int32_t b) { return labs((long)a - (long)b) <= 1; }

static void fixToStatus(const char* nmea, int32_t wantLat, int32_t wantLon, int16_t wantAlt,
                        uint16_t wantAccDm, uint8_t wantSats) {
    TinyGPSPlus gps;
    feed(gps, nmea);
    GpsData g;
    CHECK(hwGpsTakeFix(gps, 1000, &g));

    MeshNodeGpsPacket p;
    CHECK(meshGpsPack(kNode, g.latitude, g.longitude, g.altitude, g.accuracy, g.satellite_count, &p));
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
    MeshGpsPager pager = {};
    s_frameLen = 0;
    CHECK(meshGpsSendPages(&pager, got, n, 182, 20000, keepFrame, nullptr) == 1);
    const uint8_t* e = s_frame + MESH_GPS_FRAME_HEADER;
    CHECK(s_frameLen == MESH_GPS_FRAME_HEADER + MESH_GPS_ENTRY);
    CHECK(s_frame[0] == MESH_GPS_FRAME_OP && s_frame[1] == 0 && s_frame[2] == 1);
    CHECK(e[0] == 0xAB && e[1] == 0x12);
    CHECK(le32(e + 2) == p.lat_e7);
    CHECK(le32(e + 6) == p.lon_e7);
    CHECK((int16_t)(e[10] | (e[11] << 8)) == p.alt_m);
    CHECK((uint16_t)(e[12] | (e[13] << 8)) == p.accuracy_dm);
    CHECK(e[14] == p.satellites && e[15] == 0);
}

struct SimResult {
    unsigned sends;
    int64_t lastSendMs;
    int64_t lastSentFixMs;
    bool resentSameFix;
};

static SimResult simulateNode(uint32_t sentencePeriodMs, int64_t fixLostAtMs, int64_t endMs) {
    static const char kFix[] = "$GPGGA,123519,4807.038,N,01131.000,E,1,08,0.9,545.4,M,46.9,M,,*47\r\n";
    static const char kNoFix[] = "$GPGGA,123521,,,,,0,00,99.9,,M,,M,,*77\r\n";
    TinyGPSPlus gps;
    GpsData current = {};
    bool hwGpsFix = false;
    int64_t lastChar = 0;
    MeshGpsTxState tx = {};
    uint8_t tick = 0;
    SimResult r = {0, -1, -1, false};
    for (int64_t t = 0; t <= endMs; t += 10) {
        if (t % sentencePeriodMs == 0) {
            feed(gps, t < fixLostAtMs ? kFix : kNoFix);
            lastChar = t;
        }
        if (hwGpsFix && t - lastChar > 5000) hwGpsFix = false;
        GpsData g;
        if (hwGpsTakeFix(gps, t, &g)) {
            current = g;
            hwGpsFix = true;
        }
        if (t % 1500 == 0 && (tick++ & 3) == 2 && hwGpsFix) {
            MeshNodeGpsPacket p;
            if (meshGpsTxDue(&tx, current.timestamp_ms) &&
                meshGpsPack(kNode, current.latitude, current.longitude, current.altitude, current.accuracy,
                            current.satellite_count, &p)) {
                if (r.sends && current.timestamp_ms == r.lastSentFixMs) r.resentSameFix = true;
                meshGpsTxDone(&tx, current.timestamp_ms);
                r.sends++;
                r.lastSendMs = t;
                r.lastSentFixMs = current.timestamp_ms;
            }
        }
    }
    return r;
}

static void testModuleRates(void) {
    const uint32_t periods[] = {200, 1000, 5000, 10000, 30000};
    for (size_t i = 0; i < sizeof(periods) / sizeof(periods[0]); i++) {
        SimResult r = simulateNode(periods[i], 60000, 180000);
        printf("[SIM] sentence every %5u ms: %u sends, last send at %lld ms, last fix sent from %lld ms\n",
               periods[i], r.sends, (long long)r.lastSendMs, (long long)r.lastSentFixMs);
        CHECK(r.sends > 0);
        CHECK(!r.resentSameFix);
        CHECK(r.lastSentFixMs < 60000);
        CHECK(r.lastSendMs < 60000 + 6000);
    }
    SimResult steady = simulateNode(1000, 1000000, 60000);
    CHECK(steady.sends >= 9 && steady.sends <= 11);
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

    testModuleRates();

    if (g_fail) { printf("gps_nmea: %d FAIL\n", g_fail); return 1; }
    printf("gps_nmea: all PASS\n");
    return 0;
}
