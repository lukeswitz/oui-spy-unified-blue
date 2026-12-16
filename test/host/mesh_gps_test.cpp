// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#include <stdio.h>
#include <math.h>
#include "mesh_gps.h"

static int g_fail = 0;
#define CHECK(c) do { if (!(c)) { printf("FAIL line %d: %s\n", __LINE__, #c); g_fail++; } } while (0)

static const char kA[MESH_NODE_ID_LEN] = {'A', 'B', '1', '2', 0};
static const char kB[MESH_NODE_ID_LEN] = {'C', 'D', '3', '4', 0};

static const uint8_t kGolden[] = {
    0x18, 0x00, 0x01,
    0xAB, 0x12, 0xD0, 0x67, 0xB3, 0x1E, 0xD0, 0x7F, 0xEC, 0xFF, 0x2A, 0x00, 0x19, 0x00, 0x0B, 0x00,
    0xCD, 0x34, 0x3B, 0x07, 0xD0, 0xEB, 0x1B, 0xB5, 0x20, 0x5A, 0xFB, 0xFF, 0x00, 0x00, 0x06, 0x03,
};

static void testPack(void) {
    MeshNodeGpsPacket p;
    CHECK(meshGpsPack(kA, 51.5074, -0.1278, 42.4, 2.5, 11, &p));
    CHECK(p.pkt_type == MESH_GPS_PKT_TYPE);
    CHECK(memcmp(p.source_node_id, kA, MESH_NODE_ID_LEN) == 0);
    CHECK(p.lat_e7 == 515074000);
    CHECK(p.lon_e7 == -1278000);
    CHECK(p.alt_m == 42);
    CHECK(p.accuracy_dm == 25);
    CHECK(p.satellites == 11);

    CHECK(meshGpsPack(kA, -33.8688197, 151.2092955, -5.6, 0.0, 6, &p));
    CHECK(p.lat_e7 == -338688197);
    CHECK(p.lon_e7 == 1512092955);
    CHECK(p.alt_m == -6);
    CHECK(p.accuracy_dm == 0);

    CHECK(meshGpsPack(kA, 90.0, -180.0, 0, 0, 0, &p));
    CHECK(p.lat_e7 == 900000000 && p.lon_e7 == -1800000000);

    CHECK(meshGpsPack(kA, 10.0, 20.0, 99999.0, 9999.0, 4, &p));
    CHECK(p.alt_m == 32767);
    CHECK(p.accuracy_dm == 65535);
    CHECK(meshGpsPack(kA, 10.0, 20.0, -99999.0, -3.0, 4, &p));
    CHECK(p.alt_m == -32768);
    CHECK(p.accuracy_dm == 0);
    CHECK(meshGpsPack(kA, 10.0, 20.0, NAN, NAN, 4, &p));
    CHECK(p.alt_m == 0 && p.accuracy_dm == 0);

    CHECK(!meshGpsPack(kA, 0.0, 0.0, 0, 0, 5, &p));
    CHECK(!meshGpsPack(kA, 90.0001, 0.5, 0, 0, 5, &p));
    CHECK(!meshGpsPack(kA, 0.5, -180.0001, 0, 0, 5, &p));
    CHECK(!meshGpsPack(kA, NAN, 1.0, 0, 0, 5, &p));
    CHECK(!meshGpsPack(kA, 1.0, INFINITY, 0, 0, 5, &p));
    const char empty[MESH_NODE_ID_LEN] = {0};
    CHECK(!meshGpsPack(empty, 1.0, 1.0, 0, 0, 5, &p));
    CHECK(!meshGpsPack(nullptr, 1.0, 1.0, 0, 0, 5, &p));
}

