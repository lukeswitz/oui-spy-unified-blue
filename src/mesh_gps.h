// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#ifndef MESH_GPS_H
#define MESH_GPS_H

#include <stdint.h>
#include <stddef.h>
#include <string.h>
#include <math.h>
#include "mesh_id.h"

#define MESH_GPS_PKT_TYPE  0x1E
#define MESH_GPS_TLV_TYPE  0x07
#define MESH_GPS_TLV_ENTRY 16
#define MESH_GPS_TTL_MS    60000u
#define MESH_GPS_SLOTS     16
#define MESH_GPS_FIX_MAX_AGE_MS 5000u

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

static inline bool meshGpsPack(const char* id, double lat, double lon, double altM, double accM,
                               uint8_t sats, uint32_t fixAgeMs, MeshNodeGpsPacket* out) {
    if (!id || !out || !id[0] || fixAgeMs > MESH_GPS_FIX_MAX_AGE_MS) return false;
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

struct MeshGpsTlvResult {
    size_t off;
    size_t visited;
    size_t written;
};

static inline MeshGpsTlvResult meshGpsAppendTlvFrom(uint8_t* buf, size_t off, size_t limit, const MeshNodeGps* g,
                                                    size_t n, uint32_t now, size_t first, size_t maxEntries) {
    MeshGpsTlvResult r = {off, 0, 0};
    const size_t start = off;
    if (n == 0 || maxEntries == 0 || off + 2 > limit) return r;
    buf[off] = MESH_GPS_TLV_TYPE;
    off += 2;
    size_t cnt = 0;
    for (size_t k = 0; k < n && cnt < maxEntries; k++) {
        if (off + MESH_GPS_TLV_ENTRY > limit || off - start - 2 + MESH_GPS_TLV_ENTRY > 255) break;
        const size_t i = (first + k) % n;
        r.visited = k + 1;
        uint8_t b[2];
        if (!meshIdToBytes(g[i].id, b)) continue;
        uint32_t age10 = (now - g[i].rx_ms) / 10000u;
        buf[off++] = b[0];
        buf[off++] = b[1];
        uint32_t lat = (uint32_t)g[i].lat_e7, lon = (uint32_t)g[i].lon_e7;
        uint16_t alt = (uint16_t)g[i].alt_m, acc = g[i].accuracy_dm;
        for (int k = 0; k < 4; k++) buf[off++] = (uint8_t)(lat >> (8 * k));
        for (int k = 0; k < 4; k++) buf[off++] = (uint8_t)(lon >> (8 * k));
        buf[off++] = (uint8_t)alt;
        buf[off++] = (uint8_t)(alt >> 8);
        buf[off++] = (uint8_t)acc;
        buf[off++] = (uint8_t)(acc >> 8);
        buf[off++] = g[i].satellites;
        buf[off++] = age10 > 255u ? 255u : (uint8_t)age10;
        cnt++;
    }
    r.written = cnt;
    if (cnt == 0) { r.off = start; return r; }
    buf[start + 1] = (uint8_t)(off - start - 2);
    r.off = off;
    return r;
}

static inline size_t meshGpsAppendTlv(uint8_t* buf, size_t off, size_t limit, const MeshNodeGps* g, size_t n, uint32_t now) {
    return meshGpsAppendTlvFrom(buf, off, limit, g, n, now, 0, n).off;
}

#define MESH_GPS_RESERVED_ENTRIES 2

struct MeshGpsFrame {
    MeshNodeGps rows[MESH_GPS_SLOTS];
    size_t count;
    size_t next;
    size_t sent;
};

static inline size_t meshGpsFrameReserved(MeshGpsFrame* f, uint8_t* buf, size_t off, size_t limit, uint32_t now) {
    f->sent = 0;
    if (f->count == 0) return off;
    if (f->next >= f->count) f->next = 0;
    MeshGpsTlvResult r = meshGpsAppendTlvFrom(buf, off, limit, f->rows, f->count, now, f->next, MESH_GPS_RESERVED_ENTRIES);
    f->sent = r.visited;
    f->next = (f->next + r.visited) % f->count;
    return r.off;
}

static inline size_t meshGpsFrameRest(MeshGpsFrame* f, uint8_t* buf, size_t off, size_t limit, uint32_t now) {
    if (f->count == 0 || f->sent >= f->count) return off;
    MeshGpsTlvResult r = meshGpsAppendTlvFrom(buf, off, limit, f->rows, f->count, now, f->next, f->count - f->sent);
    f->next = (f->next + r.visited) % f->count;
    return r.off;
}

#endif
