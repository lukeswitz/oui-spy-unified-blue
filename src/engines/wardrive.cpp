// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#include "wardrive.h"
extern bool flockAllowOuiOnly;
extern volatile uint32_t g_flockOuiSuppressed;
extern volatile uint32_t g_flockOuiAllowed;
extern volatile uint32_t g_flockCorroborated;
#include "../protocol.h"
#include "../mesh_espnow.h"
#include "../radio_coex.h"
#include "../ble_coex.h"

#define MESH_RENDEZVOUS_CH meshChannel()
#include "flock_match.h"
#include "flock_auth_cache.h"
#include "wifi_auth.h"
#include "dedup_ring.h"
#include "apple_model.h"
#include "detector.h"
#include "flock_wifi.h"
#include "flock_ble.h"
#include "foxhunter.h"
#ifdef OUISPY_DUAL_BAND
#include "ieee802154.h"
#include "ieee802154_frame.h"
#endif
#include <esp_attr.h>
#include <esp_heap_caps.h>
#include <new>
#include <Arduino.h>
#include <WiFi.h>
#include <esp_wifi.h>
#include <NimBLEDevice.h>

// Flock predicates and OUI live in flock_match.h / flock_oui.h.

static volatile bool wardriveActive = false;
static unsigned long lastBleScan = 0;
static volatile uint8_t wardriveRadio = 0x03;
#ifdef OUISPY_DUAL_BAND
#define WD_RADIO_MASK (WARDRIVE_RADIO_WIFI | WARDRIVE_RADIO_BLE | WARDRIVE_RADIO_802154)
#else
#define WD_RADIO_MASK (WARDRIVE_RADIO_WIFI | WARDRIVE_RADIO_BLE)
#endif

static uint8_t channelStart = 1;
static uint8_t channelEnd   = 14;
static unsigned long lastChannelHop = 0;
#ifdef OUISPY_DUAL_BAND
static uint8_t wardrive24Mode = 0;
#endif

#ifdef OUISPY_DUAL_BAND
static const uint8_t k5GhzChannels[] = {
    36, 40, 44, 48, 52, 56, 60, 64,
    100, 104, 108, 112, 116, 120, 124, 128, 132, 136, 140, 144,
    149, 153, 157, 161, 165
};
#endif

static uint16_t priorityDwellMs = 300;
static uint16_t normalDwellMs   = 110;

#ifdef OUISPY_DUAL_BAND
#define WD_MAX_HOPS 48
#else
#define WD_MAX_HOPS 32
#endif
static uint8_t  hopSchedule[WD_MAX_HOPS];
static uint16_t hopDwellMs[WD_MAX_HOPS];
static uint8_t  hopScheduleLen = 1;
static uint8_t  hopIdx = 0;
static uint8_t  currentChannel = 1;
static uint8_t  scheduledMeshCh = 0;

static uint16_t sweepEverySec = 0;
static volatile uint64_t slotBusyCur = 0;
static uint64_t slotBusyLast = 0;
static uint32_t sweepStartMs = 0;
static bool     camping = false;

static const uint16_t kAdaptiveMinDwellMs = 80;
static const uint16_t kAdaptiveQuietMs    = 40;
static volatile uint32_t wifiLastNetMs = 0;

#define MESH_RENDEZVOUS_DWELL_MS 40

static bool isPriorityChannel(uint8_t ch) {
    return ch == 1 || ch == 6 || ch == 11 || ch == 44 || ch == 149 || ch == 157;
}

static uint16_t scanDwellForChannel(uint8_t ch) {
    return isPriorityChannel(ch) ? priorityDwellMs : normalDwellMs;
}

static void buildHopSchedule(void) {
    hopScheduleLen = 0;
#ifdef OUISPY_DUAL_BAND
    {
        uint8_t ch24[16]; uint8_t ch24n = 0;
        if (wardrive24Mode == 1) {
            const uint8_t p[3] = {1, 6, 11};
            for (uint8_t k = 0; k < 3; k++)
                if (p[k] >= channelStart && p[k] <= channelEnd) ch24[ch24n++] = p[k];
        } else {
            for (uint16_t c = channelStart; c <= channelEnd && ch24n < 16; c++)
                ch24[ch24n++] = (uint8_t)c;
        }
        if (ch24n == 0) ch24[ch24n++] = channelStart;

        const bool en24 = wifiChanEnabled(1);
        const bool en5  = wifiChanEnabled(36);
        if (en24 && en5) {
            uint8_t i24 = 0, i5 = 0;
            while (hopScheduleLen < WD_MAX_HOPS && (i5 < sizeof(k5GhzChannels) || i24 < ch24n)) {
                if (i24 < ch24n) {
                    hopSchedule[hopScheduleLen] = ch24[i24];
                    hopDwellMs[hopScheduleLen] = scanDwellForChannel(ch24[i24]);
                    hopScheduleLen++; i24++;
                }
                for (uint8_t b = 0; b < 2 && i5 < sizeof(k5GhzChannels) && hopScheduleLen < WD_MAX_HOPS; b++) {
                    hopSchedule[hopScheduleLen] = k5GhzChannels[i5];
                    hopDwellMs[hopScheduleLen] = scanDwellForChannel(k5GhzChannels[i5]);
                    hopScheduleLen++; i5++;
                }
            }
        } else if (en24) {
            for (uint8_t k = 0; k < ch24n && hopScheduleLen < WD_MAX_HOPS; k++) {
                hopSchedule[hopScheduleLen] = ch24[k];
                hopDwellMs[hopScheduleLen] = scanDwellForChannel(ch24[k]);
                hopScheduleLen++;
            }
        } else {
            for (uint8_t i = 0; i < sizeof(k5GhzChannels) && hopScheduleLen < WD_MAX_HOPS; i++) {
                hopSchedule[hopScheduleLen] = k5GhzChannels[i];
                hopDwellMs[hopScheduleLen] = scanDwellForChannel(k5GhzChannels[i]);
                hopScheduleLen++;
            }
        }
    }
#else
    for (uint16_t c = channelStart; c <= channelEnd && hopScheduleLen < WD_MAX_HOPS; c++) {
        hopSchedule[hopScheduleLen] = (uint8_t)c;
        hopDwellMs[hopScheduleLen] = scanDwellForChannel((uint8_t)c);
        hopScheduleLen++;
    }
#endif
#ifndef OUISPY_DUAL_BAND
    const uint8_t kPri[3] = {1, 6, 11};
    for (uint8_t i = 0; i < 3 && hopScheduleLen < WD_MAX_HOPS; i++) {
        if (kPri[i] >= channelStart && kPri[i] <= channelEnd && wifiChanEnabled(kPri[i])) {
            hopSchedule[hopScheduleLen] = kPri[i];
            hopDwellMs[hopScheduleLen] = scanDwellForChannel(kPri[i]);
            hopScheduleLen++;
        }
    }
#endif
    if (meshIsEnabled() && meshManagerJoined()) {
        bool hasMeshCh = false;
        for (uint8_t i = 0; i < hopScheduleLen; i++)
            if (hopSchedule[i] == MESH_RENDEZVOUS_CH) { hasMeshCh = true; break; }
        if (!hasMeshCh && hopScheduleLen < WD_MAX_HOPS) {
            hopSchedule[hopScheduleLen] = MESH_RENDEZVOUS_CH;
            hopDwellMs[hopScheduleLen] = scanDwellForChannel(MESH_RENDEZVOUS_CH);
            hopScheduleLen++;
        }
    }
    if (hopScheduleLen == 0) {
        hopSchedule[0] = channelStart;
        hopDwellMs[0] = scanDwellForChannel(channelStart);
        hopScheduleLen = 1;
    }
#ifdef OUISPY_SWEEPLOG
    Serial.printf("[WDSCHED] len=%u:", hopScheduleLen);
    for (uint8_t i = 0; i < hopScheduleLen; i++) Serial.printf(" %u", hopSchedule[i]);
    Serial.println();
#endif
    scheduledMeshCh = meshChannel();
    hopIdx = 0;
    currentChannel = hopSchedule[0];
    slotBusyCur = 0;
    slotBusyLast = 0;
    camping = false;
    sweepStartMs = millis();
}