static void testValid(void) {
    MeshNodeGpsPacket p;
    meshGpsPack(kA, 10.0, 20.0, 0, 0, 5, &p);
    CHECK(meshGpsValid(&p, kB));
    CHECK(!meshGpsValid(&p, kA));
    CHECK(meshGpsValid(&p, nullptr));
    MeshNodeGpsPacket q = p;
    q.pkt_type = 0x1D;
    CHECK(!meshGpsValid(&q, kB));
    q = p; q.source_node_id[0] = 0;
    CHECK(!meshGpsValid(&q, kB));
    q = p; q.lat_e7 = 900000001;
    CHECK(!meshGpsValid(&q, kB));
    q = p; q.lat_e7 = -900000001;
    CHECK(!meshGpsValid(&q, kB));
    q = p; q.lon_e7 = 1800000001;
    CHECK(!meshGpsValid(&q, kB));
    q = p; q.lon_e7 = -1800000001;
    CHECK(!meshGpsValid(&q, kB));
    q = p; q.lat_e7 = 0; q.lon_e7 = 0;
    CHECK(!meshGpsValid(&q, kB));
    q = p; q.lat_e7 = 0;
    CHECK(meshGpsValid(&q, kB));
}

static MeshNodeGpsPacket pkt(const char* id, int32_t lat, int32_t lon, uint8_t sats) {
    MeshNodeGpsPacket p;
    memset(&p, 0, sizeof(p));
    p.pkt_type = MESH_GPS_PKT_TYPE;
    memcpy(p.source_node_id, id, MESH_NODE_ID_LEN);
    p.lat_e7 = lat;
    p.lon_e7 = lon;
    p.satellites = sats;
    return p;
}

static void testTable(void) {
    MeshGpsTable t;
    memset(&t, 0, sizeof(t));
    MeshNodeGps out[MESH_GPS_SLOTS];
    MeshNodeGpsPacket a = pkt(kA, 1, 2, 3);
    meshGpsStore(&t, &a, 1000);
    CHECK(meshGpsCollect(&t, out, MESH_GPS_SLOTS, 1000, MESH_GPS_TTL_MS) == 1);
    CHECK(out[0].lat_e7 == 1 && out[0].satellites == 3 && out[0].rx_ms == 1000);

    a = pkt(kA, 5, 6, 7);
    meshGpsStore(&t, &a, 5000);
    CHECK(meshGpsCollect(&t, out, MESH_GPS_SLOTS, 5000, MESH_GPS_TTL_MS) == 1);
    CHECK(out[0].lat_e7 == 5 && out[0].satellites == 7 && out[0].rx_ms == 5000);

    MeshNodeGpsPacket b = pkt(kB, 8, 9, 1);
    meshGpsStore(&t, &b, 6000);
    CHECK(meshGpsCollect(&t, out, MESH_GPS_SLOTS, 6000, MESH_GPS_TTL_MS) == 2);
    CHECK(meshGpsCollect(&t, out, 1, 6000, MESH_GPS_TTL_MS) == 1);

    CHECK(meshGpsCollect(&t, out, MESH_GPS_SLOTS, 5000 + MESH_GPS_TTL_MS, MESH_GPS_TTL_MS) == 2);
    CHECK(meshGpsCollect(&t, out, MESH_GPS_SLOTS, 5001 + MESH_GPS_TTL_MS, MESH_GPS_TTL_MS) == 1);
    CHECK(memcmp(out[0].id, kB, MESH_NODE_ID_LEN) == 0);
    CHECK(t.slot[0].id[0] == 0);
    CHECK(meshGpsCollect(&t, out, MESH_GPS_SLOTS, 6001 + MESH_GPS_TTL_MS, MESH_GPS_TTL_MS) == 0);

    memset(&t, 0, sizeof(t));
    char ids[MESH_GPS_SLOTS + 1][MESH_NODE_ID_LEN];
    for (int i = 0; i <= MESH_GPS_SLOTS; i++) snprintf(ids[i], MESH_NODE_ID_LEN, "%04X", 0x1000 + i);
    for (int i = 0; i < MESH_GPS_SLOTS; i++) {
        MeshNodeGpsPacket p = pkt(ids[i], 10 + i, 20, 1);
        meshGpsStore(&t, &p, 100 + (uint32_t)i);
    }
    MeshNodeGpsPacket fresh = pkt(ids[3], 77, 20, 1);
    meshGpsStore(&t, &fresh, 500);
    MeshNodeGpsPacket extra = pkt(ids[MESH_GPS_SLOTS], 99, 20, 1);
    meshGpsStore(&t, &extra, 600);
    CHECK(meshGpsCollect(&t, out, MESH_GPS_SLOTS, 600, MESH_GPS_TTL_MS) == MESH_GPS_SLOTS);
    bool firstGone = true, extraIn = false, freshKept = false;
    for (int i = 0; i < MESH_GPS_SLOTS; i++) {
        if (memcmp(out[i].id, ids[0], MESH_NODE_ID_LEN) == 0) firstGone = false;
        if (memcmp(out[i].id, ids[MESH_GPS_SLOTS], MESH_NODE_ID_LEN) == 0) extraIn = out[i].lat_e7 == 99;
        if (memcmp(out[i].id, ids[3], MESH_NODE_ID_LEN) == 0) freshKept = out[i].lat_e7 == 77;
    }
    CHECK(firstGone && extraIn && freshKept);

    memset(&t, 0, sizeof(t));
    MeshNodeGpsPacket w1 = pkt(kA, 1, 1, 1), w2 = pkt(kB, 2, 2, 1);
    meshGpsStore(&t, &w1, 0xFFFFF000u);
    meshGpsStore(&t, &w2, 0x00000100u);
    CHECK(meshGpsCollect(&t, out, MESH_GPS_SLOTS, 0x00000200u, MESH_GPS_TTL_MS) == 2);
    for (int i = 2; i < MESH_GPS_SLOTS; i++) {
        MeshNodeGpsPacket p = pkt(ids[i], 3, 3, 1);
        meshGpsStore(&t, &p, 0x00000150u);
    }
    MeshNodeGpsPacket w3 = pkt(ids[MESH_GPS_SLOTS], 4, 4, 1);
    meshGpsStore(&t, &w3, 0x00000300u);
    bool aGone = true;
    size_t n = meshGpsCollect(&t, out, MESH_GPS_SLOTS, 0x00000300u, MESH_GPS_TTL_MS);
    for (size_t i = 0; i < n; i++) if (memcmp(out[i].id, kA, MESH_NODE_ID_LEN) == 0) aGone = false;
    CHECK(aGone);
}

