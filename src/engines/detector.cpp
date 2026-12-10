// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#include "detector.h"
#include "protocol.h"
#include "../mesh_espnow.h"
#include "../radio_coex.h"
#include "../ble_coex.h"
#include "dedup_ring.h"
#include "camera_oui.h"
#include "wifi_auth.h"
#include "detector_presets.h"
#include "deauth_track.h"
#include "glasses_match.h"
#include <Arduino.h>
#include <NimBLEDevice.h>
#include <Preferences.h>
#include <WiFi.h>
#include <esp_wifi.h>

struct TargetFilter {
    uint8_t macBytes[6];
    uint8_t prefixLen;
    char desc[32];
};

struct UuidFilter {
    uint16_t uuid;
    char desc[32];
};

struct ExtRule {
    uint8_t type;
    uint8_t len;
    uint8_t b[DET_RULE_PAYLOAD_MAX];
};

static TargetFilter filters[50];
static int filterCount = 0;
static UuidFilter uuidFilters[50];
static int uuidFilterCount = 0;
static ExtRule extRules[DET_EXT_MAX];
static volatile int extCount = 0;
static volatile bool extEditing = false;
static bool extDirty = false;
static bool blobKnown = false;
static bool localEdits = false;
static bool localDirty = false;
static uint8_t extNameN = 0, extMfrN = 0, extU128N = 0, extWifiN = 0;
static uint8_t wifiRuleFirst[32];
static NimBLEScan* bleScan = nullptr;
static volatile bool scanning = false;
static unsigned long lastScanStart = 0;
static const unsigned long SCAN_INTERVAL_MS = 3000;
static const int SCAN_DURATION_S = 2;

static volatile bool wifiActive = false;
static uint8_t detectorRadioMask = 0x03;
#ifdef OUISPY_DUAL_BAND
static const uint8_t channels[] = {
    1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14,
    36, 40, 44, 48, 149, 153, 157, 161, 165
};
#else
static const uint8_t channels[] = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14};
#endif
static const int channelCount = sizeof(channels) / sizeof(channels[0]);
static int channelIdx = 0;
static unsigned long lastChannelHop = 0;
static const unsigned long DWELL_MS = 120;

static DedupRing<32, 3000> dedup;
static DedupRingISR<32, 3000> wifiDedupISR;
static DedupRing<32, 10000> sigDedup;
static DedupRingISR<32, 8000> probeDedup;
static DedupRingISR<16, 8000> axonDedupISR;
static DedupRingISR<32, 8000> cameraDedupISR;
static DedupRingISR<16, 8000> wifiSigDedupISR;

static const uint8_t AXON_OUI[3] = {0x00, 0x25, 0xdf};

struct LeVendorOui { uint8_t b[3]; const char* desc; };
static const LeVendorOui LE_VENDOR_OUIS[] = {
    {{0x00, 0x00, 0xC3}, "Harris radio"},
    {{0x00, 0x04, 0x7D}, "Motorola Solutions"},
    {{0x00, 0x06, 0xEC}, "Harris radio"},
    {{0x00, 0x09, 0xBC}, "Utility car router"},
    {{0x00, 0x0D, 0x4F}, "Kenwood radio"},
    {{0x00, 0x0D, 0xCA}, "Tait radio"},
    {{0x00, 0x16, 0xED}, "Utility car router"},
    {{0x00, 0x17, 0xF3}, "Harris radio"},
    {{0x00, 0x18, 0x85}, "Motorola Solutions"},
    {{0x00, 0x1D, 0x96}, "WatchGuard Video"},
    {{0x00, 0x1F, 0x92}, "Motorola Solutions"},
    {{0x00, 0x23, 0xBD}, "Digital Ally"},
    {{0x10, 0x74, 0x6F}, "Motorola Solutions"},
    {{0x38, 0x1D, 0x14}, "Skydio drone"},
    {{0x48, 0x2C, 0xEA}, "Motorola radio"},
    {{0x4C, 0xCC, 0x34}, "Motorola Solutions"},
    {{0x64, 0x69, 0xBC}, "Hytera radio"},
    {{0x9C, 0x06, 0x6E}, "Hytera radio"},
    {{0x9C, 0x86, 0x2B}, "Motorola Solutions"},
    {{0xB8, 0xE2, 0x8C}, "Motorola Solutions"},
    {{0xD4, 0x2D, 0xC5}, "i-PRO body camera"},
    {{0xE0, 0xDA, 0xDC}, "Kenwood radio"},
};

struct BleSig { uint16_t id; uint8_t isSvc; uint16_t sig; uint8_t method; const char* desc; };
static const BleSig BLE_SIGS[] = {
    {0x0E29, 0, SIG_FLIPPER,  METHOD_DET_FLIPPER,  "Flipper Zero"},
    {0x3080, 1, SIG_FLIPPER,  METHOD_DET_FLIPPER,  "Flipper Zero"},
    {0x04EC, 0, SIG_AXON,     METHOD_DET_AXON,     "Motorola Solutions"},
    {0xFD8E, 1, SIG_AXON,     METHOD_DET_AXON,     "Motorola Solutions"},
    {0xFE04, 1, SIG_AXON,     METHOD_DET_AXON,     "Motorola Solutions"},
    {0x02F2, 0, SIG_WEARABLE, METHOD_DET_WEARABLE, "GoPro camera"},
    {0xFEA5, 1, SIG_WEARABLE, METHOD_DET_WEARABLE, "GoPro camera"},
    {0xFEA6, 1, SIG_WEARABLE, METHOD_DET_WEARABLE, "GoPro camera"},
    {0x10D7, 0, SIG_WEARABLE, METHOD_DET_WEARABLE, "Insta360 camera"},
    {0xFC2D, 1, SIG_WEARABLE, METHOD_DET_WEARABLE, "Insta360 camera"},
    {0xFC2E, 1, SIG_WEARABLE, METHOD_DET_WEARABLE, "Insta360 camera"},
    {0xFC2F, 1, SIG_WEARABLE, METHOD_DET_WEARABLE, "Insta360 camera"},
    {0xFC30, 1, SIG_WEARABLE, METHOD_DET_WEARABLE, "Insta360 camera"},
    {0x03C2, 0, SIG_WEARABLE, METHOD_DET_WEARABLE, "Snap Spectacles"},
    {0xFE45, 1, SIG_WEARABLE, METHOD_DET_WEARABLE, "Snap Spectacles"},
    {0x10F9, 0, SIG_WEARABLE, METHOD_DET_WEARABLE, "Even Realities glasses"},
    {0x060C, 0, SIG_WEARABLE, METHOD_DET_WEARABLE, "Vuzix smart glasses"},
    {0x0FB2, 0, SIG_WEARABLE, METHOD_DET_WEARABLE, "PLAUD voice recorder"},
    {0x022B, 0, SIG_VEHICLE,  METHOD_DET_VEHICLE,  "Tesla vehicle"},
    {0xFE96, 1, SIG_VEHICLE,  METHOD_DET_VEHICLE,  "Tesla vehicle"},
    {0xFE97, 1, SIG_VEHICLE,  METHOD_DET_VEHICLE,  "Tesla vehicle"},
    {0xFFFA, 1, SIG_DRONE,    METHOD_DET_DRONE,    "Remote ID drone"},
    {0x08AA, 0, SIG_DRONE,    METHOD_DET_DRONE,    "DJI drone or controller"},
};

static const BleSig* bleSigLookup(uint16_t id, bool isSvc, uint16_t mask) {
    for (const auto& s : BLE_SIGS) {
        if (s.id == id && s.isSvc == (isSvc ? 1 : 0) && (mask & s.sig)) return &s;
    }
    return nullptr;
}

static const char* const VEHICLE_NAMES[][2] = {
    {"OBDII", "OBD-II dongle"},
    {"OBDBLE", "OBD-II dongle"},
    {"OBDLink", "OBDLink dongle"},
    {"Vgate", "Vgate OBD dongle"},
    {"vLinker", "vLinker OBD dongle"},
    {"VEEPEAK", "Veepeak OBD dongle"},
};

static bool teslaVehicleName(const char* s, size_t n) {
    if (n != 18 || s[0] != 'S' || s[17] != 'C') return false;
    for (size_t i = 1; i < 17; i++) {
        if (!isxdigit((unsigned char)s[i])) return false;
    }
    return true;
}

struct WifiSigOui { uint8_t b[3]; uint16_t sig; uint8_t method; const char* desc; };
static const WifiSigOui WIFI_SIG_OUIS[] = {
    {{0x98, 0xA4, 0x0E}, SIG_WEARABLE, METHOD_DET_WEARABLE, "Snap Spectacles"},
    {{0xB0, 0x30, 0xC8}, SIG_DRONE,    METHOD_DET_DRONE,    "Teal drone"},
};

static const WifiSigOui* IRAM_ATTR wifiSigOuiFor(const uint8_t* mac, uint16_t mask) {
    for (const auto& w : WIFI_SIG_OUIS) {
        if ((mask & w.sig) && mac[0] == w.b[0] && mac[1] == w.b[1] && mac[2] == w.b[2]) return &w;
    }
    return nullptr;
}

static const char* IRAM_ATTR leVendorForMac(const uint8_t* mac) {
    for (const auto& v : LE_VENDOR_OUIS) {
        if (mac[0] == v.b[0] && mac[1] == v.b[1] && mac[2] == v.b[2]) return v.desc;
    }
    return nullptr;
}

static DeauthSender deauthSenders[DEAUTH_SENDER_SLOTS];
static DeauthHopClock deauthHop = {};
struct JoinTarget {
    uint8_t bssid[6];
    uint8_t sources;
    uint16_t count;
    uint16_t sourceTails[8];
    uint32_t windowStart;
    uint32_t lastAlert;
};
static const int JOIN_TARGET_SLOTS = 8;
static const uint16_t JOIN_FLOOD_FRAMES = 30;
static const uint16_t JOIN_FLOOD_CROWD_FRAMES = 300;
static const uint8_t JOIN_FLOOD_FEW_SOURCES = 2;
static const uint32_t JOIN_FLOOD_WINDOW_MS = 10000;
static const uint8_t JOIN_FLOOD_MANY_SOURCES = 8;
static const uint32_t JOIN_ALERT_COOLDOWN_MS = 60000;
static JoinTarget* joinTargets = nullptr;
static const int TAG_CHURN_SLOTS = 64;
static const uint16_t TAG_CHURN_NEW_ADDRS = 24;
static const int TAG_CHURN_RSSI_BAND_DB = 4;
static const uint32_t TAG_CHURN_WINDOW_MS = 10000;
static const uint32_t TAG_CHURN_COOLDOWN_MS = 60000;
struct TagChurn {
    uint32_t prev[TAG_CHURN_SLOTS];
    uint32_t cur[TAG_CHURN_SLOTS];
    uint8_t prevN;
    uint8_t curN;
    uint16_t curNew;
    int8_t anchorRssi;
    bool prevHot;
    uint32_t windowStart;
    uint32_t lastAlert;
};
static TagChurn* tagChurn = nullptr;
struct BeaconSeen { uint32_t key; uint32_t lastMs; int8_t rssi; uint8_t channel; };
static const int BEACON_SEEN_SLOTS = 64;
static const uint8_t BEACON_FLOOD_APS = 15;
static const uint8_t BEACON_FLOOD_HIGH_APS = 30;
static const int BEACON_FLOOD_RSSI_BAND_DB = 3;
static const int BEACON_FLOOD_MIN_RSSI = -75;
static const uint32_t BEACON_FLOOD_WINDOW_MS = 5000;
static const uint32_t BEACON_FLOOD_COOLDOWN_MS = 60000;
static BeaconSeen* beaconSeen = nullptr;
static uint32_t beaconFloodLastAlert = 0;
static uint8_t beaconFloodLastConf = 0;
static volatile unsigned long lastPwnAlert = 0;
static uint16_t sigMask = 0;

struct SsidOwner { uint32_t hash; uint8_t bssid[6]; uint32_t lastMs; bool alerted; uint8_t auth; };
struct BssidSsids { uint8_t bssid[6]; uint32_t hashes[8]; uint8_t n; uint32_t lastMs; bool alerted; };
static const int SSID_OWNER_SLOTS = 48;
static const int BSSID_SSID_SLOTS = 24;
static SsidOwner* ssidOwners = nullptr;
static BssidSsids* bssidSsids = nullptr;
struct ApClock {
    uint8_t bssid[6];
    uint8_t side;
    uint8_t switches;
    int64_t off[2];
    uint32_t lastMs;
    uint32_t windowMs;
    bool alerted;
};
static const int AP_CLOCK_SLOTS = 64;
static const int64_t AP_CLOCK_TOL_US = 1000000;
static const uint32_t AP_CLOCK_WINDOW_MS = 60000;
static const uint8_t AP_CLOCK_MIN_SWITCHES = 3;
static ApClock* apClocks = nullptr;
static const uint32_t AP_STALE_MS = 300000;
static const uint8_t KARMA_MIN_SSIDS = 5;

static void detectorStart(void);
static void detectorStop(void);

static const TargetFilter* matchFilterBytes(const uint8_t* mac) {
    for (int i = 0; i < filterCount; i++) {
        if (memcmp(mac, filters[i].macBytes, filters[i].prefixLen) == 0) {
            return &filters[i];
        }
    }
    return nullptr;
}

static const UuidFilter* matchUuidFilter(NimBLEAdvertisedDevice* dev) {
    if (uuidFilterCount == 0) return nullptr;
    if (!dev->haveServiceUUID()) return nullptr;
    int n = dev->getServiceUUIDCount();
    for (int i = 0; i < n; i++) {
        NimBLEUUID u = dev->getServiceUUID(i);
        for (int j = 0; j < uuidFilterCount; j++) {
            if (u.equals(NimBLEUUID(uuidFilters[j].uuid))) return &uuidFilters[j];
        }
    }
    return nullptr;
}

static inline uint8_t lcAscii(uint8_t c) { return (c >= 'A' && c <= 'Z') ? (uint8_t)(c + 32) : c; }

static bool namePrefixCi(const uint8_t* s, size_t sl, const uint8_t* pat, size_t pl) {
    if (pl == 0 || pl > sl) return false;
    for (size_t k = 0; k < pl; k++) if (lcAscii(s[k]) != lcAscii(pat[k])) return false;
    return true;
}

static bool nameGlobCi(const uint8_t* s, size_t sl, const uint8_t* pat, size_t pl) {
    size_t pi = 0, si = 0, star = (size_t)-1, mark = 0;
    while (si < sl) {
        if (pi < pl && pat[pi] == '*') { star = pi++; mark = si; continue; }
        if (pi < pl && (pat[pi] == '?' || (pat[pi] == '#' ? isxdigit(s[si]) != 0 : lcAscii(pat[pi]) == lcAscii(s[si])))) {
            pi++; si++; continue;
        }
        if (star != (size_t)-1) { pi = star + 1; si = ++mark; continue; }
        return false;
    }
    while (pi < pl && pat[pi] == '*') pi++;
    return pi == pl;
}

static bool extRuleValid(uint8_t type, const uint8_t* p, uint8_t n) {
    switch (type) {
        case DET_RULE_NAME_CONTAINS:
        case DET_RULE_NAME_PREFIX:
        case DET_RULE_NAME_PATTERN:
            if (n < 1 || n > DET_RULE_PAYLOAD_MAX) return false;
            for (uint8_t i = 0; i < n; i++) if (p[i] < 0x20 || p[i] > 0x7E) return false;
            return true;
        case DET_RULE_COMPANY_ID: return n == 2;
        case DET_RULE_COMPANY_DATA: return n >= 4 && ((n - 2) % 2) == 0 && (n - 2) / 2 <= 8;
        case DET_RULE_UUID128: return n == 16;
        case DET_RULE_WIFI_PROBE:
        case DET_RULE_WIFI_BEACON: return n >= 3 && n <= 6;
        default: return false;
    }
}

static void extRebuild(void) {
    extNameN = extMfrN = extU128N = extWifiN = 0;
    memset(wifiRuleFirst, 0, sizeof(wifiRuleFirst));
    for (int i = 0; i < extCount; i++) {
        const ExtRule& r = extRules[i];
        switch (r.type) {
            case DET_RULE_NAME_CONTAINS:
            case DET_RULE_NAME_PREFIX:
            case DET_RULE_NAME_PATTERN: extNameN++; break;
            case DET_RULE_COMPANY_ID:
            case DET_RULE_COMPANY_DATA: extMfrN++; break;
            case DET_RULE_UUID128: extU128N++; break;
            case DET_RULE_WIFI_PROBE:
            case DET_RULE_WIFI_BEACON:
                extWifiN++;
                wifiRuleFirst[r.b[0] >> 3] |= (uint8_t)(1u << (r.b[0] & 7));
                break;
        }
    }
}

static void extReset(void) {
    extEditing = true;
    extCount = 0;
    extRebuild();
    extEditing = false;
    extDirty = true;
}

static bool extHas(uint8_t type, const uint8_t* p, uint8_t n) {
    for (int i = 0; i < extCount; i++) {
        if (extRules[i].type == type && extRules[i].len == n && memcmp(extRules[i].b, p, n) == 0) return true;
    }
    return false;
}

static int hexNib(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
}

static int hexBytes(const char* s, size_t chars, uint8_t* out) {
    if (chars == 0 || (chars & 1)) return -1;
    for (size_t i = 0; i < chars; i += 2) {
        int h = hexNib(s[i]), l = hexNib(s[i + 1]);
        if (h < 0 || l < 0) return -1;
        out[i / 2] = (uint8_t)((h << 4) | l);
    }
    return (int)(chars / 2);
}

static bool presetRecord(const DetPresetRow& r, uint8_t* kind, uint8_t* p, uint8_t* n) {
    size_t il = strlen(r.id);
    uint8_t b[16];
    switch (r.kind) {
        case PR_OUI:
            if (il != 6 || hexBytes(r.id, 6, b) != 3) return false;
            *kind = DET_REC_MAC; p[0] = 3; memcpy(p + 1, b, 3); *n = 4;
            return true;
        case PR_PROBE:
        case PR_BEACON:
            if (il != 6 || hexBytes(r.id, 6, b) != 3) return false;
            *kind = r.kind == PR_PROBE ? DET_RULE_WIFI_PROBE : DET_RULE_WIFI_BEACON;
            memcpy(p, b, 3); *n = 3;
            return true;
        case PR_SVC:
        case PR_CID:
            if (il != 4 || hexBytes(r.id, 4, b) != 2) return false;
            *kind = r.kind == PR_SVC ? DET_REC_UUID16 : DET_RULE_COMPANY_ID;
            p[0] = b[1]; p[1] = b[0]; *n = 2;
            return true;
        case PR_NAME:
        case PR_PFX:
        case PR_PAT:
            if (il < 1 || il > DET_RULE_PAYLOAD_MAX) return false;
            *kind = r.kind == PR_NAME ? DET_RULE_NAME_CONTAINS : r.kind == PR_PFX ? DET_RULE_NAME_PREFIX : DET_RULE_NAME_PATTERN;
            memcpy(p, r.id, il); *n = (uint8_t)il;
            return true;
        case PR_MFR: {
            const char* colon = strchr(r.id, ':');
            const char* slash = strchr(r.id, '/');
            if (!colon || !slash || colon != r.id + 4 || slash < colon + 3 || hexBytes(r.id, 4, b) != 2) return false;
            size_t dl = (size_t)(slash - colon - 1);
            if (dl < 2 || dl > 16 || strlen(slash + 1) != dl) return false;
            uint8_t d[8], m[8];
            if (hexBytes(colon + 1, dl, d) != (int)(dl / 2) || hexBytes(slash + 1, dl, m) != (int)(dl / 2)) return false;
            *kind = DET_RULE_COMPANY_DATA;
            p[0] = b[1]; p[1] = b[0];
            memcpy(p + 2, d, dl / 2);
            memcpy(p + 2 + dl / 2, m, dl / 2);
            *n = (uint8_t)(2 + dl);
            return true;
        }
        case PR_UUID:
            if (il != 32 || hexBytes(r.id, 32, b) != 16) return false;
            *kind = DET_RULE_UUID128;
            for (int i = 0; i < 16; i++) p[i] = b[15 - i];
            *n = 16;
            return true;
    }
    return false;
}

static const char* presetDescFor(uint8_t kind, const uint8_t* b, uint8_t n) {
    uint8_t k, p[DET_RULE_PAYLOAD_MAX + 1], pn;
    for (size_t i = 0; i < DET_PRESET_COUNT; i++) {
        for (uint8_t j = 0; j < DET_PRESETS[i].count; j++) {
            const DetPresetRow& r = DET_PRESETS[i].rows[j];
            if (presetRecord(r, &k, p, &pn) && k == kind && pn == n && memcmp(p, b, n) == 0) return r.desc;
        }
    }
    return nullptr;
}