static uint8_t nextHopIdx(uint32_t now) {
    const uint8_t n = hopScheduleLen;
    uint8_t nx = (uint8_t)((hopIdx + 1) % n);
    if (sweepEverySec == 0) return nx;
    if (!camping) {
        if (nx != 0) return nx;
        slotBusyLast = slotBusyCur;
        camping = slotBusyLast != 0;
    }
    if (!camping || now - sweepStartMs >= (uint32_t)sweepEverySec * 1000UL) {
        camping = false;
        slotBusyCur = 0;
        sweepStartMs = now;
        return 0;
    }
    const bool meshHome = meshIsEnabled() && meshManagerJoined();
    for (uint8_t s = 0; s < n; s++, nx = (uint8_t)((nx + 1) % n)) {
        if ((slotBusyLast >> nx) & 1ULL) return nx;
        if (meshHome && hopSchedule[nx] == MESH_RENDEZVOUS_CH) return nx;
    }
    return nx;
}

static uint16_t currentSlotDwellMs(void) {
    return hopDwellMs[hopIdx];
}

static uint16_t bleScanDurationMs  = 800;
static uint16_t bleScanIntervalMs  = 3000;

#if defined(OUISPY_TINYRAM) || (defined(OUISPY_ROLE_MANAGER) && defined(OUISPY_LOWRAM))
#define WD_DEDUP_SLOTS 256
#else
#define WD_DEDUP_SLOTS 1024
#endif
#if defined(OUISPY_XIAO_C5) || defined(OUISPY_TDONGLE_C5)
typedef DedupRing<WD_DEDUP_SLOTS, 5000> WardriveDedup;
static WardriveDedup* wardriveDedupPtr = nullptr;
static WardriveDedup& wardriveDedupRef(void) {
    if (!wardriveDedupPtr) {
        void* mem = heap_caps_malloc(sizeof(WardriveDedup), MALLOC_CAP_SPIRAM);
        if (!mem) mem = heap_caps_malloc(sizeof(WardriveDedup), MALLOC_CAP_8BIT);
        wardriveDedupPtr = new (mem) WardriveDedup();
    }
    return *wardriveDedupPtr;
}
typedef DedupRingISR<WD_DEDUP_SLOTS, 2000> WardriveWifiDedup;
static WardriveWifiDedup* wifiDedupPtr = nullptr;
static WardriveWifiDedup& wifiDedupRef(void) {
    if (!wifiDedupPtr) {
        void* mem = heap_caps_malloc(sizeof(WardriveWifiDedup), MALLOC_CAP_SPIRAM);
        if (!mem) mem = heap_caps_malloc(sizeof(WardriveWifiDedup), MALLOC_CAP_8BIT);
        wifiDedupPtr = new (mem) WardriveWifiDedup();
    }
    return *wifiDedupPtr;
}
#else
static DedupRing<WD_DEDUP_SLOTS, 5000> wardriveDedupStatic;
static inline DedupRing<WD_DEDUP_SLOTS, 5000>& wardriveDedupRef(void) { return wardriveDedupStatic; }
static DedupRingISR<WD_DEDUP_SLOTS, 2000> wifiDedupStatic;
static inline DedupRingISR<WD_DEDUP_SLOTS, 2000>& wifiDedupRef(void) { return wifiDedupStatic; }
#endif
static DedupRingISR<64, 5000> isrFlockWifiDedup;
static DedupRingISR<64, 5000> isrClientDedup;

static volatile uint8_t wdFlockBleActive = 0;
static volatile uint8_t wdFlockWifiActive = 0;
static volatile uint8_t wdFoxhunterActive = 0;
static volatile uint8_t wdDetectorActive = 0;

static uint8_t IRAM_ATTR parseAuthFromFrame(const uint8_t* p, int len) {
    return wifiAuthFromMgmt(p, len);
}

static bool IRAM_ATTR isNullSsid(const uint8_t* ssidBytes, uint8_t ssidLen) {
    for (uint8_t i = 0; i < ssidLen; i++) {
        if (ssidBytes[i] != 0) return false;
    }
    return true;
}

static const uint8_t wildcardProbeTemplate[] = {
    // Frame control: probe request (type 0, subtype 4)
    0x40, 0x00,
    // Duration
    0x00, 0x00,
    // Destination: broadcast
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    // Source: random (filled at runtime)
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    // BSSID: broadcast
    0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF,
    // Sequence number
    0x00, 0x00,
    // SSID parameter set: tag 0, length 0 (wildcard)
    0x00, 0x00,
    // Supported rates: 1, 2, 5.5, 11 Mbps
    0x01, 0x04, 0x82, 0x84, 0x8B, 0x96,
};

static const uint8_t ofdmRatesIe[] = {0x01, 0x08, 0x8C, 0x12, 0x98, 0x24, 0xB0, 0x48, 0x60, 0x6C};