struct Captured {
    uint8_t frame[8][MESH_GPS_FRAME_MAX];
    size_t len[8];
    size_t n;
};

static void capture(const uint8_t* frame, size_t len, void* ctx) {
    Captured* c = (Captured*)ctx;
    if (c->n < 8) {
        memcpy(c->frame[c->n], frame, len);
        c->len[c->n] = len;
    }
    c->n++;
}

static void testFrames(void) {
    MeshNodeGps g[2];
    memset(g, 0, sizeof(g));
    memcpy(g[0].id, kA, MESH_NODE_ID_LEN);
    g[0].lat_e7 = 515074000; g[0].lon_e7 = -1278000; g[0].alt_m = 42; g[0].accuracy_dm = 25;
    g[0].satellites = 11; g[0].rx_ms = 39999;
    memcpy(g[1].id, kB, MESH_NODE_ID_LEN);
    g[1].lat_e7 = -338688197; g[1].lon_e7 = 1512092955; g[1].alt_m = -5; g[1].accuracy_dm = 0;
    g[1].satellites = 6; g[1].rx_ms = 0;

    MeshGpsPager p = {};
    Captured c = {};
    CHECK(meshGpsSendPages(&p, g, 2, 509, 39999, capture, &c) == 1);
    CHECK(c.n == 1 && c.len[0] == sizeof(kGolden));
    CHECK(memcmp(c.frame[0], kGolden, sizeof(kGolden)) == 0);
    printf("[GPS-FRAME]");
    for (size_t i = 0; i < c.len[0]; i++) printf(" %02X", c.frame[0][i]);
    printf("\n");

    c = {};
    g[1].rx_ms = 0;
    CHECK(meshGpsSendPages(&p, &g[1], 1, 509, 3000000u, capture, &c) == 1);
    CHECK(c.len[0] == MESH_GPS_FRAME_HEADER + MESH_GPS_ENTRY && c.frame[0][MESH_GPS_FRAME_HEADER + 15] == 255);

    c = {};
    CHECK(meshGpsSendPages(&p, g, 0, 509, 0, capture, &c) == 0 && c.n == 0);
    CHECK(meshGpsSendPages(&p, g, 2, MESH_GPS_FRAME_HEADER + MESH_GPS_ENTRY - 1, 0, capture, &c) == 0 && c.n == 0);

    MeshNodeGps bad = g[0];
    memcpy(bad.id, "ZZ99", MESH_NODE_ID_LEN);
    c = {};
    CHECK(meshGpsSendPages(&p, &bad, 1, 509, 0, capture, &c) == 0 && c.n == 0);
    MeshNodeGps mix[2] = {bad, g[1]};
    c = {};
    CHECK(meshGpsSendPages(&p, mix, 2, 509, 0, capture, &c) == 1);
    CHECK(c.len[0] == MESH_GPS_FRAME_HEADER + MESH_GPS_ENTRY && c.frame[0][3] == 0xCD && c.frame[0][2] == 1);
}

