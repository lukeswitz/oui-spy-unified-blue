// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#ifndef MESH_GPS_H
#define MESH_GPS_H

#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <math.h>
#include "mesh_id.h"

#define MESH_GPS_PKT_TYPE       0x1E
#define MESH_GPS_TTL_MS         60000u
#define MESH_GPS_SLOTS          16
#define MESH_GPS_FRAME_OP       0x18
#define MESH_GPS_FRAME_HEADER   3
#define MESH_GPS_ENTRY          16
#define MESH_GPS_PAGES_PER_CALL 4
#define MESH_GPS_FRAME_MAX      (MESH_GPS_FRAME_HEADER + MESH_GPS_SLOTS * MESH_GPS_ENTRY)

typedef struct __attribute__((packed)) {
    uint8_t  pkt_type;
    char     source_node_id[MESH_NODE_ID_LEN];
    int32_t  lat_e7;
    int32_t  lon_e7;
    int16_t  alt_m;
    uint16_t accuracy_dm;
    uint8_t  satellites;
} MeshNodeGpsPacket;

static_assert(sizeof(MeshNodeGpsPacket) == 19, "MeshNodeGpsPacket is a mesh wire format");

struct MeshNodeGps {
    char     id[MESH_NODE_ID_LEN];
    int32_t  lat_e7;
    int32_t  lon_e7;
    int16_t  alt_m;
    uint16_t accuracy_dm;
    uint8_t  satellites;
    uint32_t rx_ms;
};

struct MeshGpsTable {
    MeshNodeGps slot[MESH_GPS_SLOTS];
};

struct MeshGpsTxState {
    bool    sentAny;
    int64_t lastFixMs;
};

struct MeshGpsPager {
    size_t nextPage;
};

static inline bool meshGpsPack(const char* id, double lat, double lon, double altM, double accM,
                               uint8_t sats, MeshNodeGpsPacket* out) {
    if (!id || !out || !id[0]) return false;
    if (!isfinite(lat) || !isfinite(lon) || fabs(lat) > 90.0 || fabs(lon) > 180.0) return false;
    if (lat == 0.0 && lon == 0.0) return false;
    memset(out, 0, sizeof(*out));
    out->pkt_type = MESH_GPS_PKT_TYPE;
    memcpy(out->source_node_id, id, MESH_NODE_ID_LEN);
    out->lat_e7 = (int32_t)llround(lat * 1e7);
    out->lon_e7 = (int32_t)llround(lon * 1e7);
    double alt = isfinite(altM) ? altM : 0.0;
    alt = alt < -32768.0 ? -32768.0 : alt > 32767.0 ? 32767.0 : alt;
    out->alt_m = (int16_t)lround(alt);
    double acc = (isfinite(accM) && accM > 0.0) ? accM * 10.0 : 0.0;
    out->accuracy_dm = (uint16_t)lround(acc > 65535.0 ? 65535.0 : acc);
    out->satellites = sats;
    return true;
}

static inline bool meshGpsTxDue(const MeshGpsTxState* s, int64_t fixMs) {
    return !s->sentAny || fixMs != s->lastFixMs;
}

static inline void meshGpsTxDone(MeshGpsTxState* s, int64_t fixMs) {
    s->sentAny = true;
    s->lastFixMs = fixMs;
}

static inline bool meshGpsValid(const MeshNodeGpsPacket* p, const char* localId) {
    if (!p || p->pkt_type != MESH_GPS_PKT_TYPE || !p->source_node_id[0]) return false;
    if (localId && memcmp(p->source_node_id, localId, MESH_NODE_ID_LEN) == 0) return false;
    if (p->lat_e7 < -900000000 || p->lat_e7 > 900000000) return false;
    if (p->lon_e7 < -1800000000 || p->lon_e7 > 1800000000) return false;
    return p->lat_e7 != 0 || p->lon_e7 != 0;
}