static void sendWildcardProbe(void) {
    if (!wifiActiveProbeAllowed()) return;
    const size_t ratesOff = sizeof(wildcardProbeTemplate) - 6;
    uint8_t probe[ratesOff + sizeof(ofdmRatesIe)];
    const bool fiveGhz = currentChannel > 14;
    const size_t probeLen = fiveGhz ? ratesOff + sizeof(ofdmRatesIe) : sizeof(wildcardProbeTemplate);
    for (int n = 0; n < 2; n++) {
        memcpy(probe, wildcardProbeTemplate, sizeof(wildcardProbeTemplate));
        if (fiveGhz) memcpy(probe + ratesOff, ofdmRatesIe, sizeof(ofdmRatesIe));
        probe[10] = 0x02 | (esp_random() & 0xFE);
        for (int i = 11; i < 16; i++) {
            probe[i] = esp_random() & 0xFF;
        }
        // Randomize sequence number too — some APs dedup by seq.
        probe[22] = esp_random() & 0xFF;
        probe[23] = esp_random() & 0xFF;
        esp_wifi_80211_tx(WIFI_IF_STA, probe, probeLen, false);
    }
}

static uint8_t IRAM_ATTR apChannelFromIes(const uint8_t* p, int len, uint8_t fallback) {
    uint8_t ht = 0;
    for (int o = 36; o + 2 <= len;) {
        uint8_t tl = p[o + 1];
        if (o + 2 + tl > len) break;
        if (p[o] == 3 && tl == 1 && p[o + 2] >= 1 && p[o + 2] <= 196) return p[o + 2];
        if (p[o] == 61 && tl >= 1 && ht == 0 && p[o + 2] >= 1 && p[o + 2] <= 196) ht = p[o + 2];
        o += 2 + tl;
    }
    return ht ? ht : fallback;
}

static uint8_t hiddenBssid[32][6];
static uint8_t hiddenCount = 0;
static uint8_t hiddenHead = 0;

static void IRAM_ATTR hiddenNote(const uint8_t* mac) {
    for (uint8_t i = 0; i < hiddenCount; i++) {
        if (memcmp(hiddenBssid[i], mac, 6) == 0) return;
    }
    uint8_t idx = hiddenCount < 32 ? hiddenCount++ : hiddenHead;
    if (hiddenCount == 32 && idx == hiddenHead) hiddenHead = (hiddenHead + 1) % 32;
    memcpy(hiddenBssid[idx], mac, 6);
}

static bool IRAM_ATTR hiddenTake(const uint8_t* mac) {
    for (uint8_t i = 0; i < hiddenCount; i++) {
        if (memcmp(hiddenBssid[i], mac, 6) == 0) {
            memset(hiddenBssid[i], 0, 6);
            return true;
        }
    }
    return false;
}

static volatile uint32_t wdWifiFrames = 0;
static uint32_t wdWifiFramesAtSweep = 0;
static uint8_t wdSilentSweeps = 0;
static bool wdRadioCycled = false;

