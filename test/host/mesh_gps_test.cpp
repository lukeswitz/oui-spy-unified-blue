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
    0x07, 0x20,
    0xAB, 0x12, 0xD0, 0x67, 0xB3, 0x1E, 0xD0, 0x7F, 0xEC, 0xFF, 0x2A, 0x00, 0x19, 0x00, 0x0B, 0x00,
    0xCD, 0x34, 0x3B, 0x07, 0xD0, 0xEB, 0x1B, 0xB5, 0x20, 0x5A, 0xFB, 0xFF, 0x00, 0x00, 0x06, 0x03,
};

static void testPack(void) {
    MeshNodeGpsPacket p;
    CHECK(meshGpsPack(kA, 51.5074, -0.1278, 42.4, 2.5, 11, 0, &p));
    CHECK(p.pkt_type == MESH_GPS_PKT_TYPE);
    CHECK(memcmp(p.source_node_id, kA, MESH_NODE_ID_LEN) == 0);
    CHECK(p.lat_e7 == 515074000);
    CHECK(p.lon_e7 == -1278000);
    CHECK(p.alt_m == 42);
    CHECK(p.accuracy_dm == 25);
    CHECK(p.satellites == 11);

    CHECK(meshGpsPack(kA, -33.8688197, 151.2092955, -5.6, 0.0, 6, 0, &p));
    CHECK(p.lat_e7 == -338688197);
    CHECK(p.lon_e7 == 1512092955);
    CHECK(p.alt_m == -6);
    CHECK(p.accuracy_dm == 0);

    CHECK(meshGpsPack(kA, 90.0, -180.0, 0, 0, 0, 0, &p));
    CHECK(p.lat_e7 == 900000000 && p.lon_e7 == -1800000000);

    CHECK(meshGpsPack(kA, 10.0, 20.0, 99999.0, 9999.0, 4, 0, &p));
    CHECK(p.alt_m == 32767);
    CHECK(p.accuracy_dm == 65535);
    CHECK(meshGpsPack(kA, 10.0, 20.0, -99999.0, -3.0, 4, 0, &p));
    CHECK(p.alt_m == -32768);
    CHECK(p.accuracy_dm == 0);
    CHECK(meshGpsPack(kA, 10.0, 20.0, NAN, NAN, 4, 0, &p));
    CHECK(p.alt_m == 0 && p.accuracy_dm == 0);

    CHECK(!meshGpsPack(kA, 0.0, 0.0, 0, 0, 5, 0, &p));
    CHECK(!meshGpsPack(kA, 90.0001, 0.5, 0, 0, 5, 0, &p));
    CHECK(!meshGpsPack(kA, 0.5, -180.0001, 0, 0, 5, 0, &p));
    CHECK(!meshGpsPack(kA, NAN, 1.0, 0, 0, 5, 0, &p));
    CHECK(!meshGpsPack(kA, 1.0, INFINITY, 0, 0, 5, 0, &p));
    const char empty[MESH_NODE_ID_LEN] = {0};
    CHECK(!meshGpsPack(empty, 1.0, 1.0, 0, 0, 5, 0, &p));
    CHECK(!meshGpsPack(nullptr, 1.0, 1.0, 0, 0, 5, 0, &p));
}