static void extDesc(const ExtRule& r, char* out, size_t n) {
    if (const char* d = presetDescFor(r.type, r.b, r.len)) {
        snprintf(out, n, "%s", d);
        return;
    }
    switch (r.type) {
        case DET_RULE_NAME_CONTAINS: snprintf(out, n, "Name has %.*s", (int)r.len, (const char*)r.b); break;
        case DET_RULE_NAME_PREFIX: snprintf(out, n, "Name starts %.*s", (int)r.len, (const char*)r.b); break;
        case DET_RULE_NAME_PATTERN: snprintf(out, n, "Name like %.*s", (int)r.len, (const char*)r.b); break;
        case DET_RULE_COMPANY_ID: snprintf(out, n, "Company 0x%04X", (unsigned)(r.b[0] | (r.b[1] << 8))); break;
        case DET_RULE_COMPANY_DATA: snprintf(out, n, "Company 0x%04X data", (unsigned)(r.b[0] | (r.b[1] << 8))); break;
        case DET_RULE_UUID128: snprintf(out, n, "Service UUID128"); break;
        case DET_RULE_WIFI_PROBE: snprintf(out, n, "Wi-Fi probe %02X:%02X:%02X", r.b[0], r.b[1], r.b[2]); break;
        case DET_RULE_WIFI_BEACON: snprintf(out, n, "Wi-Fi beacon %02X:%02X:%02X", r.b[0], r.b[1], r.b[2]); break;
        default: snprintf(out, n, "Rule"); break;
    }
}

static uint8_t extEvidence(const ExtRule& r) {
    switch (r.type) {
        case DET_RULE_NAME_CONTAINS:
        case DET_RULE_NAME_PREFIX:
        case DET_RULE_NAME_PATTERN: return DET_EV_NAME;
        case DET_RULE_COMPANY_ID: return DET_EV_COMPANY_ID;
        case DET_RULE_COMPANY_DATA: return DET_EV_COMPANY_ID | DET_EV_PAYLOAD;
        case DET_RULE_UUID128: return DET_EV_SERVICE;
        case DET_RULE_WIFI_PROBE:
        case DET_RULE_WIFI_BEACON: return r.len == 6 ? DET_EV_FULL_MAC : DET_EV_MAC_PREFIX;
        default: return 0;
    }
}

static bool extNameHit(const ExtRule& r, const uint8_t* s, size_t sl) {
    switch (r.type) {
        case DET_RULE_NAME_CONTAINS: return nameHasWordCi(s, sl, r.b, r.len);
        case DET_RULE_NAME_PREFIX: return namePrefixCi(s, sl, r.b, r.len);
        case DET_RULE_NAME_PATTERN: return nameGlobCi(s, sl, r.b, r.len);
        default: return false;
    }
}

static bool extMfrHit(const ExtRule& r, const uint8_t* d, size_t dl) {
    if (dl < 2 || d[0] != r.b[0] || d[1] != r.b[1]) return false;
    if (r.type == DET_RULE_COMPANY_ID) return true;
    if (r.type != DET_RULE_COMPANY_DATA) return false;
    size_t k = (size_t)(r.len - 2) / 2;
    if (dl < 2 + k) return false;
    for (size_t i = 0; i < k; i++) {
        if ((d[2 + i] & r.b[2 + k + i]) != (r.b[2 + i] & r.b[2 + k + i])) return false;
    }
    return true;
}

static const ExtRule* extMatchAdv(const uint8_t* ad, size_t n) {
    int cnt = extCount;
    if (cnt == 0 || ad == nullptr || (extNameN == 0 && extMfrN == 0 && extU128N == 0)) return nullptr;
    size_t i = 0;
    while (i + 1 < n) {
        size_t l = ad[i];
        if (l == 0 || i + 1 + l > n) break;
        uint8_t t = ad[i + 1];
        const uint8_t* d = ad + i + 2;
        size_t dl = l - 1;
        if ((t == 0x08 || t == 0x09) && extNameN) {
            for (int k = 0; k < cnt; k++) if (extNameHit(extRules[k], d, dl)) return &extRules[k];
        } else if (t == 0xFF && extMfrN) {
            for (int k = 0; k < cnt; k++) if (extMfrHit(extRules[k], d, dl)) return &extRules[k];
        } else if ((t == 0x06 || t == 0x07 || t == 0x21) && extU128N) {
            size_t chunks = t == 0x21 ? (dl >= 16 ? 1 : 0) : dl / 16;
            for (size_t c = 0; c < chunks; c++) {
                for (int k = 0; k < cnt; k++) {
                    if (extRules[k].type == DET_RULE_UUID128 && memcmp(extRules[k].b, d + c * 16, 16) == 0) return &extRules[k];
                }
            }
        }
        i += 1 + l;
    }
    return nullptr;
}

static const ExtRule* IRAM_ATTR extMatchWifi(const uint8_t* p, int len) {
    if (extWifiN == 0 || len < 24 || (p[0] & 0x0C) != 0) return nullptr;
    uint8_t fc = p[0];
    uint8_t want = (fc == 0x40 || fc == 0x00 || fc == 0x20) ? DET_RULE_WIFI_PROBE
                 : (fc == 0x80 || fc == 0x50) ? DET_RULE_WIFI_BEACON : 0;
    if (want == 0) return nullptr;
    const uint8_t* src = &p[10];
    if (!(wifiRuleFirst[src[0] >> 3] & (1u << (src[0] & 7)))) return nullptr;
    int cnt = extCount;
    for (int k = 0; k < cnt; k++) {
        const ExtRule& r = extRules[k];
        if (r.type == want && memcmp(src, r.b, r.len) == 0) return &r;
    }
    return nullptr;
}

static const char* const TRACKER_FAMILY[] = {"Find My", "SmartTag", "Tile", "Google Find Hub", "AirTag",
                                             "Find My item", "AirPods", "Chipolo", "Pebblebee", "DULT tracker"};
enum { TRK_APPLE = 0, TRK_SAMSUNG, TRK_TILE, TRK_GOOGLE, TRK_AIRTAG, TRK_FM_ITEM, TRK_AIRPODS, TRK_CHIPOLO,
       TRK_PEBBLEBEE, TRK_DULT, TRK_FAMILY_COUNT };

struct FindMyTrack {
    uint8_t  mac[6];
    uint32_t firstMs;
    uint32_t lastMs;
    uint16_t hits;
    uint8_t  windows;
    uint8_t  family;
    uint8_t  alertedTier;
};
static FindMyTrack fmTracks[24];
static const uint32_t FM_PERSIST_MS      = 3000;
static const uint16_t FM_MIN_HITS        = 3;
static const uint32_t FM_FOLLOW_MS       = 300000;
static const uint32_t FM_GAP_MS          = 60000;
static const uint8_t  FM_RETURN_WINDOWS  = 3;
static const uint32_t FM_RETURN_SPAN_MS  = 600000;
static const uint32_t FM_STALE_MS        = 1800000;

static uint32_t fmClockMillis(void) { return millis(); }
static uint32_t (*fmClock)(void) = fmClockMillis;

static void tagChurnObserve(const uint8_t* mac, int rssi) {
    TagChurn* c = tagChurn;
    if (!c) return;
    uint32_t now = fmClock();
    uint32_t elapsed = now - c->windowStart;
    if (elapsed >= TAG_CHURN_WINDOW_MS) {
        c->prevHot = elapsed < 2 * TAG_CHURN_WINDOW_MS && c->curNew >= TAG_CHURN_NEW_ADDRS;
        memcpy(c->prev, c->cur, sizeof(c->prev));
        c->prevN = c->curN;
        c->curN = 0;
        c->curNew = 0;
        c->windowStart = now;
    }
    uint32_t key = ((uint32_t)mac[2] << 24) | ((uint32_t)mac[3] << 16) | ((uint32_t)mac[4] << 8) | mac[5];
    for (uint8_t i = 0; i < c->curN; i++) if (c->cur[i] == key) return;
    if (c->curN >= TAG_CHURN_SLOTS) return;
    c->cur[c->curN++] = key;
    for (uint8_t i = 0; i < c->prevN; i++) if (c->prev[i] == key) return;
    if (c->curNew == 0) c->anchorRssi = (int8_t)rssi;
    if (abs(rssi - c->anchorRssi) > TAG_CHURN_RSSI_BAND_DB) return;
    c->curNew++;
    if (!c->prevHot || c->curNew < TAG_CHURN_NEW_ADDRS) return;
    if (c->lastAlert != 0 && now - c->lastAlert < TAG_CHURN_COOLDOWN_MS) return;
    c->lastAlert = now;
    DetectionEvent evt = {};
    evt.engine_id = ENGINE_DETECTOR;
    memcpy(evt.mac, mac, 6);
    evt.rssi = rssi;
    evt.timestamp_ms = now;
    evt.method = METHOD_DET_TAGFLOOD;
    evt.ext.detector.confidence = DET_CONF_SUSPECTED;
    evt.ext.detector.evidence = DET_EV_PAYLOAD | DET_EV_BEHAVIOR;
    strncpy(evt.ext.detector.filter_desc, "Tag address flood, 24+ in 10 s",
            sizeof(evt.ext.detector.filter_desc) - 1);
    pushDetection(&evt);
    Serial.printf("[DETECTOR] tag address flood: %u new this window, %u seen last window\n",
                  (unsigned)c->curNew, (unsigned)c->prevN);
}

static void findMyObserve(const uint8_t* mac, int rssi, uint8_t family) {
    tagChurnObserve(mac, rssi);
    uint32_t now = fmClock();
    const int n = sizeof(fmTracks) / sizeof(fmTracks[0]);
    int slot = -1, freeSlot = -1, oldest = -1;
    uint32_t oldestMs = 0xFFFFFFFF;
    for (int i = 0; i < n; i++) {
        if (fmTracks[i].hits == 0) { if (freeSlot < 0) freeSlot = i; continue; }
        if (now - fmTracks[i].lastMs > FM_STALE_MS) {
            fmTracks[i].hits = 0;
            if (freeSlot < 0) freeSlot = i;
            continue;
        }
        if (memcmp(fmTracks[i].mac, mac, 6) == 0) { slot = i; break; }
        if (fmTracks[i].lastMs < oldestMs) { oldestMs = fmTracks[i].lastMs; oldest = i; }
    }
    if (slot < 0) {
        slot = (freeSlot >= 0) ? freeSlot : oldest;
        if (slot < 0) return;
        memcpy(fmTracks[slot].mac, mac, 6);
        fmTracks[slot].firstMs = now;
        fmTracks[slot].hits = 0;
        fmTracks[slot].windows = 1;
        fmTracks[slot].alertedTier = DET_CONF_NONE;
    } else if (now - fmTracks[slot].lastMs > FM_GAP_MS && fmTracks[slot].windows < 0xFF) {
        fmTracks[slot].windows++;
    }
    FindMyTrack& t = fmTracks[slot];
    t.family = family;
    t.lastMs = now;
    if (t.hits < 0xFFFF) t.hits++;
    if (t.hits < FM_MIN_HITS) return;

    uint32_t span = now - t.firstMs;
    uint8_t tier = DET_CONF_NONE;
    if (t.windows >= FM_RETURN_WINDOWS && span >= FM_RETURN_SPAN_MS) tier = DET_CONF_VERIFIED;
    else if (span >= FM_FOLLOW_MS) tier = DET_CONF_HIGH;
    else if (span >= FM_PERSIST_MS) tier = DET_CONF_SUSPECTED;
    if (tier <= t.alertedTier) return;
    t.alertedTier = tier;

    const char* fam = TRACKER_FAMILY[family < TRK_FAMILY_COUNT ? family : 0];
    DetectionEvent evt = {};
    evt.engine_id = ENGINE_DETECTOR;
    memcpy(evt.mac, mac, 6);
    evt.rssi = rssi;
    evt.timestamp_ms = now;
    evt.method = METHOD_DET_TRACKER;
    evt.ext.detector.confidence = tier;
    evt.ext.detector.evidence = (family == TRK_APPLE || family == TRK_AIRTAG || family == TRK_FM_ITEM ||
                                 family == TRK_AIRPODS ? DET_EV_COMPANY_ID | DET_EV_PAYLOAD : DET_EV_SERVICE) |
                                (tier >= DET_CONF_HIGH ? DET_EV_BEHAVIOR : 0);
    if (tier == DET_CONF_VERIFIED) {
        snprintf(evt.ext.detector.filter_desc, sizeof(evt.ext.detector.filter_desc),
                 "%s returned %ux in %lum", fam, (unsigned)t.windows, (unsigned long)(span / 60000));
    } else if (tier == DET_CONF_HIGH) {
        snprintf(evt.ext.detector.filter_desc, sizeof(evt.ext.detector.filter_desc),
                 "%s following %lum", fam, (unsigned long)(span / 60000));
    } else {
        snprintf(evt.ext.detector.filter_desc, sizeof(evt.ext.detector.filter_desc),
                 "%s tracker nearby %lus", fam, (unsigned long)(span / 1000));
    }
    pushDetection(&evt);
    Serial.printf("[DETECTOR] STALKER %s %02x:%02x:%02x:%02x:%02x:%02x tier=%u span=%lus windows=%u\n",
                  fam, mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], (unsigned)tier,
                  (unsigned long)(span / 1000), (unsigned)t.windows);
}

static int appleFindMyFamily(const std::string& md) {
    if (md.size() < 4 || (uint8_t)md[0] != 0x4C || (uint8_t)md[1] != 0x00) return -1;
    size_t i = 2;
    while (i + 2 <= md.size()) {
        uint8_t type = (uint8_t)md[i];
        uint8_t len = (uint8_t)md[i + 1];
        if (i + 2 + len > md.size()) return -1;
        if (type == 0x12 && len == 0x19) {
            switch (((uint8_t)md[i + 2] & 0x30) >> 4) {
                case 1: return TRK_AIRTAG;
                case 2: return TRK_FM_ITEM;
                case 3: return TRK_AIRPODS;
                default: return TRK_APPLE;
            }
        }
        i += 2 + len;
    }
    return -1;
}

static bool uuid16Of(const NimBLEUUID& u, uint16_t* out) {
    if (u.bitSize() != BLE_UUID_TYPE_16) return false;
    memcpy(out, u.getValue(), 2);
    return true;
}

static const BleSig* bleSigMatch(NimBLEAdvertisedDevice* dev, uint16_t mask) {
    if (dev->haveManufacturerData()) {
        std::string m = dev->getManufacturerData();
        if (m.size() >= 2) {
            uint16_t cid = (uint16_t)((uint8_t)m[0] | ((uint8_t)m[1] << 8));
            if (const BleSig* s = bleSigLookup(cid, false, mask)) return s;
        }
    }
    uint16_t v;
    for (int i = 0, n = dev->getServiceUUIDCount(); i < n; i++) {
        if (uuid16Of(dev->getServiceUUID(i), &v)) {
            if (const BleSig* s = bleSigLookup(v, true, mask)) return s;
        }
    }
    for (int i = 0, n = dev->getServiceDataCount(); i < n; i++) {
        if (uuid16Of(dev->getServiceDataUUID(i), &v)) {
            if (const BleSig* s = bleSigLookup(v, true, mask)) return s;
        }
    }
    return nullptr;
}

static bool hasSvc16(NimBLEAdvertisedDevice* dev, uint16_t uuid) {
    NimBLEUUID u(uuid);
    return dev->isAdvertisingService(u) || !dev->getServiceData(u).empty();
}

static int otherTrackerFamily(NimBLEAdvertisedDevice* dev) {
    if (dev->haveServiceData()) {
        std::string s = dev->getServiceData(NimBLEUUID((uint16_t)0xFD5A));
        if (s.size() >= 1 && ((uint8_t)s[0] & 0xF8) == 0x10) return TRK_SAMSUNG;
        if (!dev->getServiceData(NimBLEUUID((uint16_t)0xFD59)).empty()) return TRK_SAMSUNG;
        s = dev->getServiceData(NimBLEUUID((uint16_t)0xFEED));
        if (s.size() >= 2 && (uint8_t)s[0] == 0x02 && (uint8_t)s[1] == 0x00) return TRK_TILE;
        if (!dev->getServiceData(NimBLEUUID((uint16_t)0xFEEC)).empty()) return TRK_TILE;
        if (!dev->getServiceData(NimBLEUUID((uint16_t)0xFD84)).empty()) return TRK_TILE;
        s = dev->getServiceData(NimBLEUUID((uint16_t)0xFEAA));
        if (s.size() >= 1 && ((uint8_t)s[0] == 0x40 || (uint8_t)s[0] == 0x41)) return TRK_GOOGLE;
    }
    if (hasSvc16(dev, 0xFE33)) return TRK_CHIPOLO;
    if (hasSvc16(dev, 0xFA25)) return TRK_PEBBLEBEE;
    if (hasSvc16(dev, 0xFCB2)) return TRK_DULT;
    return -1;
}

static void pushSig(const uint8_t* mac, int rssi, uint8_t method, uint8_t conf, const char* desc, uint8_t ev) {
    DetectionEvent evt = {};
    evt.engine_id = ENGINE_DETECTOR;
    memcpy(evt.mac, mac, 6);
    evt.rssi = rssi;
    evt.timestamp_ms = millis();
    evt.method = method;
    evt.ext.detector.confidence = conf;
    evt.ext.detector.evidence = ev;
    strncpy(evt.ext.detector.filter_desc, desc, sizeof(evt.ext.detector.filter_desc) - 1);
    pushDetection(&evt);
    Serial.printf("[DETECTOR] SIG %02x:%02x:%02x:%02x:%02x:%02x RSSI:%d conf=%u [%s]\n",
                  mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], rssi, (unsigned)conf, desc);
}

static void detectorCheckSignatures(NimBLEAdvertisedDevice* dev, const uint8_t* mac, int rssi) {
#ifdef OUISPY_SIG_DEBUG
    {
        std::string dbgName = dev->getName();
        Serial.printf("[SIG-DBG] %02x:%02x:%02x:%02x:%02x:%02x rssi=%d name='%s'",
                      mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], rssi,
                      dbgName.c_str());
        if (dev->haveManufacturerData()) {
            std::string dm = dev->getManufacturerData();
            if (dm.size() >= 2) {
                Serial.printf(" cid=0x%04X mlen=%u",
                              (unsigned)((uint8_t)dm[0] | ((uint8_t)dm[1] << 8)),
                              (unsigned)dm.size());
            }
        }
        if (dev->haveServiceUUID()) {
            int un = dev->getServiceUUIDCount();
            for (int i = 0; i < un; i++) {
                Serial.printf(" svc=%s", dev->getServiceUUID(i).toString().c_str());
            }
        }
        Serial.printf(" sig=0x%03X\n", (unsigned)sigMask);
    }