#ifdef CONFIG_IDF_TARGET_ESP32
#define WD_WIFI_CB_ATTR
#else
#define WD_WIFI_CB_ATTR IRAM_ATTR
#endif
static void WD_WIFI_CB_ATTR wardriveWifiCb(void* buf, wifi_promiscuous_pkt_type_t type) {
    g_engRawSeen++;
    wdWifiFrames++;
    if (!wardriveActive) return;

    if (type != WIFI_PKT_MGMT && type != WIFI_PKT_DATA) return;

    wifi_promiscuous_pkt_t* pkt = (wifi_promiscuous_pkt_t*)buf;
    uint8_t* p = pkt->payload;
    int len = (int)pkt->rx_ctrl.sig_len - 4;
    if (len < 24) return;

    uint8_t frameType = (p[0] >> 2) & 0x03;
    uint8_t frameSubtype = (p[0] >> 4) & 0x0F;

    const uint8_t* addr1 = &p[4];
    const uint8_t* addr2 = &p[10];
    const uint8_t* addr3 = &p[16];

    if (wdFlockWifiActive && pkt->rx_ctrl.rssi >= FLOCK_RSSI_MIN) {
        uint8_t fMethod = 0xFF;
        const uint8_t* fMac = NULL;
        if (flockMatchOuiISR(addr2)) {
            fMethod = METHOD_OUI_ADDR2;
            fMac = addr2;
            // Probe-request with wildcard SSID is a strong cam signal.
            if (frameType == 0 && frameSubtype == 4) {
                int bodyOff = 24;
                int bodyLen = len - bodyOff;
                if (bodyLen > 0) {
                    int r = isWildcardProbeIE(p + bodyOff, bodyLen);
                    if (r == 1) {
                        const uint8_t* body = p + bodyOff;
                        fMethod = (flockHasLiteonVendorIE(body, bodyLen) && flockProbeIeSigMatches(body, bodyLen))
                                      ? METHOD_WILDCARD_PROBE_IE_SIG
                                      : METHOD_WILDCARD_PROBE;
                    }
                }
            }
        } else if (!(addr1[0] & 0x01) && flockMatchOuiISR(addr1)) {
            fMethod = METHOD_OUI_ADDR1;
            fMac = addr1;
        } else if (frameType == 0 && !(addr3[0] & 0x01) && flockMatchOuiISR(addr3)) {
            fMethod = METHOD_OUI_ADDR3;
            fMac = addr3;
        }
        if (fMac && (fMethod == METHOD_OUI_ADDR1 || fMethod == METHOD_OUI_ADDR2 || fMethod == METHOD_OUI_ADDR3 ||
                     fMethod == METHOD_WILDCARD_PROBE)) {
            if (!flockAllowOuiOnly) { g_flockOuiSuppressed++; fMac = NULL; }
            else                    { g_flockOuiAllowed++; }
        } else if (fMac) {
            g_flockCorroborated++;
        }
        if (fMac) {
            if (frameType == 0 && (frameSubtype == 8 || frameSubtype == 5)) {
                uint8_t a = parseAuthFromFrame(p, len);
                if (a > 0) flockAuthCacheSet(fMac, a);
            }
            if (!isrFlockWifiDedup.check(fMac)) {
                DetectionEvent fEvt = {};
                fEvt.engine_id = ENGINE_FLOCK_WIFI;
                memcpy(fEvt.mac, fMac, 6);
                fEvt.rssi = pkt->rx_ctrl.rssi;
                fEvt.channel = pkt->rx_ctrl.channel;
                fEvt.timestamp_ms = millis();
                fEvt.method = fMethod;
                fEvt.ext.flock.auth_mode = flockAuthCacheGet(fMac);
                fEvt.ext.flock.sig_mask = FLOCK_SIG_OUI;
                pushDetectionFromISR(&fEvt);
            }
        }
    }

    if (wdDetectorActive) {
        detectorCheckWifiSignaturesISR(p, len, pkt->rx_ctrl.rssi, pkt->rx_ctrl.channel);
        detectorCheckWifiDeviceISR(addr2, pkt->rx_ctrl.rssi, pkt->rx_ctrl.channel);
        if (!(addr1[0] & 0x01)) {
            detectorCheckWifiDeviceISR(addr1, pkt->rx_ctrl.rssi, pkt->rx_ctrl.channel);
        }
        if (frameType == 0) {
            detectorCheckWifiDeviceISR(addr3, pkt->rx_ctrl.rssi, pkt->rx_ctrl.channel);
        }
    }

    if (frameType == 2) {
        const uint8_t ds = p[1] & 0x03;
        const uint8_t* sta = ds == 0x01 ? addr2 : (ds == 0x02 ? addr1 : NULL);
        const uint8_t* bss = ds == 0x01 ? addr1 : addr2;
        if (sta && !(sta[0] & 0x03) && !(bss[0] & 0x01) && memcmp(sta, bss, 6) != 0 &&
            !isrClientDedup.check(sta)) {
            DetectionEvent cEvt = {};
            cEvt.engine_id = ENGINE_WARDRIVE;
            memcpy(cEvt.mac, sta, 6);
            cEvt.rssi = pkt->rx_ctrl.rssi;
            cEvt.channel = pkt->rx_ctrl.channel;
            cEvt.timestamp_ms = millis();
            cEvt.method = METHOD_WIFI_CLIENT;
            memcpy(cEvt.ext.wardrive.ap_bssid, bss, 6);
            pushDetectionFromISR(&cEvt);
        }
    }

    // Beacons / probe-resp only beyond this point
    if (frameType != 0 || (frameSubtype != 8 && frameSubtype != 5)) {
        // Foxhunter still wants any frame from a target. Cheap when inactive.
        if (wdFoxhunterActive) {
            foxhunterCheckWifiDeviceISR(addr1, addr2, addr3,
                                         pkt->rx_ctrl.rssi,
                                         pkt->rx_ctrl.channel);
        }
        return;
    }

    // Foxhunter check on the beacon/probe-resp frame too
    if (wdFoxhunterActive) {
        foxhunterCheckWifiDeviceISR(addr1, addr2, addr3,
                                     pkt->rx_ctrl.rssi,
                                     pkt->rx_ctrl.channel);
    }

    {
        int tagOffset = 36;
        char ssid[33] = {0};
        if (tagOffset + 2 <= len) {
            uint8_t tagId = p[tagOffset];
            uint8_t tagLen = p[tagOffset + 1];
            if (tagId == 0 && tagLen > 0 && tagLen <= 32 && tagOffset + 2 + tagLen <= len) {
                if (!isNullSsid(&p[tagOffset + 2], tagLen)) {
                    memcpy(ssid, &p[tagOffset + 2], tagLen);
                    ssid[tagLen] = '\0';
                }
            }
        }

        const bool named = ssid[0] != '\0';
        if (!(named && hiddenTake(addr3))) {
            if (wifiDedupRef().check(addr3)) return;
            if (!named) hiddenNote(addr3);
        }
        wifiLastNetMs = millis();
        slotBusyCur |= (1ULL << hopIdx);

        uint8_t authMode = parseAuthFromFrame(p, len);

        DetectionEvent evt = {};
        evt.engine_id = ENGINE_WARDRIVE;
        memcpy(evt.mac, addr3, 6);
        evt.rssi = pkt->rx_ctrl.rssi;
        evt.channel = apChannelFromIes(p, len, pkt->rx_ctrl.channel);
        evt.timestamp_ms = millis();
        evt.method = METHOD_WIFI_AP;
        memcpy(evt.ext.wardrive.ssid, ssid, 33);
        evt.ext.wardrive.auth_mode = authMode;
        uint8_t n = 0;
        for (int o = tagOffset; o + 2 <= len && n + 3 <= sizeof(evt.ext.wardrive.adv);) {
            uint8_t tl = p[o + 1];
            if (o + 2 + tl > len) break;
            if (p[o] == 0xDD && tl >= 3) {
                const uint8_t* oui = &p[o + 2];
                bool dup = false;
                for (uint8_t k = 0; k < n; k += 3) {
                    if (memcmp(&evt.ext.wardrive.adv[k], oui, 3) == 0) { dup = true; break; }
                }
                if (!dup) { memcpy(&evt.ext.wardrive.adv[n], oui, 3); n += 3; }
            }
            o += 2 + tl;
        }
        evt.ext.wardrive.adv_len = n;
        pushDetectionFromISR(&evt);
    }
}

static NimBLEScan* pWardriveScan = nullptr;

