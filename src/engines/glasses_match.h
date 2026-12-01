// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT
//
// Meta smart-glasses matcher. The Meta/Luxottica identifier list and the blocklist follow
// NullPxl/banrays bt_monitor/esp32/ble_scan.ino (also used by ESP32Marauder BT_SCAN_RAYBAN).
#pragma once

#include <stdint.h>
#include <stddef.h>
#include <string.h>

#define GLASSES_CID_META          0x01AB
#define GLASSES_CID_META_TECH     0x058E
#define GLASSES_CID_LUXOTTICA     0x0D53

static const uint16_t kGlassesMetaIds[] = {0xFD5F, 0xFEB7, 0xFEB8, 0x01AB, 0x058E, 0x0D53};
static const uint16_t kGlassesBlockedIds[] = {0xFD5A, 0xFD69, 0x004C, 0x0006, 0x0075};

static const uint8_t kLuxotticaOuis[][3] = {
    {0x98, 0x59, 0x49}, {0x80, 0xAA, 0x1C}, {0x38, 0x47, 0x12}};

struct GlassesEvidence {
    bool luxotticaCid;
    bool metaFingerprint;
    bool name;
    bool luxotticaMac;
    bool metaId;
    bool blocked;
};

enum GlassesVerdict : uint8_t { GLASSES_NONE = 0, GLASSES_META_DEVICE, GLASSES_SPECIFIC };

static inline bool glassesInList(const uint16_t* list, size_t n, uint16_t id) {
    for (size_t i = 0; i < n; i++) if (list[i] == id) return true;
    return false;
}

static inline void glassesAddId(GlassesEvidence& e, uint16_t id) {
    if (glassesInList(kGlassesMetaIds, sizeof(kGlassesMetaIds) / sizeof(kGlassesMetaIds[0]), id)) e.metaId = true;
    if (glassesInList(kGlassesBlockedIds, sizeof(kGlassesBlockedIds) / sizeof(kGlassesBlockedIds[0]), id)) e.blocked = true;
}

static inline bool glassesMfgHasFingerprint(const uint8_t* mfg, size_t len) {
    static const char tag[] = "META_RB_GLASS";
    const size_t n = sizeof(tag) - 1;
    if (len < 2 + n) return false;
    for (size_t i = 2; i + n <= len; i++) {
        if (memcmp(mfg + i, tag, n) == 0) return true;
    }
    return false;
}

static inline bool glassesNameMatch(const char* nm) {
    if (!nm) return false;
    return strstr(nm, "Ray-Ban") || strstr(nm, "RayBan") || strstr(nm, "Wayfarer") ||
           strstr(nm, "Oakley Meta");
}

static inline GlassesEvidence glassesEvaluate(const uint8_t* mac, const uint8_t* mfg, size_t mfgLen,
                                              const char* name) {
    GlassesEvidence e = {false, false, false, false, false, false};
    if (mfg && mfgLen >= 2) {
        uint16_t cid = (uint16_t)(mfg[0] | (mfg[1] << 8));
        glassesAddId(e, cid);
        e.luxotticaCid = cid == GLASSES_CID_LUXOTTICA;
        e.metaFingerprint = (cid == GLASSES_CID_META || cid == GLASSES_CID_META_TECH) &&
                            glassesMfgHasFingerprint(mfg, mfgLen);
    }
    e.name = glassesNameMatch(name);
    for (const auto& oui : kLuxotticaOuis) {
        if (memcmp(mac, oui, 3) == 0) { e.luxotticaMac = true; break; }
    }
    return e;
}

static inline GlassesVerdict glassesVerdict(const GlassesEvidence& e) {
    if (e.blocked) return GLASSES_NONE;
    if (e.luxotticaCid || e.metaFingerprint || e.name || e.luxotticaMac) return GLASSES_SPECIFIC;
    return e.metaId ? GLASSES_META_DEVICE : GLASSES_NONE;
}

static inline int glassesSpecificCount(const GlassesEvidence& e) {
    return (int)e.luxotticaCid + (int)e.metaFingerprint + (int)e.name + (int)e.luxotticaMac;
}