#endif
    if (dev->haveManufacturerData()) {
        std::string md = dev->getManufacturerData();
#ifdef OUISPY_FM_DEBUG
        if (md.size() >= 4 && (uint8_t)md[0] == 0x4C && (uint8_t)md[1] == 0x00 &&
            ((uint8_t)md[2] == 0x12 || (uint8_t)md[2] == 0x07)) {
            Serial.printf("[FM-DBG] %02x:%02x:%02x:%02x:%02x:%02x type=0x%02x len=0x%02x size=%u rssi=%d sig=0x%02x\n",
                mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
                (uint8_t)md[2], (uint8_t)md[3], (unsigned)md.size(), rssi, sigMask);
        }
#endif
        int fmFam = appleFindMyFamily(md);
        if (fmFam >= 0) {
            if (sigMask & SIG_TRACKER) findMyObserve(mac, rssi, (uint8_t)fmFam);
            return;
        }
    }
    if (sigMask & SIG_TRACKER) {
        int fam = otherTrackerFamily(dev);
        if (fam >= 0) {
            findMyObserve(mac, rssi, (uint8_t)fam);
            return;
        }
    }
    if (sigMask & SIG_MESH) {
        static const NimBLEUUID MESHTASTIC_SVC("6ba1b218-15a8-461f-9fa8-5dcae273eafd");
        const char* kind = nullptr;
        uint8_t conf = DET_CONF_NONE;
        uint8_t ev = 0;
        if (dev->isAdvertisingService(MESHTASTIC_SVC)) {
            kind = "Meshtastic node";
            conf = DET_CONF_VERIFIED;
            ev = DET_EV_SERVICE;
        } else if (dev->haveName()) {
            std::string nm = dev->getName();
            if (nameHasWordCi(nm.c_str(), "meshtastic")) { kind = "Meshtastic node"; conf = DET_CONF_HIGH; }
            else if (nameHasWordCi(nm.c_str(), "meshcore")) { kind = "MeshCore node"; conf = DET_CONF_HIGH; }
            ev = DET_EV_NAME;
        }
        if (kind && !sigDedup.check(mac)) pushSig(mac, rssi, METHOD_DET_MESH, conf, kind, ev);
    }
    if (sigMask & SIG_FLIPPER) {
        const bool flipUuid = dev->isAdvertisingService(NimBLEUUID((uint16_t)0x3081)) ||
                              dev->isAdvertisingService(NimBLEUUID((uint16_t)0x3082)) ||
                              dev->isAdvertisingService(NimBLEUUID((uint16_t)0x3083));
        const BleSig* flipSig = flipUuid ? nullptr : bleSigMatch(dev, SIG_FLIPPER);
        bool flipSvc = flipUuid || flipSig != nullptr;
        static const uint8_t FLIPPER_OUIS[][3] = {
            {0x0C, 0xFA, 0x22}, {0x80, 0xE1, 0x26}, {0x80, 0xE1, 0x27}};
        bool flipMac = false;
        for (const auto& oui : FLIPPER_OUIS) {
            if (memcmp(mac, oui, 3) == 0) { flipMac = true; break; }
        }
        if ((flipSvc || flipMac) && !sigDedup.check(mac)) {
            DetectionEvent evt = {};
            evt.engine_id = ENGINE_DETECTOR;
            memcpy(evt.mac, mac, 6);
            evt.rssi = rssi;
            evt.timestamp_ms = millis();
            evt.method = METHOD_DET_FLIPPER;
            evt.ext.detector.confidence = (flipSvc && flipMac) ? DET_CONF_VERIFIED
                                        : flipSvc ? DET_CONF_HIGH : DET_CONF_SUSPECTED;
            evt.ext.detector.evidence = (flipUuid || (flipSig && flipSig->isSvc) ? DET_EV_SERVICE : 0) |
                                        (flipSig && !flipSig->isSvc ? DET_EV_COMPANY_ID : 0) |
                                        (flipMac ? DET_EV_MAC_PREFIX : 0);
            strncpy(evt.ext.detector.filter_desc, "Flipper Zero",
                    sizeof(evt.ext.detector.filter_desc) - 1);
            pushDetection(&evt);
            Serial.printf("[DETECTOR] SIG %02x:%02x:%02x:%02x:%02x:%02x RSSI:%d [Flipper Zero]\n",
                          mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], rssi);
        }
    }
    if (sigMask & SIG_GLASSES) {
        std::string gm = dev->haveManufacturerData() ? dev->getManufacturerData() : std::string();
        std::string nm = dev->haveName() ? dev->getName() : std::string();
        GlassesEvidence ge = glassesEvaluate(mac, (const uint8_t*)gm.data(), gm.size(),
                                             nm.empty() ? nullptr : nm.c_str());
        const bool metaCid = ge.metaId;
        uint16_t gv;
        for (int i = 0, n = dev->getServiceUUIDCount(); i < n; i++) {
            if (uuid16Of(dev->getServiceUUID(i), &gv)) glassesAddId(ge, gv);
        }
        for (int i = 0, n = dev->getServiceDataCount(); i < n; i++) {
            if (uuid16Of(dev->getServiceDataUUID(i), &gv)) glassesAddId(ge, gv);
        }
        GlassesVerdict verdict = glassesVerdict(ge);
        if (verdict == GLASSES_SPECIFIC && !sigDedup.check(mac)) {
            int sigs = glassesSpecificCount(ge) + (int)ge.metaId;
            DetectionEvent evt = {};
            evt.engine_id = ENGINE_DETECTOR;
            memcpy(evt.mac, mac, 6);
            evt.rssi = rssi;
            evt.timestamp_ms = millis();
            evt.method = METHOD_DET_GLASSES;
            evt.ext.detector.confidence = sigs >= 2 ? DET_CONF_VERIFIED
                                        : ge.luxotticaMac ? DET_CONF_SUSPECTED : DET_CONF_HIGH;
            evt.ext.detector.evidence = (ge.luxotticaCid || metaCid ? DET_EV_COMPANY_ID : 0) |
                                        (ge.metaFingerprint ? DET_EV_COMPANY_ID | DET_EV_PAYLOAD : 0) |
                                        (ge.metaId && !metaCid ? DET_EV_SERVICE : 0) |
                                        (ge.name ? DET_EV_NAME : 0) |
                                        (ge.luxotticaMac ? DET_EV_MAC_PREFIX : 0);
            strncpy(evt.ext.detector.filter_desc, "Meta smart glasses",
                    sizeof(evt.ext.detector.filter_desc) - 1);
            pushDetection(&evt);
            Serial.printf("[DETECTOR] SIG %02x:%02x:%02x:%02x:%02x:%02x RSSI:%d [Meta glasses]\n",
                          mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], rssi);
        }
    }
    if (sigMask & SIG_AXON) {
        bool axonMfg = false;
        if (dev->haveManufacturerData()) {
            std::string am = dev->getManufacturerData();
            if (am.size() >= 2) {
                uint16_t cid = (uint16_t)((uint8_t)am[0] | ((uint8_t)am[1] << 8));
                axonMfg = (cid == 0x034D);
            }
        }
        bool axonSvc = dev->isAdvertisingService(NimBLEUUID((uint16_t)0xFC81)) ||
                       dev->isAdvertisingService(NimBLEUUID((uint16_t)0xFE6B)) ||
                       dev->isAdvertisingService(NimBLEUUID((uint16_t)0xFE6C));
        bool axonMac = (memcmp(mac, AXON_OUI, 3) == 0);
        if ((axonMac || axonMfg || axonSvc) && !sigDedup.check(mac)) {
            DetectionEvent evt = {};
            evt.engine_id = ENGINE_DETECTOR;
            memcpy(evt.mac, mac, 6);
            evt.rssi = rssi;
            evt.timestamp_ms = millis();
            evt.method = METHOD_DET_AXON;
            evt.ext.detector.confidence = (axonMac && (axonMfg || axonSvc)) ? DET_CONF_VERIFIED : DET_CONF_HIGH;
            evt.ext.detector.evidence = (axonMac ? DET_EV_MAC_PREFIX : 0) | (axonMfg ? DET_EV_COMPANY_ID : 0) |
                                        (axonSvc ? DET_EV_SERVICE : 0);
            strncpy(evt.ext.detector.filter_desc, "Axon (Law Enforcement)",
                    sizeof(evt.ext.detector.filter_desc) - 1);
            pushDetection(&evt);
            Serial.printf("[DETECTOR] SIG %02x:%02x:%02x:%02x:%02x:%02x RSSI:%d [Axon LE]\n",
                          mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], rssi);
        } else if (!(axonMac || axonMfg || axonSvc)) {
            const BleSig* ps = bleSigMatch(dev, SIG_AXON);
            const char* le = leVendorForMac(mac);
            if ((ps || le) && !sigDedup.check(mac)) {
                pushSig(mac, rssi, METHOD_DET_AXON, ps ? DET_CONF_HIGH : DET_CONF_SUSPECTED, ps ? ps->desc : le,
                        ps ? (ps->isSvc ? DET_EV_SERVICE : DET_EV_COMPANY_ID) : DET_EV_MAC_PREFIX);
            }
        }
    }
    if (sigMask & (SIG_WEARABLE | SIG_VEHICLE | SIG_DRONE)) {
        const BleSig* s = bleSigMatch(dev, sigMask & (SIG_WEARABLE | SIG_VEHICLE | SIG_DRONE));
        uint8_t method = s ? s->method : 0;
        const char* desc = s ? s->desc : nullptr;
        uint8_t conf = DET_CONF_HIGH;
        uint8_t ev = s ? (s->isSvc ? DET_EV_SERVICE : DET_EV_COMPANY_ID) : 0;
        if (!s && (sigMask & SIG_WEARABLE)) {
            static const NimBLEUUID BRILLIANT_FRAME_SVC("7a230001-5475-a6a4-654c-8431f6ad49c4");
            if (dev->isAdvertisingService(BRILLIANT_FRAME_SVC)) {
                method = METHOD_DET_WEARABLE;
                desc = "Brilliant Labs Frame glasses";
                ev = DET_EV_SERVICE;
            } else if (const WifiSigOui* w = wifiSigOuiFor(mac, SIG_WEARABLE)) {
                method = w->method;
                desc = w->desc;
                conf = DET_CONF_SUSPECTED;
                ev = DET_EV_MAC_PREFIX;
            }
        }
        if (!desc && (sigMask & SIG_VEHICLE) && dev->haveName()) {
            std::string nm = dev->getName();
            if (teslaVehicleName(nm.data(), nm.size())) {
                method = METHOD_DET_VEHICLE;
                desc = "Tesla vehicle";
                ev = DET_EV_NAME;
            } else {
                for (const auto& v : VEHICLE_NAMES) {
                    if (nameHasWordCi(nm.c_str(), v[0])) { method = METHOD_DET_VEHICLE; desc = v[1]; ev = DET_EV_NAME; break; }
                }
            }
        }
        if (desc && !sigDedup.check(mac)) pushSig(mac, rssi, method, conf, desc, ev);
    }
    if (sigMask & SIG_CAMERA) {
        int brand = cameraBrandForMac(mac);
        bool amazonMfg = false;
        if (dev->haveManufacturerData()) {
            std::string zm = dev->getManufacturerData();
            if (zm.size() >= 2) {
                uint16_t cid = (uint16_t)((uint8_t)zm[0] | ((uint8_t)zm[1] << 8));
                amazonMfg = (cid == 0x0171);
            }
        }
        bool sidewalkSvc = dev->isAdvertisingService(NimBLEUUID((uint16_t)0xFE03));
        bool amazonSvc = dev->isAdvertisingService(NimBLEUUID((uint16_t)0xFE00)) ||
                         dev->isAdvertisingService(NimBLEUUID((uint16_t)0xFE15)) ||
                         dev->isAdvertisingService(NimBLEUUID((uint16_t)0xFCDC)) ||
                         dev->isAdvertisingService(NimBLEUUID((uint16_t)0xFD41));
        bool isCamera = brand >= 0 && brand < CAMERA_BRAND_COUNT;
        bool isAmazon = amazonMfg || sidewalkSvc || amazonSvc;
        const char* nameBrand = nullptr;
        if (dev->haveName()) {
            std::string camName = dev->getName();
            nameBrand = cameraBrandForName(camName.data(), camName.size());
        }
        if ((isCamera || isAmazon || nameBrand) && !sigDedup.check(mac)) {
            DetectionEvent evt = {};
            evt.engine_id = ENGINE_DETECTOR;
            memcpy(evt.mac, mac, 6);
            evt.rssi = rssi;
            evt.timestamp_ms = millis();
            evt.method = (isCamera || nameBrand) ? METHOD_DET_CAMERA : METHOD_DET_AMAZON;
            evt.ext.detector.confidence = (isCamera && isAmazon) ? DET_CONF_VERIFIED
                                        : nameBrand ? cameraConfidence(brand, nameBrand)
                                        : isAmazon ? DET_CONF_HIGH : DET_CONF_SUSPECTED;
            evt.ext.detector.evidence = (isCamera ? DET_EV_MAC_PREFIX : 0) | (nameBrand ? DET_EV_NAME : 0) |
                                        (amazonMfg ? DET_EV_COMPANY_ID : 0) |
                                        (sidewalkSvc || amazonSvc ? DET_EV_SERVICE : 0);
            const char* desc = nameBrand ? nameBrand
                             : isCamera ? CAMERA_BRANDS[brand]
                             : (sidewalkSvc || amazonMfg) ? "Amazon Sidewalk" : "Amazon";
            strncpy(evt.ext.detector.filter_desc, desc, sizeof(evt.ext.detector.filter_desc) - 1);
            pushDetection(&evt);
            Serial.printf("[DETECTOR] SIG %02x:%02x:%02x:%02x:%02x:%02x RSSI:%d [%s]\n",
                          mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], rssi, desc);
        }
    }
}

class DetectorCallback : public NimBLEAdvertisedDeviceCallbacks {
    void onResult(NimBLEAdvertisedDevice* dev) override {
        g_engRawSeen++;
        if (!scanning) return;
        uint8_t mac[6];
        bleAddrToMac(dev->getAddress().getNative(), mac);
        detectorCheckSignatures(dev, mac, dev->getRSSI());

        const TargetFilter* hit = matchFilterBytes(mac);
        if (!hit) { detectorCheckBleUuid(dev, mac, dev->getRSSI()); return; }
        if (dedup.check(mac)) return;

        DetectionEvent evt = {};
        evt.engine_id = ENGINE_DETECTOR;
        memcpy(evt.mac, mac, 6);
        evt.rssi = dev->getRSSI();
        evt.timestamp_ms = millis();
        evt.ext.detector.is_full_mac = (hit->prefixLen == 6) ? 1 : 0;
        evt.ext.detector.confidence = (hit->prefixLen == 6) ? DET_CONF_VERIFIED : DET_CONF_HIGH;
        evt.ext.detector.evidence = (hit->prefixLen == 6) ? DET_EV_FULL_MAC : DET_EV_MAC_PREFIX;
        strncpy(evt.ext.detector.filter_desc, hit->desc, sizeof(evt.ext.detector.filter_desc) - 1);
        pushDetection(&evt);

        Serial.printf("[DETECTOR] BLE %02x:%02x:%02x:%02x:%02x:%02x RSSI:%d [%s] %s\n",
                      mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
                      dev->getRSSI(),
                      hit->prefixLen == 6 ? "MAC" : "OUI", hit->desc);
    }
};

static DetectorCallback scanCb;

static void IRAM_ATTR detectorCameraFrameISR(const uint8_t* p, int len, int rssi, uint8_t channel) {
    const uint8_t* a1 = &p[4];
    const uint8_t* a2 = &p[10];
    const uint8_t* cam = a2;
    int brand = cameraBrandForMac(a2);
    const char* nameBrand = nullptr;
    if ((p[0] == 0x80 || p[0] == 0x50) && len >= 38 && p[36] == 0x00 && p[37] > 0 && p[37] <= 32 && 38 + p[37] <= len) {
        nameBrand = cameraBrandForName((const char*)&p[38], p[37]);
    }
    if (brand < 0 && !nameBrand && !(a1[0] & 0x01)) {
        cam = a1;
        brand = cameraBrandForMac(a1);
    }
    bool ouiKnown = brand >= 0 && brand < CAMERA_BRAND_COUNT;
    if ((!ouiKnown && !nameBrand) || cameraDedupISR.check(cam)) return;
    DetectionEvent evt = {};
    evt.engine_id = ENGINE_DETECTOR;
    memcpy(evt.mac, cam, 6);
    evt.rssi = rssi;
    evt.channel = channel;
    evt.timestamp_ms = millis();
    evt.method = METHOD_DET_CAMERA;
    evt.ext.detector.confidence = cameraConfidence(brand, nameBrand);
    evt.ext.detector.evidence = (ouiKnown ? DET_EV_MAC_PREFIX : 0) | (nameBrand ? DET_EV_NAME : 0);
    strncpy(evt.ext.detector.filter_desc, nameBrand ? nameBrand : CAMERA_BRANDS[brand],
            sizeof(evt.ext.detector.filter_desc) - 1);
    pushDetectionFromISR(&evt);
}

static void IRAM_ATTR pushApSigISR(const uint8_t* bssid, int rssi, uint8_t channel,
                                   uint8_t method, uint8_t conf, const char* desc, uint8_t ev) {
    DetectionEvent evt = {};
    evt.engine_id = ENGINE_DETECTOR;
    memcpy(evt.mac, bssid, 6);
    evt.rssi = rssi;
    evt.channel = channel;
    evt.timestamp_ms = millis();
    evt.method = method;
    evt.ext.detector.confidence = conf;
    evt.ext.detector.evidence = ev;
    strncpy(evt.ext.detector.filter_desc, desc, sizeof(evt.ext.detector.filter_desc) - 1);
    pushDetectionFromISR(&evt);
}

static void IRAM_ATTR apTwinDesc(char* desc, const uint8_t* ssid, uint8_t slen, const char* tail) {
    uint8_t n = slen < 18 ? slen : 18;
    int k = 0;
    for (uint8_t i = 0; i < n; i++) desc[k++] = (ssid[i] >= 0x20 && ssid[i] < 0x7F) ? (char)ssid[i] : '?';
    desc[k] = 0;
    strncat(desc, tail, 31 - k);
}

static void IRAM_ATTR detectorApCloneISR(const uint8_t* p, const uint8_t* bssid, const uint8_t* ssid, uint8_t slen,
                                         int rssi, uint8_t channel, uint32_t now) {
    int64_t tsf = 0;
    for (int i = 7; i >= 0; i--) tsf = (tsf << 8) | p[24 + i];
    const int64_t off = tsf - (int64_t)now * 1000;
    int freeSlot = -1;
    int oldest = 0;
    for (int i = 0; i < AP_CLOCK_SLOTS; i++) {
        ApClock& c = apClocks[i];
        if (c.lastMs == 0) { if (freeSlot < 0) freeSlot = i; continue; }
        if (now - c.lastMs > now - apClocks[oldest].lastMs) oldest = i;
        if (memcmp(c.bssid, bssid, 6) != 0) continue;
        c.lastMs = now;
        if (now - c.windowMs > AP_CLOCK_WINDOW_MS) { c.windowMs = now; c.switches = 0; }
        int64_t dA = off - c.off[c.side];
        if (dA < 0) dA = -dA;
        if (dA <= AP_CLOCK_TOL_US) { c.off[c.side] = off; return; }
        const uint8_t other = c.side ^ 1;
        int64_t dB = off - c.off[other];
        if (dB < 0) dB = -dB;
        c.off[other] = off;
        c.side = other;
        if (c.switches < 255) c.switches++;
        if (dB <= AP_CLOCK_TOL_US && c.switches >= AP_CLOCK_MIN_SWITCHES && !c.alerted) {
            c.alerted = true;
            char desc[32];
            apTwinDesc(desc, ssid, slen, " cloned BSSID");
            pushApSigISR(bssid, rssi, channel, METHOD_DET_EVILTWIN, DET_CONF_HIGH, desc, DET_EV_BEHAVIOR);
        }
        return;
    }
    ApClock& c = apClocks[freeSlot >= 0 ? freeSlot : oldest];
    memcpy(c.bssid, bssid, 6);
    c.off[0] = off;
    c.off[1] = off;
    c.side = 0;
    c.switches = 0;
    c.lastMs = now ? now : 1;
    c.windowMs = now;
    c.alerted = false;
}

static void IRAM_ATTR detectorRogueApISR(const uint8_t* p, int len, int rssi, uint8_t channel) {
    if (!ssidOwners || !bssidSsids || !apClocks) return;
    if (len < 38 || p[36] != 0x00) return;
    uint8_t slen = p[37];
    if (slen == 0 || slen > 32 || 38 + slen > len) return;
    const uint8_t* ssid = &p[38];
    bool allZero = true;
    uint32_t h = 2166136261u;
    for (uint8_t i = 0; i < slen; i++) {
        if (ssid[i]) allZero = false;
        h = (h ^ ssid[i]) * 16777619u;
    }
    if (allZero) return;
    if (h == 0) h = 1;
    const uint8_t* bssid = &p[16];
    uint32_t now = millis();
    detectorApCloneISR(p, bssid, ssid, slen, rssi, channel, now);

    int freeSlot = -1;
    bool known = false;
    for (int oi = 0; oi < SSID_OWNER_SLOTS; oi++) {
        SsidOwner& o = ssidOwners[oi];
        if (o.hash != 0 && now - o.lastMs > AP_STALE_MS) o.hash = 0;
        if (o.hash == 0) { if (freeSlot < 0) freeSlot = oi; continue; }
        if (o.hash != h) continue;
        known = true;
        if (memcmp(o.bssid, bssid, 6) == 0) { o.lastMs = now; break; }
        if (!o.alerted) {
            const uint8_t twinAuth = wifiAuthFromMgmt(p, len);
            const bool downgrade = (o.auth >= AUTHC_WPA) != (twinAuth >= AUTHC_WPA);
            if (downgrade) {
                o.alerted = true;
                char desc[32];
                apTwinDesc(desc, ssid, slen, " open twin");
                const uint8_t* report = twinAuth >= AUTHC_WPA ? o.bssid : bssid;
                pushApSigISR(report, rssi, channel, METHOD_DET_EVILTWIN, DET_CONF_HIGH, desc, DET_EV_BEHAVIOR);
            }
        }
        break;
    }
    if (!known && freeSlot >= 0) {
        SsidOwner& o = ssidOwners[freeSlot];
        o.hash = h;
        memcpy(o.bssid, bssid, 6);
        o.lastMs = now;
        o.alerted = false;
        o.auth = wifiAuthFromMgmt(p, len);
    }

    int bFree = -1;
    for (int bi = 0; bi < BSSID_SSID_SLOTS; bi++) {
        BssidSsids& b = bssidSsids[bi];
        if (b.n != 0 && now - b.lastMs > AP_STALE_MS) b.n = 0;
        if (b.n == 0) { if (bFree < 0) bFree = bi; continue; }
        if (memcmp(b.bssid, bssid, 6) != 0) continue;
        b.lastMs = now;
        for (uint8_t k = 0; k < b.n; k++) if (b.hashes[k] == h) return;
        if (b.n < 8) b.hashes[b.n++] = h;
        if (b.n >= KARMA_MIN_SSIDS && !b.alerted) {
            b.alerted = true;
            pushApSigISR(bssid, rssi, channel, METHOD_DET_KARMA, DET_CONF_HIGH, "KARMA AP: many SSIDs, 1 BSSID", DET_EV_BEHAVIOR);
        }
        return;
    }
    if (bFree >= 0) {
        BssidSsids& b = bssidSsids[bFree];
        memcpy(b.bssid, bssid, 6);
        b.hashes[0] = h;
        b.n = 1;
        b.lastMs = now;
        b.alerted = false;
    }
}