class WardriveAdvCallbacks : public NimBLEAdvertisedDeviceCallbacks {
    void onResult(NimBLEAdvertisedDevice* dev) override {
        g_engRawSeen++;
        if (!wardriveActive) return;

        uint8_t mac[6];
        bleAddrToMac(dev->getAddress().getNative(), mac);
        if (wdDetectorActive) detectorCheckBleSignatures(dev, mac, dev->getRSSI());
        if (wardriveDedupRef().check(mac)) return;
        appleModelConsider(dev, mac);

        int rssi = dev->getRSSI();
        uint32_t now = millis();
        std::string name = dev->getName();

        if (wdFlockBleActive && flockShouldConsiderAddr(dev)) {
            bool isFlock = false;
            uint8_t flockMethod = 0;
            bool isRaven = false;
            const char* ravenFw = "";
            char tnSerial[20] = {0};
            uint8_t sigMask = 0;

            if (dev->haveManufacturerData()) {
                std::string md = dev->getManufacturerData();
                if (flockMatchMfgPayload((const uint8_t*)md.data(), md.size(),
                                         tnSerial, sizeof(tnSerial))) {
                    sigMask |= FLOCK_SIG_MFG;
                    if (tnSerial[0]) sigMask |= FLOCK_SIG_TN;
                }
            }
            if (flockMatchOui(mac)) sigMask |= FLOCK_SIG_OUI;
            if (name.length() > 0) {
                if (flockMatchNameStr(name.c_str()))        sigMask |= FLOCK_SIG_NAME;
                if (flockMatchBareSerialName(name.c_str())) sigMask |= FLOCK_SIG_SERIAL;
            }
            if (flockMatchGattUuid(dev)) sigMask |= FLOCK_SIG_GATT;
            if (flockMatchNordicDfu(dev, name.c_str())) sigMask |= FLOCK_SIG_DFU;

            if (sigMask & FLOCK_SIG_NAME) {
                isFlock = true;
                flockMethod = METHOD_NAME_MATCH;
            } else if ((sigMask & FLOCK_SIG_VALIDATED) == FLOCK_SIG_VALIDATED) {
                isFlock = true;
                flockMethod = METHOD_NAME_MATCH;
            }
            if (!isFlock && flockMatchRavenUuid(dev, &ravenFw)) {
                isFlock = true;
                flockMethod = METHOD_RAVEN_UUID;
                isRaven = true;
                sigMask |= FLOCK_SIG_RAVEN_UUID;
            }
            if (!isFlock && (sigMask & FLOCK_SIG_GATT)) {
                isFlock = true;
                flockMethod = METHOD_GATT_UUID;
            }
            if (!isFlock && (sigMask & FLOCK_SIG_DFU) && g_flockExtendedOui) {
                isFlock = true;
                flockMethod = METHOD_NORDIC_DFU;
            }

            if (isFlock) {
                DetectionEvent fEvt = {};
                fEvt.engine_id = ENGINE_FLOCK_BLE;
                memcpy(fEvt.mac, mac, 6);
                fEvt.rssi = rssi;
                fEvt.timestamp_ms = now;
                fEvt.method = flockMethod;
                fEvt.ext.flock.is_raven = isRaven ? 1 : 0;
                if (isRaven) {
                    strncpy(fEvt.ext.flock.raven_fw, ravenFw,
                            sizeof(fEvt.ext.flock.raven_fw) - 1);
                } else if (tnSerial[0]) {
                    strncpy(fEvt.ext.flock.raven_fw, tnSerial,
                            sizeof(fEvt.ext.flock.raven_fw) - 1);
                }
                if (!name.empty()) {
                    strncpy(fEvt.ext.flock.name, name.c_str(),
                            sizeof(fEvt.ext.flock.name) - 1);
                }
                fEvt.ext.flock.sig_mask = sigMask;
                pushDetection(&fEvt);
            }
        }

        DetectionEvent evt = {};
        evt.engine_id = ENGINE_WARDRIVE;
        memcpy(evt.mac, mac, 6);
        evt.rssi = rssi;
        evt.timestamp_ms = now;
        evt.method = METHOD_BLE_ADV;
        strncpy(evt.ext.wardrive.device_name, name.c_str(), 20);
        {
#ifdef OUISPY_NIMBLE2_API
            const std::vector<uint8_t>& pl = dev->getPayload();
            size_t plLen = pl.size();
            const uint8_t* plData = pl.data();
#else
            size_t plLen = dev->getPayloadLength();
            const uint8_t* plData = dev->getPayload();
#endif
            if (plData && plLen) {
                if (plLen > sizeof(evt.ext.wardrive.adv)) plLen = sizeof(evt.ext.wardrive.adv);
                memcpy(evt.ext.wardrive.adv, plData, plLen);
                evt.ext.wardrive.adv_len = (uint8_t)plLen;
            }
        }
        pushDetection(&evt);

        // Dispatch to other active engines that went passive
        if (wdDetectorActive) {
            detectorCheckBleDevice(mac, evt.rssi);
            detectorCheckBleUuid(dev, mac, evt.rssi);
        }
        if (wdFoxhunterActive) {
            foxhunterCheckBleDevice(mac, evt.rssi);
        }
    }
};

static void wardriveBleOnComplete(NimBLEScanResults results) {
    if (pWardriveScan && wardriveActive) {
        pWardriveScan->clearResults();
    }
}

static WardriveAdvCallbacks wardriveBleCallbacks;

#ifdef OUISPY_DUAL_BAND
static DedupRingISR<256, 5000> zbDedup;
static const uint16_t kZbDwellMs = 120;
static const uint16_t kZbSoloDwellMs = 400;
static const uint32_t kZbPeriodMs = 8000;
static const uint8_t kZbChannels = ZB154_CH_MAX - ZB154_CH_MIN + 1;
static bool zbSlotActive = false;
static bool zbRegistered = false;
static uint8_t zbIdx = 0;
static uint32_t zbChanStart = 0;
static uint32_t zbLastEnd = 0;

static bool zbShared(void) {
    return (wardriveRadio & (WARDRIVE_RADIO_WIFI | WARDRIVE_RADIO_BLE)) != 0;
}

static uint16_t zbDwellFor(uint8_t ch) {
    uint16_t d = zbShared() ? kZbDwellMs : kZbSoloDwellMs;
    const bool pri = ch == 11 || ch == 15 || ch == 20 || ch == 25;
    return pri ? (uint16_t)(d * 2) : d;
}

static void IRAM_ATTR wardriveZbCb(const uint8_t* mac, uint8_t macLen, int8_t rssi, uint8_t lqi, uint8_t channel) {
    g_engRawSeen++;
    if (!wardriveActive || !(wardriveRadio & WARDRIVE_RADIO_802154)) return;
    Zb154Frame f;
    if (!zb154ParseMac(mac, macLen, &f)) return;
    uint8_t key[6];
    if (!zb154SourceKey(&f, key)) return;
    if (zbDedup.check(key)) return;
    DetectionEvent evt = {};
    evt.engine_id = ENGINE_WARDRIVE;
    memcpy(evt.mac, key, 6);
    evt.rssi = rssi;
    evt.channel = channel;
    evt.timestamp_ms = millis();
    evt.method = METHOD_802154;
    if (f.beaconKind == ZB154_BEACON_THREAD) memcpy(evt.ext.wardrive.ssid, f.netName, sizeof(f.netName));
    evt.ext.wardrive.adv_len = zb154PackAdv(&f, lqi, evt.ext.wardrive.adv);
    pushDetectionFromISR(&evt);
}

static void zbSlotBegin(uint32_t now) {
    zbSlotActive = true;
    zbIdx = 0;
    zbChanStart = now;
    if (zbShared()) {
        if (pWardriveScan != nullptr && pWardriveScan->isScanning()) pWardriveScan->stop();
        if (wardriveRadio & WARDRIVE_RADIO_WIFI) wifiCoexPause();
    }
    zb154Tune((uint8_t)(ZB154_CH_MIN + zbIdx));
}

static void zbSlotEnd(uint32_t now) {
    zb154Idle();
    zbSlotActive = false;
    zbLastEnd = now;
    wifiCoexResume();
    lastChannelHop = now;
}

static bool wardriveZbStep(uint32_t now) {
    if (!zbSlotActive) {
        if (zbShared() && now - zbLastEnd < kZbPeriodMs) return false;
        zbSlotBegin(now);
        return true;
    }
    if (now - zbChanStart < zbDwellFor((uint8_t)(ZB154_CH_MIN + zbIdx))) return true;
    zbIdx++;
    if (zbIdx >= kZbChannels) {
        if (zbShared()) {
            zbSlotEnd(now);
            return false;
        }
        zbIdx = 0;
    }
    zbChanStart = now;
    zb154Tune((uint8_t)(ZB154_CH_MIN + zbIdx));
    return true;
}