static void testValid(void) {
    MeshNodeGpsPacket p;
    meshGpsPack(kA, 10.0, 20.0, 0, 0, 5, 0, &p);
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

static void testTlv(void) {
    uint8_t buf[600];
    MeshNodeGps g[MESH_GPS_SLOTS + 2];
    memset(g, 0, sizeof(g));
    memcpy(g[0].id, kA, MESH_NODE_ID_LEN);
    g[0].lat_e7 = 515074000; g[0].lon_e7 = -1278000; g[0].alt_m = -20; g[0].accuracy_dm = 42;
    g[0].satellites = 25; g[0].rx_ms = 11000;
    memcpy(g[1].id, kB, MESH_NODE_ID_LEN);
    g[1].lat_e7 = -338688197; g[1].lon_e7 = 1512092955; g[1].alt_m = -5; g[1].accuracy_dm = 0;
    g[1].satellites = 6; g[1].rx_ms = 0;

    CHECK(meshGpsAppendTlv(buf, 7, sizeof(buf), g, 0, 0) == 7);

    size_t end = meshGpsAppendTlv(buf, 0, sizeof(buf), g, 2, 39999);
    CHECK(end == 2 + 2 * MESH_GPS_TLV_ENTRY);
    CHECK(buf[0] == MESH_GPS_TLV_TYPE && buf[1] == 2 * MESH_GPS_TLV_ENTRY);
    CHECK(buf[2] == 0xAB && buf[3] == 0x12);
    CHECK(buf[17] == 2);
    CHECK(buf[18] == 0xCD && buf[19] == 0x34);
    CHECK(buf[33] == 3);

    g[0].alt_m = 42; g[0].accuracy_dm = 25; g[0].satellites = 11; g[0].rx_ms = 39999;
    g[1].rx_ms = 0;
    end = meshGpsAppendTlv(buf, 0, sizeof(buf), g, 2, 39999);
    CHECK(end == sizeof(kGolden));
    CHECK(memcmp(buf, kGolden, sizeof(kGolden)) == 0);
    printf("[GPS-TLV]");
    for (size_t i = 0; i < end; i++) printf(" %02X", buf[i]);
    printf("\n");

    g[1].rx_ms = 0;
    CHECK(meshGpsAppendTlv(buf, 0, sizeof(buf), &g[1], 1, 3000000u) == 18 && buf[17] == 255);

    CHECK(meshGpsAppendTlv(buf, 10, 11, g, 2, 0) == 10);
    CHECK(meshGpsAppendTlv(buf, 10, 12 + MESH_GPS_TLV_ENTRY - 1, g, 2, 0) == 10);
    end = meshGpsAppendTlv(buf, 10, 12 + MESH_GPS_TLV_ENTRY, g, 2, 0);
    CHECK(end == 12 + MESH_GPS_TLV_ENTRY && buf[11] == MESH_GPS_TLV_ENTRY);
    end = meshGpsAppendTlv(buf, 10, 12 + 2 * MESH_GPS_TLV_ENTRY - 1, g, 2, 0);
    CHECK(end == 12 + MESH_GPS_TLV_ENTRY);

    MeshNodeGps bad = g[0];
    memcpy(bad.id, "ZZ99", MESH_NODE_ID_LEN);
    CHECK(meshGpsAppendTlv(buf, 4, sizeof(buf), &bad, 1, 0) == 4);
    MeshNodeGps mix[2] = {bad, g[1]};
    end = meshGpsAppendTlv(buf, 0, sizeof(buf), mix, 2, 0);
    CHECK(end == 2 + MESH_GPS_TLV_ENTRY && buf[2] == 0xCD);

    MeshNodeGps many[MESH_GPS_SLOTS];
    for (int i = 0; i < MESH_GPS_SLOTS; i++) { many[i] = g[0]; many[i].rx_ms = 0; }
    end = meshGpsAppendTlv(buf, 0, sizeof(buf), many, MESH_GPS_SLOTS, 0);
    CHECK(end == 2 + 15 * MESH_GPS_TLV_ENTRY);
    CHECK(buf[1] == 15 * MESH_GPS_TLV_ENTRY);
}

static size_t countEntries(const uint8_t* buf, size_t end, uint8_t seen[MESH_GPS_SLOTS]) {
    size_t total = 0;
    size_t pos = 0;
    while (pos + 2 <= end) {
        uint8_t type = buf[pos], len = buf[pos + 1];
        if (type == MESH_GPS_TLV_TYPE) {
            for (size_t o = pos + 2; o + MESH_GPS_TLV_ENTRY <= pos + 2 + len; o += MESH_GPS_TLV_ENTRY) {
                seen[buf[o + 1]]++;
                total++;
            }
        }
        pos += 2 + len;
    }
    return total;
}

static void testFrameRotation(void) {
    MeshGpsFrame f;
    memset(&f, 0, sizeof(f));
    f.count = 5;
    for (size_t i = 0; i < f.count; i++) {
        snprintf(f.rows[i].id, MESH_NODE_ID_LEN, "00%02X", (unsigned)i);
        f.rows[i].lat_e7 = 1; f.rows[i].lon_e7 = 1; f.rows[i].rx_ms = 0;
    }

    uint8_t buf[512];
    uint8_t seen[MESH_GPS_SLOTS] = {0};
    size_t off = meshGpsFrameReserved(&f, buf, 0, sizeof(buf), 0);
    CHECK(off == 2 + 2 * MESH_GPS_TLV_ENTRY);
    buf[off] = 0x05; buf[off + 1] = 3; buf[off + 2] = 0; buf[off + 3] = 0; buf[off + 4] = 0;
    off += 5;
    off = meshGpsFrameRest(&f, buf, off, sizeof(buf), 0);
    CHECK(countEntries(buf, off, seen) == 5);
    for (int i = 0; i < 5; i++) CHECK(seen[i] == 1);

    memset(seen, 0, sizeof(seen));
    for (int frame = 0; frame < 5; frame++) {
        size_t limit = 2 + 2 * MESH_GPS_TLV_ENTRY;
        size_t e = meshGpsFrameReserved(&f, buf, 0, limit, 0);
        CHECK(e == limit);
        CHECK(meshGpsFrameRest(&f, buf, e, limit, 0) == e);
        countEntries(buf, e, seen);
    }
    for (int i = 0; i < 5; i++) CHECK(seen[i] == 2);

    memset(seen, 0, sizeof(seen));
    for (int frame = 0; frame < 5; frame++) {
        size_t limit = 2 + MESH_GPS_TLV_ENTRY;
        size_t e = meshGpsFrameReserved(&f, buf, 0, limit, 0);
        countEntries(buf, e, seen);
    }
    for (int i = 0; i < 5; i++) CHECK(seen[i] == 1);

    memset(seen, 0, sizeof(seen));
    for (int frame = 0; frame < 3; frame++) {
        size_t e = meshGpsFrameReserved(&f, buf, 0, 1, 0);
        CHECK(e == 0);
        e = meshGpsFrameReserved(&f, buf, 0, 2 + 2 * MESH_GPS_TLV_ENTRY, 0);
        size_t e2 = meshGpsFrameRest(&f, buf, e, e + 2 + MESH_GPS_TLV_ENTRY, 0);
        countEntries(buf, e2, seen);
    }
    for (int i = 0; i < 5; i++) CHECK(seen[i] >= 1);

    f.count = 0;
    CHECK(meshGpsFrameReserved(&f, buf, 7, sizeof(buf), 0) == 7);
    CHECK(meshGpsFrameRest(&f, buf, 7, sizeof(buf), 0) == 7);

    f.count = 2;
    f.next = 9;
    size_t e = meshGpsFrameReserved(&f, buf, 0, sizeof(buf), 0);
    CHECK(e == 2 + 2 * MESH_GPS_TLV_ENTRY);
    CHECK(meshGpsFrameRest(&f, buf, e, sizeof(buf), 0) == e);
}

int main(void) {
    testPack();
    testValid();
    testTable();
    testTlv();
    testFrameRotation();
    if (g_fail) { printf("mesh_gps: %d FAIL\n", g_fail); return 1; }
    printf("mesh_gps: all PASS\n");
    return 0;
}