static void IRAM_ATTR detectorBeaconFloodISR(const uint8_t* p, int len, int rssi, uint8_t channel) {
    if (!beaconSeen || len < 24 || rssi < BEACON_FLOOD_MIN_RSSI) return;
    const uint8_t* b = &p[16];
    uint32_t key = ((uint32_t)b[1] << 24) | ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 8) | b[4];
    uint32_t now = millis();
    if (now == 0) now = 1;
    int slot = -1, freeSlot = -1, oldest = 0;
    for (int i = 0; i < BEACON_SEEN_SLOTS; i++) {
        const BeaconSeen& c = beaconSeen[i];
        bool live = c.lastMs != 0 && now - c.lastMs <= BEACON_FLOOD_WINDOW_MS;
        if (live && c.key == key) { slot = i; break; }
        if (!live) { if (freeSlot < 0) freeSlot = i; continue; }
        if (c.lastMs < beaconSeen[oldest].lastMs) oldest = i;
    }
    bool fresh = slot < 0;
    BeaconSeen& s = beaconSeen[fresh ? (freeSlot >= 0 ? freeSlot : oldest) : slot];
    s.key = key;
    s.lastMs = now;
    s.rssi = (int8_t)rssi;
    s.channel = channel;
    if (!fresh) return;
    uint8_t near = 0;
    for (int i = 0; i < BEACON_SEEN_SLOTS; i++) {
        const BeaconSeen& o = beaconSeen[i];
        if (o.lastMs == 0 || now - o.lastMs > BEACON_FLOOD_WINDOW_MS || o.channel != channel) continue;
        if (abs(o.rssi - rssi) <= BEACON_FLOOD_RSSI_BAND_DB) near++;
    }
    if (near < BEACON_FLOOD_APS) return;
    uint8_t conf = near >= BEACON_FLOOD_HIGH_APS ? DET_CONF_HIGH : DET_CONF_SUSPECTED;
    bool cooling = beaconFloodLastAlert != 0 && now - beaconFloodLastAlert < BEACON_FLOOD_COOLDOWN_MS;
    if (cooling && conf <= beaconFloodLastConf) return;
    beaconFloodLastAlert = now;
    beaconFloodLastConf = conf;
    char desc[32];
    snprintf(desc, sizeof(desc), "Beacon flood, %u fake APs", (unsigned)near);
    pushApSigISR(b, rssi, channel, METHOD_DET_BEACONFLOOD, conf, desc, DET_EV_BEHAVIOR);
}

static void detectorJoinFrame(const uint8_t* p, int len, int rssi, uint8_t channel) {
    if (!joinTargets || len < 24 || (p[1] & 0x08)) return;
    const uint8_t* bssid = &p[16];
    if (memcmp(&p[4], bssid, 6) != 0 || (bssid[0] & 0x01)) return;
    uint32_t now = millis();
    int slot = -1, oldest = 0;
    for (int i = 0; i < JOIN_TARGET_SLOTS; i++) {
        if (memcmp(joinTargets[i].bssid, bssid, 6) == 0) { slot = i; break; }
        if (joinTargets[i].windowStart < joinTargets[oldest].windowStart) oldest = i;
    }
    if (slot < 0) {
        slot = oldest;
        memset(&joinTargets[slot], 0, sizeof(JoinTarget));
        memcpy(joinTargets[slot].bssid, bssid, 6);
        joinTargets[slot].windowStart = now;
    }
    JoinTarget& t = joinTargets[slot];
    if (now - t.windowStart > JOIN_FLOOD_WINDOW_MS) {
        t.windowStart = now;
        t.count = 0;
        t.sources = 0;
    }
    if (t.count < 0xFFFF) t.count++;
    uint16_t tail = ((uint16_t)p[14] << 8) | p[15];
    bool known = false;
    for (uint8_t i = 0; i < t.sources; i++) if (t.sourceTails[i] == tail) { known = true; break; }
    if (!known && t.sources < sizeof(t.sourceTails) / sizeof(t.sourceTails[0])) t.sourceTails[t.sources++] = tail;
    if (t.count < (t.sources <= JOIN_FLOOD_FEW_SOURCES ? JOIN_FLOOD_FRAMES : JOIN_FLOOD_CROWD_FRAMES)) return;
    if (t.lastAlert != 0 && now - t.lastAlert <= JOIN_ALERT_COOLDOWN_MS) return;
    t.lastAlert = now;
    pushApSigISR(bssid, rssi, channel, METHOD_DET_JOINFLOOD,
                 t.sources >= JOIN_FLOOD_MANY_SOURCES ? DET_CONF_HIGH : DET_CONF_SUSPECTED,
                 "Join flood at this AP", DET_EV_BEHAVIOR);
}

static void __attribute__((noinline)) detectorHopEnter(uint8_t channel) {
    deauthHopEnter(deauthHop, channel, millis());
}

static void __attribute__((noinline)) detectorDeauthFrame(const uint8_t* p, int len, int rssi, uint8_t channel) {
    uint32_t now = millis();
    DeauthSender* s = deauthTrackFrame(deauthSenders, DEAUTH_SENDER_SLOTS, p, len, now, deauthHop.seq, DWELL_MS,
                                       deauthStreakGapMs(deauthHop));
    if (!s) return;
    DetectionEvent evt = {};
    evt.engine_id = ENGINE_DETECTOR;
    memcpy(evt.mac, s->mac, 6);
    evt.rssi = rssi;
    evt.channel = channel;
    evt.timestamp_ms = now;
    evt.method = METHOD_DET_DEAUTH;
    evt.ext.detector.confidence = DET_CONF_HIGH;
    evt.ext.detector.evidence = DET_EV_BEHAVIOR;
    deauthDescribe(*s, now, evt.ext.detector.filter_desc, sizeof(evt.ext.detector.filter_desc));
    pushDetectionFromISR(&evt);
}

static void WIFI_RX_ATTR detectorRulesWifiISR(const uint8_t* p, int len, int rssi, uint8_t channel) {
    if (extEditing) return;
    const ExtRule* r = extMatchWifi(p, len);
    if (!r || wifiSigDedupISR.check(&p[10])) return;
    char desc[32];
    extDesc(*r, desc, sizeof(desc));
    pushApSigISR(&p[10], rssi, channel, METHOD_DET_WIFI_WATCH, DET_CONF_HIGH, desc,
                 r->len == 6 ? DET_EV_FULL_MAC : DET_EV_MAC_PREFIX);
}

static bool IRAM_ATTR detectorSigFrameISR(const uint8_t* p, int len, int rssi, uint8_t channel) {
    uint8_t fctl = p[0];
    if ((sigMask & SIG_DEAUTH) && channel != deauthHop.channel) detectorHopEnter(channel);
    if (sigMask & SIG_CAMERA) detectorCameraFrameISR(p, len, rssi, channel);
    if ((sigMask & SIG_DEAUTH) && (fctl == 0xB0 || fctl == 0x00 || fctl == 0x20)) {
        detectorJoinFrame(p, len, rssi, channel);
    }
    if ((sigMask & SIG_DEAUTH) && (fctl == 0xC0 || fctl == 0xA0)) {
        detectorDeauthFrame(p, len, rssi, channel);
        return true;
    }

    if ((sigMask & SIG_PROBE) && fctl == 0x40) {
        if (len >= 28 && p[24] == 0x00) {
            uint8_t ssidLen = p[25];
            if (ssidLen > 0 && ssidLen <= 32 && 26 + ssidLen <= len) {
                const uint8_t* src = &p[10];
                if (!probeDedup.check(src)) {
                    DetectionEvent evt = {};
                    evt.engine_id = ENGINE_DETECTOR;
                    memcpy(evt.mac, src, 6);
                    evt.rssi = rssi;
                    evt.channel = channel;
                    evt.timestamp_ms = millis();
                    evt.method = METHOD_DET_PROBE;
                    evt.ext.detector.confidence = DET_CONF_SUSPECTED;
                    evt.ext.detector.evidence = DET_EV_NAME;
                    uint8_t n = ssidLen < 31 ? ssidLen : 31;
                    uint8_t k = 0;
                    for (uint8_t i = 0; i < n; i++) {
                        uint8_t c = p[26 + i];
                        if (c >= 0x20 && c < 0x7F) evt.ext.detector.filter_desc[k++] = (char)c;
                    }
                    evt.ext.detector.filter_desc[k] = 0;
                    if (k > 0) pushDetectionFromISR(&evt);
                }
            }
        }
        return true;
    }

    if ((sigMask & SIG_ROGUEAP) && fctl == 0x80) detectorRogueApISR(p, len, rssi, channel);
    if ((sigMask & SIG_BEACONFLOOD) && fctl == 0x80) detectorBeaconFloodISR(p, len, rssi, channel);

    static const uint8_t pwnMac[6] = {0xde, 0xad, 0xbe, 0xef, 0xde, 0xad};
    if ((sigMask & SIG_PWNAGOTCHI) && fctl == 0x80 && memcmp(&p[10], pwnMac, 6) == 0) {
        unsigned long now = millis();
        if (now - lastPwnAlert > 15000) {
            lastPwnAlert = now;
            DetectionEvent evt = {};
            evt.engine_id = ENGINE_DETECTOR;
            memcpy(evt.mac, &p[10], 6);
            evt.rssi = rssi;
            evt.channel = channel;
            evt.timestamp_ms = now;
            evt.method = METHOD_DET_PWNAGOTCHI;
            evt.ext.detector.confidence = DET_CONF_HIGH;
            evt.ext.detector.evidence = DET_EV_FULL_MAC;
            strncpy(evt.ext.detector.filter_desc, "Pwnagotchi",
                    sizeof(evt.ext.detector.filter_desc) - 1);
            pushDetectionFromISR(&evt);
        }
        return true;
    }

    if (sigMask & SIG_AXON) {
        const uint8_t* src = &p[10];
        if (memcmp(src, AXON_OUI, 3) == 0) {
            if (!axonDedupISR.check(src)) {
                DetectionEvent evt = {};
                evt.engine_id = ENGINE_DETECTOR;
                memcpy(evt.mac, src, 6);
                evt.rssi = rssi;
                evt.channel = channel;
                evt.timestamp_ms = millis();
                evt.method = METHOD_DET_AXON;
                evt.ext.detector.confidence = DET_CONF_HIGH;
                evt.ext.detector.evidence = DET_EV_MAC_PREFIX;
                strncpy(evt.ext.detector.filter_desc, "Axon (Law Enforcement)",
                        sizeof(evt.ext.detector.filter_desc) - 1);
                pushDetectionFromISR(&evt);
            }
            return true;
        }
        const char* le = leVendorForMac(src);
        if (le) {
            if (!axonDedupISR.check(src)) pushApSigISR(src, rssi, channel, METHOD_DET_AXON, DET_CONF_SUSPECTED, le, DET_EV_MAC_PREFIX);
            return true;
        }
    }

    if (sigMask & (SIG_WEARABLE | SIG_DRONE)) {
        const uint8_t* src = &p[10];
        if (const WifiSigOui* w = wifiSigOuiFor(src, sigMask)) {
            if (!wifiSigDedupISR.check(src)) pushApSigISR(src, rssi, channel, w->method, DET_CONF_SUSPECTED, w->desc, DET_EV_MAC_PREFIX);
            return true;
        }
    }

    return false;
}

void IRAM_ATTR detectorCheckWifiSignaturesISR(const uint8_t* payload, int len, int rssi,
                                              uint8_t channel) {
    if (!scanning || payload == nullptr || len < 24) return;
    detectorRulesWifiISR(payload, len, rssi, channel);
    if (sigMask == 0) return;
    detectorSigFrameISR(payload, len, rssi, channel);
}

static void IRAM_ATTR wifiSnifferCb(void* buf, wifi_promiscuous_pkt_type_t type) {
    g_engRawSeen++;
    if (!scanning || !wifiActive) return;
    if (type != WIFI_PKT_MGMT && type != WIFI_PKT_DATA) return;

    wifi_promiscuous_pkt_t* pkt = (wifi_promiscuous_pkt_t*)buf;
    uint8_t* p = pkt->payload;
    int len = (int)pkt->rx_ctrl.sig_len - 4;
    if (len < 24) return;

    detectorRulesWifiISR(p, len, pkt->rx_ctrl.rssi, pkt->rx_ctrl.channel);
    if (detectorSigFrameISR(p, len, pkt->rx_ctrl.rssi, pkt->rx_ctrl.channel)) return;

    const uint8_t* addr2 = &p[10];
    const TargetFilter* hit = matchFilterBytes(addr2);
    if (!hit) return;
    if (wifiDedupISR.check(addr2)) return;

    DetectionEvent evt = {};
    evt.engine_id = ENGINE_DETECTOR;
    memcpy(evt.mac, addr2, 6);
    evt.rssi = pkt->rx_ctrl.rssi;
    evt.channel = pkt->rx_ctrl.channel;
    evt.timestamp_ms = millis();
    evt.method = METHOD_DET_WIFI_WATCH;
    evt.ext.detector.is_full_mac = (hit->prefixLen == 6) ? 1 : 0;
    evt.ext.detector.confidence = (hit->prefixLen == 6) ? DET_CONF_VERIFIED : DET_CONF_HIGH;
    evt.ext.detector.evidence = (hit->prefixLen == 6) ? DET_EV_FULL_MAC : DET_EV_MAC_PREFIX;
    strncpy(evt.ext.detector.filter_desc, hit->desc, sizeof(evt.ext.detector.filter_desc) - 1);
    pushDetectionFromISR(&evt);
}

void detectorCheckBleDevice(const uint8_t* mac, int rssi) {
    if (!scanning) return;
    const TargetFilter* hit = matchFilterBytes(mac);
    if (!hit) return;
    if (dedup.check(mac)) return;

    DetectionEvent evt = {};
    evt.engine_id = ENGINE_DETECTOR;
    memcpy(evt.mac, mac, 6);
    evt.rssi = rssi;
    evt.timestamp_ms = millis();
    evt.ext.detector.is_full_mac = (hit->prefixLen == 6) ? 1 : 0;
    evt.ext.detector.confidence = (hit->prefixLen == 6) ? DET_CONF_VERIFIED : DET_CONF_HIGH;
    evt.ext.detector.evidence = (hit->prefixLen == 6) ? DET_EV_FULL_MAC : DET_EV_MAC_PREFIX;
    strncpy(evt.ext.detector.filter_desc, hit->desc, sizeof(evt.ext.detector.filter_desc) - 1);
    pushDetection(&evt);

    Serial.printf("[DETECTOR] BLE %02x:%02x:%02x:%02x:%02x:%02x RSSI:%d [%s] %s (via wardrive)\n",
                  mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
                  rssi, hit->prefixLen == 6 ? "MAC" : "OUI", hit->desc);
}

void detectorCheckBleSignatures(NimBLEAdvertisedDevice* dev, const uint8_t* mac, int rssi) {
    if (!scanning || sigMask == 0 || dev == nullptr) return;
    detectorCheckSignatures(dev, mac, rssi);
}

void detectorCheckBleUuid(NimBLEAdvertisedDevice* dev, const uint8_t* mac, int rssi) {
    if (!scanning) return;
    const UuidFilter* hit = matchUuidFilter(dev);
    if (!hit) {
        if (extCount == 0 || dev == nullptr) return;
#ifdef OUISPY_NIMBLE2_API
        const std::vector<uint8_t>& pl = dev->getPayload();
        const ExtRule* r = extMatchAdv(pl.data(), pl.size());
#else
        const ExtRule* r = extMatchAdv(dev->getPayload(), dev->getPayloadLength());
#endif
        if (!r || dedup.check(mac)) return;
        char desc[32];
        extDesc(*r, desc, sizeof(desc));
        DetectionEvent evt = {};
        evt.engine_id = ENGINE_DETECTOR;
        memcpy(evt.mac, mac, 6);
        evt.rssi = rssi;
        evt.timestamp_ms = millis();
        evt.method = METHOD_DET_BLE_WATCH;
        evt.ext.detector.confidence = DET_CONF_HIGH;
        evt.ext.detector.evidence = extEvidence(*r);
        strncpy(evt.ext.detector.filter_desc, desc, sizeof(evt.ext.detector.filter_desc) - 1);
        pushDetection(&evt);
        Serial.printf("[DETECTOR] BLE %02x:%02x:%02x:%02x:%02x:%02x RSSI:%d [RULE] %s\n",
                      mac[0], mac[1], mac[2], mac[3], mac[4], mac[5], rssi, desc);
        return;
    }
    if (dedup.check(mac)) return;

    DetectionEvent evt = {};
    evt.engine_id = ENGINE_DETECTOR;
    memcpy(evt.mac, mac, 6);
    evt.rssi = rssi;
    evt.timestamp_ms = millis();
    evt.ext.detector.is_full_mac = 0;
    evt.ext.detector.confidence = DET_CONF_HIGH;
    evt.ext.detector.evidence = DET_EV_SERVICE;
    strncpy(evt.ext.detector.filter_desc, hit->desc, sizeof(evt.ext.detector.filter_desc) - 1);
    pushDetection(&evt);

    Serial.printf("[DETECTOR] BLE %02x:%02x:%02x:%02x:%02x:%02x RSSI:%d [UUID:%04X] %s\n",
                  mac[0], mac[1], mac[2], mac[3], mac[4], mac[5],
                  rssi, hit->uuid, hit->desc);
}

void IRAM_ATTR detectorCheckWifiDeviceISR(const uint8_t* mac, int rssi, uint8_t channel) {
    if (!scanning) return;
    const TargetFilter* hit = matchFilterBytes(mac);
    if (!hit) return;
    if (wifiDedupISR.check(mac)) return;

    DetectionEvent evt = {};
    evt.engine_id = ENGINE_DETECTOR;
    memcpy(evt.mac, mac, 6);
    evt.rssi = rssi;
    evt.channel = channel;
    evt.timestamp_ms = millis();
    evt.method = 1;
    evt.ext.detector.is_full_mac = (hit->prefixLen == 6) ? 1 : 0;
    evt.ext.detector.confidence = (hit->prefixLen == 6) ? DET_CONF_VERIFIED : DET_CONF_HIGH;
    evt.ext.detector.evidence = (hit->prefixLen == 6) ? DET_EV_FULL_MAC : DET_EV_MAC_PREFIX;
    strncpy(evt.ext.detector.filter_desc, hit->desc, sizeof(evt.ext.detector.filter_desc) - 1);
    pushDetectionFromISR(&evt);
}

void detectorClearFilters(void) {
    filterCount = 0;
    uuidFilterCount = 0;
    extReset();
    Serial.println("[DETECTOR] Filters cleared");
}

bool detectorAddRule(uint8_t type, const uint8_t* payload, uint8_t len) {
    if (payload == nullptr || !extRuleValid(type, payload, len)) {
        Serial.printf("[DETECTOR] rule refused: type=%u len=%u\n", (unsigned)type, (unsigned)len);
        return false;
    }
    if (extHas(type, payload, len)) return true;
    if (extCount >= DET_EXT_MAX) {
        Serial.printf("[DETECTOR] rule refused: list full (%d)\n", DET_EXT_MAX);
        return false;
    }
    extEditing = true;
    ExtRule& r = extRules[extCount];
    r.type = type;
    r.len = len;
    memset(r.b, 0, sizeof(r.b));
    memcpy(r.b, payload, len);
    extCount = extCount + 1;
    extRebuild();
    extEditing = false;
    extDirty = true;
    Serial.printf("[DETECTOR] +rule type=%u len=%u (total=%d)\n", (unsigned)type, (unsigned)len, (int)extCount);
    return true;
}