static void zbSlotAbort(void) {
    if (zbSlotActive) zbSlotEnd(millis());
}
#endif

static void wardriveInit(void) {
    wardriveDedupRef().reset();
    wifiDedupRef().reset();
    isrFlockWifiDedup.reset();
    isrClientDedup.reset();
    flockMatchInit();
    Serial.println("[WARDRIVE] Initialized");
}

static void wardriveStart(void) {
    wardriveActive = true;
    lastBleScan = 0;
    wdWifiFramesAtSweep = wdWifiFrames;
    wdSilentSweeps = 0;
    wdRadioCycled = false;
    wardriveDedupRef().reset();
    wifiDedupRef().reset();
    isrFlockWifiDedup.reset();
    isrClientDedup.reset();
    hiddenCount = 0;
    hiddenHead = 0;
    meshResetTxDedup();
    uint32_t relog = engineGetRediscoverMs();
    wardriveDedupRef().setCooldownMs(relog);
    wifiDedupRef().setCooldownMs(relog);
    isrFlockWifiDedup.setCooldownMs(relog);
    isrClientDedup.setCooldownMs(relog);
    wdFlockBleActive = (engineGetState(ENGINE_FLOCK_BLE) != ESTATE_DISABLED) ? 1 : 0;
    wdFlockWifiActive = (engineGetState(ENGINE_FLOCK_WIFI) != ESTATE_DISABLED) ? 1 : 0;
    wdFoxhunterActive = (engineGetState(ENGINE_FOXHUNTER) != ESTATE_DISABLED) ? 1 : 0;
    wdDetectorActive = (engineGetState(ENGINE_DETECTOR) != ESTATE_DISABLED) ? 1 : 0;
    buildHopSchedule();
    lastChannelHop = millis();

    if (wardriveRadio & 0x01) {
#ifndef OUISPY_NIMBLE2
        if (!meshIsEnabled()) {
            WiFi.mode(WIFI_STA);
            WiFi.disconnect(false, false);
            vTaskDelay(pdMS_TO_TICKS(50));
        }
#endif

        wifiApplyRegdomain();

        wifi_promiscuous_filter_t ctrl_filter = {
            .filter_mask = 0
        };
        esp_wifi_set_promiscuous_ctrl_filter(&ctrl_filter);

        wifiSnifferApplyPs();
        wifiCoexRegister(wardriveWifiCb,
                         WIFI_PROMIS_FILTER_MASK_MGMT | WIFI_PROMIS_FILTER_MASK_DATA);
        esp_wifi_set_channel(currentChannel, WIFI_SECOND_CHAN_NONE);

        sendWildcardProbe();
    }

    // BLE scanner
    if (wardriveRadio & 0x02) {
        pWardriveScan = NimBLEDevice::getScan();
        bleCoexRegister(&wardriveBleCallbacks, true);
        pWardriveScan->setActiveScan(bleCoexActiveScanAllowed());
        pWardriveScan->setInterval(100);
        pWardriveScan->setWindow(99);
    }

#ifdef OUISPY_DUAL_BAND
    zbSlotActive = false;
    zbLastEnd = millis();
    zbDedup.reset();
    zbDedup.setCooldownMs(relog);
    if (wardriveRadio & WARDRIVE_RADIO_802154) {
        zbRegistered = zb154Register(wardriveZbCb);
        if (zbRegistered) {
            if (!zbShared()) zbSlotBegin(millis());
            Serial.printf("[WARDRIVE] 802.15.4 receive on (%s)\n", zbShared() ? "time-shared" : "solo");
        } else {
            Serial.println("[WARDRIVE] 802.15.4 driver unavailable");
        }
    }
#endif

    engineSetState(ENGINE_WARDRIVE, ESTATE_SCANNING);
    flockWifiHostSuspend(true);
    flockBleHostSuspend(true);
    detectorHostSuspend(true);
    Serial.printf("[WARDRIVE] Started (radio=0x%02X ch=%d-%d pri=%dms norm=%dms ble=%d/%d)\n",
        wardriveRadio, channelStart, channelEnd,
        priorityDwellMs, normalDwellMs,
        bleScanDurationMs, bleScanIntervalMs);
}

static void wardriveStop(void) {
    Serial.println("[WARDRIVE] Stopping...");
    wardriveActive = false;
    vTaskDelay(pdMS_TO_TICKS(50));

#ifdef OUISPY_DUAL_BAND
    if (zbRegistered) {
        zbSlotAbort();
        zb154Unregister(wardriveZbCb);
        zbRegistered = false;
    }
#endif

    if (pWardriveScan != nullptr) {
        bleCoexUnregister(&wardriveBleCallbacks);
        if (pWardriveScan->isScanning()) pWardriveScan->stop();
#ifdef OUISPY_NIMBLE2
        vTaskDelay(pdMS_TO_TICKS(100));
#else
        vTaskDelay(pdMS_TO_TICKS(200));
#endif
        pWardriveScan->clearResults();
        pWardriveScan = nullptr;
    }

    wifiCoexUnregister(wardriveWifiCb);
#ifdef OUISPY_NIMBLE2
    vTaskDelay(pdMS_TO_TICKS(40));
#else
    vTaskDelay(pdMS_TO_TICKS(100));
#endif
    if (meshIsEnabled() || wifiCoexActive() || wifiRadioExternallyOwned()) {
        WiFi.disconnect(false, false);
        esp_wifi_set_channel(meshChannel(), WIFI_SECOND_CHAN_NONE);
    } else {
        WiFi.disconnect(true, true);
    }

    engineSetState(ENGINE_WARDRIVE, ESTATE_DISABLED);
    flockWifiHostSuspend(false);
    flockBleHostSuspend(false);
    detectorHostSuspend(false);
    Serial.println("[WARDRIVE] Stopped");
}

static volatile uint32_t g_wdHopCount = 0;
static volatile uint32_t g_wdMeshSkip = 0;
uint32_t wardriveGetHopCount(void) { return g_wdHopCount; }
uint32_t wardriveGetMeshSkipCount(void) { return g_wdMeshSkip; }

static void wardriveSnifferWatchdog(void) {
    uint32_t frames = wdWifiFrames;
    bool silent = (frames == wdWifiFramesAtSweep);
    wdWifiFramesAtSweep = frames;
    if (!silent || frames == 0) { wdSilentSweeps = 0; return; }
    if (wdSilentSweeps < 0xFF) wdSilentSweeps++;
    if (wdSilentSweeps == 4) {
        Serial.println("[WARDRIVE] 4 silent sweeps, re-asserting sniffer");
        wifiCoexReassert(wardriveWifiCb);
    } else if (wdSilentSweeps == 8 && !wdRadioCycled && !meshIsEnabled()) {
        Serial.println("[WARDRIVE] 8 silent sweeps, cycling radio");
        wdRadioCycled = wifiCoexCycleRadio(wardriveWifiCb, currentChannel);
    }
}