static inline void meshGpsStore(MeshGpsTable* t, const MeshNodeGpsPacket* p, uint32_t now) {
    int slot = -1, oldest = 0;
    uint32_t oldestAge = 0;
    for (int i = 0; i < MESH_GPS_SLOTS; i++) {
        MeshNodeGps& e = t->slot[i];
        if (e.id[0] == 0) { if (slot < 0) slot = i; continue; }
        if (memcmp(e.id, p->source_node_id, MESH_NODE_ID_LEN) == 0) { slot = i; break; }
        uint32_t age = now - e.rx_ms;
        if (age >= oldestAge) { oldestAge = age; oldest = i; }
    }
    if (slot < 0) slot = oldest;
    MeshNodeGps& e = t->slot[slot];
    memcpy(e.id, p->source_node_id, MESH_NODE_ID_LEN);
    e.lat_e7 = p->lat_e7;
    e.lon_e7 = p->lon_e7;
    e.alt_m = p->alt_m;
    e.accuracy_dm = p->accuracy_dm;
    e.satellites = p->satellites;
    e.rx_ms = now;
}

static inline size_t meshGpsCollect(MeshGpsTable* t, MeshNodeGps* out, size_t maxOut, uint32_t now, uint32_t ttlMs) {
    size_t n = 0;
    for (int i = 0; i < MESH_GPS_SLOTS; i++) {
        MeshNodeGps& e = t->slot[i];
        if (e.id[0] == 0) continue;
        if (now - e.rx_ms > ttlMs) { memset(&e, 0, sizeof(e)); continue; }
        if (n < maxOut) out[n++] = e;
    }
    return n;
}

static inline bool meshGpsEntry(uint8_t* out, const MeshNodeGps* g, uint32_t now) {
    uint8_t b[2];
    if (!meshIdToBytes(g->id, b)) return false;
    uint32_t age10 = (now - g->rx_ms) / 10000u;
    uint32_t lat = (uint32_t)g->lat_e7, lon = (uint32_t)g->lon_e7;
    uint16_t alt = (uint16_t)g->alt_m, acc = g->accuracy_dm;
    size_t o = 0;
    out[o++] = b[0];
    out[o++] = b[1];
    for (int k = 0; k < 4; k++) out[o++] = (uint8_t)(lat >> (8 * k));
    for (int k = 0; k < 4; k++) out[o++] = (uint8_t)(lon >> (8 * k));
    out[o++] = (uint8_t)alt;
    out[o++] = (uint8_t)(alt >> 8);
    out[o++] = (uint8_t)acc;
    out[o++] = (uint8_t)(acc >> 8);
    out[o++] = g->satellites;
    out[o++] = age10 > 255u ? 255u : (uint8_t)age10;
    return true;
}

typedef void (*MeshGpsSendFn)(const uint8_t* frame, size_t len, void* ctx);

static inline size_t meshGpsSendPages(MeshGpsPager* p, const MeshNodeGps* rows, size_t n, size_t limit, uint32_t now,
                                      MeshGpsSendFn send, void* ctx) {
    static uint8_t entries[MESH_GPS_SLOTS][MESH_GPS_ENTRY];
    static uint8_t frame[MESH_GPS_FRAME_MAX];
    size_t m = 0;
    for (size_t i = 0; i < n && m < MESH_GPS_SLOTS; i++)
        if (meshGpsEntry(entries[m], &rows[i], now)) m++;
    if (m == 0 || limit < MESH_GPS_FRAME_HEADER + MESH_GPS_ENTRY) return 0;
    size_t perPage = (limit - MESH_GPS_FRAME_HEADER) / MESH_GPS_ENTRY;
    if (perPage > MESH_GPS_SLOTS) perPage = MESH_GPS_SLOTS;
    const size_t pages = (m + perPage - 1) / perPage;
    if (p->nextPage >= pages) p->nextPage = 0;
    const size_t count = pages < MESH_GPS_PAGES_PER_CALL ? pages : MESH_GPS_PAGES_PER_CALL;
    for (size_t s = 0; s < count; s++) {
        const size_t page = (p->nextPage + s) % pages;
        const size_t first = page * perPage;
        const size_t k = (m - first) < perPage ? (m - first) : perPage;
        frame[0] = MESH_GPS_FRAME_OP;
        frame[1] = (uint8_t)page;
        frame[2] = (uint8_t)pages;
        memcpy(frame + MESH_GPS_FRAME_HEADER, entries[first], k * MESH_GPS_ENTRY);
        send(frame, MESH_GPS_FRAME_HEADER + k * MESH_GPS_ENTRY, ctx);
    }
    p->nextPage = (p->nextPage + count) % pages;
    return count;
}

#endif