int detectorRuleCount(void) { return extCount; }

void detectorAddUuidFilter(uint16_t uuid, const char* desc) {
    if (uuidFilterCount >= 50) return;
    UuidFilter f = {};
    f.uuid = uuid;
    if (desc) strncpy(f.desc, desc, sizeof(f.desc) - 1);
    uuidFilters[uuidFilterCount++] = f;
    Serial.printf("[DETECTOR] +uuid filter 0x%04X desc=%s (total=%d)\n",
                  uuid, f.desc, uuidFilterCount);
}

void detectorAddFilter(const uint8_t* macBytes, uint8_t prefixLen, const char* desc) {
    if (filterCount >= 50) return;
    if (prefixLen == 0 || prefixLen > 6) return;
    TargetFilter f = {};
    memcpy(f.macBytes, macBytes, 6);
    f.prefixLen = prefixLen;
    if (desc) strncpy(f.desc, desc, sizeof(f.desc) - 1);
    filters[filterCount++] = f;
    Serial.printf("[DETECTOR] +filter %02x:%02x:%02x len=%u desc=%s (total=%d)\n",
                  macBytes[0], macBytes[1], macBytes[2], prefixLen,
                  f.desc, filterCount);
}

int detectorFilterCount(void) { return filterCount; }
int detectorUuidFilterCount(void) { return uuidFilterCount; }

const char* detectorLookupDesc(const uint8_t* mac) {
    if (!mac) return "";
    const TargetFilter* f = matchFilterBytes(mac);
    return f ? f->desc : "";
}

size_t detectorSerialize(uint8_t* out, size_t maxLen) {
    if (out == nullptr || maxLen < 1) return 0;
    size_t off = 1;
    uint8_t cnt = 0;
    for (int i = 0; i < filterCount; i++) {
        if (off + 7 > maxLen) break;
        out[off++] = filters[i].prefixLen;
        memcpy(out + off, filters[i].macBytes, 6);
        off += 6;
        cnt++;
    }
    out[0] = cnt;

    if (off + 1 <= maxLen) {
        size_t ucntPos = off++;
        uint8_t ucnt = 0;
        for (int i = 0; i < uuidFilterCount; i++) {
            if (off + 2 > maxLen) break;
            out[off++] = uuidFilters[i].uuid & 0xFF;
            out[off++] = (uuidFilters[i].uuid >> 8) & 0xFF;
            ucnt++;
        }
        out[ucntPos] = ucnt;
    }
    return off;
}

size_t detectorSerializeWire(uint8_t* out, size_t maxLen) {
    size_t off = detectorSerialize(out, maxLen);
    if (off == 0 || extCount == 0 || off + 1 > maxLen) return off;
    size_t cntAt = off++;
    uint8_t cnt = 0;
    for (int i = 0; i < extCount; i++) {
        const ExtRule& r = extRules[i];
        if (off + 2 + r.len > maxLen) break;
        out[off++] = r.type;
        out[off++] = r.len;
        memcpy(out + off, r.b, r.len);
        off += r.len;
        cnt++;
    }
    out[cntAt] = cnt;
    return cnt ? off : cntAt;
}

static uint32_t extHash(void) {
    uint32_t h = 2166136261u ^ (uint32_t)extCount;
    const uint8_t* p = (const uint8_t*)extRules;
    for (size_t i = 0; i < (size_t)extCount * sizeof(ExtRule); i++) h = (h ^ p[i]) * 16777619u;
    return h;
}

static uint32_t extSavedHash = 0;
static bool extSavedKnown = false;

void detectorExtPersist(void) {
    if (localDirty) {
        localDirty = false;
        Preferences pl;
        pl.begin("ouispy-off", false);
        pl.putBool("det_loc", localEdits);
        pl.end();
    }
    if (!extDirty) return;
    extDirty = false;
    uint32_t h = extHash();
    if (extSavedKnown && h == extSavedHash) return;
    Preferences po;
    po.begin("ouispy-off", false);
    po.putUChar("det_extn", (uint8_t)extCount);
    if (extCount > 0) po.putBytes("det_ext", extRules, (size_t)extCount * sizeof(ExtRule));
    po.end();
    extSavedHash = h;
    extSavedKnown = true;
    Serial.printf("[DETCFG] persisted rules=%d (%uB)\n", (int)extCount, (unsigned)((size_t)extCount * sizeof(ExtRule)));
}

bool detectorLocalEdits(void) { return localEdits; }

void detectorSetLocalEdits(bool on) {
    if (on == localEdits) return;
    localEdits = on;
    localDirty = true;
    blobKnown = false;
}

enum { REC_ADDED = 0, REC_PRESENT, REC_FULL, REC_UNMATCHABLE, REC_BAD, REC_REMOVED, REC_ABSENT };

static bool recNeedsWifi(uint8_t kind) { return kind == DET_RULE_WIFI_PROBE || kind == DET_RULE_WIFI_BEACON; }

static bool uuid16Has(uint16_t u) {
    for (int i = 0; i < uuidFilterCount; i++) if (uuidFilters[i].uuid == u) return true;
    return false;
}

static int filterIndex(uint8_t pl, const uint8_t* mac) {
    for (int i = 0; i < filterCount; i++) {
        if (filters[i].prefixLen == pl && memcmp(filters[i].macBytes, mac, pl) == 0) return i;
    }
    return -1;
}

static int applyRecord(uint8_t kind, const uint8_t* p, uint8_t n, const char* desc) {
    if (kind == DET_REC_MAC) {
        if (n < 2 || p[0] < 1 || p[0] > 6 || n != 1 + p[0]) return REC_BAD;
        if (filterIndex(p[0], p + 1) >= 0) return REC_PRESENT;
        if (filterCount >= 50) return REC_FULL;
        uint8_t mac[6] = {0};
        memcpy(mac, p + 1, p[0]);
        detectorAddFilter(mac, p[0], desc);
        return REC_ADDED;
    }
    if (kind == DET_REC_UUID16) {
        if (n != 2) return REC_BAD;
        if (!(detectorRadioMask & 0x02)) return REC_UNMATCHABLE;
        uint16_t u = (uint16_t)(p[0] | (p[1] << 8));
        if (uuid16Has(u)) return REC_PRESENT;
        if (uuidFilterCount >= 50) return REC_FULL;
        detectorAddUuidFilter(u, desc);
        return REC_ADDED;
    }
    if (!extRuleValid(kind, p, n)) return REC_BAD;
    if (!(detectorRadioMask & (recNeedsWifi(kind) ? 0x01 : 0x02))) return REC_UNMATCHABLE;
    if (extHas(kind, p, n)) return REC_PRESENT;
    return detectorAddRule(kind, p, n) ? REC_ADDED : REC_FULL;
}

static int removeRecord(uint8_t kind, const uint8_t* p, uint8_t n) {
    if (kind == DET_REC_MAC) {
        if (n < 2 || p[0] < 1 || p[0] > 6 || n != 1 + p[0]) return REC_BAD;
        int i = filterIndex(p[0], p + 1);
        if (i < 0) return REC_ABSENT;
        memmove(&filters[i], &filters[i + 1], (size_t)(filterCount - i - 1) * sizeof(TargetFilter));
        filterCount--;
        return REC_REMOVED;
    }
    if (kind == DET_REC_UUID16) {
        if (n != 2) return REC_BAD;
        uint16_t u = (uint16_t)(p[0] | (p[1] << 8));
        for (int i = 0; i < uuidFilterCount; i++) {
            if (uuidFilters[i].uuid != u) continue;
            memmove(&uuidFilters[i], &uuidFilters[i + 1], (size_t)(uuidFilterCount - i - 1) * sizeof(UuidFilter));
            uuidFilterCount--;
            return REC_REMOVED;
        }
        return REC_ABSENT;
    }
    if (!extRuleValid(kind, p, n)) return REC_BAD;
    for (int i = 0; i < extCount; i++) {
        if (extRules[i].type != kind || extRules[i].len != n || memcmp(extRules[i].b, p, n) != 0) continue;
        extEditing = true;
        memmove(&extRules[i], &extRules[i + 1], (size_t)(extCount - i - 1) * sizeof(ExtRule));
        extCount = extCount - 1;
        extRebuild();
        extEditing = false;
        extDirty = true;
        return REC_REMOVED;
    }
    return REC_ABSENT;
}

uint8_t detectorFilterEdit(uint8_t op, const uint8_t* data, size_t len, DetEditResult* r) {
    memset(r, 0, sizeof(*r));
    int added = 0, present = 0, full = 0, unmatch = 0, bad = 0, removed = 0, seen = 0;
    switch (op) {
        case MESH_FOP_CLEAR: {
            int total = filterCount + uuidFilterCount + extCount;
            detectorClearFilters();
            added = total;
            break;
        }
        case MESH_FOP_ADD:
        case MESH_FOP_DEL: {
            size_t off = 0;
            while (data && off + 2 <= len) {
                uint8_t kind = data[off], rl = data[off + 1];
                if (off + 2 + rl > len) { bad++; break; }
                int rc = op == MESH_FOP_ADD ? applyRecord(kind, data + off + 2, rl, "") : removeRecord(kind, data + off + 2, rl);
                seen++;
                if (rc == REC_ADDED) added++;
                else if (rc == REC_PRESENT) present++;
                else if (rc == REC_FULL) full++;
                else if (rc == REC_UNMATCHABLE) unmatch++;
                else if (rc == REC_REMOVED) removed++;
                else if (rc == REC_BAD) bad++;
                off += 2 + rl;
            }
            if (off < len) bad++;
            break;
        }
        case MESH_FOP_PRESET: {
            if (!data || len < 1 || data[0] >= DET_PRESET_COUNT) { bad++; break; }
            const DetPreset& ps = DET_PRESETS[data[0]];
            for (uint8_t j = 0; j < ps.count; j++) {
                uint8_t kind, p[DET_RULE_PAYLOAD_MAX + 1], pn;
                if (!presetRecord(ps.rows[j], &kind, p, &pn)) { bad++; continue; }
                int rc = applyRecord(kind, p, pn, ps.rows[j].desc);
                seen++;
                if (rc == REC_ADDED) added++;
                else if (rc == REC_PRESENT) present++;
                else if (rc == REC_FULL) full++;
                else if (rc == REC_UNMATCHABLE) unmatch++;
                else bad++;
            }
            break;
        }
        case MESH_FOP_GET:
            break;
        default:
            bad++;
            break;
    }
    r->macs = (uint8_t)filterCount;
    r->uuids = (uint8_t)uuidFilterCount;
    r->rules = (uint8_t)extCount;
    r->changed = (uint8_t)((added + removed) > 255 ? 255 : (added + removed));
    r->skipped = (uint8_t)((full + unmatch + bad) > 255 ? 255 : (full + unmatch + bad));
    if (r->changed > 0 || op == MESH_FOP_CLEAR) {
        detectorSetLocalEdits(true);
        blobKnown = false;
    }
    if (op == MESH_FOP_GET || op == MESH_FOP_CLEAR) return MESH_FILTER_ACCEPTED;
    if (op == MESH_FOP_DEL) return (seen == 0 || (bad > 0 && removed == 0)) ? MESH_FILTER_REFUSED_INVALID : MESH_FILTER_ACCEPTED;
    if (seen == 0) return MESH_FILTER_REFUSED_INVALID;
    if (added + present > 0) return MESH_FILTER_ACCEPTED;
    if (full > 0) return MESH_FILTER_REFUSED_FULL;
    if (unmatch > 0) return MESH_FILTER_REFUSED_UNSUPPORTED;
    return MESH_FILTER_REFUSED_INVALID;
}

static size_t reportRecord(int idx, uint8_t* out) {
    if (idx < filterCount) {
        uint8_t pl = filters[idx].prefixLen;
        out[0] = DET_REC_MAC; out[1] = (uint8_t)(1 + pl); out[2] = pl;
        memcpy(out + 3, filters[idx].macBytes, pl);
        return 3u + pl;
    }
    idx -= filterCount;
    if (idx < uuidFilterCount) {
        out[0] = DET_REC_UUID16; out[1] = 2;
        out[2] = (uint8_t)(uuidFilters[idx].uuid & 0xFF);
        out[3] = (uint8_t)(uuidFilters[idx].uuid >> 8);
        return 4;
    }
    idx -= uuidFilterCount;
    if (idx < extCount) {
        out[0] = extRules[idx].type; out[1] = extRules[idx].len;
        memcpy(out + 2, extRules[idx].b, extRules[idx].len);
        return 2u + extRules[idx].len;
    }
    return 0;
}

size_t detectorReportPage(uint8_t page, size_t pageMax, uint8_t* out, uint8_t* pages) {
    uint8_t rec[2 + DET_RULE_PAYLOAD_MAX];
    size_t fill = 0, got = 0;
    uint8_t pg = 0;
    int total = filterCount + uuidFilterCount + extCount;
    for (int i = 0; i < total; i++) {
        size_t n = reportRecord(i, rec);
        if (n == 0) break;
        if (fill + n > pageMax) { pg++; fill = 0; }
        if (pg == page) { memcpy(out + fill, rec, n); got = fill + n; }
        fill += n;
    }
    if (pages) *pages = (uint8_t)(pg + 1);
    return got;
}

void detectorExtRestore(void) {
    Preferences po;
    po.begin("ouispy-off", true);
    uint8_t n = po.getUChar("det_extn", 0);
    localEdits = po.getBool("det_loc", false);
    extEditing = true;
    size_t got = (n > 0 && n <= DET_EXT_MAX) ? po.getBytes("det_ext", extRules, sizeof(extRules)) : 0;
    po.end();
    int kept = 0;
    if (got == (size_t)n * sizeof(ExtRule)) {
        for (uint8_t i = 0; i < n; i++) {
            if (!extRuleValid(extRules[i].type, extRules[i].b, extRules[i].len)) continue;
            if (kept != i) extRules[kept] = extRules[i];
            kept++;
        }
    }
    extCount = kept;
    extRebuild();
    extEditing = false;
    extSavedHash = extHash();
    extSavedKnown = true;
    extDirty = false;
    Serial.printf("[DETCFG] restored rules=%d of %u\n", kept, (unsigned)n);
}

static char* labelAt(int i) {
    return i < filterCount ? filters[i].desc : uuidFilters[i - filterCount].desc;
}

size_t detectorSerializeLabels(uint8_t* out, size_t maxLen) {
    if (out == nullptr || maxLen < 2) return 0;
    out[0] = (uint8_t)filterCount;
    out[1] = (uint8_t)uuidFilterCount;
    size_t off = 2;
    for (int i = 0; i < filterCount + uuidFilterCount; i++) {
        const char* d = labelAt(i);
        size_t n = strnlen(d, sizeof(filters[0].desc) - 1);
        if (off + 1 + n > maxLen) return 0;
        out[off++] = (uint8_t)n;
        memcpy(out + off, d, n);
        off += n;
    }
    return off;
}

uint32_t detectorLabelsHash(void) {
    uint32_t h = 2166136261u ^ (uint32_t)filterCount ^ ((uint32_t)uuidFilterCount << 8);
    for (int i = 0; i < filterCount + uuidFilterCount; i++) {
        for (const char* p = labelAt(i); *p; p++) h = (h ^ (uint8_t)*p) * 16777619u;
        h = (h ^ 0xFFu) * 16777619u;
    }
    return h;
}

bool detectorSetLabels(const uint8_t* data, size_t len) {
    if (data == nullptr || len < 2 || data[0] != filterCount || data[1] != uuidFilterCount) return false;
    size_t off = 2;
    for (int i = 0; i < filterCount + uuidFilterCount; i++) {
        if (off >= len || data[off] >= sizeof(filters[0].desc) || off + 1 + data[off] > len) return false;
        off += 1 + data[off];
    }
    off = 2;
    for (int i = 0; i < filterCount + uuidFilterCount; i++) {
        size_t n = data[off++];
        char* d = labelAt(i);
        memcpy(d, data + off, n);
        d[n] = 0;
        off += n;
    }
    return true;
}

void detectorSetFilters(const uint8_t* data, size_t len) {
    if (data == nullptr || len < 1) return;
    static uint8_t lastFilters[512]; static size_t lastFilterLen = 0;
    if (blobKnown && len == lastFilterLen && len <= sizeof(lastFilters) && memcmp(lastFilters, data, len) == 0) return;
    if (len <= sizeof(lastFilters)) { memcpy(lastFilters, data, len); lastFilterLen = len; blobKnown = true; }
    detectorClearFilters();
    uint8_t cnt = data[0];
    size_t off = 1;
    for (uint8_t i = 0; i < cnt; i++) {
        if (off + 7 > len) break;
        uint8_t prefixLen = data[off];
        detectorAddFilter(data + off + 1, prefixLen, "");
        off += 7;
    }
    if (off < len) {
        uint8_t ucnt = data[off++];
        for (uint8_t i = 0; i < ucnt; i++) {
            if (off + 2 > len) break;
            uint16_t uuid = data[off] | (data[off + 1] << 8);
            detectorAddUuidFilter(uuid, "");
            off += 2;
        }
        if (off < len) {
            uint8_t ecnt = data[off++];
            for (uint8_t i = 0; i < ecnt; i++) {
                if (off + 2 > len) break;
                uint8_t type = data[off], rl = data[off + 1];
                if (off + 2 + rl > len) break;
                detectorAddRule(type, data + off + 2, rl);
                off += 2 + rl;
            }
        }
    }
    Serial.printf("[CFG] Detector watchlist: %u mac + %u uuid + %d rule filters sig=0x%03X\n",
                  detectorFilterCount(), uuidFilterCount, (int)extCount, (unsigned)sigMask);
}

bool detectorHoldsAll(const uint8_t* data, size_t len) {
    if (data == nullptr || len < 1) return false;
    size_t off = 1 + (size_t)data[0] * 7;
    if (off > len) return false;
    int wantUuids = (off < len) ? data[off] : 0;
    int wantRules = 0;
    size_t extAt = off + 1 + (size_t)wantUuids * 2;
    if (off < len && extAt < len) wantRules = data[extAt];
    return filterCount == (int)data[0] && uuidFilterCount == wantUuids && extCount == wantRules;
}

static const uint16_t DETECTOR_WIFI_SIGS = SIG_DEAUTH | SIG_PROBE | SIG_PWNAGOTCHI | SIG_AXON | SIG_CAMERA | SIG_BEACONFLOOD |
                                           SIG_WEARABLE | SIG_DRONE | SIG_ROGUEAP;

static uint32_t detectorWifiFilter(void) {
    return (sigMask & SIG_CAMERA) ? (WIFI_PROMIS_FILTER_MASK_MGMT | WIFI_PROMIS_FILTER_MASK_DATA)
                                  : WIFI_PROMIS_FILTER_MASK_MGMT;
}

static bool wifiNeeded(void) { return (sigMask & DETECTOR_WIFI_SIGS) != 0 || extWifiN != 0; }
static bool lastWifiNeed = false;

void detectorSetSigMask(uint16_t mask) {
    bool prevWifi = wifiNeeded();
    uint32_t prevFilter = detectorWifiFilter();
    sigMask = mask;
    bool newWifi = wifiNeeded();
    if (scanning && engineGetState(ENGINE_WARDRIVE) == ESTATE_DISABLED) {
        if (prevWifi != newWifi) {
            detectorStop();
            detectorStart();
        } else if (wifiActive && prevFilter != detectorWifiFilter()) {
            wifiCoexRegister(wifiSnifferCb, detectorWifiFilter());
        }
    }
}
uint16_t detectorGetSigMask(void) { return sigMask; }

bool detectorUsesWifi(void) {
    return (detectorRadioMask & 0x01) != 0 && wifiNeeded();
}

static void detectorInit(void) {
    dedup.reset();
    wifiDedupISR.reset();
    Serial.printf("[DETECTOR] Initialized (preserved filters=%d)\n", filterCount);
}