static void wardriveLoop(void) {
#ifdef OUISPY_SWEEPLOG
    {
        static uint32_t lastDiag = 0;
        uint32_t nowd = millis();
        if (nowd - lastDiag >= 2000) {
            lastDiag = nowd;
            uint8_t pri = 0;
            wifi_second_chan_t sec = WIFI_SECOND_CHAN_NONE;
            esp_wifi_get_channel(&pri, &sec);
            Serial.printf("[WDDIAG] active=%d radio=0x%02X ch=%u schedLen=%u meshEn=%d meshWin=%d ridWin=%d mgrJoined=%d skip=%lu hops=%lu\n",
                          wardriveActive ? 1 : 0, wardriveRadio, pri, hopScheduleLen,
                          meshIsEnabled() ? 1 : 0, meshInMeshWindow() ? 1 : 0,
                          meshInRidWindow() ? 1 : 0, meshManagerJoined() ? 1 : 0,
                          (unsigned long)g_wdMeshSkip, (unsigned long)g_wdHopCount);
        }
    }
#endif
    if ((meshManagerJoined() && (meshInMeshWindow() || meshInRidWindow())) || meshHealing()) {
        g_wdMeshSkip++;
#ifdef OUISPY_DUAL_BAND
        zbSlotAbort();
#endif
        return;
    }
    if (!wardriveActive) return;
    unsigned long now = millis();

    if (meshIsEnabled() && meshChannel() != scheduledMeshCh) {
        buildHopSchedule();
        if (wardriveRadio & 0x01) esp_wifi_set_channel(currentChannel, WIFI_SECOND_CHAN_NONE);
        lastChannelHop = now;
    }

    wdFlockBleActive   = (engineGetState(ENGINE_FLOCK_BLE)  != ESTATE_DISABLED) ? 1 : 0;
    wdFlockWifiActive  = (engineGetState(ENGINE_FLOCK_WIFI) != ESTATE_DISABLED) ? 1 : 0;
    wdFoxhunterActive  = (engineGetState(ENGINE_FOXHUNTER)  != ESTATE_DISABLED) ? 1 : 0;
    wdDetectorActive   = (engineGetState(ENGINE_DETECTOR)   != ESTATE_DISABLED) ? 1 : 0;

#ifdef OUISPY_DUAL_BAND
    if (zbRegistered && wardriveZbStep(now)) return;
#endif

    if (wardriveRadio & 0x01) {
        uint16_t maxDwell = currentSlotDwellMs();
        uint16_t minDwell = maxDwell < kAdaptiveMinDwellMs ? maxDwell : kAdaptiveMinDwellMs;
        uint32_t elapsed = now - lastChannelHop;
#ifdef OUISPY_ADAPTIVE_DWELL
        bool due = (elapsed >= maxDwell) ||
                   (elapsed >= minDwell && (uint32_t)(now - wifiLastNetMs) >= kAdaptiveQuietMs);
#else
        (void)minDwell;
        bool due = (elapsed >= maxDwell);
#endif
        if (due && wifiCoexShouldHop(ENGINE_WARDRIVE)) {
#ifdef OUISPY_SWEEPLOG
            Serial.printf("[HOP] ch=%u dwelt=%lums\n", currentChannel, (unsigned long)elapsed);
#endif
            g_wdHopCount++;
            hopIdx = nextHopIdx(now);
            if (hopIdx == 0 && !camping) wardriveSnifferWatchdog();
#ifdef OUISPY_SWEEPLOG
            if (hopIdx == 0) {
                static uint32_t g_lastSweepMs = 0;
                Serial.printf("[SWEEP] ms=%lu len=%u\n",
                              (unsigned long)(now - g_lastSweepMs), hopScheduleLen);
                g_lastSweepMs = now;
            }
#endif
            currentChannel = hopSchedule[hopIdx];
            esp_wifi_set_channel(currentChannel, WIFI_SECOND_CHAN_NONE);
            lastChannelHop = now;
            wifiLastNetMs = now;
            sendWildcardProbe();
            if (meshIsEnabled() && currentChannel == MESH_RENDEZVOUS_CH) meshNoteOnHome();
        }
    }

    if (wardriveRadio & 0x02) {
        if (pWardriveScan != nullptr) {
            if (now - lastBleScan >= bleScanIntervalMs && !pWardriveScan->isScanning()) {
                lastBleScan = now;
                bool bleOk = pWardriveScan->start(0, wardriveBleOnComplete, false);
                if (!bleOk) {
                    Serial.printf("[WARDRIVE] ble scan start FAILED internal=%u dma=%u\n",
                                  (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                                  (unsigned)heap_caps_get_free_size(MALLOC_CAP_DMA));
                }
#ifdef OUISPY_SWEEPLOG
                Serial.printf("[BLEDUTY] ON  t=%lu (dur=%u int=%u)\n",
                              (unsigned long)now, bleScanDurationMs, bleScanIntervalMs);
#endif
            } else if (pWardriveScan->isScanning() && (now - lastBleScan >= bleScanDurationMs)) {
                pWardriveScan->stop();
#ifdef OUISPY_SWEEPLOG
                Serial.printf("[BLEDUTY] OFF t=%lu (on for %lums) rawSeen=%lu\n",
                              (unsigned long)now, (unsigned long)(now - lastBleScan),
                              (unsigned long)g_engRawSeen);
#endif
            }
        }
    }
}

static void wardriveConfig(const uint8_t* payload, uint8_t len) {
    if (len < 1) return;
    const char* self = meshGetLocalNodeId();
    if (!cfgTgtStrip(&payload, &len, self)) {
        Serial.printf("[WARDRIVE] cfg target mismatch self=%s — ignored\n", self);
        return;
    }
    if (len < 1) return;
    uint8_t  prevStart = channelStart, prevEnd = channelEnd;
    uint16_t prevPri = priorityDwellMs, prevNorm = normalDwellMs;
    uint8_t  prevRadio = wardriveRadio;
#ifdef OUISPY_DUAL_BAND
    uint8_t  prev24Mode = wardrive24Mode;
#endif

    uint8_t newRadio = payload[0] & WD_RADIO_MASK;
    if (newRadio == 0) newRadio = 0x03;
    wardriveRadio = newRadio;

    if (len >= 5) {
        priorityDwellMs = payload[1] | (payload[2] << 8);
        normalDwellMs   = payload[3] | (payload[4] << 8);
        if (priorityDwellMs < 50) priorityDwellMs = 50;
        if (normalDwellMs < 50) normalDwellMs = 50;
    }
    if (len >= 9) {
        bleScanDurationMs = payload[5] | (payload[6] << 8);
        bleScanIntervalMs = payload[7] | (payload[8] << 8);
        if (bleScanDurationMs < 100) bleScanDurationMs = 100;
        uint32_t minInterval = (uint32_t)bleScanDurationMs + 100;
        if (minInterval > 0xFFFF) minInterval = 0xFFFF;
        if (bleScanIntervalMs < minInterval) bleScanIntervalMs = (uint16_t)minInterval;
    }
    if (len >= 11) {
        uint8_t cs = payload[9];
        uint8_t ce = payload[10];
        if (cs >= 1 && cs <= 14 && ce >= cs && ce <= 14) {
            channelStart = cs;
            channelEnd = ce;
        }
    }
#ifdef OUISPY_DUAL_BAND
    if (len >= 12) wardrive24Mode = payload[11] & 0x01;
#endif
    if (len >= 14) {
        uint16_t sw = payload[12] | (payload[13] << 8);
        if (sw != sweepEverySec) {
            sweepEverySec = sw;
            camping = false;
            Serial.printf("[WARDRIVE] full sweep every %us\n", (unsigned)sw);
        }
    }

    if (wardriveActive && newRadio != prevRadio) {
        Serial.printf("[WARDRIVE] radio change 0x%02X->0x%02X while running — restart\n",
                      prevRadio, newRadio);
        wardriveStop();
        wardriveStart();
        return;
    }

    bool scheduleChanged = (channelStart != prevStart) || (channelEnd != prevEnd) ||
                           (priorityDwellMs != prevPri) || (normalDwellMs != prevNorm);
#ifdef OUISPY_DUAL_BAND
    scheduleChanged = scheduleChanged || (wardrive24Mode != prev24Mode);
#endif
    if (scheduleChanged || !wardriveActive) {
        buildHopSchedule();
    } else {
        return;
    }

    Serial.printf("[WARDRIVE] Config: radio=0x%02X ch=%d-%d pri=%dms norm=%dms ble=%d/%d\n",
        wardriveRadio, channelStart, channelEnd,
        priorityDwellMs, normalDwellMs,
        bleScanDurationMs, bleScanIntervalMs);
#ifdef OUISPY_DUAL_BAND
    Serial.printf("[WARDRIVE] 2.4 mode=%s\n", wardrive24Mode ? "1/6/11" : "all");
#endif
}

uint16_t wardriveGetBleScanDurationMs(void) { return bleScanDurationMs; }
uint16_t wardriveGetBleScanIntervalMs(void) { return bleScanIntervalMs; }
uint8_t  wardriveGetRadio(void) { return wardriveRadio; }

void wardriveSetDwell(uint16_t pri, uint16_t norm) {
    priorityDwellMs = pri < 50 ? 50 : pri;
    normalDwellMs = norm < 50 ? 50 : norm;
}

void wardriveSetRadioMask(uint8_t mask) {
    uint8_t m = mask & WD_RADIO_MASK;
    if (m == 0) m = 0x03;
    if (m == wardriveRadio) return;
    uint8_t prev = wardriveRadio;
    wardriveRadio = m;
    Serial.printf("[WARDRIVE] local radio mask 0x%02X->0x%02X\n", prev, m);
    if (wardriveActive) { wardriveStop(); wardriveStart(); }
}

static void wardriveApplyPrefs(void) {
    uint32_t relog = engineGetRediscoverMs();
    wardriveDedupRef().setCooldownMs(relog);
    wifiDedupRef().setCooldownMs(relog);
    isrFlockWifiDedup.setCooldownMs(relog);
    isrClientDedup.setCooldownMs(relog);
#ifdef OUISPY_DUAL_BAND
    zbDedup.setCooldownMs(relog);
#endif
}

const EngineCallbacks wardriveCallbacks = {
    .init       = wardriveInit,
    .start      = wardriveStart,
    .stop       = wardriveStop,
    .loop       = wardriveLoop,
    .config     = wardriveConfig,
    .applyPrefs = wardriveApplyPrefs,
    .name       = "Wardrive",
};

#ifdef OUISPY_PORT_SELFTEST
int wardrivePortSelfTest(void) {
    int fail = 0;
    auto check = [&](const char* n, bool ok, const char* d = "") {
        Serial.printf("[PST] wardrive.%s %s %s\n", n, ok ? "PASS" : "FAIL", d);
        if (!ok) fail++;
    };
    uint32_t savedFrames = wdWifiFrames;
    wdWifiFrames = 0; wdWifiFramesAtSweep = 0; wdSilentSweeps = 0; wdRadioCycled = true;
    for (int i = 0; i < 6; i++) wardriveSnifferWatchdog();
    check("never_seen_frames_left_alone", wdSilentSweeps == 0);
    wdWifiFrames = 100;
    wardriveSnifferWatchdog();
    for (int i = 0; i < 4; i++) wardriveSnifferWatchdog();
    char d[32];
    snprintf(d, sizeof(d), "silent=%u", wdSilentSweeps);
    check("silent_sweeps_counted", wdSilentSweeps == 4, d);
    wdWifiFrames = 150;
    wardriveSnifferWatchdog();
    check("traffic_resets_count", wdSilentSweeps == 0);
    check("probe_tx_default_off", !wifiActiveProbeAllowed());
    check("flock_name_penguin_prefix", flockMatchNameStr("Penguin-1234567890") && flockMatchNameStr("penguin-x"));
    check("flock_name_ignores_contains", !flockMatchNameStr("Emperor Penguin") && !flockMatchNameStr("Penguin") &&
                                             !flockMatchNameStr("Flock of Seagulls") && !flockMatchNameStr("TWS-FS-01"));
    check("flock_name_keeps_known", flockMatchNameStr("FS Ext Battery") && flockMatchNameStr("Flock-123456") &&
                                        flockMatchNameStr("Pigvision"));
    const uint8_t laOui[6] = {0x82, 0x6b, 0xf2, 0x00, 0x00, 0x01};
    const uint8_t apple[6] = {0x00, 0x23, 0x6c, 0x00, 0x00, 0x01};
    bool savedExt = g_flockExtendedOui;
    g_flockExtendedOui = true;
    check("flock_oui_accepts_locally_administered", flockMatchOui(laOui) && flockMatchOuiISR(laOui));
    check("flock_oui_sierra_rows_gone", !flockMatchOui(apple) && !flockMatchOuiISR(apple));
    g_flockExtendedOui = savedExt;
    wdWifiFrames = savedFrames; wdWifiFramesAtSweep = savedFrames; wdSilentSweeps = 0; wdRadioCycled = false;
    return fail;
}
#endif