static void testMeshSizesAndMtus(void) {
    const size_t mtus[] = {23, 27, 185, 247, 251, 512};
    const uint32_t kStatusPeriodMs = 5000;
    for (size_t mi = 0; mi < sizeof(mtus) / sizeof(mtus[0]); mi++) {
        size_t limit = mtus[mi] - 3;
        if (limit > MESH_GPS_FRAME_MAX) limit = MESH_GPS_FRAME_MAX;
        for (size_t n = 1; n <= MESH_GPS_SLOTS; n++) {
            MeshNodeGps rows[MESH_GPS_SLOTS];
            memset(rows, 0, sizeof(rows));
            for (size_t i = 0; i < n; i++) {
                snprintf(rows[i].id, MESH_NODE_ID_LEN, "10%02X", (unsigned)i);
                rows[i].lat_e7 = 100000000 + (int32_t)i;
                rows[i].lon_e7 = 200000000;
            }
            MeshGpsPager p = {};
            unsigned seen[MESH_GPS_SLOTS] = {0};
            size_t calls = 0;
            bool allSeen = false;
            while (!allSeen && calls < 64) {
                Captured c = {};
                size_t sent = meshGpsSendPages(&p, rows, n, limit, 0, capture, &c);
                calls++;
                CHECK(sent >= 1 && sent <= MESH_GPS_PAGES_PER_CALL && sent == c.n);
                for (size_t f = 0; f < c.n && f < 8; f++) {
                    CHECK(c.len[f] <= limit);
                    CHECK(c.frame[f][0] == MESH_GPS_FRAME_OP);
                    CHECK(c.frame[f][1] < c.frame[f][2]);
                    CHECK((c.len[f] - MESH_GPS_FRAME_HEADER) % MESH_GPS_ENTRY == 0);
                    for (size_t o = MESH_GPS_FRAME_HEADER; o + MESH_GPS_ENTRY <= c.len[f]; o += MESH_GPS_ENTRY)
                        seen[c.frame[f][o + 1]]++;
                }
                allSeen = true;
                for (size_t i = 0; i < n; i++) if (!seen[i]) allSeen = false;
            }
            CHECK(allSeen);
            CHECK(calls * kStatusPeriodMs < MESH_GPS_TTL_MS);
            if (!allSeen || calls * kStatusPeriodMs >= MESH_GPS_TTL_MS)
                printf("  mtu=%zu nodes=%zu calls=%zu\n", mtus[mi], n, calls);
        }
    }
}

static void testTxDue(void) {
    MeshGpsTxState s = {};
    CHECK(meshGpsTxDue(&s, 0));
    meshGpsTxDone(&s, 1000);
    CHECK(!meshGpsTxDue(&s, 1000));
    CHECK(meshGpsTxDue(&s, 2000));
    meshGpsTxDone(&s, 2000);
    CHECK(!meshGpsTxDue(&s, 2000));
}

int main(void) {
    testPack();
    testValid();
    testTable();
    testFrames();
    testMeshSizesAndMtus();
    testTxDue();
    if (g_fail) { printf("mesh_gps: %d FAIL\n", g_fail); return 1; }
    printf("mesh_gps: all PASS\n");
    return 0;
}