static void detectorStart(void) {
    if (!ssidOwners) ssidOwners = (SsidOwner*)calloc(SSID_OWNER_SLOTS, sizeof(SsidOwner));
    if (!bssidSsids) bssidSsids = (BssidSsids*)calloc(BSSID_SSID_SLOTS, sizeof(BssidSsids));
    if (!apClocks) {
        Serial.printf("[DETECTOR] apClocks pre heap=%u largest=%u\n", (unsigned)ESP.getFreeHeap(),
                      (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_8BIT));
        apClocks = (ApClock*)calloc(AP_CLOCK_SLOTS, sizeof(ApClock));
        Serial.printf("[DETECTOR] apClocks %u B post heap=%u largest=%u\n", (unsigned)(AP_CLOCK_SLOTS * sizeof(ApClock)),
                      (unsigned)ESP.getFreeHeap(), (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_8BIT));
    }
    if (!joinTargets) joinTargets = (JoinTarget*)calloc(JOIN_TARGET_SLOTS, sizeof(JoinTarget));
    if (!tagChurn) tagChurn = (TagChurn*)calloc(1, sizeof(TagChurn));
    if (!beaconSeen) beaconSeen = (BeaconSeen*)calloc(BEACON_SEEN_SLOTS, sizeof(BeaconSeen));
    memset(deauthSenders, 0, sizeof(deauthSenders));
    deauthHop = {};
    scanning = true;
    dedup.setCooldownMs(engineGetRediscoverMs());
    wifiDedupISR.setCooldownMs(engineGetRediscoverMs());
    bool wardriveOwns = (engineGetState(ENGINE_WARDRIVE) != ESTATE_DISABLED);
    bool wantBle  = (detectorRadioMask & 0x02) != 0;
    bool wantWifi = (detectorRadioMask & 0x01) != 0 && wifiNeeded();
    lastWifiNeed = wifiNeeded();

    if (!wardriveOwns && wantBle) {
        bleScan = NimBLEDevice::getScan();
        bleCoexRegister(&scanCb, true);
        bleScan->setActiveScan(bleCoexActiveScanAllowed());
        bleScan->setInterval(100);
        bleScan->setWindow(99);
        lastScanStart = 0;
    }

    if (!wardriveOwns && wantWifi) {
        if (!meshIsEnabled()) {
            WiFi.mode(WIFI_STA);
        }
        wifiSnifferApplyPs();
        wifiApplyRegdomain();
        wifiCoexRegister(wifiSnifferCb, detectorWifiFilter());
        channelIdx = 0;
        while (channelIdx < channelCount - 1 && !wifiChanEnabled(channels[channelIdx])) channelIdx++;
        esp_wifi_set_channel(channels[channelIdx], WIFI_SECOND_CHAN_NONE);
        lastChannelHop = millis();
        wifiActive = true;
    }

    const char* mode = wardriveOwns ? "passive — wardrive feeds"
                     : (wantWifi && wantBle) ? "WiFi+BLE"
                     : wantWifi ? "WiFi only"
                     : wantBle  ? "BLE only" : "no radio";
    Serial.printf("[DETECTOR] Started (%s) filters=%d\n", mode, filterCount);
}

static void detectorConfig(const uint8_t* payload, uint8_t len) {
    if (len < 1) return;
    const char* self = meshGetLocalNodeId();
    if (!cfgTgtStrip(&payload, &len, self)) return;
    if (len < 1) return;
    uint8_t mask = payload[0] & 0x03;
    if (mask == 0) mask = 0x03;
    uint8_t prev = detectorRadioMask;
    detectorRadioMask = mask;
    Serial.printf("[DETECTOR] Config radio mask=0x%02x\n", detectorRadioMask);
    if (scanning && mask != prev) {
        Serial.printf("[DETECTOR] radio 0x%02x->0x%02x while running — restart\n", prev, mask);
        detectorStop();
        detectorStart();
    }
}

static void detectorStop(void) {
    scanning = false;

    if (wifiActive) {
        wifiActive = false;
        wifiCoexUnregister(wifiSnifferCb);
        if (meshIsEnabled() || wifiCoexActive() || wifiRadioExternallyOwned()) {
            WiFi.disconnect(false, false);
            esp_wifi_set_channel(meshChannel(), WIFI_SECOND_CHAN_NONE);
        } else {
            WiFi.disconnect(true);
            WiFi.mode(WIFI_OFF);
        }
    }

    bleCoexUnregister(&scanCb);
    bleScan = nullptr;

    Serial.println("[DETECTOR] Stopped");
}

void detectorHostSuspend(bool suspend) {
    if (suspend) {
        wifiCoexUnregister(wifiSnifferCb);
        bleCoexUnregister(&scanCb);
    } else if (scanning) {
        if (detectorRadioMask & 0x02) {
            bleScan = NimBLEDevice::getScan();
            bleCoexRegister(&scanCb, true);
        }
        if ((detectorRadioMask & 0x01) && wifiNeeded()) {
            if (!meshIsEnabled()) WiFi.mode(WIFI_STA);
            wifiSnifferApplyPs();
            wifiCoexRegister(wifiSnifferCb, detectorWifiFilter());
            wifiActive = true;
        }
    }
}

static void detectorLoop(void) {
    if (meshIsEnabled() && (meshInMeshWindow() || meshInRidWindow())) return;
    if (!scanning) return;
    if (engineGetState(ENGINE_WARDRIVE) != ESTATE_DISABLED) return;

    if (wifiNeeded() != lastWifiNeed) {
        detectorStop();
        detectorStart();
        return;
    }

    if (wifiActive && wifiCoexShouldHop(ENGINE_DETECTOR) &&
        millis() - lastChannelHop >= DWELL_MS) {
        int guard = 0;
        do {
            channelIdx = (channelIdx + 1) % channelCount;
        } while (!wifiChanEnabled(channels[channelIdx]) && ++guard < channelCount);
        esp_wifi_set_channel(channels[channelIdx], WIFI_SECOND_CHAN_NONE);
        lastChannelHop = millis();
        if (meshIsEnabled() && channels[channelIdx] == meshChannel()) meshNoteOnHome();
    }

    if (detectorRadioMask & 0x02) bleCoexEnsureScanning();
}

static void detectorApplyPrefs(void) {
    dedup.setCooldownMs(engineGetRediscoverMs());
}

const EngineCallbacks detectorCallbacks = {
    .init       = detectorInit,
    .start      = detectorStart,
    .stop       = detectorStop,
    .loop       = detectorLoop,
    .config     = detectorConfig,
    .applyPrefs = detectorApplyPrefs,
    .name       = "Detector"
};

#ifdef OUISPY_PORT_SELFTEST
static uint32_t pstNow = 0;
static uint32_t pstClock(void) { return pstNow; }

static int pstFail = 0;
static void pstCheck(const char* name, bool ok, const char* detail = "") {
    Serial.printf("[PST] detector.%s %s %s\n", name, ok ? "PASS" : "FAIL", detail);
    if (!ok) pstFail++;
}

static bool pstPop(DetectionEvent* e) { return xQueueReceive(detectionQueue, e, 0) == pdTRUE; }

static void pstDrain(void) { DetectionEvent e; while (pstPop(&e)) {} }

static int pstBeacon(uint8_t* f, const uint8_t bssid[6], const char* ssid, uint64_t tsf = 0, bool rsn = false) {
    memset(f, 0, 80);
    f[0] = 0x80;
    memcpy(&f[10], bssid, 6);
    memcpy(&f[16], bssid, 6);
    for (int i = 0; i < 8; i++) f[24 + i] = (uint8_t)(tsf >> (8 * i));
    uint8_t n = (uint8_t)strlen(ssid);
    f[36] = 0x00;
    f[37] = n;
    memcpy(&f[38], ssid, n);
    int len = 38 + n;
    if (rsn) {
        static const uint8_t rsnIe[22] = {48, 20, 1, 0, 0x00, 0x0F, 0xAC, 4, 1, 0, 0x00, 0x0F, 0xAC, 4,
                                          1, 0, 0x00, 0x0F, 0xAC, 2, 0, 0};
        memcpy(&f[len], rsnIe, sizeof(rsnIe));
        len += sizeof(rsnIe);
    }
    return len + 4;
}

int detectorPortSelfTest(void) {
    pstFail = 0;
    uint16_t savedMask = sigMask;
    DetectionEvent e;

    std::string md = std::string("\x4c\x00\x10\x02\x01\x02\x12\x19", 8) + std::string(25, '\x01');
    pstCheck("tlv_second_record", appleFindMyFamily(md) == TRK_APPLE);
    pstCheck("tlv_nearby_only", appleFindMyFamily(std::string("\x4c\x00\x10\x02\x01\x02", 6)) < 0);
    pstCheck("tlv_truncated", appleFindMyFamily(std::string("\x4c\x00\x12\x19\x01\x02", 6)) < 0);
    {
        auto fm = [](uint8_t status) {
            return appleFindMyFamily(std::string("\x4c\x00\x12\x19", 4) + std::string(1, (char)status) + std::string(24, '\x00'));
        };
        pstCheck("fm_airtag", fm(0x10) == TRK_AIRTAG && fm(0x14) == TRK_AIRTAG);
        pstCheck("fm_item", fm(0x20) == TRK_FM_ITEM);
        pstCheck("fm_airpods", fm(0x30) == TRK_AIRPODS);
        pstCheck("fm_apple_device", fm(0x00) == TRK_APPLE && fm(0xC4) == TRK_APPLE);
    }
    pstCheck("tesla_name", teslaVehicleName("S0123456789abcdefC", 18));
    pstCheck("tesla_name_not_hex", !teslaVehicleName("S0123456789abcdeXC", 18));
    pstCheck("tesla_name_length", !teslaVehicleName("S0123456789abcdeC", 17));
    pstCheck("ble_sig_cid", bleSigLookup(0x02F2, false, SIG_WEARABLE) != nullptr);
    pstCheck("ble_sig_mask_gated", bleSigLookup(0x02F2, false, SIG_VEHICLE) == nullptr);
    pstCheck("ble_sig_kind", bleSigLookup(0x02F2, true, SIG_WEARABLE) == nullptr);
    pstCheck("ble_sig_rid", bleSigLookup(0xFFFA, true, SIG_DRONE) != nullptr);

    if (uint8_t* lbl = (uint8_t*)heap_caps_malloc(DETECTOR_LABELS_MAX, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT)
                           ?: (uint8_t*)malloc(DETECTOR_LABELS_MAX)) {
        uint8_t blob[512];
        const uint8_t lm[6] = {0x40, 0x48, 0x6E, 0x00, 0x00, 0x00};
        detectorClearFilters();
        detectorAddFilter(lm, 3, "Kitchen cam");
        detectorAddUuidFilter(0xFD5A, "Tag");
        size_t bn = detectorSerialize(blob, sizeof(blob));
        size_t ln = detectorSerializeLabels(lbl, DETECTOR_LABELS_MAX);
        uint32_t h = detectorLabelsHash();
        detectorSetFilters(blob, bn);
        pstCheck("labels_cleared_by_wire_blob", detectorLookupDesc(lm)[0] == 0);
        pstCheck("labels_restore", detectorSetLabels(lbl, ln) && strcmp(detectorLookupDesc(lm), "Kitchen cam") == 0 &&
                                       strcmp(uuidFilters[0].desc, "Tag") == 0 && detectorLabelsHash() == h);
        lbl[0] = 2;
        pstCheck("labels_count_mismatch_refused", !detectorSetLabels(lbl, ln));
        lbl[0] = 1;
        pstCheck("labels_truncated_refused", !detectorSetLabels(lbl, ln - 1));
        detectorClearFilters();
        free(lbl);
    }

    sigMask = SIG_TRACKER;
    pstDrain();
    fmClock = pstClock;
    memset(fmTracks, 0, sizeof(fmTracks));
    const uint8_t tag[6] = {0x02, 0x00, 0x00, 0x00, 0x00, 0x01};
    pstNow = 100000; findMyObserve(tag, -60, TRK_SAMSUNG);
    pstNow = 101000; findMyObserve(tag, -60, TRK_SAMSUNG);
    pstNow = 103500; findMyObserve(tag, -60, TRK_SAMSUNG);
    bool s1 = pstPop(&e) && e.ext.detector.confidence == DET_CONF_SUSPECTED && strncmp(e.ext.detector.filter_desc, "SmartTag", 8) == 0;
    pstCheck("tracker_nearby_suspected", s1, e.ext.detector.filter_desc);
    pstCheck("tracker_nearby_evidence_service", e.ext.detector.evidence == DET_EV_SERVICE);
    pstNow = 401000; findMyObserve(tag, -60, TRK_SAMSUNG);
    bool s2 = pstPop(&e) && e.ext.detector.confidence == DET_CONF_HIGH &&
              e.ext.detector.evidence == (DET_EV_SERVICE | DET_EV_BEHAVIOR);
    pstCheck("tracker_following_high", s2, e.ext.detector.filter_desc);
    pstNow = 470000; findMyObserve(tag, -60, TRK_SAMSUNG);
    pstNow = 710000; findMyObserve(tag, -60, TRK_SAMSUNG);
    bool s3 = pstPop(&e) && e.ext.detector.confidence == DET_CONF_VERIFIED;
    pstCheck("tracker_returning_verified", s3, e.ext.detector.filter_desc);
    pstCheck("tracker_one_alert_per_tier", !pstPop(&e));
    if (!tagChurn) tagChurn = (TagChurn*)calloc(1, sizeof(TagChurn));
    uint8_t churnMac[6] = {0xC2, 0x00, 0x00, 0x00, 0x00, 0x00};
    auto churnWindow = [&](uint32_t at, uint8_t group, int count) {
        pstNow = at;
        churnMac[4] = group;
        for (int i = 0; i < count; i++) { churnMac[5] = (uint8_t)i; tagChurnObserve(churnMac, -60); }
    };
    memset(tagChurn, 0, sizeof(TagChurn));
    pstDrain();
    churnWindow(1000000, 1, 40);
    pstCheck("tag_flood_one_window_quiet", !pstPop(&e));
    churnWindow(1010000, 2, 23);
    pstCheck("tag_flood_below_threshold_quiet", !pstPop(&e));
    churnWindow(1010001, 3, 1);
    bool tf = pstPop(&e) && e.method == METHOD_DET_TAGFLOOD && e.ext.detector.confidence == DET_CONF_SUSPECTED;
    pstCheck("tag_flood_two_windows_alert", tf, e.ext.detector.filter_desc);
    memset(tagChurn, 0, sizeof(TagChurn));
    churnWindow(2000000, 4, 40);
    churnWindow(2010000, 4, 40);
    churnWindow(2020000, 4, 40);
    pstCheck("tag_flood_same_tags_quiet", !pstPop(&e));
    memset(tagChurn, 0, sizeof(TagChurn));
    churnWindow(3000000, 5, 40);
    churnWindow(3030000, 6, 40);
    pstCheck("tag_flood_gap_quiet", !pstPop(&e));
    memset(tagChurn, 0, sizeof(TagChurn));
    for (int w = 0; w < 3; w++) {
        pstNow = 4000000 + w * 10000;
        churnMac[4] = (uint8_t)(7 + w);
        for (int i = 0; i < 40; i++) { churnMac[5] = (uint8_t)i; tagChurnObserve(churnMac, -50 - (i % 40)); }
    }
    pstCheck("tag_flood_spread_crowd_quiet", !pstPop(&e));
    fmClock = fmClockMillis;

    const uint8_t moto[6] = {0x00, 0x04, 0x7D, 0x11, 0x22, 0x33};
    const uint8_t rnd[6] = {0x02, 0x11, 0x22, 0x33, 0x44, 0x55};
    pstCheck("le_vendor_motorola", leVendorForMac(moto) != nullptr);
    pstCheck("le_vendor_none", leVendorForMac(rnd) == nullptr);
    const uint8_t ipro[6] = {0xD4, 0x2D, 0xC5, 0x11, 0x22, 0x33};
    pstCheck("le_vendor_ipro", leVendorForMac(ipro) != nullptr);
    {
        const uint16_t maskBefore = sigMask;
        pstDrain();
        uint8_t f[80];
        const uint8_t snap[6] = {0x98, 0xA4, 0x0E, 0x01, 0x02, 0x03};
        sigMask = SIG_DRONE;
        detectorSigFrameISR(f, pstBeacon(f, snap, "MyNetwork"), -50, 6);
        pstCheck("wifi_sig_mask_gated", !pstPop(&e));
        sigMask = SIG_WEARABLE;
        detectorSigFrameISR(f, pstBeacon(f, snap, "MyNetwork"), -50, 6);
        pstCheck("wifi_sig_wearable", pstPop(&e) && e.method == METHOD_DET_WEARABLE &&
                                          e.ext.detector.confidence == DET_CONF_SUSPECTED);
        sigMask = maskBefore;
    }

    if (!ssidOwners) ssidOwners = (SsidOwner*)calloc(SSID_OWNER_SLOTS, sizeof(SsidOwner));
    if (!bssidSsids) bssidSsids = (BssidSsids*)calloc(BSSID_SSID_SLOTS, sizeof(BssidSsids));
    if (!apClocks) apClocks = (ApClock*)calloc(AP_CLOCK_SLOTS, sizeof(ApClock));
    memset(ssidOwners, 0, SSID_OWNER_SLOTS * sizeof(SsidOwner));
    memset(bssidSsids, 0, BSSID_SSID_SLOTS * sizeof(BssidSsids));
    memset(apClocks, 0, AP_CLOCK_SLOTS * sizeof(ApClock));
    sigMask = SIG_PROBE;
    pstDrain();
    {
        uint8_t g[80];
        const uint8_t s1[6] = {0x10, 0x20, 0x30, 0x40, 0x50, 0x60};
        const uint8_t s2[6] = {0x60, 0x50, 0x40, 0x30, 0x20, 0x10};
        detectorSigFrameISR(g, pstBeacon(g, s1, "Lab", 0, true), -50, 6);
        detectorSigFrameISR(g, pstBeacon(g, s2, "Lab", 0, false), -50, 6);
        pstCheck("rogue_off_with_probe_only", !pstPop(&e));
    }
    memset(ssidOwners, 0, SSID_OWNER_SLOTS * sizeof(SsidOwner));
    memset(apClocks, 0, AP_CLOCK_SLOTS * sizeof(ApClock));
    sigMask = SIG_PROBE | SIG_ROGUEAP;
    pstDrain();
    uint8_t f[80];
    auto tsfAt = [](uint64_t base) { return base + (uint64_t)millis() * 1000; };
    const uint8_t ap1[6] = {0xAA, 0xBB, 0xCC, 0x00, 0x00, 0x01};
    const uint8_t ap2[6] = {0x11, 0x22, 0x33, 0x44, 0x55, 0x66};
    int n = pstBeacon(f, ap1, "MyNetwork", tsfAt(1000000000ULL), true); detectorSigFrameISR(f, n, -50, 6);
    n = pstBeacon(f, ap2, "MyNetwork", tsfAt(7000000000ULL), true); detectorSigFrameISR(f, n, -60, 6);
    pstCheck("no_twin_other_vendor", !pstPop(&e));
    const uint8_t ap5[6] = {0x22, 0x33, 0x44, 0x55, 0x66, 0x77};
    n = pstBeacon(f, ap5, "MyNetwork", tsfAt(9000000000ULL), false); detectorSigFrameISR(f, n, -40, 6);
    bool open = pstPop(&e) && e.method == METHOD_DET_EVILTWIN && e.ext.detector.confidence == DET_CONF_HIGH &&
                memcmp(e.mac, ap5, 6) == 0 && strstr(e.ext.detector.filter_desc, "open twin");
    pstCheck("open_twin", open, e.ext.detector.filter_desc);
    const uint8_t cl[6] = {0x44, 0x55, 0x66, 0x77, 0x88, 0x99};
    for (int i = 0; i < 4; i++) {
        n = pstBeacon(f, cl, "Cafe", tsfAt(2000000000ULL), true); detectorSigFrameISR(f, n, -70, 6);
        n = pstBeacon(f, cl, "Cafe", tsfAt(50000000ULL), true); detectorSigFrameISR(f, n, -35, 6);
    }
    bool clone = pstPop(&e) && e.method == METHOD_DET_EVILTWIN && e.ext.detector.confidence == DET_CONF_HIGH &&
                 memcmp(e.mac, cl, 6) == 0 && strstr(e.ext.detector.filter_desc, "cloned BSSID");
    pstCheck("clone_two_clocks", clone, e.ext.detector.filter_desc);
    pstCheck("clone_alerts_once", !pstPop(&e));
    const uint8_t rb[6] = {0x55, 0x66, 0x77, 0x88, 0x99, 0xAA};
    for (int i = 0; i < 3; i++) { n = pstBeacon(f, rb, "Home", tsfAt(3000000000ULL), true); detectorSigFrameISR(f, n, -50, 6); }
    for (int i = 0; i < 6; i++) { n = pstBeacon(f, rb, "Home", tsfAt(0), true); detectorSigFrameISR(f, n, -50, 6); }
    pstCheck("no_clone_reboot", !pstPop(&e));
    const uint8_t ap3[6] = {0xAA, 0xBB, 0xCC, 0x00, 0x00, 0x02};
    const uint8_t ap4[6] = {0xAA, 0xBB, 0xCC, 0x09, 0x09, 0x09};
    n = pstBeacon(f, ap3, "Office"); detectorSigFrameISR(f, n, -50, 6);
    n = pstBeacon(f, ap4, "Office"); detectorSigFrameISR(f, n, -50, 6);
    pstCheck("no_twin_same_vendor", !pstPop(&e));
    const uint8_t karma[6] = {0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB};
    const char* names[] = {"A1", "B2", "C3", "D4", "E5"};
    for (const char* s : names) { n = pstBeacon(f, karma, s); detectorSigFrameISR(f, n, -50, 6); }
    bool k = pstPop(&e) && e.method == METHOD_DET_KARMA && e.ext.detector.confidence == DET_CONF_HIGH &&
             e.ext.detector.evidence == DET_EV_BEHAVIOR;
    pstCheck("karma_five_ssids", k, e.ext.detector.filter_desc);

    if (!joinTargets) joinTargets = (JoinTarget*)calloc(JOIN_TARGET_SLOTS, sizeof(JoinTarget));
    memset(joinTargets, 0, JOIN_TARGET_SLOTS * sizeof(JoinTarget));
    uint16_t maskBeforeJoin = sigMask;
    sigMask = SIG_DEAUTH;
    pstDrain();
    const uint8_t joinAp[6] = {0x02, 0x10, 0x00, 0x00, 0x00, 0x01};
    uint8_t joinSrc[6] = {0x02, 0x20, 0x00, 0x00, 0x00, 0x00};
    auto joinFrames = [&](const uint8_t* ap, uint8_t subtype, uint8_t flags, int count, bool toAp, bool spoofed) {
        for (int i = 0; i < count; i++) {
            memset(f, 0, sizeof(f));
            f[0] = subtype;
            f[1] = flags;
            if (spoofed) joinSrc[5] = (uint8_t)i;
            memcpy(&f[4], toAp ? ap : joinSrc, 6);
            memcpy(&f[10], toAp ? joinSrc : ap, 6);
            memcpy(&f[16], ap, 6);
            detectorSigFrameISR(f, 30, -50, 6);
        }
    };
    joinFrames(joinAp, 0xB0, 0, 29, true, false);
    pstCheck("join_flood_below_threshold_quiet", !pstPop(&e));
    joinFrames(joinAp, 0x00, 0, 1, true, false);
    bool jf = pstPop(&e) && e.method == METHOD_DET_JOINFLOOD && e.ext.detector.confidence == DET_CONF_SUSPECTED &&
              memcmp(e.mac, joinAp, 6) == 0;
    pstCheck("join_flood_one_source_suspected", jf, e.ext.detector.filter_desc);
    joinFrames(joinAp, 0xB0, 0, 40, true, false);
    pstCheck("join_flood_cooldown", !pstPop(&e));
    const uint8_t joinAp2[6] = {0x02, 0x10, 0x00, 0x00, 0x00, 0x02};
    joinFrames(joinAp2, 0x20, 0, JOIN_FLOOD_FRAMES, true, true);
    pstCheck("join_flood_busy_ap_quiet", !pstPop(&e));
    joinFrames(joinAp2, 0x20, 0, JOIN_FLOOD_CROWD_FRAMES - JOIN_FLOOD_FRAMES, true, true);
    jf = pstPop(&e) && e.method == METHOD_DET_JOINFLOOD && e.ext.detector.confidence == DET_CONF_HIGH;
    pstCheck("join_flood_many_sources_high", jf, e.ext.detector.filter_desc);
    const uint8_t joinAp3[6] = {0x02, 0x10, 0x00, 0x00, 0x00, 0x03};
    joinFrames(joinAp3, 0xB0, 0x08, 40, true, true);
    pstCheck("join_flood_ignores_retries", !pstPop(&e));
    joinFrames(joinAp3, 0xB0, 0, 40, false, true);
    pstCheck("join_flood_ignores_ap_replies", !pstPop(&e));
    memset(deauthSenders, 0, sizeof(deauthSenders));
    const uint8_t deauthAp1[6] = {0x02, 0x30, 0x00, 0x00, 0x00, 0x01};
    joinFrames(deauthAp1, 0xC0, 0x40, 20, false, false);
    pstCheck("deauth_ignores_protected", !pstPop(&e));
    const uint8_t deauthAp2[6] = {0x02, 0x30, 0x00, 0x00, 0x00, 0x02};
    joinFrames(deauthAp2, 0xC0, 0x08, 20, false, false);
    pstCheck("deauth_ignores_retransmits", !pstPop(&e));
    const uint8_t deauthAp3[6] = {0x02, 0x30, 0x00, 0x00, 0x00, 0x03};
    joinFrames(deauthAp3, 0xC0, 0, 12, false, true);
    pstCheck("deauth_mass_kick_quiet", !pstPop(&e));
    const uint8_t deauthAp4[6] = {0x02, 0x30, 0x00, 0x00, 0x00, 0x04};
    joinFrames(deauthAp4, 0xA0, 0, 12, false, false);
    bool da = pstPop(&e) && e.method == METHOD_DET_DEAUTH && memcmp(e.mac, deauthAp4, 6) == 0 &&
              strstr(e.ext.detector.filter_desc, "frames in") != nullptr;
    pstCheck("deauth_burst_alerts_with_count", da, e.ext.detector.filter_desc);
    joinFrames(deauthAp4, 0xC0, 0, 12, false, false);
    pstCheck("deauth_cooldown", !pstPop(&e));
    sigMask = maskBeforeJoin;

    uint16_t maskBeforeCam = sigMask;
    sigMask = SIG_CAMERA;
    pstDrain();
    pstCheck("camera_token_prefix", cameraBrandForName("RING-abc123", 11) != nullptr);
    pstCheck("camera_token_not_mid_prefix", cameraBrandForName("Spring-abc", 10) == nullptr);
    pstCheck("camera_token_contains", cameraBrandForName("Front WyzeCam", 13) != nullptr);
    pstCheck("camera_token_none", cameraBrandForName("MyNetwork", 9) == nullptr);
    {
        static const char* const notCams[] = {"eufy T9146", "eufy", "Wyze Scale", "Tapo_Plug_1A2B", "Hanwha Q.HOME",
                                              "Rhombus", "Carlos's iPhone", "Gestapo"};
        bool clean = true;
        for (const char* s : notCams) clean = clean && cameraBrandForName(s, strlen(s)) == nullptr;
        pstCheck("camera_token_no_brand_word", clean);
        pstCheck("camera_token_tapo_cam", cameraBrandForName("Tapo_Cam_1A2B", 13) != nullptr);
        pstCheck("camera_token_eufycam", cameraBrandForName("eufyCam 2C", 10) != nullptr);
        pstCheck("camera_token_model_digit", cameraBrandForName("eufyCam2C", 9) != nullptr);
        pstCheck("camera_token_whole_word", cameraBrandForName("MyWyzeCamX", 10) == nullptr);
        const uint8_t obd[] = "OBDLink";
        pstCheck("name_word_not_inside", !nameHasWordCi((const uint8_t*)"MyOBDLinkX", 10, obd, 7) &&
                                             nameHasWordCi((const uint8_t*)"OBDLink MX+", 11, obd, 7));
    }
    const uint8_t ringOui[6] = {0x54, 0xE0, 0x19, 0x00, 0x00, 0x01};
    const uint8_t ringOui2[6] = {0x54, 0xE0, 0x19, 0x00, 0x00, 0x02};
    const uint8_t ringOui3[6] = {0x54, 0xE0, 0x19, 0x00, 0x00, 0x03};
    const uint8_t plainMac[6] = {0x02, 0x30, 0x00, 0x00, 0x00, 0x01};
    n = pstBeacon(f, ringOui, "MyNetwork"); detectorSigFrameISR(f, n, -50, 6);
    bool camTier = pstPop(&e) && e.method == METHOD_DET_CAMERA && e.ext.detector.confidence == DET_CONF_SUSPECTED &&
                   e.ext.detector.evidence == DET_EV_MAC_PREFIX;
    pstCheck("camera_oui_only_suspected", camTier, e.ext.detector.filter_desc);
    n = pstBeacon(f, plainMac, "Reolink-Yard"); detectorSigFrameISR(f, n, -50, 6);
    camTier = pstPop(&e) && e.method == METHOD_DET_CAMERA && e.ext.detector.confidence == DET_CONF_HIGH &&
              e.ext.detector.evidence == DET_EV_NAME;
    pstCheck("camera_name_only_high", camTier, e.ext.detector.filter_desc);
    n = pstBeacon(f, ringOui2, "Ring Setup"); detectorSigFrameISR(f, n, -50, 6);
    camTier = pstPop(&e) && e.ext.detector.confidence == DET_CONF_VERIFIED &&
              e.ext.detector.evidence == (DET_EV_MAC_PREFIX | DET_EV_NAME);
    pstCheck("camera_oui_and_name_verified", camTier, e.ext.detector.filter_desc);
    n = pstBeacon(f, ringOui3, "Reolink-Yard"); detectorSigFrameISR(f, n, -50, 6);
    camTier = pstPop(&e) && e.ext.detector.confidence == DET_CONF_HIGH;
    pstCheck("camera_brands_disagree_high", camTier, e.ext.detector.filter_desc);
    sigMask = maskBeforeCam;

    memset(f, 0, sizeof(f));
    f[0] = 0x40;
    const uint8_t prober[6] = {0x02, 0x55, 0x55, 0x55, 0x55, 0x01};
    memcpy(&f[10], prober, 6);
    const uint8_t raw[] = {'A', 'b', 0x01, 'c', 0xFF, 'D'};
    f[24] = 0x00; f[25] = sizeof(raw); memcpy(&f[26], raw, sizeof(raw));
    detectorSigFrameISR(f, 26 + sizeof(raw) + 4, -60, 1);
    bool pr = pstPop(&e) && e.method == METHOD_DET_PROBE && strcmp(e.ext.detector.filter_desc, "AbcD") == 0;
    pstCheck("probe_ssid_ascii_only", pr, e.ext.detector.filter_desc);

    if (!beaconSeen) beaconSeen = (BeaconSeen*)calloc(BEACON_SEEN_SLOTS, sizeof(BeaconSeen));
    uint16_t maskBeforeBeacon = sigMask;
    sigMask = SIG_BEACONFLOOD;
    auto beaconBurst = [&](uint8_t tag, int count, int rssiStep) {
        memset(beaconSeen, 0, BEACON_SEEN_SLOTS * sizeof(BeaconSeen));
        beaconFloodLastAlert = 0;
        beaconFloodLastConf = 0;
        pstDrain();
        for (int i = 0; i < count; i++) {
            const uint8_t fake[6] = {0x02, tag, 0x00, (uint8_t)i, 0x40, 0x01};
            int fn = pstBeacon(f, fake, "MyNetwork");
            detectorSigFrameISR(f, fn, -50 - (i * rssiStep) % 40, 6);
        }
    };
    beaconBurst(0x01, BEACON_FLOOD_APS - 1, 0);
    pstCheck("beacon_flood_below_threshold_quiet", !pstPop(&e));
    beaconBurst(0x02, BEACON_FLOOD_APS, 0);
    bool bf = pstPop(&e) && e.method == METHOD_DET_BEACONFLOOD && e.ext.detector.confidence == DET_CONF_SUSPECTED;
    pstCheck("beacon_flood_one_radio_suspected", bf, e.ext.detector.filter_desc);
    beaconBurst(0x03, BEACON_FLOOD_HIGH_APS + 5, 0);
    bf = pstPop(&e) && e.method == METHOD_DET_BEACONFLOOD && e.ext.detector.confidence == DET_CONF_SUSPECTED;
    bf = bf && pstPop(&e) && e.method == METHOD_DET_BEACONFLOOD && e.ext.detector.confidence == DET_CONF_HIGH;
    pstCheck("beacon_flood_upgrades_to_high", bf, e.ext.detector.filter_desc);
    pstCheck("beacon_flood_one_alert_per_tier", !pstPop(&e));
    beaconBurst(0x04, BEACON_FLOOD_HIGH_APS, 7);
    pstCheck("beacon_flood_spread_crowd_quiet", !pstPop(&e));
    memset(beaconSeen, 0, BEACON_SEEN_SLOTS * sizeof(BeaconSeen));
    beaconFloodLastAlert = 0;
    pstDrain();
    const uint8_t vapBase[6] = {0x02, 0x05, 0x06, 0x07, 0x08, 0x00};
    for (int i = 0; i < BEACON_FLOOD_HIGH_APS; i++) {
        uint8_t vap[6];
        memcpy(vap, vapBase, 6);
        vap[0] = (uint8_t)(0x02 | (i << 2));
        vap[5] = (uint8_t)i;
        int fn = pstBeacon(f, vap, "MyNetwork");
        detectorSigFrameISR(f, fn, -50, 6);
    }
    pstCheck("beacon_flood_one_ap_many_ssids_quiet", !pstPop(&e));
    sigMask = maskBeforeBeacon;

    {
        detectorClearFilters();
        pstDrain();
        const uint8_t flip[] = {'F', 'l', 'i', 'p'};
        pstCheck("rule_add_valid", detectorAddRule(DET_RULE_NAME_CONTAINS, flip, sizeof(flip)) && detectorRuleCount() == 1);
        pstCheck("rule_add_duplicate_kept_once", detectorAddRule(DET_RULE_NAME_CONTAINS, flip, sizeof(flip)) && detectorRuleCount() == 1);
        const uint8_t odd[3] = {1, 2, 3};
        pstCheck("rule_refuse_unknown_type", !detectorAddRule(0x7F, odd, 1) && detectorRuleCount() == 1);
        pstCheck("rule_refuse_empty_name", !detectorAddRule(DET_RULE_NAME_PREFIX, odd, 0));
        pstCheck("rule_refuse_company_id_length", !detectorAddRule(DET_RULE_COMPANY_ID, odd, 3));
        pstCheck("rule_refuse_company_data_odd", !detectorAddRule(DET_RULE_COMPANY_DATA, odd, 3));
        pstCheck("rule_refuse_wifi_short", !detectorAddRule(DET_RULE_WIFI_PROBE, odd, 2));
        const uint8_t ctl[] = {'a', 0x07};
        pstCheck("rule_refuse_control_char", !detectorAddRule(DET_RULE_NAME_CONTAINS, ctl, 2));

        uint8_t ad[64];
        size_t an = 0;
        auto field = [&](uint8_t type, const uint8_t* d, size_t n) {
            ad[an++] = (uint8_t)(n + 1);
            ad[an++] = type;
            memcpy(ad + an, d, n);
            an += n;
        };
        auto reset = [&]() { an = 0; };

        reset(); field(0x09, (const uint8_t*)"My FLIPPER", 10);
        pstCheck("name_contains_ignores_case", extMatchAdv(ad, an) != nullptr);
        reset(); field(0x08, (const uint8_t*)"flip", 4);
        pstCheck("name_contains_shortened_name", extMatchAdv(ad, an) != nullptr);
        reset(); field(0x09, (const uint8_t*)"Fli", 3);
        pstCheck("name_contains_partial_no", extMatchAdv(ad, an) == nullptr);
        reset(); field(0x0A, flip, 4);
        pstCheck("name_contains_other_field_no", extMatchAdv(ad, an) == nullptr);

        detectorClearFilters();
        const uint8_t pre[] = {'F', 'l', 'i', 'p', 'p', 'e', 'r', ' '};
        detectorAddRule(DET_RULE_NAME_PREFIX, pre, sizeof(pre));
        reset(); field(0x09, (const uint8_t*)"flipper abc", 11);
        pstCheck("name_prefix_hit", extMatchAdv(ad, an) != nullptr);
        reset(); field(0x09, (const uint8_t*)"Flipperabc", 10);
        pstCheck("name_prefix_space_counts", extMatchAdv(ad, an) == nullptr);
        reset(); field(0x09, (const uint8_t*)"Flip", 4);
        pstCheck("name_prefix_shorter_than_rule", extMatchAdv(ad, an) == nullptr);
        reset(); field(0x09, (const uint8_t*)"My Flipper x", 12);
        pstCheck("name_prefix_not_mid_name", extMatchAdv(ad, an) == nullptr);

        detectorClearFilters();
        const char* tesla = "S################C";
        detectorAddRule(DET_RULE_NAME_PATTERN, (const uint8_t*)tesla, 18);
        reset(); field(0x09, (const uint8_t*)"S0123456789abcdefC", 18);
        pstCheck("name_pattern_hex_digits", extMatchAdv(ad, an) != nullptr);
        reset(); field(0x09, (const uint8_t*)"S0123456789abcdeXC", 18);
        pstCheck("name_pattern_not_hex", extMatchAdv(ad, an) == nullptr);
        reset(); field(0x09, (const uint8_t*)"S0123456789abcdeC", 17);
        pstCheck("name_pattern_length", extMatchAdv(ad, an) == nullptr);
        detectorClearFilters();
        detectorAddRule(DET_RULE_NAME_PATTERN, (const uint8_t*)"a*b?c", 5);
        reset(); field(0x09, (const uint8_t*)"AxxxbYc", 7);
        pstCheck("name_pattern_star_and_any", extMatchAdv(ad, an) != nullptr);
        reset(); field(0x09, (const uint8_t*)"AxxxbYcd", 8);
        pstCheck("name_pattern_whole_name", extMatchAdv(ad, an) == nullptr);

        detectorClearFilters();
        const uint8_t cid[2] = {0x4C, 0x00};
        detectorAddRule(DET_RULE_COMPANY_ID, cid, 2);
        const uint8_t mfrA[] = {0x4C, 0x00, 0x12, 0x19};
        reset(); field(0xFF, mfrA, sizeof(mfrA));
        pstCheck("company_id_hit", extMatchAdv(ad, an) != nullptr);
        const uint8_t mfrB[] = {0x4D, 0x00, 0x12, 0x19};
        reset(); field(0xFF, mfrB, sizeof(mfrB));
        pstCheck("company_id_other_no", extMatchAdv(ad, an) == nullptr);
        reset(); field(0x01, mfrA, 1); field(0xFF, mfrA, sizeof(mfrA));
        pstCheck("company_id_after_other_field", extMatchAdv(ad, an) != nullptr);

        detectorClearFilters();
        const uint8_t mfr[] = {0x4C, 0x00, 0x12, 0x19, 0x10, 0xFF, 0xFF, 0x30};
        pstCheck("company_data_add", detectorAddRule(DET_RULE_COMPANY_DATA, mfr, sizeof(mfr)));
        const uint8_t dA[] = {0x4C, 0x00, 0x12, 0x19, 0x1A};
        reset(); field(0xFF, dA, sizeof(dA));
        pstCheck("company_data_mask_ignores_clear_bits", extMatchAdv(ad, an) != nullptr);
        const uint8_t dB[] = {0x4C, 0x00, 0x12, 0x19, 0x2A};
        reset(); field(0xFF, dB, sizeof(dB));
        pstCheck("company_data_mask_set_bits_must_match", extMatchAdv(ad, an) == nullptr);
        const uint8_t dC[] = {0x4C, 0x00, 0x12, 0x18, 0x1A};
        reset(); field(0xFF, dC, sizeof(dC));
        pstCheck("company_data_full_mask_byte", extMatchAdv(ad, an) == nullptr);
        const uint8_t dD[] = {0x4C, 0x00, 0x12, 0x19};
        reset(); field(0xFF, dD, sizeof(dD));
        pstCheck("company_data_too_short", extMatchAdv(ad, an) == nullptr);
        const uint8_t dE[] = {0x4D, 0x00, 0x12, 0x19, 0x10};
        reset(); field(0xFF, dE, sizeof(dE));
        pstCheck("company_data_other_company", extMatchAdv(ad, an) == nullptr);

        detectorClearFilters();
        uint8_t u128[16];
        for (int i = 0; i < 16; i++) u128[i] = (uint8_t)(0xA0 + i);
        pstCheck("uuid128_add", detectorAddRule(DET_RULE_UUID128, u128, 16));
        uint8_t two[32];
        memcpy(two, u128, 16);
        memcpy(two + 16, u128, 16);
        two[0] ^= 0xFF;
        reset(); field(0x07, two, 32);
        pstCheck("uuid128_second_in_list", extMatchAdv(ad, an) != nullptr);
        reset(); field(0x06, u128, 16);
        pstCheck("uuid128_incomplete_list", extMatchAdv(ad, an) != nullptr);
        uint8_t svcData[18];
        memcpy(svcData, u128, 16);
        reset(); field(0x21, svcData, 18);
        pstCheck("uuid128_service_data", extMatchAdv(ad, an) != nullptr);
        two[16] ^= 0xFF;
        reset(); field(0x07, two, 32);
        pstCheck("uuid128_other_no", extMatchAdv(ad, an) == nullptr);
        pstCheck("uuid16_equals_base_uuid128",
                 NimBLEUUID("0000fd5a-0000-1000-8000-00805f9b34fb").equals(NimBLEUUID((uint16_t)0xFD5A)) &&
                 !NimBLEUUID("0000fd5b-0000-1000-8000-00805f9b34fb").equals(NimBLEUUID((uint16_t)0xFD5A)));

        detectorClearFilters();
        pstDrain();
        wifiSigDedupISR.reset();
        const uint16_t maskBeforeRules = sigMask;
        sigMask = 0;
        pstCheck("wifi_rules_need_wifi_no", !wifiNeeded());
        const uint8_t ouiR[3] = {0xD4, 0x2D, 0xC5};
        const uint8_t oui4[4] = {0xD4, 0x2D, 0xC6, 0x01};
        detectorAddRule(DET_RULE_WIFI_PROBE, ouiR, 3);
        detectorAddRule(DET_RULE_WIFI_BEACON, oui4, 4);
        pstCheck("wifi_rules_need_wifi_yes", wifiNeeded());
        uint8_t wf[80];
        const uint8_t srcP[6] = {0xD4, 0x2D, 0xC5, 0x00, 0x00, 0x01};
        int wn = pstBeacon(wf, srcP, "MyNetwork");
        detectorRulesWifiISR(wf, wn, -50, 6);
        pstCheck("wifi_probe_rule_not_on_beacon", !pstPop(&e));
        wf[0] = 0x40;
        detectorRulesWifiISR(wf, wn, -50, 6);
        bool pr1 = pstPop(&e) && e.method == METHOD_DET_WIFI_WATCH && e.ext.detector.confidence == DET_CONF_HIGH &&
                   memcmp(e.mac, srcP, 6) == 0 && e.channel == 6;
        pstCheck("wifi_probe_rule_hits_probe_request", pr1, e.ext.detector.filter_desc);
        detectorRulesWifiISR(wf, wn, -50, 6);
        pstCheck("wifi_rule_dedup", !pstPop(&e));
        wifiSigDedupISR.reset();
        wf[0] = 0x00;
        detectorRulesWifiISR(wf, wn, -50, 6);
        pstCheck("wifi_probe_rule_hits_association_request", pstPop(&e));
        wifiSigDedupISR.reset();
        wf[0] = 0x08;
        detectorRulesWifiISR(wf, wn, -50, 6);
        pstCheck("wifi_rule_ignores_data_frame", !pstPop(&e));
        const uint8_t srcB[6] = {0xD4, 0x2D, 0xC6, 0x01, 0x09, 0x09};
        wn = pstBeacon(wf, srcB, "MyNetwork");
        detectorRulesWifiISR(wf, wn, -50, 11);
        bool bc1 = pstPop(&e) && e.method == METHOD_DET_WIFI_WATCH && memcmp(e.mac, srcB, 6) == 0 && e.channel == 11;
        pstCheck("wifi_beacon_rule_hits_beacon_four_byte_prefix", bc1, e.ext.detector.filter_desc);
        wifiSigDedupISR.reset();
        wf[0] = 0x50;
        detectorRulesWifiISR(wf, wn, -50, 11);
        pstCheck("wifi_beacon_rule_hits_probe_response", pstPop(&e));
        wifiSigDedupISR.reset();
        const uint8_t srcM[6] = {0xD4, 0x2D, 0xC6, 0x02, 0x09, 0x09};
        wn = pstBeacon(wf, srcM, "MyNetwork");
        detectorRulesWifiISR(wf, wn, -50, 11);
        pstCheck("wifi_beacon_rule_fourth_byte_must_match", !pstPop(&e));
        const uint8_t srcO[6] = {0x02, 0x2D, 0xC5, 0x00, 0x00, 0x01};
        wn = pstBeacon(wf, srcO, "MyNetwork");
        wf[0] = 0x40;
        detectorRulesWifiISR(wf, wn, -50, 6);
        pstCheck("wifi_rule_other_first_byte_no", !pstPop(&e));
        sigMask = maskBeforeRules;

        detectorClearFilters();
        const uint8_t mac3[6] = {0x40, 0x48, 0x6E, 0, 0, 0};
        detectorAddFilter(mac3, 3, "");
        detectorAddUuidFilter(0xFD5A, "");
        detectorAddRule(DET_RULE_NAME_CONTAINS, flip, sizeof(flip));
        detectorAddRule(DET_RULE_COMPANY_DATA, mfr, sizeof(mfr));
        detectorAddRule(DET_RULE_WIFI_BEACON, ouiR, 3);
        uint8_t wire[MESH_IGNORELIST_MAX];
        size_t wl = detectorSerializeWire(wire, sizeof(wire));
        pstCheck("wire_size", wl == 1 + 7 + 1 + 2 + 1 + (2 + 4) + (2 + 8) + (2 + 3), "");
        detectorClearFilters();
        pstCheck("wire_holds_all_before_apply_no", !detectorHoldsAll(wire, wl));
        detectorSetFilters(wire, wl);
        pstCheck("wire_roundtrip_counts", detectorFilterCount() == 1 && detectorUuidFilterCount() == 1 && detectorRuleCount() == 3);
        pstCheck("wire_roundtrip_rules", extHas(DET_RULE_NAME_CONTAINS, flip, 4) && extHas(DET_RULE_COMPANY_DATA, mfr, 8) &&
                                             extHas(DET_RULE_WIFI_BEACON, ouiR, 3));
        pstCheck("wire_holds_all_after_apply", detectorHoldsAll(wire, wl));
        wire[11] = 4;
        pstCheck("wire_holds_all_more_rules_than_held_no", !detectorHoldsAll(wire, wl));
        wire[11] = 3;
        uint8_t v1only[16];
        size_t v1n = detectorSerialize(v1only, sizeof(v1only));
        detectorSetFilters(v1only, v1n);
        pstCheck("v1_blob_replaces_rules_with_none", detectorRuleCount() == 0 && detectorFilterCount() == 1);
        pstCheck("v1_blob_holds_all", detectorHoldsAll(v1only, v1n));
        uint8_t skip[] = {0, 0, 2, 0x7F, 1, 0x55, DET_RULE_COMPANY_ID, 2, 0x4C, 0x00};
        detectorSetFilters(skip, sizeof(skip));
        pstCheck("wire_skips_unknown_rule_type", detectorRuleCount() == 1);
        uint8_t cut[] = {0, 0, 1, DET_RULE_NAME_CONTAINS, 6, 'a'};
        detectorSetFilters(cut, sizeof(cut));
        pstCheck("wire_truncated_rule_dropped", detectorRuleCount() == 0);

        detectorClearFilters();
        for (int i = 0; i < DET_EXT_MAX; i++) {
            uint8_t c[2] = {(uint8_t)i, 0x01};
            detectorAddRule(DET_RULE_COMPANY_ID, c, 2);
        }
        const uint8_t extra[2] = {0xEE, 0xEE};
        pstCheck("rule_capacity", detectorRuleCount() == DET_EXT_MAX && !detectorAddRule(DET_RULE_COMPANY_ID, extra, 2));
        uint8_t small[40];
        size_t sn = detectorSerializeWire(small, sizeof(small));
        size_t eo = 2;
        uint8_t sc = small[eo];
        pstCheck("wire_stops_at_record_boundary", sn <= sizeof(small) && sc == (sn - 3) / 4 && (sn - 3) % 4 == 0 && sc > 0 && sc < DET_EXT_MAX);
        detectorClearFilters();
    }

    {
        const uint8_t radioBefore = detectorRadioMask;
        detectorRadioMask = 0x03;
        DetEditResult er;
        detectorClearFilters();
        const uint8_t recMac[] = {DET_REC_MAC, 4, 3, 0xAA, 0xBB, 0xCC};
        const uint8_t recUuid[] = {DET_REC_UUID16, 2, 0x5F, 0xFD};
        const uint8_t recRule[] = {DET_RULE_COMPANY_ID, 2, 0x4C, 0x00};
        uint8_t three[sizeof(recMac) + sizeof(recUuid) + sizeof(recRule)];
        memcpy(three, recMac, sizeof(recMac));
        memcpy(three + sizeof(recMac), recUuid, sizeof(recUuid));
        memcpy(three + sizeof(recMac) + sizeof(recUuid), recRule, sizeof(recRule));
        uint8_t st = detectorFilterEdit(MESH_FOP_ADD, three, sizeof(three), &er);
        pstCheck("op_add_three_kinds", st == MESH_FILTER_ACCEPTED && er.changed == 3 && er.macs == 1 && er.uuids == 1 && er.rules == 1 && er.skipped == 0);
        pstCheck("op_add_sets_local_edits", detectorLocalEdits());
        st = detectorFilterEdit(MESH_FOP_ADD, three, sizeof(three), &er);
        pstCheck("op_add_again_changes_nothing", st == MESH_FILTER_ACCEPTED && er.changed == 0 && er.macs == 1 && er.rules == 1);
        const uint8_t mac3[3] = {0xAA, 0xBB, 0xCC};
        pstCheck("op_add_mac_prefix_stored", filterIndex(3, mac3) == 0);
        st = detectorFilterEdit(MESH_FOP_DEL, recUuid, sizeof(recUuid), &er);
        pstCheck("op_del_uuid", st == MESH_FILTER_ACCEPTED && er.changed == 1 && er.uuids == 0 && er.macs == 1);
        st = detectorFilterEdit(MESH_FOP_DEL, recUuid, sizeof(recUuid), &er);
        pstCheck("op_del_absent_changes_nothing", st == MESH_FILTER_ACCEPTED && er.changed == 0);
        st = detectorFilterEdit(MESH_FOP_DEL, recRule, sizeof(recRule), &er);
        pstCheck("op_del_rule", st == MESH_FILTER_ACCEPTED && er.changed == 1 && er.rules == 0);
        st = detectorFilterEdit(MESH_FOP_DEL, recMac, sizeof(recMac), &er);
        pstCheck("op_del_mac", st == MESH_FILTER_ACCEPTED && er.changed == 1 && er.macs == 0);
        const uint8_t junk[] = {0x7F, 1, 0x55};
        st = detectorFilterEdit(MESH_FOP_ADD, junk, sizeof(junk), &er);
        pstCheck("op_add_unknown_kind_invalid", st == MESH_FILTER_REFUSED_INVALID && er.changed == 0 && er.skipped == 1);
        const uint8_t cutRec[] = {DET_RULE_COMPANY_ID, 9, 0x4C};
        st = detectorFilterEdit(MESH_FOP_ADD, cutRec, sizeof(cutRec), &er);
        pstCheck("op_add_truncated_invalid", st == MESH_FILTER_REFUSED_INVALID);
        st = detectorFilterEdit(MESH_FOP_ADD, nullptr, 0, &er);
        pstCheck("op_add_empty_invalid", st == MESH_FILTER_REFUSED_INVALID);
        st = detectorFilterEdit(MESH_FOP_DEL, junk, sizeof(junk), &er);
        pstCheck("op_del_unknown_kind_invalid", st == MESH_FILTER_REFUSED_INVALID);
        st = detectorFilterEdit(0x66, nullptr, 0, &er);
        pstCheck("op_unknown_invalid", st == MESH_FILTER_REFUSED_INVALID);

        detectorFilterEdit(MESH_FOP_ADD, three, sizeof(three), &er);
        st = detectorFilterEdit(MESH_FOP_CLEAR, nullptr, 0, &er);
        pstCheck("op_clear", st == MESH_FILTER_ACCEPTED && er.changed == 3 && er.macs == 0 && er.uuids == 0 && er.rules == 0);

        const uint8_t wifiOnly[] = {DET_RULE_WIFI_PROBE, 3, 0xD4, 0x2D, 0xC5};
        detectorRadioMask = 0x02;
        st = detectorFilterEdit(MESH_FOP_ADD, wifiOnly, sizeof(wifiOnly), &er);
        pstCheck("op_wifi_rule_refused_on_ble_only_radio", st == MESH_FILTER_REFUSED_UNSUPPORTED && er.changed == 0 && er.skipped == 1 && er.rules == 0);
        uint8_t mixed[sizeof(wifiOnly) + sizeof(recRule)];
        memcpy(mixed, wifiOnly, sizeof(wifiOnly));
        memcpy(mixed + sizeof(wifiOnly), recRule, sizeof(recRule));
        st = detectorFilterEdit(MESH_FOP_ADD, mixed, sizeof(mixed), &er);
        pstCheck("op_mixed_takes_what_it_can_match", st == MESH_FILTER_ACCEPTED && er.changed == 1 && er.skipped == 1 && er.rules == 1);
        detectorFilterEdit(MESH_FOP_CLEAR, nullptr, 0, &er);
        detectorRadioMask = 0x01;
        st = detectorFilterEdit(MESH_FOP_ADD, recRule, sizeof(recRule), &er);
        pstCheck("op_ble_rule_refused_on_wifi_only_radio", st == MESH_FILTER_REFUSED_UNSUPPORTED);
        st = detectorFilterEdit(MESH_FOP_ADD, recUuid, sizeof(recUuid), &er);
        pstCheck("op_uuid_refused_on_wifi_only_radio", st == MESH_FILTER_REFUSED_UNSUPPORTED);
        st = detectorFilterEdit(MESH_FOP_ADD, recMac, sizeof(recMac), &er);
        pstCheck("op_mac_taken_on_any_radio", st == MESH_FILTER_ACCEPTED && er.changed == 1);
        detectorRadioMask = 0x03;

        int rowsParsed = 0, rowsTotal = 0;
        for (size_t i = 0; i < DET_PRESET_COUNT; i++) {
            for (uint8_t j = 0; j < DET_PRESETS[i].count; j++) {
                uint8_t k, p[DET_RULE_PAYLOAD_MAX + 1], pn;
                rowsTotal++;
                if (presetRecord(DET_PRESETS[i].rows[j], &k, p, &pn)) rowsParsed++;
            }
        }
        pstCheck("preset_every_row_parses", rowsParsed == rowsTotal && rowsTotal == 99, "");
        detectorFilterEdit(MESH_FOP_CLEAR, nullptr, 0, &er);
        st = detectorFilterEdit(MESH_FOP_PRESET, (const uint8_t*)"\x63", 1, &er);
        pstCheck("preset_unknown_id_invalid", st == MESH_FILTER_REFUSED_INVALID);
        st = detectorFilterEdit(MESH_FOP_PRESET, nullptr, 0, &er);
        pstCheck("preset_missing_id_invalid", st == MESH_FILTER_REFUSED_INVALID);
        const uint8_t police = 9;
        st = detectorFilterEdit(MESH_FOP_PRESET, &police, 1, &er);
        pstCheck("preset_police_installs", st == MESH_FILTER_ACCEPTED && er.changed == 23 && er.skipped == 0 && er.macs == 7 && er.uuids == 2 && er.rules == 14);
        st = detectorFilterEdit(MESH_FOP_PRESET, &police, 1, &er);
        pstCheck("preset_again_changes_nothing", st == MESH_FILTER_ACCEPTED && er.changed == 0 && er.rules == 14);
        pstCheck("preset_mac_row_keeps_its_label", strcmp(filters[0].desc, "Motorola Solutions OUI") == 0);
        pstCheck("preset_uuid_row_keeps_its_label", strcmp(uuidFilters[0].desc, "Motorola Solutions svc UUID") == 0);
        const uint8_t gen[3] = {0x00, 0x1D, 0x96};
        char pd[32] = {0};
        for (int i = 0; i < extCount; i++) {
            if (extRules[i].type == DET_RULE_WIFI_BEACON && memcmp(extRules[i].b, gen, 3) == 0) extDesc(extRules[i], pd, sizeof(pd));
        }
        pstCheck("preset_rule_hit_uses_row_label", strcmp(pd, "WatchGuard Video AP (WiFi)") == 0, pd);
        uint8_t pg[MESH_FILTERREPORT_MAX], pages = 0;
        size_t pn0 = detectorReportPage(0, sizeof(pg), pg, &pages);
        pstCheck("report_police_two_pages", pages == 2 && pn0 > 0 && pn0 <= sizeof(pg));
        int recs = 0;
        bool whole = true;
        for (uint8_t p = 0; p < pages; p++) {
            size_t pl = detectorReportPage(p, sizeof(pg), pg, nullptr);
            size_t o = 0;
            while (o + 2 <= pl) { o += 2 + pg[o + 1]; recs++; }
            if (o != pl) whole = false;
        }
        pstCheck("report_pages_hold_whole_records", whole && recs == 23);
        detectorFilterEdit(MESH_FOP_CLEAR, nullptr, 0, &er);
        pstCheck("report_empty_is_one_empty_page", detectorReportPage(0, sizeof(pg), pg, &pages) == 0 && pages == 1);

        const uint8_t trackers = 4;
        detectorFilterEdit(MESH_FOP_PRESET, &trackers, 1, &er);
        const uint8_t airtag[] = {0x4C, 0x00, 0x12, 0x19, 0x10, 0xFF, 0xFF, 0x30};
        pstCheck("preset_company_data_row_parsed", extHas(DET_RULE_COMPANY_DATA, airtag, sizeof(airtag)) && er.rules == 3 && er.uuids == 7);
        const uint8_t wearables = 7;
        detectorFilterEdit(MESH_FOP_PRESET, &wearables, 1, &er);
        const uint8_t frameRev[16] = {0xC4, 0x49, 0xAD, 0xF6, 0x31, 0x84, 0x4C, 0x65, 0xA4, 0xA6, 0x75, 0x54, 0x01, 0x00, 0x23, 0x7A};
        pstCheck("preset_uuid128_row_reversed", extHas(DET_RULE_UUID128, frameRev, 16));
        const uint8_t meta = 1, flip = 8;
        detectorFilterEdit(MESH_FOP_PRESET, &police, 1, &er);
        detectorFilterEdit(MESH_FOP_PRESET, &meta, 1, &er);
        st = detectorFilterEdit(MESH_FOP_PRESET, &flip, 1, &er);
        pstCheck("preset_over_capacity_skips_rows_it_cannot_hold", st == MESH_FILTER_ACCEPTED && er.rules == DET_EXT_MAX && er.skipped > 0, "");

        detectorFilterEdit(MESH_FOP_CLEAR, nullptr, 0, &er);
        detectorRadioMask = 0x02;
        const uint8_t verkada = 3, axon = 0;
        st = detectorFilterEdit(MESH_FOP_PRESET, &verkada, 1, &er);
        pstCheck("preset_wifi_only_refused_on_ble_only_radio", st == MESH_FILTER_REFUSED_UNSUPPORTED && er.changed == 0 && er.skipped == 2);
        st = detectorFilterEdit(MESH_FOP_PRESET, &axon, 1, &er);
        pstCheck("preset_skips_wifi_rows_on_ble_only_radio", st == MESH_FILTER_ACCEPTED && er.changed == 1 && er.skipped == 2 && er.macs == 1 && er.rules == 0);
        detectorRadioMask = 0x01;
        const uint8_t drones = 5;
        detectorFilterEdit(MESH_FOP_CLEAR, nullptr, 0, &er);
        st = detectorFilterEdit(MESH_FOP_PRESET, &drones, 1, &er);
        pstCheck("preset_skips_ble_rows_on_wifi_only_radio", st == MESH_FILTER_ACCEPTED && er.macs == 2 && er.rules == 1 && er.uuids == 0 && er.skipped == 2);
        detectorRadioMask = 0x03;

        detectorClearFilters();
        detectorSetLocalEdits(false);
        detectorAddRule(DET_RULE_NAME_CONTAINS, (const uint8_t*)"Flip", 4);
        uint8_t keep[MESH_IGNORELIST_MAX];
        size_t kn = detectorSerializeWire(keep, sizeof(keep));
        detectorSetFilters(keep, kn);
        detectorFilterEdit(MESH_FOP_CLEAR, nullptr, 0, &er);
        detectorSetLocalEdits(false);
        detectorSetFilters(keep, kn);
        pstCheck("push_after_local_edit_is_not_deduped", detectorRuleCount() == 1 && !detectorLocalEdits());
        detectorClearFilters();
        detectorSetLocalEdits(false);
        detectorRadioMask = radioBefore;
    }

    detectorSetSigMask(SIG_ALL);
    pstCheck("sigmask_14bit", detectorGetSigMask() == 0x3FFF);

    pstDrain();
    detectorSetSigMask(savedMask);
    return pstFail;
}
#endif
