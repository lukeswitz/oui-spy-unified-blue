// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#include "ble_gatt.h"
#include "det_spool.h"
#include "engine_registry.h"
#include "ignore_list.h"
#include "engines/pcap.h"
#include "engines/fpv.h"
#include "engines/detector.h"
#include "engines/apple_model.h"
#include "engines/flock_wifi.h"
#include "engines/flock_ble.h"
#include "engines/wardrive.h"
#include "engines/tracker_ring.h"
#include "engines/enow_hub.h"
#include "mesh_espnow.h"
#include "ota_handler.h"
#include "wifi_ota_handler.h"
#include "opsec_mac.h"
#include "usb_link.h"
#include "radio_coex.h"
#include "ble_coex.h"
#include <Arduino.h>

#ifndef OUISPY_BLE_SECURE
#define OUISPY_BLE_SECURE 1
#endif
#if OUISPY_BLE_SECURE
#define SEC_R (NIMBLE_PROPERTY::READ_ENC | NIMBLE_PROPERTY::READ_AUTHEN)
#define SEC_W (NIMBLE_PROPERTY::WRITE_ENC | NIMBLE_PROPERTY::WRITE_AUTHEN)
extern "C" void ble_gatts_set_clt_cfg_perm_flags(uint8_t flags);
extern "C" int ble_hs_set_rpa_timeout(uint16_t timeout);
extern "C" void ble_svc_gatt_changed(uint16_t start_handle, uint16_t end_handle);
extern "C" void ble_gap_preempt(void);
extern "C" void ble_gap_preempt_done(void);
#else
#define SEC_R 0
#define SEC_W 0
#endif
#include <Preferences.h>
#include <NimBLEDevice.h>
#include <nvs_flash.h>
#include <esp_ota_ops.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>

// Forward declarations
static NimBLEServer* pServer = nullptr;
static NimBLECharacteristic* chrDeviceInfo = nullptr;
static NimBLECharacteristic* chrEngineControl = nullptr;
static NimBLECharacteristic* chrDetectionEvents = nullptr;
static NimBLECharacteristic* chrDeviceStatus = nullptr;
static NimBLECharacteristic* chrGpsReceive = nullptr;
static NimBLECharacteristic* chrHardwareConfig = nullptr;
static NimBLECharacteristic* chrAlertConfig = nullptr;
static NimBLECharacteristic* chrIgnoreList = nullptr;
static NimBLECharacteristic* chrNodeRadio = nullptr;
static NimBLECharacteristic* chrFoxhunterRssi = nullptr;
static NimBLECharacteristic* chrFoxhunterConfig = nullptr;
static NimBLECharacteristic* chrUnipwnCommand = nullptr;
static NimBLECharacteristic* chrMeshConfig = nullptr;
static NimBLECharacteristic* chrMeshStatus = nullptr;
static NimBLECharacteristic* chrDfuControl = nullptr;
static NimBLECharacteristic* chrDfuData = nullptr;
static NimBLECharacteristic* chrSystemControl = nullptr;
static NimBLECharacteristic* chrWifiConfig = nullptr;
static NimBLECharacteristic* chrPcapControl = nullptr;
static NimBLECharacteristic* chrPcapStats = nullptr;
static NimBLECharacteristic* chrPcapData = nullptr;
#ifdef OUISPY_FPV
static NimBLECharacteristic* chrFpvControl = nullptr;
static NimBLECharacteristic* chrFpvState = nullptr;
#endif

static bool phoneConnected = false;
static volatile bool usbPhoneUp = false;
static SemaphoreHandle_t chrDetMutex = nullptr;

static void notifyChr(NimBLECharacteristic* chr, const uint8_t* data, size_t len) {
    chr->setValue(data, len);
    chr->notify(data, len);
#ifdef OUISPY_USB_LINK
    usbLinkNotify(chr, data, len);
#endif
}

static void notifyChrExact(NimBLECharacteristic* chr, const uint8_t* data, size_t len) {
    chr->setValue(data, len);
    chr->notify(data, len);
#ifdef OUISPY_USB_LINK
    usbLinkNotify(chr, data, len);
#endif
}
static volatile bool pcapDownloadRunning = false;
static volatile uint32_t mgrPhoneGoneMs = 0;
static volatile bool mgrTornDown = false;
static volatile uint32_t nodePhoneGoneMs = 0;
static bool offlineScanEnabled = false;
bool bleGattOfflineScanEnabled() { return offlineScanEnabled; }
void offlineScanEnabledSetFromPref(bool v) { offlineScanEnabled = v; }
#define MGR_PHONE_GRACE_MS 30000
#define NODE_PHONE_GRACE_MS 30000

#ifdef OUISPY_ROLE_MANAGER
static volatile uint8_t  mgrCommandedMask = 0;
static volatile uint8_t  mgrCommandedStates[ENGINE_COUNT] = {0};
static volatile uint8_t  mgrPcapMode = 0;
static volatile uint8_t  mgrPcapChStart = 1;
static volatile uint8_t  mgrPcapChEnd = 11;
static volatile uint32_t mgrPcapStartedMs = 0;
static volatile uint8_t  mgrAutoPcapEnabled = 0;
static volatile uint16_t mgrAutoPcapDurationSec = 10;
static volatile uint16_t mgrAutoPcapCooldownSec = 0;
static void mgrAutoPcapSyncToNodes(void);
static volatile bool     mgrDetPushPending = false;
static volatile uint32_t mgrDetPushDueMs = 0;

void bleGattMgrDetPushTick(void) {
    if (!mgrDetPushPending || (int32_t)(millis() - mgrDetPushDueMs) < 0) return;
    mgrDetPushPending = false;
    uint8_t db[MESH_IGNORELIST_MAX];
    size_t dn = detectorSerializeWire(db, sizeof(db));
    meshStartDetectorPush(db, dn);
}

static void mgrAutoPcapSave(void) {
    Preferences p;
    p.begin("ouispy-mgrap", false);
    p.putBool("en", mgrAutoPcapEnabled != 0);
    p.putUShort("dur", mgrAutoPcapDurationSec);
    p.putUShort("cool", mgrAutoPcapCooldownSec);
    p.end();
}

static void mgrAutoPcapLoad(void) {
    Preferences p;
    p.begin("ouispy-mgrap", true);
    mgrAutoPcapEnabled = p.getBool("en", false) ? 1 : 0;
    mgrAutoPcapDurationSec = p.getUShort("dur", 10);
    mgrAutoPcapCooldownSec = p.getUShort("cool", 0);
    p.end();
}

static uint8_t mgrWardriveCfg[16] = {
    0x03, 0xFA, 0x00, 0x96, 0x00, 0x20, 0x03, 0xDC, 0x05, 0x01, 0x0B
};
static uint8_t mgrWardriveCfgLen = 11;

#define MGR_NODE_RADIO_MAX MESH_LIVE_NODES_MAX
static struct { char id[MESH_NODE_ID_LEN]; uint8_t radio; } mgrNodeRadio[MGR_NODE_RADIO_MAX];
static uint8_t mgrNodeRadioCount = 0;

static uint8_t mgrGetNodeRadio(const char* id) {
    for (uint8_t i = 0; i < mgrNodeRadioCount; i++)
        if (memcmp(mgrNodeRadio[i].id, id, MESH_NODE_ID_LEN - 1) == 0)
            return mgrNodeRadio[i].radio;
    return 0x03;
}

static void mgrApplyLocalRadio(void) {
    uint8_t r = mgrGetNodeRadio(meshGetLocalNodeId());
    if (r == 0) r = 0x03;
    flockWifiSetRadioGate((r & 0x01) != 0);
    flockBleSetRadioGate((r & 0x02) != 0);
    wardriveSetRadioMask(r);
}

static void mgrNodeRadioSave(void) {
    Preferences p;
    p.begin("ouispy-nrad", false);
    p.putUChar("n", mgrNodeRadioCount);
    p.putBytes("map", mgrNodeRadio, (size_t)mgrNodeRadioCount * sizeof(mgrNodeRadio[0]));
    p.end();
}

static void mgrNodeRadioLoad(void) {
    Preferences p;
    p.begin("ouispy-nrad", true);
    uint8_t n = p.getUChar("n", 0);
    if (n > MGR_NODE_RADIO_MAX) n = MGR_NODE_RADIO_MAX;
    size_t want = (size_t)n * sizeof(mgrNodeRadio[0]);
    size_t got = p.getBytes("map", mgrNodeRadio, want);
    mgrNodeRadioCount = (got == want) ? n : 0;
    p.end();
}

#define MGR_WD_CFG_BAND_AT 14
struct MgrChanPlanEntry { char id[MESH_NODE_ID_LEN]; uint8_t cs; uint8_t ce; uint8_t band; };
static bool mgrChanSplit = false;
static MgrChanPlanEntry mgrChanPlan[MGR_NODE_RADIO_MAX];
static uint8_t mgrChanPlanCount = 0;

static const MgrChanPlanEntry* mgrFindChanPlan(const char* id) {
    for (uint8_t i = 0; i < mgrChanPlanCount; i++)
        if (memcmp(mgrChanPlan[i].id, id, MESH_NODE_ID_LEN - 1) == 0) return &mgrChanPlan[i];
    return nullptr;
}

static void mgrChanPlanSave(void) {
    Preferences p;
    p.begin("ouispy-nchan", false);
    p.putBool("split", mgrChanSplit);
    p.putUChar("n", mgrChanPlanCount);
    p.putBytes("plan", mgrChanPlan, (size_t)mgrChanPlanCount * sizeof(mgrChanPlan[0]));
    p.end();
}

static void mgrChanPlanLoad(void) {
    Preferences p;
    if (!p.begin("ouispy-nchan", true)) return;
    mgrChanSplit = p.getBool("split", false);
    uint8_t n = p.getUChar("n", 0);
    if (n > MGR_NODE_RADIO_MAX) n = MGR_NODE_RADIO_MAX;
    size_t want = (size_t)n * sizeof(mgrChanPlan[0]);
    mgrChanPlanCount = (p.getBytes("plan", mgrChanPlan, want) == want) ? n : 0;
    p.end();
}

static bool mgrSetChanPlan(const uint8_t* d, size_t len) {
    if (len < 3 || d[0] != NODE_CHAN_PLAN_TAG) return false;
    uint8_t count = d[2];
    if (len != 3u + (size_t)count * 7u) return false;
    if (count > MGR_NODE_RADIO_MAX) count = MGR_NODE_RADIO_MAX;
    mgrChanSplit = (d[1] & 0x01) != 0;
    mgrChanPlanCount = 0;
    for (uint8_t i = 0; i < count; i++) {
        const uint8_t* e = d + 3 + (size_t)i * 7;
        uint8_t cs = e[4], ce = e[5];
        if (cs < 1 || cs > 14 || ce < cs || ce > 14) continue;
        MgrChanPlanEntry& m = mgrChanPlan[mgrChanPlanCount++];
        memcpy(m.id, e, MESH_NODE_ID_LEN - 1);
        m.id[MESH_NODE_ID_LEN - 1] = 0;
        m.cs = cs;
        m.ce = ce;
        m.band = e[6] & (WIFI_BAND_24 | WIFI_BAND_5);
    }
    mgrChanPlanSave();
    Serial.printf("[NODE-CHAN] split=%d %u entries\n", (int)mgrChanSplit, mgrChanPlanCount);
    return true;
}

static const uint8_t kHopperMask = ENGINE_BITMASK(ENGINE_WARDRIVE) | ENGINE_BITMASK(ENGINE_FLOCK_WIFI)
                                 | ENGINE_BITMASK(ENGINE_DETECTOR) | ENGINE_BITMASK(ENGINE_FOXHUNTER);

static const uint8_t kHopperExt = (uint8_t)(ENGINE_BITMASK(ENGINE_AXEOFF) >> 8);

static uint8_t mgrCommandedExt(void) {
    uint8_t ext = 0;
    for (int i = ENGINE_COUNT_V1; i < ENGINE_COUNT; i++)
        if (mgrCommandedStates[i] != (uint8_t)ESTATE_DISABLED) ext |= (uint8_t)(1u << (i - ENGINE_COUNT_V1));
    return ext;
}

#define MGR_SKYSPY_NODE_MIN_FLEET 3

static bool mgrFanoutSkyspyNode(char* outId) {
    if (!(mgrCommandedMask & ENGINE_BITMASK(ENGINE_SKYSPY))) return false;
    if (!(mgrCommandedMask & kHopperMask) && !(mgrCommandedExt() & kHopperExt)) return false;
    MeshLiveNode live[MESH_LIVE_NODES_MAX];
    size_t total = meshGetLiveNodes(live, MESH_LIVE_NODES_MAX, MESH_NODE_TIMEOUT_MS);
    char ids[MESH_LIVE_NODES_MAX][MESH_NODE_ID_LEN];
    uint8_t nn = 0;
    for (size_t i = 0; i < total; i++) {
        if (live[i].role == MESH_ROLE_MANAGER) continue;
        memcpy(ids[nn++], live[i].id, MESH_NODE_ID_LEN);
    }
    if (nn < MGR_SKYSPY_NODE_MIN_FLEET) return false;
    int lo = 0;
    for (int i = 1; i < nn; i++)
        if (memcmp(ids[i], ids[lo], MESH_NODE_ID_LEN - 1) < 0) lo = i;
    memcpy(outId, ids[lo], MESH_NODE_ID_LEN);
    return true;
}

static uint8_t mgrNodeDenyMask(const char* id) {
    char skyId[MESH_NODE_ID_LEN];
    if (!mgrFanoutSkyspyNode(skyId)) return 0;
    return (memcmp(id, skyId, MESH_NODE_ID_LEN - 1) == 0)
             ? kHopperMask : ENGINE_BITMASK(ENGINE_SKYSPY);
}

static uint8_t mgrNodeDenyExt(const char* id) {
    char skyId[MESH_NODE_ID_LEN];
    if (!mgrFanoutSkyspyNode(skyId)) return 0;
    return (memcmp(id, skyId, MESH_NODE_ID_LEN - 1) == 0) ? kHopperExt : 0;
}

static uint32_t mgrLastDenyHash = 0xFFFFFFFFu;
static void mgrPushEngineDeny(void) {
    if (!meshIsEnabled()) return;
    MeshLiveNode live[MESH_LIVE_NODES_MAX];
    size_t total = meshGetLiveNodes(live, MESH_LIVE_NODES_MAX, MESH_NODE_TIMEOUT_MS);
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < total; i++) {
        if (live[i].role == MESH_ROLE_MANAGER) continue;
        uint8_t deny = mgrNodeDenyMask(live[i].id);
        uint8_t denyExt = mgrNodeDenyExt(live[i].id);
        for (int j = 0; j < MESH_NODE_ID_LEN; j++) { h ^= (uint8_t)live[i].id[j]; h *= 16777619u; }
        h ^= deny; h *= 16777619u;
        h ^= denyExt; h *= 16777619u;
    }
    bool changed = (h != mgrLastDenyHash);
    mgrLastDenyHash = h;
    const uint8_t pcapBit = ENGINE_BITMASK(ENGINE_PCAP);
    for (size_t i = 0; i < total; i++) {
        if (live[i].role == MESH_ROLE_MANAGER) continue;
        uint8_t deny = mgrNodeDenyMask(live[i].id);
        uint8_t denyExt = mgrNodeDenyExt(live[i].id);
        bool nonCompliant = (live[i].active_engines & deny & ~pcapBit) != 0 ||
                            (live[i].active_ext & denyExt) != 0;
        if (!changed && !nonCompliant) continue;
        uint8_t out[CFG_TGT_OVERHEAD + 2];
        out[0] = CFG_TGT_PREFIX;
        memcpy(out + 1, live[i].id, MESH_NODE_ID_LEN - 1);
        out[5] = 0x00;
        out[CFG_TGT_OVERHEAD] = deny;
        out[CFG_TGT_OVERHEAD + 1] = denyExt;
        meshBroadcastCommand(0x12, 0, out, (uint8_t)(CFG_TGT_OVERHEAD + 2), 3);
        Serial.printf("[MGR-FANOUT] node=%.4s deny=0x%02x ext=0x%02x%s\n",
                      live[i].id, deny, denyExt, nonCompliant ? " (re-push)" : "");
    }
}

static void mgrBroadcastWardriveSliced(const uint8_t* cfg, uint8_t len) {
    if (len < 11) { meshBroadcastCommand(0x10, ENGINE_WARDRIVE, cfg, len); return; }

    MeshLiveNode live[MESH_LIVE_NODES_MAX];
    size_t total = meshGetLiveNodes(live, MESH_LIVE_NODES_MAX, MESH_NODE_TIMEOUT_MS);
    MeshLiveNode nodes[MESH_LIVE_NODES_MAX];
    uint8_t radios[MESH_LIVE_NODES_MAX];
    size_t nn = 0;
    for (size_t i = 0; i < total; i++) {
        if (live[i].role == MESH_ROLE_MANAGER) continue;
        nodes[nn] = live[i];
        radios[nn] = mgrGetNodeRadio(live[i].id);
        nn++;
    }
    if (nn == 0) { meshBroadcastCommand(0x10, ENGINE_WARDRIVE, cfg, len); return; }

    uint8_t cs = cfg[9], ce = cfg[10];
    if (cs < 1 || cs > 14) cs = 1;
    if (ce < cs || ce > 14) ce = 11;
    uint16_t span = (uint16_t)(ce - cs + 1);

    char skyId[MESH_NODE_ID_LEN];
    bool fanout = mgrFanoutSkyspyNode(skyId);

    uint8_t wifiCount = 0;
    for (size_t i = 0; i < nn; i++) {
        if (fanout && memcmp(nodes[i].id, skyId, MESH_NODE_ID_LEN - 1) == 0) continue;
        if (radios[i] & 0x01) wifiCount++;
    }

    uint8_t wifiIdx = 0;
    for (size_t i = 0; i < nn; i++) {
        uint8_t r = radios[i];
        bool isSky = fanout && memcmp(nodes[i].id, skyId, MESH_NODE_ID_LEN - 1) == 0;
        uint8_t sStart = cs, sEnd = ce, band = 0;
        const MgrChanPlanEntry* plan = mgrChanSplit ? mgrFindChanPlan(nodes[i].id) : nullptr;
        if (plan) {
            sStart = plan->cs;
            sEnd = plan->ce;
            band = plan->band;
        } else if (mgrChanSplit && !isSky && (r & 0x01) && wifiCount > 1) {
            sStart = (uint8_t)(cs + (span * wifiIdx) / wifiCount);
            sEnd   = (uint8_t)(cs + (span * (wifiIdx + 1)) / wifiCount - 1);
            if (sEnd < sStart) sEnd = sStart;
        }
        if (!isSky && (r & 0x01)) wifiIdx++;

        uint8_t clen = len > 63 ? 63 : len;
        uint8_t out[CFG_TGT_OVERHEAD + 64];
        out[0] = CFG_TGT_PREFIX;
        memcpy(out + 1, nodes[i].id, MESH_NODE_ID_LEN - 1);
        out[5] = 0x00;
        memcpy(out + CFG_TGT_OVERHEAD, cfg, clen);
        out[CFG_TGT_OVERHEAD + 0]  = (uint8_t)(r | (cfg[0] & WARDRIVE_RADIO_802154));
        out[CFG_TGT_OVERHEAD + 9]  = sStart;
        out[CFG_TGT_OVERHEAD + 10] = sEnd;
        if (clen >= MGR_WD_CFG_BAND_AT) {
            out[CFG_TGT_OVERHEAD + MGR_WD_CFG_BAND_AT] = band;
            if (clen == MGR_WD_CFG_BAND_AT) clen++;
        }
        meshBroadcastCommand(0x10, ENGINE_WARDRIVE, out, (uint8_t)(CFG_TGT_OVERHEAD + clen));
        Serial.printf("[MGR-SLICE] node=%.4s radio=0x%02X ch=%u-%u band=0x%02X split=%d (%u nodes, %u wifi)\n",
                      nodes[i].id, r, sStart, sEnd, band, (int)mgrChanSplit, (unsigned)nn, wifiCount);
    }
}

static void mgrBroadcastNodeRadioConfig(uint8_t engineId) {
    if (!meshIsEnabled()) return;
    MeshLiveNode live[MESH_LIVE_NODES_MAX];
    size_t total = meshGetLiveNodes(live, MESH_LIVE_NODES_MAX, MESH_NODE_TIMEOUT_MS);
    for (size_t i = 0; i < total; i++) {
        if (live[i].role == MESH_ROLE_MANAGER) continue;
        uint8_t r = mgrGetNodeRadio(live[i].id);
        if (r == 0) r = 0x03;
        uint8_t out[CFG_TGT_OVERHEAD + 1];
        out[0] = CFG_TGT_PREFIX;
        memcpy(out + 1, live[i].id, MESH_NODE_ID_LEN - 1);
        out[5] = 0x00;
        out[CFG_TGT_OVERHEAD] = r;
        meshBroadcastCommand(0x10, engineId, out, (uint8_t)(CFG_TGT_OVERHEAD + 1), 3);
        Serial.printf("[NODE-RADIO] eng=%u node=%.4s radio=0x%02X\n",
                      engineId, live[i].id, r);
    }
}

static void mgrSetNodeRadioList(const uint8_t* data, size_t len) {
    if (len < 1) return;
    uint8_t count = data[0];
    if ((size_t)1 + (size_t)count * 5 > len) return;
    if (count > MGR_NODE_RADIO_MAX) count = MGR_NODE_RADIO_MAX;
    mgrNodeRadioCount = 0;
    for (uint8_t i = 0; i < count; i++) {
        const uint8_t* e = data + 1 + (size_t)i * 5;
        memcpy(mgrNodeRadio[mgrNodeRadioCount].id, e, MESH_NODE_ID_LEN - 1);
        mgrNodeRadio[mgrNodeRadioCount].id[MESH_NODE_ID_LEN - 1] = 0;
        uint8_t r = e[4] & 0x03;
        mgrNodeRadio[mgrNodeRadioCount].radio = r ? r : 0x03;
        mgrNodeRadioCount++;
    }
    mgrNodeRadioSave();
    Serial.printf("[NODE-RADIO] set %u entries\n", mgrNodeRadioCount);
    mgrApplyLocalRadio();
    if ((mgrCommandedMask & ENGINE_BITMASK(ENGINE_WARDRIVE)) && meshIsEnabled())
        mgrBroadcastWardriveSliced(mgrWardriveCfg, mgrWardriveCfgLen);
}

#define MGR_SLICE_DEBOUNCE 3
static uint32_t mgrLastSliceSetHash = 0xFFFFFFFFu;
static uint32_t mgrPendingSetHash = 0;
static uint8_t  mgrPendingStable = 0;
#endif

void bleGattMaybeResliceWardrive(void) {
#ifdef OUISPY_ROLE_MANAGER
    if (!(mgrCommandedMask & ENGINE_BITMASK(ENGINE_WARDRIVE)) || !meshIsEnabled()) {
        mgrLastSliceSetHash = 0xFFFFFFFFu;
        mgrPendingStable = 0;
        return;
    }
    MeshLiveNode live[MESH_LIVE_NODES_MAX];
    size_t total = meshGetLiveNodes(live, MESH_LIVE_NODES_MAX, MESH_NODE_TIMEOUT_MS);
    char ids[MESH_LIVE_NODES_MAX][MESH_NODE_ID_LEN];
    uint8_t nn = 0;
    for (size_t i = 0; i < total; i++) {
        if (live[i].role == MESH_ROLE_MANAGER) continue;
        memcpy(ids[nn++], live[i].id, MESH_NODE_ID_LEN);
    }
    for (int a = 1; a < nn; a++) {
        char tmp[MESH_NODE_ID_LEN];
        memcpy(tmp, ids[a], MESH_NODE_ID_LEN);
        int b = a - 1;
        while (b >= 0 && memcmp(ids[b], tmp, MESH_NODE_ID_LEN) > 0) {
            memcpy(ids[b + 1], ids[b], MESH_NODE_ID_LEN);
            b--;
        }
        memcpy(ids[b + 1], tmp, MESH_NODE_ID_LEN);
    }
    uint32_t h = 2166136261u;
    h ^= nn; h *= 16777619u;
    for (int i = 0; i < nn; i++) {
        for (int j = 0; j < MESH_NODE_ID_LEN; j++) {
            h ^= (uint8_t)ids[i][j]; h *= 16777619u;
        }
    }
    if (h == mgrLastSliceSetHash) { mgrPendingStable = 0; return; }
    if (h == mgrPendingSetHash) {
        if (mgrPendingStable < 255) mgrPendingStable++;
    } else {
        mgrPendingSetHash = h;
        mgrPendingStable = 1;
    }
    if (mgrPendingStable < MGR_SLICE_DEBOUNCE) return;
    mgrLastSliceSetHash = h;
    mgrPendingStable = 0;
    Serial.printf("[MGR-SLICE] node set changed (n=%u, stable) — re-slicing wardrive\n", nn);
    mgrBroadcastWardriveSliced(mgrWardriveCfg, mgrWardriveCfgLen);
#endif
}

#if defined(OUISPY_STOP_SELFTEST) || defined(OUISPY_ENGSTRESS)
void mgrDebugSetCommanded(uint8_t mask) {
    mgrCommandedMask = mask;
    for (int i = 0; i < ENGINE_COUNT; i++)
        mgrCommandedStates[i] = (mask & (1u << i)) ? (uint8_t)ESTATE_SCANNING : (uint8_t)ESTATE_DISABLED;
}
#endif

#ifdef OUISPY_NETCOUNT
void bleGattNetcountDrive(void) {
#ifdef OUISPY_ROLE_MANAGER
    mgrCommandedMask |= ENGINE_BITMASK(ENGINE_WARDRIVE);
    mgrCommandedStates[ENGINE_WARDRIVE] = (uint8_t)ESTATE_SCANNING;
    mgrBroadcastWardriveSliced(mgrWardriveCfg, mgrWardriveCfgLen);
    delay(120);
    meshBroadcastCommand(0x01, ENGINE_WARDRIVE, nullptr, 0);
#ifdef OUISPY_NC_ALLENGINES
    const uint8_t ncExtra[] = { ENGINE_DETECTOR, ENGINE_FLOCK_BLE, ENGINE_FLOCK_WIFI, ENGINE_SKYSPY };
    for (uint8_t i = 0; i < sizeof(ncExtra); i++) {
        mgrCommandedMask |= ENGINE_BITMASK(ncExtra[i]);
        mgrCommandedStates[ncExtra[i]] = (uint8_t)ESTATE_SCANNING;
        delay(120);
        meshBroadcastCommand(0x01, ncExtra[i], nullptr, 0);
    }
#endif
#endif
}
#endif

#define MGR_ENG_PUSH_SETTLE_MS 400
#ifdef OUISPY_ROLE_MANAGER
static uint16_t g_engStateVer = 0;
#endif
static void mgrPushEngineState(void) {
#ifdef OUISPY_ROLE_MANAGER
    if (!meshIsEnabled()) return;
    static uint16_t lastPushedMask = 0xFFFF;
    static uint16_t lastSeenMask = 0xFFFF;
    static uint32_t maskChangedMs = 0;
    uint8_t em8 = (uint8_t)(mgrCommandedMask & ~ENGINE_BITMASK(ENGINE_PCAP));
    uint8_t emExt = (uint8_t)(mgrCommandedExt() & ~(ENGINE_BITMASK(ENGINE_BLESNIFF) >> 8));
    uint16_t em = (uint16_t)(em8 | ((uint16_t)emExt << 8));
    uint32_t now = millis();
    if (em != lastSeenMask) { lastSeenMask = em; maskChangedMs = now; }
    if (em != lastPushedMask && (uint32_t)(now - maskChangedMs) < MGR_ENG_PUSH_SETTLE_MS) return;
    if (em != lastPushedMask) { g_engStateVer++; lastPushedMask = em; }
    uint8_t out[4] = { em8, (uint8_t)(g_engStateVer & 0xFF), (uint8_t)(g_engStateVer >> 8), emExt };
#ifdef OUISPY_E2E_SMOKETEST
    Serial.printf("[ENG-PUSH] em=0x%03X ver=%u cmdMask=0x%02X\n", em, g_engStateVer, mgrCommandedMask);
#endif
    meshBroadcastConfig(MESH_CFG_KIND_ENGINE, out, sizeof(out));
#endif
}

void bleGattMgrSyncNodeEngineState(uint8_t nodeReportedMask) {
#ifdef OUISPY_ROLE_MANAGER
    if (!meshIsEnabled()) return;
    uint8_t em = (uint8_t)(mgrCommandedMask & ~ENGINE_BITMASK(ENGINE_PCAP));
    if ((uint8_t)(nodeReportedMask & ~ENGINE_BITMASK(ENGINE_PCAP)) == em) return;
    uint8_t emExt = (uint8_t)(mgrCommandedExt() & ~(ENGINE_BITMASK(ENGINE_BLESNIFF) >> 8));
    uint8_t out[4] = { em, (uint8_t)(g_engStateVer & 0xFF), (uint8_t)(g_engStateVer >> 8), emExt };
    meshBroadcastConfig(MESH_CFG_KIND_ENGINE, out, sizeof(out));
#else
    (void)nodeReportedMask;
#endif
}

#ifdef OUISPY_ROLE_MANAGER
static void mgrDropWigleForOffline(void) {
    mgrCommandedMask &= (uint8_t)~ENGINE_BITMASK(ENGINE_WARDRIVE);
    mgrCommandedStates[ENGINE_WARDRIVE] = (uint8_t)ESTATE_DISABLED;
    engineDisable(ENGINE_WARDRIVE);
    meshMarkNodesEngine((uint8_t)ENGINE_WARDRIVE, false);
    if (meshIsEnabled()) meshBroadcastCommand(0x00, ENGINE_WARDRIVE, nullptr, 0);
}

static void mgrReconcileDropWigle(void) {
    if (mgrCommandedMask & ENGINE_BITMASK(ENGINE_WARDRIVE)) return;
    MeshLiveNode live[MESH_LIVE_NODES_MAX];
    size_t total = meshGetLiveNodes(live, MESH_LIVE_NODES_MAX, MESH_NODE_TIMEOUT_MS);
    bool anyWigle = false;
    for (size_t i = 0; i < total; i++) {
        if (live[i].role == MESH_ROLE_MANAGER) continue;
        if (live[i].active_engines & ENGINE_BITMASK(ENGINE_WARDRIVE)) { anyWigle = true; break; }
    }
    if (!anyWigle) return;
    meshBroadcastCommand(0x00, ENGINE_WARDRIVE, nullptr, 0);
    Serial.println("[MGR] reconcile: node still running wigle while uncommanded — re-disabling");
}

void bleGattMgrPersistOfflineTick(void) {
    if (!offlineScanEnabled) return;
    detectorExtPersist();
    static uint8_t lastMask = 0xFF;
    static uint8_t lastFilt[512];
    static size_t lastFiltLen = 0;
    uint8_t m = mgrCommandedMask;
    int fc = detectorFilterCount();
    uint8_t fb[512];
    size_t fn = detectorSerialize(fb, sizeof(fb));
    if (m == lastMask && fn == lastFiltLen && memcmp(fb, lastFilt, fn) == 0) return;
    Preferences po;
    po.begin("ouispy-off", false);
    po.putUChar("mgr_mask", m);
    po.putBytes("mgr_filt", fb, fn);
    po.end();
    lastMask = m;
    memcpy(lastFilt, fb, fn);
    lastFiltLen = fn;
    Serial.printf("[OFFLINE-MGR] persisted mask=0x%02X filt=%d\n", m, fc);
}

void bleGattMgrRestoreOffline(void) {
    if (!offlineScanEnabled) return;
    Preferences po;
    po.begin("ouispy-off", true);
    uint8_t savedMask = po.getUChar("mgr_mask", 0);
    uint8_t fb[512];
    size_t fn = po.getBytes("mgr_filt", fb, sizeof(fb));
    po.end();
    if (fn > 0) detectorSetFilters(fb, fn);
    detectorExtRestore();
    savedMask &= (uint8_t)~ENGINE_BITMASK(ENGINE_WARDRIVE);
    if (savedMask != 0) {
        mgrCommandedMask = savedMask;
        for (int i = 0; i < ENGINE_COUNT; i++) {
            mgrCommandedStates[i] = (savedMask & (1u << i)) ? (uint8_t)ESTATE_SCANNING
                                                            : (uint8_t)ESTATE_DISABLED;
            if ((savedMask & (1u << i)) && i != ENGINE_PCAP) meshMarkNodesEngine((uint8_t)i, true);
        }
        g_meshManagerActive = true;
        Serial.printf("[OFFLINE-MGR] restored mask=0x%02X filt=%uB — re-commanding nodes\n",
                      savedMask, (unsigned)fn);
    }
}

#ifdef OUISPY_MGR_DET_TEST
void bleGattMgrCommandDetectorTest(void) {
    uint8_t f[8] = {1, 6, 0xC0, 0xFF, 0xEE, 0x00, 0x00, 0x01};
    detectorSetFilters(f, sizeof(f));
    uint8_t db[MESH_IGNORELIST_MAX];
    size_t dn = detectorSerializeWire(db, sizeof(db));
    meshBroadcastDetectorList(db, dn);
    delay(120);
    mgrCommandedMask |= ENGINE_BITMASK(ENGINE_DETECTOR);
    mgrCommandedStates[ENGINE_DETECTOR] = (uint8_t)ESTATE_SCANNING;
    meshMarkNodesEngine((uint8_t)ENGINE_DETECTOR, true);
    meshBroadcastCommand(0x01, ENGINE_DETECTOR, nullptr, 0);
    Serial.println("[MGR-DET-TEST] pushed watchlist + commanded DETECTOR on nodes");
}
#endif

#ifdef OUISPY_WD_CYCLE_TEST
void bleGattWdCycleTick(void) {
    static uint32_t t = 0;
    static int cycle = 0, okc = 0, failc = 0;
    static bool driven = false, started = false;
    uint32_t now = millis();
    MeshLiveNode ln[8];
    size_t n = meshGetLiveNodes(ln, 8, 30000);
    if (!started) {
        if (n == 0 || now < 8000) return;
        started = true;
        t = now;
    }
    if (cycle >= 15) return;
    if (!driven) {
        if (now - t < 3000) return;
        driven = true;
        t = now;
        mgrCommandedMask |= ENGINE_BITMASK(ENGINE_WARDRIVE);
        mgrCommandedStates[ENGINE_WARDRIVE] = (uint8_t)ESTATE_SCANNING;
        mgrBroadcastWardriveSliced(mgrWardriveCfg, mgrWardriveCfgLen);
        delay(120);
        meshBroadcastCommand(0x01, ENGINE_WARDRIVE, nullptr, 0);
        Serial.printf("[WD-CYCLE] cycle %d: START wardrive -> nodes\n", cycle);
    } else {
        if (now - t < 5000) return;
        bool nodeWd = false;
        for (size_t i = 0; i < n; i++)
            if (ln[i].role == MESH_ROLE_NODE &&
                (ln[i].active_engines & ENGINE_BITMASK(ENGINE_WARDRIVE))) nodeWd = true;
        if (nodeWd) okc++; else failc++;
        Serial.printf("[WD-CYCLE] cycle %d: node wardrive=%s (ok=%d fail=%d)\n",
                      cycle, nodeWd ? "ON" : "OFF-FAIL", okc, failc);
        mgrCommandedMask &= (uint8_t)~ENGINE_BITMASK(ENGINE_WARDRIVE);
        mgrCommandedStates[ENGINE_WARDRIVE] = (uint8_t)ESTATE_DISABLED;
        meshBroadcastCommand(0x00, ENGINE_WARDRIVE, nullptr, 0);
        cycle++;
        driven = false;
        t = now;
        if (cycle >= 15)
            Serial.printf("[WD-CYCLE] === DONE: %d ok, %d fail of %d ===\n", okc, failc, cycle);
    }
}
#endif
#endif

#ifdef OUISPY_SPOOL_E2E
static void spoolE2ETask(void* arg) {
    (void)arg;
    vTaskDelay(pdMS_TO_TICKS(4000));
    Serial.println("\n[SPOOL-E2E] ===== STANDALONE NODE WARDRIVE + SPOOL E2E =====");
    bool pass = true;

    Serial.println("[REPRO] ===== A/B: wardrive LAST, phoneConnected false vs true =====");
    for (int phase = 0; phase < 2; phase++) {
        phoneConnected = (phase == 1);
        engineEnable(ENGINE_FLOCK_WIFI);
        engineEnable(ENGINE_FLOCK_BLE);
        engineEnable(ENGINE_SKYSPY);
        engineEnable(ENGINE_DETECTOR);
        vTaskDelay(pdMS_TO_TICKS(300));
        engineEnable(ENGINE_WARDRIVE);
        uint32_t h0 = wardriveGetHopCount();
        vTaskDelay(pdMS_TO_TICKS(8000));
        uint32_t h = wardriveGetHopCount() - h0;
        Serial.printf("[REPRO] phoneConnected=%d -> hops in 8s=%lu %s\n",
                      phase, (unsigned long)h, h > 5 ? "OK" : "STUCK");
        engineDisableAll();
        vTaskDelay(pdMS_TO_TICKS(1500));
    }
    phoneConnected = false;
    Serial.println("[REPRO] A/B done");
    vTaskDelay(pdMS_TO_TICKS(500));
    const uint8_t want = (uint8_t)(ENGINE_BITMASK(ENGINE_WARDRIVE) |
                                   ENGINE_BITMASK(ENGINE_FLOCK_BLE) |
                                   ENGINE_BITMASK(ENGINE_FLOCK_WIFI) |
                                   ENGINE_BITMASK(ENGINE_SKYSPY) |
                                   ENGINE_BITMASK(ENGINE_DETECTOR));

    const EngineId perEng[] = { ENGINE_WARDRIVE, ENGINE_FLOCK_WIFI, ENGINE_FLOCK_BLE,
                                ENGINE_SKYSPY, ENGINE_DETECTOR, ENGINE_FOXHUNTER };
    const char* perName[] = { "WIGLE", "FLOCK_WIFI", "FLOCK_BLE", "SKYSPY", "DETECTOR", "FOXHUNTER" };
    Serial.println("[SPOOL-E2E] P0: each engine enables/activates/disables standalone");
    for (size_t k = 0; k < sizeof(perEng) / sizeof(perEng[0]); k++) {
        EngineId id = perEng[k];
        engineEnable(id);
        vTaskDelay(pdMS_TO_TICKS(500));
        bool on = (engineGetActiveMask() & ENGINE_BITMASK(id)) != 0;
        engineDisable(id);
        vTaskDelay(pdMS_TO_TICKS(300));
        bool off = (engineGetActiveMask() & ENGINE_BITMASK(id)) == 0;
        Serial.printf("[SPOOL-E2E] P0 %-10s enable=%d disable=%d -> %s\n",
                      perName[k], on ? 1 : 0, off ? 1 : 0, (on && off) ? "PASS" : "FAIL");
        if (!(on && off)) { pass = false; }
    }

    Serial.println("[SPOOL-E2E] P1: enable ALL wardrive engines (wigle+flock+drone+detect)");
    engineEnable(ENGINE_WARDRIVE);
    engineEnable(ENGINE_FLOCK_BLE);
    engineEnable(ENGINE_FLOCK_WIFI);
    engineEnable(ENGINE_SKYSPY);
    engineEnable(ENGINE_DETECTOR);
    vTaskDelay(pdMS_TO_TICKS(600));
    uint8_t am = engineGetActiveMask();
    Serial.printf("[SPOOL-E2E] P1 active mask=0x%02X want=0x%02X\n", am, want);
    if ((am & want) != want) { pass = false; Serial.println("[SPOOL-E2E] P1 FAIL not all engines active"); }
    else Serial.println("[SPOOL-E2E] P1 PASS all wardrive engines scanning");

    uint32_t raw0 = g_engRawSeen;
    for (int t = 0; t < 4; t++) {
        vTaskDelay(pdMS_TO_TICKS(2000));
        Serial.printf("[SPOOL-E2E] P1 t=%ds raw frames+=%u\n", (t + 1) * 2, g_engRawSeen - raw0);
    }
    if (g_engRawSeen - raw0 == 0) { pass = false; Serial.println("[SPOOL-E2E] P1 FAIL radio captured 0 frames"); }
    else Serial.printf("[SPOOL-E2E] P1 PASS radio hot: %u frames in 8s\n", g_engRawSeen - raw0);

    Serial.println("[SPOOL-E2E] P2: phone GONE + offline ON -> spool via real capture hook");
    detSpoolClear();
    bool prevPhone = phoneConnected, prevOff = offlineScanEnabled;
    phoneConnected = false;
    offlineScanEnabled = true;
    DetectionEvent e; memset(&e, 0, sizeof(e));
    e.source_node_id[0] = '\0';
    for (int i = 0; i < 20; i++) { e.engine_id = ENGINE_FLOCK_BLE; e.mac[5] = (uint8_t)i;      e.timestamp_ms = 1000 + i; bleGattNotifyDetection(&e); }
    for (int i = 0; i < 10; i++) { e.engine_id = ENGINE_SKYSPY;    e.mac[5] = (uint8_t)(100 + i); e.timestamp_ms = 2000 + i; bleGattNotifyDetection(&e); }
    for (int i = 0; i < 15; i++) { e.engine_id = ENGINE_WARDRIVE;  e.mac[5] = (uint8_t)(200 + i); e.timestamp_ms = 3000 + i; bleGattNotifyDetection(&e); }
    uint16_t sc = detSpoolCount();
    Serial.printf("[SPOOL-E2E] P2 spooled=%u (want 30: 20 flock + 10 drone; 15 wigle MUST be excluded)\n", sc);
    if (sc != 30) { pass = false; Serial.printf("[SPOOL-E2E] P2 FAIL count %u != 30 (wigle leaked into spool, or drop)\n", sc); }
    else Serial.println("[SPOOL-E2E] P2 PASS 30 targeted spooled, wigle excluded from spool");

    Serial.println("[SPOOL-E2E] P3: phone BACK -> spool readable + drains");
    phoneConnected = true;
    DetectionEvent out; uint16_t hc; int readable = 0;
    uint16_t total = detSpoolCount();
    for (uint16_t i = 0; i < total; i++) if (detSpoolReadSlot(i, &out, &hc)) readable++;
    Serial.printf("[SPOOL-E2E] P3 readable slots=%d/%u\n", readable, total);
    if (readable != (int)total) { pass = false; Serial.println("[SPOOL-E2E] P3 FAIL not all slots readable for flush"); }
    else Serial.println("[SPOOL-E2E] P3 PASS every spooled slot readable");
    detSpoolClear();
    Serial.printf("[SPOOL-E2E] P3 after flush/clear count=%u\n", detSpoolCount());
    if (detSpoolCount() != 0) { pass = false; Serial.println("[SPOOL-E2E] P3 FAIL clear did not drain"); }

    phoneConnected = prevPhone;
    offlineScanEnabled = prevOff;

    Serial.println("[SPOOL-E2E] P4: disable ALL -> must STAY disabled (no self re-arm)");
    engineEnable(ENGINE_WARDRIVE);
    engineEnable(ENGINE_FLOCK_BLE);
    engineEnable(ENGINE_SKYSPY);
    engineEnable(ENGINE_DETECTOR);
    vTaskDelay(pdMS_TO_TICKS(500));
    engineDisableAll();
    uint8_t rearm = 0;
    for (int t = 0; t < 5; t++) {
        vTaskDelay(pdMS_TO_TICKS(1000));
        uint8_t m = (uint8_t)(engineGetActiveMask() & ~ENGINE_BITMASK(ENGINE_PCAP));
        rearm |= m;
        Serial.printf("[SPOOL-E2E] P4 t=%ds active mask=0x%02X\n", t + 1, m);
    }
    if (rearm != 0) { pass = false; Serial.printf("[SPOOL-E2E] P4 FAIL engines re-armed after disable-all: 0x%02X\n", rearm); }
    else Serial.println("[SPOOL-E2E] P4 PASS stayed disabled 5s (stop stays stopped)");

    Serial.printf("[SPOOL-E2E] ===== RESULT: %s =====\n", pass ? "PASS (P0..P4)" : "FAIL");
    vTaskDelete(NULL);
}

void bleGattSpoolE2EStart(void) {
#ifdef OUISPY_ROLE_MANAGER
    Serial.println("[SPOOL-E2E] SKIP — node-only test");
#else
    xTaskCreatePinnedToCore(spoolE2ETask, "spoole2e", 8192, NULL, 1, NULL, 1);
#endif
}
#endif

#ifdef OUISPY_WIGLE_OFFLINE_SELFTEST
void bleGattWigleOfflineSelfTest(void) {
#ifdef OUISPY_ROLE_MANAGER
    const uint8_t kept = (uint8_t)(ENGINE_BITMASK(ENGINE_FLOCK_BLE) |
                                   ENGINE_BITMASK(ENGINE_SKYSPY) |
                                   ENGINE_BITMASK(ENGINE_DETECTOR));
    mgrCommandedMask = (uint8_t)(ENGINE_BITMASK(ENGINE_WARDRIVE) | kept);
    for (int i = 0; i < ENGINE_COUNT; i++)
        mgrCommandedStates[i] = (mgrCommandedMask & (1u << i)) ? (uint8_t)ESTATE_SCANNING
                                                              : (uint8_t)ESTATE_DISABLED;
    Serial.printf("[WIGLE-OFFL] pre  mask=0x%02X (wardrive+flock+sky+det)\n", mgrCommandedMask);

    bool prevOffline = offlineScanEnabled;
    offlineScanEnabled = true;
    mgrDropWigleForOffline();
    offlineScanEnabled = prevOffline;

    bool ok = true;
    if (mgrCommandedMask & ENGINE_BITMASK(ENGINE_WARDRIVE)) {
        ok = false; Serial.println("[WIGLE-OFFL] FAIL wardrive still commanded");
    }
    if ((mgrCommandedMask & kept) != kept) {
        ok = false; Serial.println("[WIGLE-OFFL] FAIL targeted engine dropped");
    }
    if (mgrCommandedStates[ENGINE_WARDRIVE] != (uint8_t)ESTATE_DISABLED) {
        ok = false; Serial.println("[WIGLE-OFFL] FAIL wardrive state not DISABLED");
    }
    Serial.printf("[WIGLE-OFFL] post mask=0x%02X -> %s\n", mgrCommandedMask,
                  ok ? "PASS wigle dropped, targeted engines kept" : "FAIL");
#else
    Serial.println("[WIGLE-OFFL] SKIP — manager-only test");
#endif
}
#endif

#ifdef OUISPY_E2E_SMOKETEST
#ifdef OUISPY_ROLE_MANAGER
static int e2eReadNodeMask(void) {
    MeshLiveNode live[MESH_LIVE_NODES_MAX];
    size_t n = meshGetLiveNodes(live, MESH_LIVE_NODES_MAX, MESH_NODE_TIMEOUT_MS);
    for (size_t i = 0; i < n; i++)
        if (live[i].role != MESH_ROLE_MANAGER) return (int)live[i].active_engines;
    return -1;
}

static bool e2eNodesMatch(const char* ph, uint8_t want, uint8_t mustOff) {
    MeshLiveNode live[MESH_LIVE_NODES_MAX];
    size_t n = meshGetLiveNodes(live, MESH_LIVE_NODES_MAX, MESH_NODE_TIMEOUT_MS);
    int seen = 0;
    bool ok = true;
    for (size_t i = 0; i < n; i++) {
        if (live[i].role == MESH_ROLE_MANAGER) continue;
        uint8_t d = mgrNodeDenyMask(live[i].id);
        uint8_t w = (uint8_t)(want & ~d);
        uint8_t m = live[i].active_engines;
        bool nok = (m & w) == w && !(m & mustOff) && !(m & d & ~ENGINE_BITMASK(ENGINE_PCAP));
        Serial.printf("[E2E] %s node=%.4s mask=0x%02X deny=0x%02X want=0x%02X off=0x%02X %s\n",
                      ph, live[i].id, m, d, w, mustOff, nok ? "ok" : "MISS");
        ok = ok && nok;
        seen++;
    }
    return seen > 0 && ok;
}

static void e2eEnableEngine(uint8_t eng) {
    mgrCommandedMask |= (uint8_t)ENGINE_BITMASK(eng);
    mgrCommandedStates[eng] = (uint8_t)ESTATE_SCANNING;
    if (eng == ENGINE_WARDRIVE) {
        mgrBroadcastWardriveSliced(mgrWardriveCfg, mgrWardriveCfgLen);
    } else if (eng == ENGINE_DETECTOR || eng == ENGINE_SKYSPY ||
               eng == ENGINE_FLOCK_WIFI || eng == ENGINE_FLOCK_BLE) {
        mgrBroadcastNodeRadioConfig(eng);
    }
}

static void e2eSmokeTask(void* arg) {
    (void)arg;
    const uint8_t targeted = (uint8_t)(ENGINE_BITMASK(ENGINE_FLOCK_BLE) |
                                       ENGINE_BITMASK(ENGINE_FLOCK_WIFI) |
                                       ENGINE_BITMASK(ENGINE_SKYSPY) |
                                       ENGINE_BITMASK(ENGINE_DETECTOR));
    const uint8_t wbit = (uint8_t)ENGINE_BITMASK(ENGINE_WARDRIVE);
    Serial.println("\n[E2E] ===== END-TO-END SMOKETEST START =====");

    int waited = 0;
    while (e2eReadNodeMask() < 0 && waited < 30000) {
        vTaskDelay(pdMS_TO_TICKS(1000)); waited += 1000;
    }
    if (e2eReadNodeMask() < 0) {
        Serial.println("[E2E] FAIL no node joined within 30s");
        vTaskDelete(NULL); return;
    }
    Serial.printf("[E2E] node joined after %dms\n", waited);
    bool pass = true;

    const uint8_t ign[] = {2, 0, 0, 6, 0xAA, 0xBB, 0xCC, 0x11, 0x22, 0x33, 1, 0, 4, 't', 'e', 's', 't'};
    ignoreListSet(ign, sizeof(ign));
    uint8_t ib[256];
    size_t in = ignoreListSerialize(ib, sizeof(ib));
    meshBroadcastIgnoreList(ib, in);
    Serial.printf("[E2E] ignore list seeded + broadcast len=%u\n", (unsigned)in);

    Serial.println("[E2E] PHASE A: phone present -> enable flock+drone+detect+WIGLE on node");
    bool prevOffline = offlineScanEnabled;
    offlineScanEnabled = true;
    phoneConnected = true;
    vTaskDelay(pdMS_TO_TICKS(4000));
    e2eEnableEngine(ENGINE_DETECTOR);
    e2eEnableEngine(ENGINE_FLOCK_BLE);
    e2eEnableEngine(ENGINE_FLOCK_WIFI);
    e2eEnableEngine(ENGINE_SKYSPY);
    e2eEnableEngine(ENGINE_WARDRIVE);
    for (int t = 0; t < 15; t++) {
        vTaskDelay(pdMS_TO_TICKS(2000));
        if (e2eNodesMatch("A", (uint8_t)(targeted | wbit), 0)) break;
    }
    if (!e2eNodesMatch("A", (uint8_t)(targeted | wbit), 0)) {
        pass = false; Serial.println("[E2E] A FAIL not all engines started");
    } else Serial.println("[E2E] A PASS all engines incl wigle scanning on node");

    Serial.println("[E2E] PHASE B: phone gone + offline -> node must drop wigle locally");
    phoneConnected = false;
    mgrDropWigleForOffline();
    Serial.printf("[E2E] B mgrCommandedMask after drop=0x%02X\n", mgrCommandedMask);
    for (int t = 0; t < 15; t++) {
        vTaskDelay(pdMS_TO_TICKS(2000));
        Serial.printf("[E2E] B t=%ds mgrMask=0x%02X\n", (t + 1) * 2, mgrCommandedMask);
        if (e2eNodesMatch("B", targeted, wbit)) break;
    }
    if (!e2eNodesMatch("B", targeted, wbit)) {
        pass = false; Serial.println("[E2E] B FAIL wigle not dropped or targeted lost");
    } else Serial.println("[E2E] B PASS wigle dropped, flock+drone+detect kept");

    Serial.println("[E2E] PHASE C: phone back -> restart WIGLE on node");
    phoneConnected = true;
    vTaskDelay(pdMS_TO_TICKS(4000));
    e2eEnableEngine(ENGINE_WARDRIVE);
    for (int t = 0; t < 12; t++) {
        vTaskDelay(pdMS_TO_TICKS(2000));
        Serial.printf("[E2E] C t=%ds\n", (t + 1) * 2);
        if (e2eNodesMatch("C", (uint8_t)(targeted | wbit), 0)) break;
    }
    if (!e2eNodesMatch("C", (uint8_t)(targeted | wbit), 0)) {
        pass = false; Serial.println("[E2E] C FAIL wigle did not restart");
    } else Serial.println("[E2E] C PASS wigle restarted like before");
    offlineScanEnabled = prevOffline;
    phoneConnected = false;

    Serial.printf("[E2E] ===== SMOKETEST %s =====\n",
                  pass ? "PASS (A+B+C)" : "FAIL");
    vTaskDelete(NULL);
}
#endif

void bleGattE2ESmokeStart(void) {
#ifdef OUISPY_ROLE_MANAGER
    xTaskCreate(e2eSmokeTask, "e2e", 6144, NULL, 1, NULL);
#else
    Serial.println("[E2E] SKIP — manager-only test");
#endif
}
#endif

static bool bleAdvStart(void);

void bleGattReconcileEngines(void) {
#ifdef OUISPY_ROLE_MANAGER
    if (!phoneConnected) {
        NimBLEAdvertising* adv = NimBLEDevice::getAdvertising();
        if (adv && !adv->isAdvertising() && bleAdvStart()) {
            Serial.println("[MGR] advertising was DOWN — restarted (watchdog)");
        }
    }
    if (mgrPhoneGoneMs != 0 && !phoneConnected && !mgrTornDown &&
        (millis() - mgrPhoneGoneMs) > MGR_PHONE_GRACE_MS) {
        if (offlineScanEnabled) {
            mgrPhoneGoneMs = 0;
        } else {
            mgrTornDown = true;
            g_meshManagerActive = false;
            mgrCommandedMask = 0;
            for (int i = 0; i < ENGINE_COUNT; i++) {
                mgrCommandedStates[i] = (uint8_t)ESTATE_DISABLED;
                if (i != ENGINE_PCAP) meshMarkNodesEngine((uint8_t)i, false);
            }
            if (meshIsEnabled()) meshBroadcastCommand(0x0F, 0, nullptr, 0);
            Serial.println("[BLE] App gone (grace expired) — DISABLE_ALL + manager demoted (nodes will self-idle)");
        }
    }
    if (!meshIsEnabled()) return;
    mgrPushEngineDeny();
    mgrPushEngineState();
    mgrReconcileDropWigle();
#endif
}

#ifndef OUISPY_ROLE_MANAGER
#define WD_AWAY_FIX_MAX_AGE_MS 3000UL
#define WD_AWAY_FIX_LOST_MS 60000UL
extern bool hwGpsActive(void);
extern bool hwGpsUtc(uint32_t* epochOut);
static bool s_wdAwayKept = false;

static void nodePhoneDisconnected(void) {
    nodePhoneGoneMs = millis();
    if (offlineScanEnabled) {
        s_wdAwayKept = hwGpsActive() && !meshManagerJoined();
        if (s_wdAwayKept) {
            Serial.println("[BLE] Phone disconnected — offline scan, board GPS fix, wardrive logs to flash");
        } else {
            engineDisable(ENGINE_WARDRIVE);
            Serial.println("[BLE] Phone disconnected — offline scan, wigle off, targeted engines kept");
        }
    } else {
        Serial.println("[BLE] Phone disconnected — teardown deferred (grace)");
    }
}
void bleGattNodeGraceTick(void) {
    if (s_wdAwayKept && !phoneConnected &&
        (!hwGpsActive() || millis() - currentGps.timestamp_ms > WD_AWAY_FIX_LOST_MS)) {
        s_wdAwayKept = false;
        engineDisable(ENGINE_WARDRIVE);
        Serial.println("[BLE] board GPS lost while phone away — wardrive off");
    }
    if (!phoneConnected) {
        NimBLEAdvertising* adv = NimBLEDevice::getAdvertising();
        if (adv && !adv->isAdvertising() && bleAdvStart()) {
            Serial.println("[NODE] advertising was DOWN — restarted (watchdog)");
        }
    }
    if (nodePhoneGoneMs != 0 && !phoneConnected &&
        (millis() - nodePhoneGoneMs) > NODE_PHONE_GRACE_MS) {
        if (!offlineScanEnabled) {
            engineDisableNonLocal();
            Serial.println("[BLE] phone gone (grace expired) — node engines off");
        }
        nodePhoneGoneMs = 0;
    }
}
#else
void bleGattNodeGraceTick(void) {}
#endif

static void phoneLinkUp(void) {
    phoneConnected = true;
#ifdef OUISPY_ROLE_MANAGER
    mgrPhoneGoneMs = 0;
    mgrTornDown = false;
    g_meshManagerActive = true;
#else
    nodePhoneGoneMs = 0;
    s_wdAwayKept = false;
#endif
}

static void phoneLinkGone(void) {
    phoneConnected = false;
    hwAlertsSuppressed = false;
#ifdef OUISPY_ROLE_MANAGER
    mgrPhoneGoneMs = millis();
    if (offlineScanEnabled) {
        mgrDropWigleForOffline();
        Serial.println("[BLE] Phone disconnected (manager) — offline scan, wigle dropped fleet-wide, targeted engines kept");
    } else {
        Serial.println("[BLE] Phone disconnected (manager) — teardown deferred (grace)");
    }
#else
    nodePhoneDisconnected();
#endif
}

void bleGattUsbLinkChanged(bool up) {
    usbPhoneUp = up;
    if (up) {
        phoneLinkUp();
        return;
    }
    if (pServer != nullptr && pServer->getConnectedCount() > 0) return;
    phoneLinkGone();
}

#define BLE_UNPAIRED_DROP_MS 60000
#define BLE_MAX_PEERS 4
#define BLE_PAIR_WINDOW_MS 120000UL
#define BLE_RPA_MIN_S 300
#define BLE_RPA_MAX_S 890

struct BlePeer {
    uint16_t handle;
    uint32_t sinceMs;
    bool authed;
    bool shortTimeout;
    bool paired;
    bool paramsRetried;
    bool paramsDeferred;
};
static BlePeer s_peers[BLE_MAX_PEERS];
static uint8_t s_irk[16];
static bool s_irkReady = false;
#define BLE_PIN_DEFAULT 123456UL
static uint32_t s_blePin = BLE_PIN_DEFAULT;

static bool blePinValid(uint32_t pin) { return pin >= 100000UL && pin <= 999999UL; }

static void bleStableBtIdentity(void) {
#if ESP_IDF_VERSION >= ESP_IDF_VERSION_VAL(5, 0, 0)
    uint8_t m[6];
    Preferences p;
    p.begin("ouispy-ble", false);
    size_t n = p.getBytes("btmac", m, sizeof(m));
    if (n != sizeof(m)) {
        esp_fill_random(m, sizeof(m));
        m[0] = (uint8_t)((m[0] & 0xFE) | 0x02);
        p.putBytes("btmac", m, sizeof(m));
    }
    p.end();
    esp_err_t e = esp_iface_mac_addr_set(m, ESP_MAC_BT);
    Serial.printf("[BLE] stable BT identity: %s\n", e == ESP_OK ? "ok" : esp_err_to_name(e));
#endif
}

static bool bleUseStableAddress(void) {
    uint8_t a[6];
    Preferences p;
    p.begin("ouispy-ble", false);
    size_t n = p.getBytes("addr", a, sizeof(a));
    bool valid = n == sizeof(a) && (a[5] & 0xC0) == 0xC0;
    if (!valid) {
        esp_fill_random(a, sizeof(a));
        a[5] |= 0xC0;
        p.putBytes("addr", a, sizeof(a));
    }
    p.end();
    return NimBLEDevice::setOwnAddr(a) && NimBLEDevice::setOwnAddrType(BLE_OWN_ADDR_RANDOM);
}

static void bleSecLoadKeys(void) {
    Preferences p;
    p.begin("ouispy-ble", false);
    if (p.getBytes("irk", s_irk, sizeof(s_irk)) != sizeof(s_irk)) {
        esp_fill_random(s_irk, sizeof(s_irk));
        p.putBytes("irk", s_irk, sizeof(s_irk));
    }
    uint32_t pin = p.getUInt("pin", BLE_PIN_DEFAULT);
    s_blePin = blePinValid(pin) ? pin : BLE_PIN_DEFAULT;
    p.end();
    s_irkReady = true;
}

#if MYNEWT_VAL(BLE_HOST_BASED_PRIVACY)
static void bleSeedHostIrk(void) {
    uint8_t mac[6];
    if (!s_irkReady || esp_read_mac(mac, ESP_MAC_BT) != ESP_OK) return;
    struct ble_store_value_local_irk v = {};
    v.addr.type = BLE_ADDR_PUBLIC;
    for (int i = 0; i < 6; i++) v.addr.val[i] = mac[5 - i];
    memcpy(v.irk, s_irk, sizeof(s_irk));
    Preferences p;
    p.begin("nimble_bond", false);
    p.putBytes("local_irk_1", &v, sizeof(v));
    p.end();
}
#else
static int bleSecGenKey(uint8_t key, struct ble_store_gen_key* gen, uint16_t) {
    if (key != BLE_STORE_GEN_KEY_IRK || !s_irkReady) return -1;
    memcpy(gen->irk, s_irk, sizeof(s_irk));
    return 0;
}
#endif

#if OUISPY_BLE_SECURE
static bool s_pairWindow = true;
static uint32_t s_pairWindowEndMs = 0;
static bool s_advOpen = false;
static uint32_t s_pairTickMs = 0;
static uint32_t s_rpaNextMs = 0;
static char s_advName[24];

static bool blePairingOpenFor(int bonds, bool window, uint32_t now, uint32_t endMs) {
    return bonds == 0 || (window && (int32_t)(endMs - now) > 0);
}

static bool blePairingOpen(void) {
    return blePairingOpenFor(NimBLEDevice::getNumBonds(), s_pairWindow, millis(), s_pairWindowEndMs);
}

static uint16_t bleRpaPickTimeout(uint32_t r) {
    return (uint16_t)(BLE_RPA_MIN_S + r % (BLE_RPA_MAX_S - BLE_RPA_MIN_S + 1));
}

static void bleRpaReschedule(uint32_t now) {
    uint16_t s = bleRpaPickTimeout(esp_random());
    int rc = ble_hs_set_rpa_timeout(s);
    if (rc != 0) Serial.printf("[BLE] RPA timeout rc=%d\n", rc);
    s_rpaNextMs = now + s * 1000UL + 1000UL;
}

static void bleAdvApply(bool open) {
    NimBLEAdvertising* adv = NimBLEDevice::getAdvertising();
    bool was = adv->isAdvertising();
    if (was) adv->stop();
    adv->clearData();
    if (open) {
        adv->addServiceUUID(SVC_UUID);
        adv->enableScanResponse(true);
        adv->setName(s_advName);
        adv->setDiscoverableMode(BLE_GAP_DISC_MODE_GEN);
    } else {
        adv->enableScanResponse(false);
        adv->setDiscoverableMode(BLE_GAP_DISC_MODE_NON);
        int rc = ble_gap_adv_rsp_set_data(nullptr, 0);
        if (rc != 0) Serial.printf("[BLE] clear scan response rc=%d\n", rc);
    }
    s_advOpen = open;
    if (was) bleAdvStart();
}

#if MYNEWT_VAL(BLE_HOST_BASED_PRIVACY)
static bool bleOwnAddrIsRpa(void) {
    return (NimBLEDevice::getAddress().getBase()->val[5] & 0xC0) == 0x40;
}
#endif
#endif

static bool bleAdvStart(void) {
#if OUISPY_BLE_SECURE && MYNEWT_VAL(BLE_HOST_BASED_PRIVACY)
    if (!bleOwnAddrIsRpa()) return false;
#endif
    return NimBLEDevice::startAdvertising();
}

static BlePeer* blePeerFind(uint16_t h) {
    for (auto& pe : s_peers) if (pe.handle == h) return &pe;
    return nullptr;
}

static bool bleAnyAuthedPeer(void) {
    for (auto& pe : s_peers) if (pe.handle != BLE_HS_CONN_HANDLE_NONE && pe.authed) return true;
    return false;
}

void bleGattSecurityTick(void) {
#if OUISPY_BLE_SECURE
    if (!pServer) return;
    uint32_t now = millis();
    for (auto& pe : s_peers) {
        if (pe.handle == BLE_HS_CONN_HANDLE_NONE || pe.authed) continue;
        if (now - pe.sinceMs >= BLE_UNPAIRED_DROP_MS) {
            Serial.printf("[BLE] dropping unpaired peer handle=%u after %us\n",
                          (unsigned)pe.handle, (unsigned)(BLE_UNPAIRED_DROP_MS / 1000));
            pServer->disconnect(pe.handle);
            pe.sinceMs = now;
        }
    }
    if (now - s_pairTickMs < 1000UL) return;
    s_pairTickMs = now;
    bool open = blePairingOpen();
    if (open != s_advOpen) {
        bleAdvApply(open);
        Serial.printf("[BLE] pairing %s\n", open ? "open" : "closed");
    }
#if MYNEWT_VAL(BLE_HOST_BASED_PRIVACY)
    if (ble_hs_synced() && !bleOwnAddrIsRpa()) {
        ble_gap_preempt();
        bool ok = NimBLEDevice::setOwnAddrType(BLE_OWN_ADDR_RPA_RANDOM_DEFAULT) && bleOwnAddrIsRpa();
        ble_gap_preempt_done();
        Serial.printf("[BLE] own address was not an RPA, restored=%d\n", (int)ok);
    }
#endif
    if ((int32_t)(now - s_rpaNextMs) >= 0) bleRpaReschedule(now);
#endif
}

#if OUISPY_BLE_SECURE
using BleGapEventFn = int (*)(struct ble_gap_event*, void*);
BleGapEventFn bleServerGapHandler();
template <BleGapEventFn Fn>
struct BleServerGapAccess {
    friend BleGapEventFn bleServerGapHandler() { return Fn; }
};
template struct BleServerGapAccess<&NimBLEServer::handleGapEvent>;

static int bleConnGapGuard(struct ble_gap_event* event, void* arg) {
    if (event->type == BLE_GAP_EVENT_IDENTITY_RESOLVED) {
        struct ble_store_key_sec key = {};
        struct ble_store_value_sec old = {};
        key.peer_addr = event->identity_resolved.peer_id_addr;
        if (ble_store_read_peer_sec(&key, &old) == 0) {
            if (!blePairingOpen()) {
                Serial.println("[BLE] bond replace refused, pairing closed");
                if (pServer) pServer->disconnect(event->identity_resolved.conn_handle);
                return 0;
            }
            int rc = ble_store_util_delete_peer(&key.peer_addr);
            Serial.printf("[BLE] new pairing replaces stored bond rc=%d\n", rc);
        }
    }
    if (event->type == BLE_GAP_EVENT_CONN_UPDATE) {
        uint16_t h = event->conn_update.conn_handle;
        struct ble_gap_conn_desc desc = {};
        bool have = ble_gap_conn_find(h, &desc) == 0;
        Serial.printf("[BLE] conn params handle=%u status=0x%X interval=%u latency=%u timeout=%u\n",
                      (unsigned)h, (unsigned)event->conn_update.status,
                      have ? (unsigned)desc.conn_itvl : 0u, have ? (unsigned)desc.conn_latency : 0u,
                      have ? (unsigned)desc.supervision_timeout : 0u);
        BlePeer* pe = blePeerFind(h);
        int st = event->conn_update.status;
        if (pe && pServer) {
            if (st == BLE_HS_ERR_HCI_BASE + BLE_ERR_LMP_COLLISION) {
                if (!pe->paramsRetried) {
                    pe->paramsRetried = true;
                    pe->paramsDeferred = true;
                    Serial.printf("[BLE] conn params collided handle=%u, asking again after the peer's update\n",
                                  (unsigned)h);
                }
            } else if (st == 0 && pe->paramsDeferred) {
                pe->paramsDeferred = false;
                pServer->updateConnParams(h, 12, 24, 0, pe->shortTimeout ? 600 : 3000);
                Serial.printf("[BLE] conn params asked again handle=%u\n", (unsigned)h);
            } else if (st == BLE_HS_ERR_HCI_BASE + BLE_ERR_CONN_PARMS && !pe->shortTimeout) {
                pe->shortTimeout = true;
                pServer->updateConnParams(h, 12, 24, 0, 600);
                Serial.printf("[BLE] conn params rejected handle=%u, asking 6 s timeout\n", (unsigned)h);
            }
        }
    }
    if (event->type == BLE_GAP_EVENT_PASSKEY_ACTION) {
        BlePeer* pe = blePeerFind(event->passkey.conn_handle);
        if (pe) pe->paired = true;
    }
    if (event->type == BLE_GAP_EVENT_REPEAT_PAIRING && !blePairingOpen()) {
        Serial.println("[BLE] repeat pairing refused, pairing closed");
        if (pServer) pServer->disconnect(event->repeat_pairing.conn_handle);
        return BLE_GAP_REPEAT_PAIRING_IGNORE;
    }
    return bleServerGapHandler()(event, arg);
}
#endif

class ServerCallbacks : public NimBLEServerCallbacks {
#if OUISPY_BLE_SECURE
    void onConnect(NimBLEServer* server, NimBLEConnInfo& info) override {
        uint16_t h = info.getConnHandle();
        if (!blePairingOpen() && !NimBLEDevice::isBonded(info.getIdAddress())) {
            Serial.printf("[BLE] refused unbonded peer handle=%u, pairing closed\n", (unsigned)h);
            server->disconnect(h);
            return;
        }
        ble_gap_set_event_cb(h, bleConnGapGuard, NimBLEDevice::getAdvertising());
        BlePeer* slot = blePeerFind(BLE_HS_CONN_HANDLE_NONE);
        if (slot) { slot->handle = h; slot->sinceMs = millis(); slot->authed = false; slot->shortTimeout = false; slot->paired = false;
                    slot->paramsRetried = false; slot->paramsDeferred = false; }
        if (info.isEncrypted()) {
            if (slot) slot->authed = true;
            server->updateConnParams(h, 12, 24, 0, 3000);
            onConnect(server);
        }
        if (!bleAnyAuthedPeer()) bleAdvStart();
        Serial.printf("[BLE] peer connected handle=%u, awaiting pairing\n", (unsigned)h);
    }

    void onAuthenticationComplete(NimBLEConnInfo& info) override {
        uint16_t h = info.getConnHandle();
        BlePeer* pe = blePeerFind(h);
        if (!info.isEncrypted() || !info.isBonded()) {
            if (blePairingOpen()) {
                Serial.printf("[BLE] encryption failed handle=%u, pairing open: waiting for re-pair\n", (unsigned)h);
                return;
            }
            Serial.printf("[BLE] pairing failed or not bonded handle=%u, disconnecting\n", (unsigned)h);
            if (pServer) pServer->disconnect(h);
            return;
        }
        struct ble_store_key_sec key = {};
        struct ble_store_value_sec bond = {};
        key.peer_addr = *info.getIdAddress().getBase();
        int bondRc = ble_store_read_peer_sec(&key, &bond);
        if (bondRc != 0 || !bond.sc || !bond.authenticated || bond.key_size != 16) {
            Serial.printf("[BLE] refused bond handle=%u rc=%d sc=%d pin=%d key=%u\n", (unsigned)h, bondRc,
                          bondRc == 0 ? (int)bond.sc : -1, bondRc == 0 ? (int)bond.authenticated : -1,
                          bondRc == 0 ? (unsigned)bond.key_size : 0u);
            NimBLEDevice::deleteBond(info.getIdAddress());
            if (pServer) pServer->disconnect(h);
            return;
        }
        bool wasAuthed = pe && pe->authed;
        bool newPairing = pe && pe->paired;
        if (pe) pe->authed = true;
        Serial.printf("[BLE] peer authenticated handle=%u bonded=%d new_pairing=%d\n", (unsigned)h,
                      (int)info.isBonded(), (int)newPairing);
        if (!wasAuthed && pServer) pServer->updateConnParams(h, 12, 24, 0, 3000);
        NimBLEDevice::stopAdvertising();
        if (newPairing) s_pairWindow = false;
        bleAdvApply(blePairingOpen());
        if (!wasAuthed && pServer) onConnect(pServer);
    }

    void onDisconnect(NimBLEServer* server, NimBLEConnInfo& info, int reason) override {
        BlePeer* pe = blePeerFind(info.getConnHandle());
        bool wasAuthed = pe && pe->authed;
        Serial.printf("[BLE] peer disconnected handle=%u reason=0x%03X authed=%d\n",
                      (unsigned)info.getConnHandle(), (unsigned)reason, (int)wasAuthed);
        if (pe) { pe->handle = BLE_HS_CONN_HANDLE_NONE; pe->authed = false; }
        if (wasAuthed && !bleAnyAuthedPeer()) onDisconnect(server);
        else bleAdvStart();
    }
#endif

    void onConnect(NimBLEServer* server) override {
        phoneLinkUp();
        bleScanStop(false);

#if !OUISPY_BLE_SECURE
        uint16_t connHandle = server->getPeerInfo(0).getConnHandle();
        server->updateConnParams(connHandle, 12, 24, 0, 3000);
#endif
        Serial.println("[BLE] Phone connected, requested fast conn params");
#if defined(OUISPY_XIAO_C5) || defined(OUISPY_TDONGLE_C5)
        {
            NimBLEConnInfo ci = server->getPeerInfo(0);
            Serial.printf("[BLET] connected t=%ums interval=%u latency=%u timeout=%u mtu=%u\n",
                          (unsigned)millis(), (unsigned)ci.getConnInterval(),
                          (unsigned)ci.getConnLatency(), (unsigned)ci.getConnTimeout(),
                          (unsigned)server->getPeerMTU(ci.getConnHandle()));
        }
#endif
    }

    void onDisconnect(NimBLEServer* server) override {
#if defined(OUISPY_XIAO_C5) || defined(OUISPY_TDONGLE_C5)
        Serial.printf("[BLET] disconnected t=%ums\n", (unsigned)millis());
#endif
        if (!usbPhoneUp) phoneLinkGone();
        bleAdvStart();
#if defined(OUISPY_XIAO_C5) || defined(OUISPY_TDONGLE_C5)
        Serial.printf("[BLET] advertising restarted t=%ums\n", (unsigned)millis());
#endif
    }
};

#ifdef OUISPY_ROLE_MANAGER
static void mgrCacheConfig(uint8_t kind, const uint8_t* data, size_t len);
#endif

// [available lo][active lo][state x ENGINE_COUNT][available ext][active ext]; ext covers engines 8+
#define ENGINE_STATUS_LEN (2 + ENGINE_COUNT + 2)

static void packEngineStatus(uint8_t* buf) {
#ifdef OUISPY_ROLE_MANAGER
    buf[0] = 0xFF;
    buf[1] = mgrCommandedMask;
    for (int i = 0; i < ENGINE_COUNT; i++) buf[2 + i] = mgrCommandedStates[i];
    buf[2 + ENGINE_COUNT] = (uint8_t)((1u << (ENGINE_COUNT - ENGINE_COUNT_V1)) - 1u);
    buf[3 + ENGINE_COUNT] = mgrCommandedExt();
#else
    buf[0] = engineGetAvailableMask();
    buf[1] = engineGetActiveMask();
    for (int i = 0; i < ENGINE_COUNT; i++) buf[2 + i] = (uint8_t)engineGetState((EngineId)i);
    buf[2 + ENGINE_COUNT] = engineGetAvailableMaskExt();
    buf[3 + ENGINE_COUNT] = engineGetActiveMaskExt();
#endif
}

class EngineControlCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        if (val.length() < 2) return;

        EngineCommand cmd;
        cmd.command = (uint8_t)val[0];
        cmd.engine_id = (uint8_t)val[1];
        cmd.payload_len = 0;

        if (val.length() > 2) {
            cmd.payload_len = (val.length() - 2 > 64) ? 64 : (val.length() - 2);
            memcpy(cmd.payload, val.data() + 2, cmd.payload_len);
        }

#ifndef OUISPY_ROLE_MANAGER
        bool targetOk = true;
        bool targetableEngine = (cmd.engine_id < ENGINE_COUNT)
                                 && kEngineTargetable[cmd.engine_id];
        if (targetableEngine &&
            (cmd.command == 0x01 || cmd.command == 0x00) &&
            cmd.payload_len >= MESH_NODE_ID_LEN) {
            const char* self = meshGetLocalNodeId();
            if (memcmp(cmd.payload, self, MESH_NODE_ID_LEN) != 0) {
                targetOk = false;
                Serial.printf("[BLE] eng=%u target=%.4s != self=%s — ignored\n",
                              cmd.engine_id, (const char*)cmd.payload, self);
            }
        }
        if (targetOk && engineCmdQueue != NULL) {
#ifdef OUISPY_NIMBLE2
            xQueueSend(engineCmdQueue, &cmd, pdMS_TO_TICKS(100));
#else
            xQueueSend(engineCmdQueue, &cmd, pdMS_TO_TICKS(10));
#endif
        }
#endif

        const char* cmdName = cmd.command == 0x01 ? "ENABLE"
                             : cmd.command == 0x00 ? "DISABLE"
                             : cmd.command == 0x0F ? "DISABLE_ALL"
                             : cmd.command == 0x10 ? "CONFIG"
                             : cmd.command == NODE_CTL_IDENTIFY ? "IDENTIFY"
                             : cmd.command == NODE_CTL_LOCATE ? "LOCATE"
                             : cmd.command == NODE_CTL_REBOOT ? "REBOOT"
                             : cmd.command == NODE_CTL_SETCHAN ? "SETCHAN"
                             : "OTHER";
        Serial.printf("[BLE] Engine command: %s engine %d\n", cmdName, cmd.engine_id);

#ifdef OUISPY_ROLE_MANAGER
        if (cmd.command == NODE_CTL_SETCHAN) {
            if (cmd.payload_len >= 1)
                meshChanRequest(cmd.payload[0], cmd.payload_len >= 2 && (cmd.payload[1] & 0x01) != 0);
            return;
        }
        if (cmd.command == 0x01 && cmd.engine_id < ENGINE_COUNT) {
            if (cmd.engine_id < ENGINE_COUNT_V1) mgrCommandedMask |= (1u << cmd.engine_id);
            mgrCommandedStates[cmd.engine_id] = (uint8_t)ESTATE_SCANNING;
            if (cmd.engine_id == ENGINE_PCAP) mgrPcapStartedMs = millis();
            if (cmd.engine_id != ENGINE_PCAP && cmd.engine_id != ENGINE_BLESNIFF) meshMarkNodesEngine(cmd.engine_id, true);
            if (cmd.engine_id == ENGINE_FLOCK_WIFI || cmd.engine_id == ENGINE_FLOCK_BLE ||
                cmd.engine_id == ENGINE_WARDRIVE)
                mgrApplyLocalRadio();
        } else if (cmd.command == 0x00 && cmd.engine_id < ENGINE_COUNT) {
            if (cmd.engine_id < ENGINE_COUNT_V1) mgrCommandedMask &= ~(1u << cmd.engine_id);
            mgrCommandedStates[cmd.engine_id] = (uint8_t)ESTATE_DISABLED;
            if (cmd.engine_id == ENGINE_PCAP) mgrPcapStartedMs = 0;
            if (cmd.engine_id != ENGINE_PCAP && cmd.engine_id != ENGINE_BLESNIFF) meshMarkNodesEngine(cmd.engine_id, false);
        } else if (cmd.command == 0x0F) {
            mgrCommandedMask = 0;
            for (int i = 0; i < ENGINE_COUNT; i++) {
                mgrCommandedStates[i] = (uint8_t)ESTATE_DISABLED;
                if (i != ENGINE_PCAP && i != ENGINE_BLESNIFF) meshMarkNodesEngine((uint8_t)i, false);
            }
            mgrPcapStartedMs = 0;
        }
        if (cmd.command == 0x10 && cmd.engine_id == ENGINE_PCAP && cmd.payload_len >= 2) {
            const uint8_t* p = cmd.payload;
            uint8_t plen = cmd.payload_len;
            if (plen >= 4 && p[0] == 0x01) {
                mgrPcapMode = p[1];
                mgrPcapChStart = p[2];
                mgrPcapChEnd = p[3];
            } else if (p[0] == 0x10 && plen >= 2) {
                mgrAutoPcapEnabled = (p[1] != 0) ? 1 : 0;
                mgrAutoPcapSave();
            } else if (p[0] == 0x11 && plen >= 3) {
                mgrAutoPcapDurationSec = (uint16_t)(p[1] | (p[2] << 8));
                mgrAutoPcapSave();
            } else if (p[0] == 0x12 && plen >= 3) {
                mgrAutoPcapCooldownSec = (uint16_t)(p[1] | (p[2] << 8));
                mgrAutoPcapSave();
            }
            if (p[0] == 0x10 || p[0] == 0x11 || p[0] == 0x12) {
                mgrAutoPcapSyncToNodes();
            }
        }
        if (cmd.command == ENGINE_CTRL_WIFI_BAND) {
            uint8_t bm = (cmd.payload_len >= 1) ? cmd.payload[0] : 0x03;
            mgrCacheConfig(MESH_CFG_KIND_WIFIBAND, &bm, 1);
            if (meshIsEnabled()) meshBroadcastConfig(MESH_CFG_KIND_WIFIBAND, &bm, 1);
        }
        if (cmd.engine_id == ENGINE_WARDRIVE && cmd.command == 0x10) {
            if (cmd.payload_len >= 11) {
                mgrWardriveCfgLen = cmd.payload_len > sizeof(mgrWardriveCfg)
                                      ? sizeof(mgrWardriveCfg) : cmd.payload_len;
                memcpy(mgrWardriveCfg, cmd.payload, mgrWardriveCfgLen);
            } else if (cmd.payload_len >= 1) {
                mgrWardriveCfg[0] = cmd.payload[0] & (WARDRIVE_RADIO_WIFI | WARDRIVE_RADIO_BLE | WARDRIVE_RADIO_802154);
                if (mgrWardriveCfg[0] == 0) mgrWardriveCfg[0] = 0x03;
            }
        }
        if (meshIsEnabled()) {
            if (cmd.engine_id == ENGINE_WARDRIVE &&
                (cmd.command == 0x10 || cmd.command == 0x01)) {
                mgrBroadcastWardriveSliced(mgrWardriveCfg, mgrWardriveCfgLen);
            } else if (cmd.command == 0x01 || cmd.command == 0x00) {
                if (cmd.command == 0x01 &&
                    (cmd.engine_id == ENGINE_DETECTOR ||
                     cmd.engine_id == ENGINE_SKYSPY ||
                     cmd.engine_id == ENGINE_FLOCK_WIFI ||
                     cmd.engine_id == ENGINE_FLOCK_BLE)) {
                    mgrBroadcastNodeRadioConfig(cmd.engine_id);
                }
            } else {
                meshBroadcastCommand(cmd.command, cmd.engine_id,
                    cmd.payload_len > 0 ? cmd.payload : nullptr,
                    cmd.payload_len);
            }
        }
        bleGattNotifyEngineState();
        if (cmd.engine_id == ENGINE_PCAP || cmd.command == 0x0F) {
            bleGattNotifyPcapStats();
        }
#endif
    }

    void onRead(NimBLECharacteristic* chr) override {
        uint8_t buf[ENGINE_STATUS_LEN];
        packEngineStatus(buf);
        chr->setValue(buf, ENGINE_STATUS_LEN);
    }
};

extern bool hwGpsActive(void);

class GpsReceiveCallbacks : public NimBLECharacteristicCallbacks {
    void onRead(NimBLECharacteristic* chr) override {
        uint8_t buf[1 + sizeof(GpsData)];
        buf[0] = hwGpsActive() ? 1 : 0;
        memcpy(buf + 1, (const void*)&currentGps, sizeof(GpsData));
        chr->setValue(buf, sizeof(buf));
    }

    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        if (val.length() < sizeof(GpsData)) return;

        GpsData gps;
        memcpy(&gps, val.data(), sizeof(GpsData));
        if (!hwGpsActive()) {
            memcpy((void*)&currentGps, &gps, sizeof(GpsData));
            gpsValid = true;
        }

        if (val.length() > sizeof(GpsData)) {
            hwAlertsSuppressed = ((const uint8_t*)val.data())[sizeof(GpsData)] != 0;
        }
    }
};

void radioPolicyApply(uint8_t policy) {
    wifiSetActiveProbe((policy & RADIO_POL_ACTIVE_PROBE) != 0);
    bleCoexSetPassiveOnly((policy & RADIO_POL_PASSIVE_BLE) != 0);
    Serial.printf("[CFG] Radio policy: probe=%s ble=%s\n",
                  (policy & RADIO_POL_ACTIVE_PROBE) ? "active" : "passive",
                  (policy & RADIO_POL_PASSIVE_BLE) ? "passive" : "active");
}

void hardwareConfigApply(const uint8_t* data, size_t len) {
    if (len < 3) return;
    static uint8_t lastCfg[8]; static size_t lastCfgLen = 0; static bool haveCfg = false;
    if (haveCfg && len == lastCfgLen && len <= sizeof(lastCfg) && memcmp(lastCfg, data, len) == 0) return;
    if (len <= sizeof(lastCfg)) { memcpy(lastCfg, data, len); lastCfgLen = len; haveCfg = true; }
#ifdef OUISPY_NO_BUZZER
    bool buzzer = false;
#else
    bool buzzer = data[0] != 0;
#endif
    bool led = data[1] != 0;
    uint8_t brightness = data[2];
    uint8_t buzzerVol = (len >= 4) ? data[3] : 100;

    hwBuzzerEnabled = buzzer;
    hwBuzzerVolume = buzzerVol;
    hwLedEnabled = led;
    hwNeopixelBrightness = brightness;

    Preferences p;
    p.begin("ouispy-hw", false);
    p.putBool("buzzer", buzzer);
    p.putUChar("bz_vol", buzzerVol);
    p.putBool("led", led);
    p.putUChar("neo_brt", brightness);
    if (len >= 5) {
        bool flockExt = data[4] != 0;
        p.putBool("flock_ext", flockExt);
        flockSetExtendedOui(flockExt);
    }
    if (len >= 6) {
        offlineScanEnabled = data[5] != 0;
        p.putBool("offl_scan", offlineScanEnabled);
    }
    if (len >= 8) {
        p.putUChar("radio_pol", data[7]);
        radioPolicyApply(data[7]);
    }
    p.end();
    if (len >= 7) flockSetAllowOuiOnly(data[6] != 0);

    Serial.printf("[CFG] Hardware: buzzer=%d vol=%d led=%d brightness=%d flock_ext=%d\n",
                  buzzer, buzzerVol, led, brightness, (int)flockGetExtendedOui());
}

void alertConfigApply(const uint8_t* data, size_t len) {
    if (len < 8) return;
    static uint8_t lastCfg[16]; static size_t lastCfgLen = 0; static bool haveCfg = false;
    if (haveCfg && len == lastCfgLen && len <= sizeof(lastCfg) && memcmp(lastCfg, data, len) == 0) return;
    if (len <= sizeof(lastCfg)) { memcpy(lastCfg, data, len); lastCfgLen = len; haveCfg = true; }
    uint16_t cooldown   = data[0] | (data[1] << 8);
    uint16_t heartbeat  = data[2] | (data[3] << 8);
    uint16_t rediscover = data[4] | (data[5] << 8);
    uint16_t hbActive   = data[6] | (data[7] << 8);

    Preferences p;
    p.begin("ouispy-alert", false);
    p.putUShort("cooldown", cooldown);
    p.putUShort("heartbeat", heartbeat);
    p.putUShort("rediscover", rediscover);
    p.putUShort("hb_active", hbActive);
    p.end();

    engineLoadAlertPrefs();

    Serial.printf("[CFG] Alert: cool=%d hb=%d redis=%d active=%d\n",
                  cooldown, heartbeat, rediscover, hbActive);
}

void autoPcapConfigApply(const uint8_t* data, size_t len) {
    if (len < 1) return;
    static uint8_t lastCfg[8]; static size_t lastCfgLen = 0; static bool haveCfg = false;
    if (haveCfg && len == lastCfgLen && len <= sizeof(lastCfg) && memcmp(lastCfg, data, len) == 0) return;
    if (len <= sizeof(lastCfg)) { memcpy(lastCfg, data, len); lastCfgLen = len; haveCfg = true; }
    uint16_t dur  = (len >= 3) ? (uint16_t)(data[1] | (data[2] << 8)) : 0;
    uint16_t cool = (len >= 5) ? (uint16_t)(data[3] | (data[4] << 8)) : 0;
    engineSetAutoPcap(data[0] != 0);
    if (len >= 3) engineSetAutoPcapDuration(dur);
    if (len >= 5) engineSetAutoPcapCooldown(cool);
    Serial.printf("[CFG] AutoPcap: en=%d dur=%us cool=%us\n", data[0], dur, cool);
}

#ifdef OUISPY_ROLE_MANAGER
static uint8_t mgrHwCfg[8]    = {0}; static uint8_t mgrHwCfgLen = 0;
static uint8_t mgrAlertCfg[8] = {0}; static uint8_t mgrAlertCfgLen = 0;
static uint8_t mgrApCfg[5]    = {0}; static uint8_t mgrApCfgLen = 0;
static uint8_t mgrFoxCfg[7]   = {0}; static uint8_t mgrFoxCfgLen = 0;
static uint8_t mgrSigCfg[2]   = {0}; static uint8_t mgrSigCfgLen = 0;
static uint8_t mgrBandCfg[1]  = {0}; static uint8_t mgrBandCfgLen = 0;

static void mgrCacheConfig(uint8_t kind, const uint8_t* data, size_t len) {
    if (kind == MESH_CFG_KIND_HW) {
        mgrHwCfgLen = len > sizeof(mgrHwCfg) ? sizeof(mgrHwCfg) : (uint8_t)len;
        memcpy(mgrHwCfg, data, mgrHwCfgLen);
    } else if (kind == MESH_CFG_KIND_ALERT) {
        mgrAlertCfgLen = len > sizeof(mgrAlertCfg) ? sizeof(mgrAlertCfg) : (uint8_t)len;
        memcpy(mgrAlertCfg, data, mgrAlertCfgLen);
    } else if (kind == MESH_CFG_KIND_AUTOPCAP) {
        mgrApCfgLen = len > sizeof(mgrApCfg) ? sizeof(mgrApCfg) : (uint8_t)len;
        memcpy(mgrApCfg, data, mgrApCfgLen);
    } else if (kind == MESH_CFG_KIND_FOXHUNTER) {
        mgrFoxCfgLen = len > sizeof(mgrFoxCfg) ? sizeof(mgrFoxCfg) : (uint8_t)len;
        memcpy(mgrFoxCfg, data, mgrFoxCfgLen);
    } else if (kind == MESH_CFG_KIND_SIGMASK) {
        mgrSigCfgLen = len > sizeof(mgrSigCfg) ? sizeof(mgrSigCfg) : (uint8_t)len;
        memcpy(mgrSigCfg, data, mgrSigCfgLen);
    } else if (kind == MESH_CFG_KIND_WIFIBAND) {
        mgrBandCfgLen = len > sizeof(mgrBandCfg) ? sizeof(mgrBandCfg) : (uint8_t)len;
        memcpy(mgrBandCfg, data, mgrBandCfgLen);
    }
}

static void mgrAutoPcapSyncToNodes(void) {
    uint8_t ap[5] = {
        (uint8_t)mgrAutoPcapEnabled,
        (uint8_t)(mgrAutoPcapDurationSec & 0xFF), (uint8_t)(mgrAutoPcapDurationSec >> 8),
        (uint8_t)(mgrAutoPcapCooldownSec & 0xFF), (uint8_t)(mgrAutoPcapCooldownSec >> 8)
    };
    mgrCacheConfig(MESH_CFG_KIND_AUTOPCAP, ap, sizeof(ap));
    if (meshIsEnabled()) meshBroadcastConfig(MESH_CFG_KIND_AUTOPCAP, ap, sizeof(ap));
}

void bleGattRebroadcastConfigs(void) {
    if (!meshIsEnabled()) return;
    if (mgrHwCfgLen)    meshBroadcastConfig(MESH_CFG_KIND_HW, mgrHwCfg, mgrHwCfgLen);
    if (mgrAlertCfgLen) meshBroadcastConfig(MESH_CFG_KIND_ALERT, mgrAlertCfg, mgrAlertCfgLen);
    if (mgrApCfgLen)    meshBroadcastConfig(MESH_CFG_KIND_AUTOPCAP, mgrApCfg, mgrApCfgLen);
    if (mgrFoxCfgLen)   meshBroadcastConfig(MESH_CFG_KIND_FOXHUNTER, mgrFoxCfg, mgrFoxCfgLen);
    if (mgrSigCfgLen)   meshBroadcastConfig(MESH_CFG_KIND_SIGMASK, mgrSigCfg, mgrSigCfgLen);
    if (mgrBandCfgLen)  meshBroadcastConfig(MESH_CFG_KIND_WIFIBAND, mgrBandCfg, mgrBandCfgLen);
    static uint8_t melIdx = 0;
    if (melodyCount()) {
        uint8_t op[6 + MELODY_MAX_NOTES * 3];
        if (melIdx >= melodyCount()) melIdx = 0;
        size_t l = melodyGetEntryOp(melIdx++, op);
        if (l) meshBroadcastConfig(MESH_CFG_KIND_MELODY, op, l);
    } else {
        uint8_t clr = MELODY_OP_CLEAR_ALL;
        meshBroadcastConfig(MESH_CFG_KIND_MELODY, &clr, 1);
    }

    uint8_t m = mgrCommandedMask;
    if (m & ENGINE_BITMASK(ENGINE_FLOCK_WIFI)) mgrBroadcastNodeRadioConfig(ENGINE_FLOCK_WIFI);
    if (m & ENGINE_BITMASK(ENGINE_FLOCK_BLE))  mgrBroadcastNodeRadioConfig(ENGINE_FLOCK_BLE);
    if (m & ENGINE_BITMASK(ENGINE_DETECTOR))   mgrBroadcastNodeRadioConfig(ENGINE_DETECTOR);
    if (m & ENGINE_BITMASK(ENGINE_SKYSPY))     mgrBroadcastNodeRadioConfig(ENGINE_SKYSPY);
    mgrApplyLocalRadio();
}

static void mgrLoadConfigCaches(void) {
    Preferences p;
    p.begin("ouispy-hw", true);
    uint8_t hw[8];
    hw[0] = p.getBool("buzzer", true) ? 1 : 0;
    hw[1] = p.getBool("led", true) ? 1 : 0;
    hw[2] = p.getUChar("neo_brt", 50);
    hw[3] = p.getUChar("bz_vol", 100);
    hw[4] = p.getBool("flock_ext", false) ? 1 : 0;
    hw[5] = p.getBool("offl_scan", false) ? 1 : 0;
    hw[7] = p.getUChar("radio_pol", 0);
    bool hwSet = p.isKey("buzzer");
    p.end();
    hw[6] = flockGetAllowOuiOnly() ? 1 : 0;
    if (hwSet) mgrCacheConfig(MESH_CFG_KIND_HW, hw, 8);

    Preferences q;
    q.begin("ouispy-alert", true);
    uint16_t cool = q.getUShort("cooldown", 5000);
    uint16_t hb   = q.getUShort("heartbeat", 30000);
    uint16_t rd   = q.getUShort("rediscover", 10000);
    uint16_t act  = q.getUShort("hb_active", 3000);
    bool alSet = q.isKey("cooldown");
    q.end();
    uint8_t al[8] = { (uint8_t)(cool & 0xFF), (uint8_t)(cool >> 8),
                      (uint8_t)(hb & 0xFF),   (uint8_t)(hb >> 8),
                      (uint8_t)(rd & 0xFF),   (uint8_t)(rd >> 8),
                      (uint8_t)(act & 0xFF),  (uint8_t)(act >> 8) };
    if (alSet) mgrCacheConfig(MESH_CFG_KIND_ALERT, al, 8);

    Preferences r;
    r.begin("ouispy-mgrap", true);
    bool apSet = r.isKey("en");
    r.end();
    uint8_t ap[5] = { (uint8_t)mgrAutoPcapEnabled,
                      (uint8_t)(mgrAutoPcapDurationSec & 0xFF), (uint8_t)(mgrAutoPcapDurationSec >> 8),
                      (uint8_t)(mgrAutoPcapCooldownSec & 0xFF),  (uint8_t)(mgrAutoPcapCooldownSec >> 8) };
    if (apSet) mgrCacheConfig(MESH_CFG_KIND_AUTOPCAP, ap, 5);
}
#endif

class HardwareConfigCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        hardwareConfigApply((const uint8_t*)val.data(), val.length());
#ifdef OUISPY_ROLE_MANAGER
        mgrCacheConfig(MESH_CFG_KIND_HW, (const uint8_t*)val.data(), val.length());
        if (meshIsEnabled())
            meshBroadcastConfig(MESH_CFG_KIND_HW, (const uint8_t*)val.data(), val.length());
#endif
    }

    void onRead(NimBLECharacteristic* chr) override {
        Preferences p;
        p.begin("ouispy-hw", true);
        uint8_t buf[8];
        buf[0] = p.getBool("buzzer", true) ? 1 : 0;
        buf[1] = p.getBool("led", true) ? 1 : 0;
        buf[2] = p.getUChar("neo_brt", 50);
        buf[3] = p.getUChar("bz_vol", 100);
        buf[4] = p.getBool("flock_ext", false) ? 1 : 0;
        buf[5] = p.getBool("offl_scan", false) ? 1 : 0;
        buf[7] = p.getUChar("radio_pol", 0);
        p.end();
        buf[6] = flockGetAllowOuiOnly() ? 1 : 0;
        chr->setValue(buf, 8);
    }
};

class AlertConfigCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        alertConfigApply((const uint8_t*)val.data(), val.length());
#ifdef OUISPY_ROLE_MANAGER
        mgrCacheConfig(MESH_CFG_KIND_ALERT, (const uint8_t*)val.data(), val.length());
        if (meshIsEnabled())
            meshBroadcastConfig(MESH_CFG_KIND_ALERT, (const uint8_t*)val.data(), val.length());
#endif
    }

    void onRead(NimBLECharacteristic* chr) override {
        Preferences p;
        p.begin("ouispy-alert", true);
        uint8_t buf[8];
        uint16_t cool = p.getUShort("cooldown", 5000);
        uint16_t hb   = p.getUShort("heartbeat", 30000);
        uint16_t redis = p.getUShort("rediscover", 10000);
        uint16_t active = p.getUShort("hb_active", 3000);
        p.end();

        buf[0] = cool & 0xFF; buf[1] = (cool >> 8) & 0xFF;
        buf[2] = hb & 0xFF;   buf[3] = (hb >> 8) & 0xFF;
        buf[4] = redis & 0xFF; buf[5] = (redis >> 8) & 0xFF;
        buf[6] = active & 0xFF; buf[7] = (active >> 8) & 0xFF;
        chr->setValue(buf, 8);
    }
};

extern void foxhunterSetTarget(const uint8_t* mac, uint8_t channel);

void foxhunterConfigApply(const uint8_t* data, size_t len) {
    if (len < 6) return;
    foxhunterSetTarget(data, len >= 7 ? data[6] : 0);
}

class IgnoreListCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        ignoreListSet((const uint8_t*)val.data(), val.length());
#ifdef OUISPY_ROLE_MANAGER
        if (meshIsEnabled()) meshBroadcastIgnoreList((const uint8_t*)val.data(), val.length());
#endif
        Serial.printf("[BLE] Ignore list write: %u bytes -> %u entries\n",
                      (unsigned)val.length(), ignoreListCount());
    }
};
static IgnoreListCallbacks ignoreListCb;

class MelodyCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        const uint8_t* d = (const uint8_t*)val.data();
        size_t len = val.length();
        if (len < 1) return;
        if (d[0] == MELODY_OP_PREVIEW) {
#ifndef OUISPY_ROLE_MANAGER
            melodyPreview(d + 1, len - 1);
#else
            if (meshIsEnabled()) meshBroadcastConfig(MESH_CFG_KIND_MELODY, d, len);
#endif
            return;
        }
        melodyApply(d, len);
#ifdef OUISPY_ROLE_MANAGER
        if (meshIsEnabled()) meshBroadcastConfig(MESH_CFG_KIND_MELODY, d, len);
#endif
        Serial.printf("[BLE] Melody op=%u -> %u assignments\n", d[0], melodyCount());
    }
};
static MelodyCallbacks melodyCb;

class NodeRadioCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
#ifdef OUISPY_ROLE_MANAGER
        std::string val = chr->getValue();
        const uint8_t* d = (const uint8_t*)val.data();
        if (mgrSetChanPlan(d, val.length())) {
            if ((mgrCommandedMask & ENGINE_BITMASK(ENGINE_WARDRIVE)) && meshIsEnabled())
                mgrBroadcastWardriveSliced(mgrWardriveCfg, mgrWardriveCfgLen);
            return;
        }
        mgrSetNodeRadioList(d, val.length());
#endif
    }
};
static NodeRadioCallbacks nodeRadioCb;

class DetectorConfigCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        if (val.length() < 1) return;
        const uint8_t* data = (const uint8_t*)val.data();
        uint8_t op = data[0];
        switch (op) {
            case 0x00:
                detectorClearFilters();
                break;
            case 0x01: {
                if (val.length() < 8) return;
                uint8_t prefixLen = data[1];
                const uint8_t* mac = &data[2];
                char desc[32] = {0};
                if (val.length() > 8) {
                    size_t dlen = val.length() - 8;
                    if (dlen > 31) dlen = 31;
                    memcpy(desc, &data[8], dlen);
                }
                detectorAddFilter(mac, prefixLen, desc);
                break;
            }
            case 0x02: {
                if (val.length() < 3) return;
                uint16_t uuid = data[1] | (data[2] << 8);
                char desc[32] = {0};
                if (val.length() > 3) {
                    size_t dlen = val.length() - 3;
                    if (dlen > 31) dlen = 31;
                    memcpy(desc, &data[3], dlen);
                }
                detectorAddUuidFilter(uuid, desc);
                break;
            }
            case 0x03:
                if (val.length() >= 2) {
                    uint16_t mask = data[1] | (val.length() >= 3 ? ((uint16_t)data[2] << 8) : 0);
                    detectorSetSigMask(mask);
                    Serial.printf("[BLE] Detector signatures mask=0x%03x\n", (unsigned)mask);
#ifdef OUISPY_ROLE_MANAGER
                    {
                        uint8_t sm[2] = { (uint8_t)(mask & 0xFF), (uint8_t)(mask >> 8) };
                        mgrCacheConfig(MESH_CFG_KIND_SIGMASK, sm, 2);
                        if (meshIsEnabled())
                            meshBroadcastConfig(MESH_CFG_KIND_SIGMASK, sm, 2);
                    }
#endif
                }
                break;
            case 0x04:
                if (val.length() >= 2) {
                    flockSetAllowOuiOnly(data[1] != 0);
                }
                break;
            case DETCFG_OP_RULE:
                if (val.length() < 3 || val.length() < 3u + data[2]) return;
                detectorAddRule(data[1], data + 3, data[2]);
                break;
            case DETCFG_OP_NODE_FILTER:
#ifdef OUISPY_ROLE_MANAGER
                if (val.length() >= 6 && val.length() - 6 <= MESH_FILTEROP_MAX && meshIsEnabled()) {
                    char target[MESH_NODE_ID_LEN] = {0};
                    if (data[2] != 0) memcpy(target, data + 2, MESH_NODE_ID_LEN - 1);
                    if (!meshStartNodeFilterOp(target, data[1], data + 6, val.length() - 6))
                        Serial.println("[BLE] node filter op not sent");
                }
#else
                Serial.println("[BLE] node filter op ignored: not a manager");
#endif
                return;
            default:
                Serial.printf("[BLE] DetectorConfig unknown op=0x%02x\n", op);
                break;
        }
#ifdef OUISPY_ROLE_MANAGER
        if (meshIsEnabled()) {
            uint8_t db[MESH_IGNORELIST_MAX];
            size_t dn = detectorSerializeWire(db, sizeof(db));
            meshBroadcastDetectorList(db, dn);
            mgrDetPushDueMs = millis() + 800;
            mgrDetPushPending = true;
        }
#endif
    }
};

class FoxhunterConfigCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        if (val.length() < 6) return;
        uint8_t channel = val.length() >= 7 ? (uint8_t)val[6] : 0;
        foxhunterSetTarget((const uint8_t*)val.data(), channel);
#ifdef OUISPY_ROLE_MANAGER
        mgrCacheConfig(MESH_CFG_KIND_FOXHUNTER, (const uint8_t*)val.data(), val.length());
        if (meshIsEnabled())
            meshBroadcastConfig(MESH_CFG_KIND_FOXHUNTER, (const uint8_t*)val.data(), val.length());
#endif
        Serial.printf("[BLE] Foxhunter target set via app (ch=%d)\n", channel);
    }
};

class UnipwnCommandCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        if (val.length() < 8) return;
        // Parse: target_mac[6] command_type[1] payload_len[1] payload[N]
        const uint8_t* data = (const uint8_t*)val.data();
        uint8_t cmdType = data[6];
        uint8_t payloadLen = data[7];
        Serial.printf("[BLE] UniPwn command: type=%d target=%02x:%02x:%02x:%02x:%02x:%02x payload=%d bytes\n",
                      cmdType, data[0], data[1], data[2], data[3], data[4], data[5], payloadLen);
    }
};

class MeshConfigCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        if (val.length() < 3) return;

        MeshConfig cfg = {};
        cfg.enabled = (uint8_t)val[0];
        cfg.encryption_enabled = (uint8_t)val[1];

        size_t offset = 2;
        if (cfg.encryption_enabled && val.length() >= offset + MESH_KEY_LEN) {
            memcpy(cfg.key, val.data() + offset, MESH_KEY_LEN);
            offset += MESH_KEY_LEN;
        } else if (cfg.encryption_enabled) {
            Serial.println("[BLE] Mesh config: encryption key too short");
            return;
        }

        if (val.length() > offset) {
            cfg.peer_count = (uint8_t)val[offset++];
            for (uint8_t i = 0; i < cfg.peer_count && i < MESH_MAX_PEERS; i++) {
                if (val.length() >= offset + 6) {
                    memcpy(cfg.peers[i], val.data() + offset, 6);
                    offset += 6;
                }
            }
        }

        if (cfg.enabled) {
            meshEnable(&cfg);
        } else {
            meshDisable();
        }

        Serial.printf("[BLE] Mesh config: enabled=%d enc=%d peers=%d\n",
                      cfg.enabled, cfg.encryption_enabled, cfg.peer_count);
    }

    void onRead(NimBLECharacteristic* chr) override {
        uint8_t buf[3];
        buf[0] = meshCurrentConfig.enabled;
        buf[1] = meshCurrentConfig.encryption_enabled;
        buf[2] = meshCurrentConfig.peer_count;
        chr->setValue(buf, 3);
    }
};

static volatile bool s_wdLogSending = false;

static void wdLogSendTask(void*) {
    uint32_t total = wdLogCount();
    uint32_t dropped = wdLogDropped();
    uint8_t buf[2 + sizeof(WdLogRecord)];
    buf[0] = SYS_OP_WD_LOG;
    buf[1] = WD_LOG_FRAME_HEADER;
    memcpy(buf + 2, &total, 4);
    memcpy(buf + 6, &dropped, 4);
    notifyChrExact(chrSystemControl, buf, 10);
    buf[1] = WD_LOG_FRAME_ROW;
    for (uint32_t i = 0; i < total && phoneConnected; i++) {
        WdLogRecord r;
        if (!wdLogRead(i, &r)) break;
        memcpy(buf + 2, &r, sizeof(r));
        notifyChrExact(chrSystemControl, buf, sizeof(buf));
        delay(8);
    }
    buf[1] = WD_LOG_FRAME_END;
    if (phoneConnected) notifyChrExact(chrSystemControl, buf, 2);
    s_wdLogSending = false;
    vTaskDelete(NULL);
}

static void wdLogStartSend(void) {
    if (s_wdLogSending || !chrSystemControl) return;
    s_wdLogSending = true;
    if (xTaskCreate(wdLogSendTask, "wd_log", 6144, nullptr, 1, nullptr) != pdPASS) {
        s_wdLogSending = false;
        Serial.println("[WDLOG] no heap for send task; log stays on the board");
    }
}

class DfuDataCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        if (val.empty()) return;
        otaOnDataWrite((const uint8_t*)val.data(), val.length());
    }
};

static void streamSpoolToPhone(void);
static volatile bool g_spoolFlushPending = false;

// System control opcodes
#define SYS_CMD_REBOOT            0x01
#define SYS_CMD_FACTORY_RESET     0x02
#define SYS_CMD_CONFIRM_OTA       0x03  // mark current image valid (cancels rollback)
#define SYS_CMD_OTA_VIA_WIFI      0x04
#define SYS_CMD_FLEET_OTA         0x05
#define SYS_CMD_WIFI_DISCONNECT   0x06
#define SYS_CMD_WIFI_WIPE         0x07
#define SYS_OP_FLEET_PROGRESS     0x08
#define SYS_CMD_FLEET_WIFI_OTA    0x0A  // push mgr WiFi creds + node URL to nodes
#define SYS_CMD_RING_TRACKER      0x0E
#define SYS_CMD_ENOW_HUB          0x0F

static void enowHubNotify(NimBLECharacteristic* chr, uint8_t refuse) {
    uint32_t r = enowHubRecordCount();
    uint8_t b[8] = { SYS_CMD_ENOW_HUB, (uint8_t)(enowHubActive() ? 1 : 0), enowHubNodeCount(), refuse,
                     (uint8_t)r, (uint8_t)(r >> 8), (uint8_t)(r >> 16), (uint8_t)(r >> 24) };
    notifyChrExact(chr, b, sizeof(b));
}

static void enowNodeOut(const uint8_t mac[6], int8_t rssi, uint8_t flags, uint32_t records, const char* name) {
    if (!chrSystemControl) return;
    uint8_t b[38];
    size_t n = name ? strnlen(name, 23) : 0;
    b[0] = SYS_OP_ENOW_NODE;
    memcpy(b + 1, mac, 6);
    b[7] = (uint8_t)rssi;
    b[8] = flags;
    b[9] = (uint8_t)records;
    b[10] = (uint8_t)(records >> 8);
    b[11] = (uint8_t)(records >> 16);
    b[12] = (uint8_t)(records >> 24);
    b[13] = (uint8_t)n;
    if (n) memcpy(b + 14, name, n);
    notifyChrExact(chrSystemControl, b, 14 + n);
}

static void enowFrameOut(const uint8_t src[6], const uint8_t dst[6], const uint8_t* body, uint16_t captured,
                         uint16_t total) {
    if (!chrSystemControl) return;
    uint8_t b[15 + 48];
    if (captured > 48) captured = 48;
    b[0] = SYS_OP_ENOW_FRAME;
    memcpy(b + 1, src, 6);
    memcpy(b + 7, dst, 6);
    b[13] = (uint8_t)total;
    b[14] = (uint8_t)(total >> 8);
    memcpy(b + 15, body, captured);
    notifyChrExact(chrSystemControl, b, 15 + captured);
}

static void trackerRingDone(const uint8_t mac[6], uint8_t status, uint8_t proto) {
    if (!chrSystemControl) return;
    uint8_t b[9] = { SYS_CMD_RING_TRACKER, status, proto, mac[0], mac[1], mac[2], mac[3], mac[4], mac[5] };
    notifyChr(chrSystemControl, b, sizeof(b));
}

#ifdef OUISPY_ROLE_MANAGER
static void fleetOtaNotify(uint8_t phase, uint8_t pct, uint8_t done, uint8_t seen) {
    if (!chrSystemControl) return;
    uint8_t b[6] = { SYS_OP_FLEET_PROGRESS, phase, pct, done, seen, 0 };
    notifyChr(chrSystemControl, b, sizeof(b));
}

static void fleetProgressCb(uint8_t phase, uint8_t pct, uint8_t done, uint8_t seen) {
    fleetOtaNotify(phase, pct, done, seen);
}
void bleGattStartFleetProgress(void) {
    meshOtaSetProgressCb(fleetProgressCb);
}

static void meshFwNodeCb(uint8_t ev, uint8_t idx, uint8_t count, const char* id, uint8_t aux, uint16_t recv, uint16_t total) {
    if (!chrSystemControl) return;
    uint8_t b[13] = { SYS_OP_MESH_FW, ev, idx, count, 0, 0, 0, 0, aux,
                      (uint8_t)recv, (uint8_t)(recv >> 8), (uint8_t)total, (uint8_t)(total >> 8) };
    memcpy(b + 4, id, 4);
    notifyChr(chrSystemControl, b, sizeof(b));
}

static void meshFwStatusNotify(void) {
    if (!chrSystemControl) return;
    uint32_t size = 0, crc = 0;
    bool staged = otaStagedImage(&size, &crc);
    uint8_t b[13] = { SYS_OP_MESH_FW, MESH_FW_EV_STAGED, (uint8_t)(staged ? 1 : 0),
                      (uint8_t)(meshOtaInitiatorRunning() ? 1 : 0),
                      (uint8_t)size, (uint8_t)(size >> 8), (uint8_t)(size >> 16), (uint8_t)(size >> 24), 0,
                      (uint8_t)crc, (uint8_t)(crc >> 8), (uint8_t)(crc >> 16), (uint8_t)(crc >> 24) };
    notifyChr(chrSystemControl, b, sizeof(b));
    uint8_t res[MESH_FW_MAX_TARGETS * 6];
    uint8_t n = meshFwRelayTakeResults(res, MESH_FW_MAX_TARGETS);
    if (n == 0) return;
    uint8_t ok = 0, bad = 0;
    for (uint8_t i = 0; i < n; i++) {
        char id[MESH_NODE_ID_LEN] = {};
        memcpy(id, res + i * 6, MESH_NODE_ID_LEN - 1);
        uint8_t code = res[i * 6 + 4];
        if (code == 0) {
            ok++;
            meshFwNodeCb(MESH_FW_EV_NODE_DONE, i, n, id, res[i * 6 + 5], 0, 0);
        } else {
            bad++;
            meshFwNodeCb(MESH_FW_EV_NODE_FAIL, i, n, id, code, 0, 0);
        }
    }
    meshFwNodeCb(MESH_FW_EV_RUN_END, n, n, "    ", ok, bad, 0);
    Serial.printf("[MESH-OTA-MGR] reported saved results ok=%u bad=%u\n", ok, bad);
}

static void meshFwCommand(const uint8_t* d, size_t len) {
    if (len < 1) return;
    if (d[0] == MESH_FW_SUB_STOP) { meshOtaStop(); return; }
    if (d[0] == MESH_FW_SUB_STATUS) { meshFwStatusNotify(); return; }
    if (d[0] != MESH_FW_SUB_SEND) return;
    uint8_t reason = MESH_FW_FAIL_ARGS;
    uint32_t size = 0, crc = 0;
    if (len >= 6 && d[5] > 0 && d[5] <= MESH_FW_MAX_TARGETS && len >= (size_t)6 + (size_t)d[5] * 4) {
        uint32_t ver = (uint32_t)d[1] | ((uint32_t)d[2] << 8) | ((uint32_t)d[3] << 16) | ((uint32_t)d[4] << 24);
        uint8_t n = d[5];
        if (!otaStagedImage(&size, &crc)) {
            reason = MESH_FW_FAIL_NO_IMAGE;
        } else {
#ifdef OUISPY_LOWRAM
            if (meshFwRelaySave(d + 6, n, size, crc, ver)) {
                meshFwNodeCb(MESH_FW_EV_RESTARTING, 0, n, "    ", 0, 0, 0);
                Serial.printf("[MESH-OTA-MGR] restarting to send to %u node(s) with Bluetooth off\n", n);
                static esp_timer_handle_t restartTimer = nullptr;
                if (!restartTimer) {
                    esp_timer_create_args_t args = {};
                    args.callback = [](void*) { esp_restart(); };
                    args.name = "mfw_restart";
                    esp_timer_create(&args, &restartTimer);
                }
                if (restartTimer && esp_timer_start_once(restartTimer, 800000) == ESP_OK) return;
                esp_restart();
            }
#else
            reason = meshOtaSendTargets(d + 6, n, size, crc, ver);
            if (reason == 0) return;
#endif
        }
    }
    meshFwNodeCb(MESH_FW_EV_RUN_END, 0, 0, "    ", reason, 0, 0);
}

static uint8_t g_fleetWifiBlob[MESH_WIFIOTA_MAX];
static size_t  g_fleetWifiBlobLen = 0;
static void fleetWifiOtaPushTask(void* arg) {
    (void)arg;
    for (int i = 0; i < 10; i++) {
        meshBroadcastWifiOta(g_fleetWifiBlob, g_fleetWifiBlobLen);
        vTaskDelay(pdMS_TO_TICKS(350));
    }
    vTaskDelete(NULL);
}
#endif

class SystemControlCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        if (val.empty()) return;
        uint8_t cmd = (uint8_t)val[0];

        bool magicOk = val.length() >= 3
                       && (uint8_t)val[1] == 0xC0
                       && (uint8_t)val[2] == 0xDE;

        switch (cmd) {
            case SYS_CMD_REBOOT:
                if (!magicOk) {
                    Serial.println("[SYS] Reboot rejected — missing magic");
                    return;
                }
                Serial.println("[SYS] Reboot requested via BLE");
                delay(200);
                esp_restart();
                break;

            case SYS_CMD_FACTORY_RESET:
                if (!magicOk) {
                    Serial.println("[SYS] Factory reset rejected — missing magic");
                    return;
                }
                Serial.println("[SYS] FACTORY RESET — erasing NVS and rebooting");
                NimBLEDevice::deleteAllBonds();
                nvs_flash_erase();
                nvs_flash_init();
                delay(200);
                esp_restart();
                break;

            case SYS_CMD_ENOW_HUB: {
                if (!magicOk || val.length() < 4) {
                    Serial.println("[SYS] ENOW hub command rejected");
                    return;
                }
                const uint8_t* d = (const uint8_t*)val.data();
                uint8_t op = d[3];
                uint8_t refuse = ENOW_HUB_OK;
                enowHubSetSinks(enowNodeOut, enowFrameOut);
                if ((op == 3 || op == 4) && val.length() < 10) {
                    refuse = ENOW_HUB_REFUSE_ARGS;
                } else if (op == 3) {
                    if (!enowHubPair(d + 4)) refuse = ENOW_HUB_REFUSE_ARGS;
                } else if (op == 4) {
                    enowHubForget(d + 4);
                } else if (op == 5) {
                    enowHubSetCapture(val.length() >= 5 && d[4] == 1);
                } else if (op == 1) {
                    size_t off = 4;
                    uint8_t plen = off < val.length() ? d[off++] : 0;
                    char pass[33] = {0};
                    if (plen > 32 || off + plen > val.length()) { refuse = ENOW_HUB_REFUSE_ARGS; }
                    else {
                        memcpy(pass, d + off, plen);
                        off += plen;
                        uint8_t ac = off < val.length() ? d[off++] : 0;
                        if (ac > ENOW_HUB_MAX_ALLOW || off + (size_t)ac * 6 > val.length()) refuse = ENOW_HUB_REFUSE_ARGS;
                        else refuse = enowHubStart(pass, d + off, ac);
                    }
                    memset(pass, 0, sizeof(pass));
                } else if (op == 0) {
                    enowHubStop();
                }
                enowHubNotify(chr, refuse);
                if (op != 0) enowHubListNodes();
                break;
            }

            case SYS_CMD_SET_BLE_PIN: {
                const uint8_t* d = (const uint8_t*)val.data();
                uint32_t pin = val.length() >= 7
                                   ? (uint32_t)d[3] | ((uint32_t)d[4] << 8) | ((uint32_t)d[5] << 16) | ((uint32_t)d[6] << 24)
                                   : 0;
                uint8_t status = 1;
                if (magicOk && blePinValid(pin)) {
                    Preferences p;
                    p.begin("ouispy-ble", false);
                    bool saved = p.putUInt("pin", pin) == sizeof(uint32_t);
                    p.end();
                    if (saved) {
                        s_blePin = pin;
                        NimBLEDevice::setSecurityPasskey(pin);
                        status = 0;
                    }
                }
                Serial.printf("[SYS] Bluetooth PIN change %s\n", status == 0 ? "saved" : "refused");
                uint8_t ack[2] = { SYS_CMD_SET_BLE_PIN, status };
                notifyChr(chr, ack, sizeof(ack));
                break;
            }

            case SYS_CMD_RING_TRACKER: {
                if (!magicOk || val.length() < 10) {
                    Serial.println("[SYS] Tracker ring rejected");
                    return;
                }
                const uint8_t* m = (const uint8_t*)val.data() + 3;
                uint8_t at = (uint8_t)val[9] ? BLE_ADDR_RANDOM : BLE_ADDR_PUBLIC;
                if (!trackerRingStart(m, at, trackerRingDone)) {
                    uint8_t busy[3] = { SYS_CMD_RING_TRACKER, TRACKER_RING_BUSY, 0xFF };
                    notifyChr(chr, busy, sizeof(busy));
                }
                break;
            }

            case SYS_CMD_CONFIRM_OTA: {
                esp_err_t err = esp_ota_mark_app_valid_cancel_rollback();
                Serial.printf("[SYS] OTA confirm: %s\n",
                              err == ESP_OK ? "OK" : esp_err_to_name(err));
                uint8_t ack = (err == ESP_OK) ? 0x00 : 0x01;
                notifyChr(chr, &ack, 1);
                break;
            }

            case SYS_CMD_OTA_VIA_WIFI: {
                if (!magicOk) {
                    Serial.println("[SYS] WiFi OTA rejected");
                    return;
                }
                if (val.length() < 4) return;
                std::string url(val.data() + 3, val.length() - 3);
                Serial.printf("[SYS] WiFi OTA: %s\n", url.c_str());
#ifdef OUISPY_ROLE_MANAGER
                if (wifiOtaSetPending(url.c_str())) {
                    Serial.println("[SYS] Manager: reboot into WiFi OTA mode (heap-constrained)");
                    delay(300);
                    esp_restart();
                }
#else
                Serial.println("[SYS] Node: in-place WiFi OTA, BLE stays up for progress");
                wifiOtaDispatch(url.c_str());
#endif
                break;
            }

            case SYS_CMD_FLEET_OTA: {
                if (!magicOk) { Serial.println("[SYS] Fleet OTA rejected"); return; }
                if (val.length() < 4) return;
                std::string url(val.data() + 3, val.length() - 3);
                Serial.printf("[SYS] Fleet OTA: %s\n", url.c_str());
#ifdef OUISPY_ROLE_MANAGER
                if (wifiOtaSetFleetPending(url.c_str())) {
                    Serial.println("[SYS] Reboot to stage node image (full heap), then relay");
                    delay(300);
                    esp_restart();
                }
#endif
                break;
            }

            case SYS_CMD_FLEET_WIFI_OTA: {
                if (!magicOk) { Serial.println("[SYS] Fleet WiFi OTA rejected"); return; }
                if (val.length() < 4) return;
                std::string url(val.data() + 3, val.length() - 3);
#ifdef OUISPY_ROLE_MANAGER
                char ssid[33] = {0}, pass[65] = {0};
                if (!wifiOtaLoadCreds(ssid, sizeof(ssid), pass, sizeof(pass))) {
                    Serial.println("[SYS] Fleet WiFi OTA: no manager WiFi creds saved");
                    uint8_t b[6] = { SYS_OP_FLEET_PROGRESS, 0x80, 0, 0, 0, 0 };
                    notifyChr(chr, b, sizeof(b));
                    return;
                }
                size_t sl = strlen(ssid), pl = strlen(pass), ul = url.length();
                if (sl > 32) sl = 32;
                if (pl > 64) pl = 64;
                if (1 + sl + 1 + pl + 1 + ul > MESH_WIFIOTA_MAX) {
                    Serial.println("[SYS] Fleet WiFi OTA: creds+url too large for mesh packet");
                    uint8_t b[6] = { SYS_OP_FLEET_PROGRESS, 0x81, 0, 0, 0, 0 };
                    notifyChr(chr, b, sizeof(b));
                    return;
                }
                size_t off = 0;
                g_fleetWifiBlob[off++] = (uint8_t)sl;
                memcpy(g_fleetWifiBlob + off, ssid, sl); off += sl;
                g_fleetWifiBlob[off++] = (uint8_t)pl;
                memcpy(g_fleetWifiBlob + off, pass, pl); off += pl;
                g_fleetWifiBlob[off++] = (uint8_t)ul;
                memcpy(g_fleetWifiBlob + off, url.data(), ul); off += ul;
                g_fleetWifiBlobLen = off;
                Serial.printf("[SYS] Fleet WiFi OTA: push creds(%s)+url to nodes (%u bytes)\n",
                              ssid, (unsigned)off);
                xTaskCreatePinnedToCore(fleetWifiOtaPushTask, "fleet_wifi", 3072, NULL, 1, NULL, 1);
                uint8_t b[6] = { SYS_OP_FLEET_PROGRESS, 2, 100, 0, 0, 0 };
                notifyChr(chr, b, sizeof(b));
#endif
                break;
            }

            case SYS_CMD_MESH_FW: {
                if (!magicOk || val.length() < 4) {
                    Serial.println("[SYS] Mesh firmware command rejected");
                    return;
                }
#ifdef OUISPY_ROLE_MANAGER
                meshFwCommand((const uint8_t*)val.data() + 3, val.length() - 3);
#endif
                break;
            }

            case SYS_CMD_WIFI_DISCONNECT: {
                if (!magicOk) return;
                Serial.println("[SYS] WiFi disconnect");
                wifiStaDisconnect();
                break;
            }

            case SYS_CMD_WIFI_WIPE: {
                if (!magicOk) return;
                Serial.println("[SYS] WiFi wipe creds + disconnect");
                wifiStaDisconnect();
                wifiOtaWipeCreds();
                break;
            }

            case SYS_CMD_FLUSH_SPOOL:
                g_spoolFlushPending = true;
                break;

            case SYS_CMD_SPOOL_CLEAR:
                detSpoolClear();
                break;

            case SYS_CMD_WD_LOG_SEND:
                wdLogStartSend();
                break;

            case SYS_CMD_WD_LOG_CLEAR:
                wdLogClear();
                break;

            default:
                Serial.printf("[SYS] Unknown command: 0x%02X\n", cmd);
                break;
        }
    }
};

class WifiConfigCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        if (val.length() < 1) return;
        const uint8_t* data = (const uint8_t*)val.data();

        if (data[0] == 0xF1) {
            if (val.length() < 2) return;
            bool en = data[1] != 0;
            wifiStaSetEnabled(en);
            if (en) wifiStaConnectAsync();
            return;
        }
        if (data[0] == 0xF2) {
            wifiStaDisconnect();
            wifiOtaWipeCreds();
            wifiStaSetEnabled(false);
            return;
        }

        if (val.length() < 2) return;
        uint8_t ssidLen = data[0];
        if (ssidLen == 0 || ssidLen > 32 || val.length() < 1u + ssidLen + 1u) {
            Serial.println("[WIFI] bad payload");
            return;
        }
        char ssid[33] = {0};
        memcpy(ssid, data + 1, ssidLen);
        uint8_t passLen = data[1 + ssidLen];
        if (passLen > 64 || val.length() < 1u + ssidLen + 1u + passLen) {
            Serial.println("[WIFI] bad pass len");
            return;
        }
        char pass[65] = {0};
        if (passLen > 0) memcpy(pass, data + 2 + ssidLen, passLen);
        wifiOtaSaveCreds(ssid, pass);
        wifiStaSetEnabled(true);
        wifiStaConnectAsync();
    }

    void onRead(NimBLECharacteristic* chr) override {
        char ssid[33] = {0};
        char pass[65] = {0};
        bool hasCreds = wifiOtaLoadCreds(ssid, sizeof(ssid), pass, sizeof(pass));
        bool connected = wifiStaIsConnected();
        bool enabled = wifiStaIsEnabled();
        char liveSsid[33] = {0};
        wifiStaGetSsid(liveSsid, sizeof(liveSsid));
        uint32_t ip = wifiStaGetIp();
        int8_t rssi = wifiStaGetRssi();
        const char* reportSsid = connected ? liveSsid : ssid;
        size_t slen = strlen(reportSsid);
        if (slen > 32) slen = 32;

        uint8_t buf[41] = {0};
        buf[0] = hasCreds ? 1 : 0;
        buf[1] = connected ? 1 : 0;
        buf[2] = (uint8_t)(ip & 0xFF);
        buf[3] = (uint8_t)((ip >> 8) & 0xFF);
        buf[4] = (uint8_t)((ip >> 16) & 0xFF);
        buf[5] = (uint8_t)((ip >> 24) & 0xFF);
        buf[6] = (uint8_t)rssi;
        buf[7] = (uint8_t)slen;
        memcpy(buf + 8, reportSsid, slen);
        buf[8 + slen] = enabled ? 1 : 0;
        chr->setValue(buf, 8 + slen + 1);
    }
};

static void dfuNotifyTrampoline(const uint8_t* data, size_t len) {
    if (chrDfuControl == nullptr) return;
    notifyChr(chrDfuControl, data, len);
}

static volatile bool     pcapIndInFlight = false;
static volatile uint32_t pcapIndSentMs   = 0;
static volatile uint16_t pcapSubValue    = 0;
class PcapDataCallbacks : public NimBLECharacteristicCallbacks {
#ifdef OUISPY_NIMBLE2_API
    void onStatus(NimBLECharacteristic* /*chr*/, int /*code*/) override {
        pcapIndInFlight = false;
    }
    void onSubscribe(NimBLECharacteristic* /*chr*/, NimBLEConnInfo& /*info*/, uint16_t subValue) override {
        pcapSubValue = subValue;
    }
#else
    void onStatus(NimBLECharacteristic* /*chr*/, Status /*s*/, int /*code*/) override {
        pcapIndInFlight = false;
    }
#endif
};

[[maybe_unused]] static unsigned pcapSubscribedCount(void) {
#ifdef OUISPY_NIMBLE2_API
    return pcapSubValue ? 1u : 0u;
#else
    return chrPcapData ? (unsigned)chrPcapData->getSubscribedCount() : 0u;
#endif
}
static PcapDataCallbacks pcapDataCallbacks;

#ifdef OUISPY_ROLE_MANAGER
#define MGR_PCAP_REASM_SLOTS  4
#define MGR_PCAP_REASM_MAX    3072
struct PcapReasmSlot {
    char     src[MESH_NODE_ID_LEN];
    uint16_t seq;
    uint32_t last_ms;
    uint32_t recv_mask;
    uint8_t  highest_idx;
    bool     last_seen;
    uint16_t total_len;
    uint8_t  buf[MGR_PCAP_REASM_MAX];
    bool     in_use;
};
static PcapReasmSlot pcapReasm[MGR_PCAP_REASM_SLOTS] = {};
static SemaphoreHandle_t pcapReasmMutex = NULL;

#define PCAP_BLE_COALESCE_BUF  2048
#define PCAP_BLE_MAX_PERNOTIFY 240
static uint8_t  pcapCoalesceBuf[PCAP_BLE_COALESCE_BUF];
static volatile size_t pcapCoalesceLen = 0;
static portMUX_TYPE pcapCoalesceMux = portMUX_INITIALIZER_UNLOCKED;
static uint32_t pcapLastFlushMs = 0;
static volatile uint32_t mgrPcapRecsOk = 0;
static volatile uint32_t mgrPcapRecsDropped = 0;
static volatile uint32_t mgrPcapBytesToPhone = 0;

struct PerNodeStats {
    char     id[5];
    PcapStats st;
    uint32_t last_update_ms;
    bool     in_use;
};
static const uint32_t PER_NODE_STATS_TTL_MS = 10000;
static PerNodeStats perNode[8] = {};
static SemaphoreHandle_t aggMutex = NULL;

#define PCAP_FLUSH_WATERMARK   480
#define PCAP_FLUSH_MAX_AGE_MS  100
#define PCAP_IND_MAX_CHUNK     480
#define PCAP_IND_WATCHDOG_MS   2000

static bool mgrAutoPcapActive(void);

static void flushPcapCoalesced(void) {
    if (!phoneConnected || chrPcapData == nullptr) return;
    if (!(mgrCommandedMask & ENGINE_BITMASK(ENGINE_PCAP)) && !mgrAutoPcapActive()) {
        portENTER_CRITICAL(&pcapCoalesceMux);
        pcapCoalesceLen = 0;
        portEXIT_CRITICAL(&pcapCoalesceMux);
        return;
    }
#ifdef OUISPY_USB_LINK
    const bool usbPcap = usbLinkSubscribed(chrPcapData);
#else
    const bool usbPcap = false;
#endif
    const bool blePcap = pcapSubscribedCount() != 0;
    if (!blePcap && !usbPcap) return;
    if (blePcap && pcapIndInFlight) {
        if (millis() - pcapIndSentMs > PCAP_IND_WATCHDOG_MS) pcapIndInFlight = false;
        else return;
    }

    portENTER_CRITICAL(&pcapCoalesceMux);
    size_t n = pcapCoalesceLen;
    uint32_t age = millis() - pcapLastFlushMs;
    if (n == 0 || (n < PCAP_FLUSH_WATERMARK && age < PCAP_FLUSH_MAX_AGE_MS)) {
        portEXIT_CRITICAL(&pcapCoalesceMux);
        return;
    }
    size_t chunk = n > PCAP_IND_MAX_CHUNK ? PCAP_IND_MAX_CHUNK : n;
    static uint8_t tmp[PCAP_IND_MAX_CHUNK];
    memcpy(tmp, pcapCoalesceBuf, chunk);
    size_t rem = n - chunk;
    if (rem) memmove(pcapCoalesceBuf, pcapCoalesceBuf + chunk, rem);
    pcapCoalesceLen = rem;
    portEXIT_CRITICAL(&pcapCoalesceMux);

#ifdef OUISPY_USB_LINK
    if (usbPcap) usbLinkSendBlocking(chrPcapData, tmp, chunk, 200);
#endif
    if (blePcap) {
        pcapIndInFlight = true;
        pcapIndSentMs = millis();
        chrPcapData->setValue(tmp, chunk);
        chrPcapData->indicate(tmp, chunk);   // ACK-gated, one in flight
    }
    mgrPcapBytesToPhone += chunk;
    pcapLastFlushMs = millis();
}

static void pcapBleFlushTaskFn(void* arg) {
    (void)arg;
    uint32_t lastLog = 0;
    for (;;) {
        vTaskDelay(pdMS_TO_TICKS(25));
        flushPcapCoalesced();
        uint32_t now = millis();
        if (now - lastLog >= 2000) {
            lastLog = now;
            size_t backlog;
            portENTER_CRITICAL(&pcapCoalesceMux);
            backlog = pcapCoalesceLen;
            portEXIT_CRITICAL(&pcapCoalesceMux);
            uint32_t aggFrames = 0; int aggNodes = 0;
            if (aggMutex && xSemaphoreTake(aggMutex, pdMS_TO_TICKS(5)) == pdTRUE) {
                for (int i = 0; i < 8; i++) {
                    if (!perNode[i].in_use) continue;
                    aggNodes++;
                    aggFrames += perNode[i].st.beacon_count + perNode[i].st.probe_req_count
                               + perNode[i].st.probe_resp_count + perNode[i].st.data_count
                               + perNode[i].st.ctrl_count + perNode[i].st.mgmt_other_count
                               + perNode[i].st.deauth_count + perNode[i].st.disassoc_count;
                }
                xSemaphoreGive(aggMutex);
            }
            if (mgrPcapRecsOk || mgrPcapRecsDropped || backlog || aggNodes) {
                Serial.printf("[PCAP-MGR] recsOk=%lu recsDrop=%lu toPhone=%luB backlog=%uB sub=%u | statsNodes=%d statsFrames=%lu\n",
                    (unsigned long)mgrPcapRecsOk, (unsigned long)mgrPcapRecsDropped,
                    (unsigned long)mgrPcapBytesToPhone, (unsigned)backlog,
                    pcapSubscribedCount(),
                    aggNodes, (unsigned long)aggFrames);
            }
        }
    }
}
static TaskHandle_t pcapBleFlushTaskHandle = NULL;

static bool mgrAutoPcapActive(void) {
    MeshAutoPcapEventPacket ev;
    uint32_t age = 0;
    if (!meshGetLatestAutoPcapEvent(20000, &ev, &age)) return false;
    return age < ((uint32_t)ev.duration_sec * 1000U);
}

void mgrPcapReasmAdd(const char* src, uint16_t seq,
                     const uint8_t* fragPayload, uint8_t fragLen) {
    if (fragLen < 1) return;
    if (!(mgrCommandedMask & ENGINE_BITMASK(ENGINE_PCAP)) && !mgrAutoPcapActive()) return;
    const uint8_t hdr = fragPayload[0];
    const bool isLast = (hdr & 0x80) != 0;
    const uint8_t idx = hdr & 0x7F;
    const uint8_t* data = fragPayload + 1;
    const uint8_t dataLen = fragLen - 1;
    const size_t fragData = (size_t)MESH_RAW_PAYLOAD_MAX - 1u;
    if (idx >= 32) return;
    if (!pcapReasmMutex) return;
    if (xSemaphoreTake(pcapReasmMutex, pdMS_TO_TICKS(10)) != pdTRUE) return;

    int slot = -1;
    int freeIdx = -1;
    uint32_t oldest = 0xFFFFFFFFu;
    int oldestIdx = 0;
    for (int i = 0; i < MGR_PCAP_REASM_SLOTS; i++) {
        if (pcapReasm[i].in_use &&
            memcmp(pcapReasm[i].src, src, MESH_NODE_ID_LEN) == 0) {
            slot = i;
            break;
        }
        if (!pcapReasm[i].in_use && freeIdx < 0) freeIdx = i;
        if (pcapReasm[i].last_ms < oldest) {
            oldest = pcapReasm[i].last_ms;
            oldestIdx = i;
        }
    }
    if (slot < 0) slot = (freeIdx >= 0) ? freeIdx : oldestIdx;
    if (!pcapReasm[slot].in_use ||
        memcmp(pcapReasm[slot].src, src, MESH_NODE_ID_LEN) != 0 ||
        pcapReasm[slot].seq != seq) {
        pcapReasm[slot].in_use = true;
        memcpy(pcapReasm[slot].src, src, MESH_NODE_ID_LEN);
        pcapReasm[slot].seq = seq;
        pcapReasm[slot].recv_mask = 0;
        pcapReasm[slot].highest_idx = 0;
        pcapReasm[slot].last_seen = false;
        pcapReasm[slot].total_len = 0;
    }
    pcapReasm[slot].last_ms = millis();
    const size_t off = (size_t)idx * fragData;
    if (off + dataLen > MGR_PCAP_REASM_MAX) {
        pcapReasm[slot].in_use = false;
        xSemaphoreGive(pcapReasmMutex);
        return;
    }
    memcpy(pcapReasm[slot].buf + off, data, dataLen);
    pcapReasm[slot].recv_mask |= (1u << idx);
    if (idx >= pcapReasm[slot].highest_idx) {
        pcapReasm[slot].highest_idx = idx;
        pcapReasm[slot].total_len = (uint16_t)(off + dataLen);
    }
    if (isLast) pcapReasm[slot].last_seen = true;
    if (pcapReasm[slot].last_seen) {
        const uint8_t expected = pcapReasm[slot].highest_idx + 1;
        const uint32_t fullMask = (expected >= 32) ? 0xFFFFFFFFu
                                : ((1u << expected) - 1u);
        if ((pcapReasm[slot].recv_mask & fullMask) == fullMask) {
            const uint16_t total = pcapReasm[slot].total_len;
            uint8_t tmp[MGR_PCAP_REASM_MAX];
            memcpy(tmp, pcapReasm[slot].buf, total);
            pcapReasm[slot].in_use = false;
            xSemaphoreGive(pcapReasmMutex);
            bool stashed = false;
            portENTER_CRITICAL(&pcapCoalesceMux);
            if (pcapCoalesceLen + total <= PCAP_BLE_COALESCE_BUF) {
                memcpy(pcapCoalesceBuf + pcapCoalesceLen, tmp, total);
                pcapCoalesceLen += total;
                stashed = true;
            }
            portEXIT_CRITICAL(&pcapCoalesceMux);
            if (stashed) mgrPcapRecsOk++; else mgrPcapRecsDropped++;
            (void)seq;
            return;
        }
    }
    xSemaphoreGive(pcapReasmMutex);
}
#endif

void bleGattDispatchMeshNotify(uint8_t kind, const char source_node_id[5],
                               uint16_t seq, const uint8_t* payload, uint8_t len) {
    if (payload == nullptr || len == 0) return;
    switch (kind) {
        case RAW_NOTIFY_PCAP_DATA:
#ifdef OUISPY_ROLE_MANAGER
            {
                extern void mgrPcapReasmAdd(const char* src, uint16_t seq,
                                            const uint8_t* fragPayload, uint8_t fragLen);
                mgrPcapReasmAdd(source_node_id, seq, payload, len);
            }
#else
            if (phoneConnected && chrPcapData) {
                notifyChr(chrPcapData, payload + 1, (uint16_t)(len - 1));
            }
#endif
            break;
        case RAW_NOTIFY_PCAP_STATS:
#ifdef OUISPY_ROLE_MANAGER
            if (len >= sizeof(PcapStats) + 1 && aggMutex &&
                xSemaphoreTake(aggMutex, pdMS_TO_TICKS(5)) == pdTRUE) {
                int slot = -1;
                for (int i = 0; i < 8; i++) {
                    if (perNode[i].in_use &&
                        memcmp(perNode[i].id, source_node_id, 5) == 0) {
                        slot = i; break;
                    }
                }
                if (slot < 0) {
                    for (int i = 0; i < 8; i++) {
                        if (!perNode[i].in_use) {
                            slot = i;
                            perNode[i].in_use = true;
                            memcpy(perNode[i].id, source_node_id, 5);
                            break;
                        }
                    }
                }
                if (slot >= 0) {
                    memcpy(&perNode[slot].st, payload + 1, sizeof(PcapStats));
                    perNode[slot].last_update_ms = millis();
                }
                xSemaphoreGive(aggMutex);
            }
#endif
            break;
        case RAW_NOTIFY_FOXHUNTER_RSSI:
            if (chrFoxhunterRssi && len >= 1) {
                notifyChr(chrFoxhunterRssi, payload + 1, (uint16_t)(len - 1));
            }
            break;
        case RAW_NOTIFY_DEVICE_MODEL:
            if (len >= 9 && payload[7] > 0 && payload[7] <= APPLE_MODEL_MAX && len == 8u + payload[7] &&
                phoneConnected && chrSystemControl) {
                uint8_t frame[8 + APPLE_MODEL_MAX];
                frame[0] = SYS_OP_DEVICE_MODEL;
                memcpy(frame + 1, payload + 1, len - 1);
                notifyChrExact(chrSystemControl, frame, len);
            }
            break;
        default:
            break;
    }
}

void bleGattReportDeviceModel(const uint8_t mac[6], const char* model) {
    size_t n = model ? strnlen(model, APPLE_MODEL_MAX) : 0;
    if (n == 0) return;
    uint8_t frame[8 + APPLE_MODEL_MAX];
    frame[0] = SYS_OP_DEVICE_MODEL;
    memcpy(frame + 1, mac, 6);
    frame[7] = (uint8_t)n;
    memcpy(frame + 8, model, n);
    if (phoneConnected && chrSystemControl) {
        notifyChrExact(chrSystemControl, frame, 8 + n);
        return;
    }
#ifndef OUISPY_ROLE_MANAGER
    if (meshIsEnabled()) meshForwardNotify(RAW_NOTIFY_DEVICE_MODEL, frame + 1, 7 + n);
#endif
}

#ifndef OUISPY_ROLE_MANAGER
static void meshForwardPcapRecordAligned(const uint8_t* buf, size_t len) {
    size_t i = 0;
    while (i + 12 <= len) {
        uint32_t m =  (uint32_t)buf[i]
                   | ((uint32_t)buf[i+1] << 8)
                   | ((uint32_t)buf[i+2] << 16)
                   | ((uint32_t)buf[i+3] << 24);
        if (m != 0xCAFEBABEu) { i++; continue; }
        uint32_t recLen = (uint32_t)buf[i+4]
                       | ((uint32_t)buf[i+5] << 8)
                       | ((uint32_t)buf[i+6] << 16)
                       | ((uint32_t)buf[i+7] << 24);
        const size_t fullLen = 8u + recLen + 4u;
        if (i + fullLen > len) break;
        meshForwardPcapRecord(buf + i, fullLen);
        i += fullLen;
    }
}
#endif

void bleGattStreamPcapBytes(const uint8_t* buf, size_t len) {
    if (len == 0) return;
#ifndef OUISPY_ROLE_MANAGER
    if (!phoneConnected) {
        if (meshIsEnabled()) meshForwardPcapRecordAligned(buf, len);
        return;
    }
#endif
    if (!phoneConnected || chrPcapData == nullptr) return;
#ifndef OUISPY_NIMBLE2_API
    if (chrPcapData->getSubscribedCount() == 0) return;
#endif
#ifdef OUISPY_USB_LINK
    if (usbLinkSubscribed(chrPcapData)) {
        usbLinkSendBlocking(chrPcapData, buf, len, 500);
        if (pcapSubscribedCount() == 0) return;
    }
#endif
    size_t chunk = 180;
    if (pServer != nullptr) {
        auto peers = pServer->getPeerDevices();
        if (!peers.empty()) {
            uint16_t mtu = pServer->getPeerMTU(peers.front());
            if (mtu > 23) chunk = (size_t)(mtu - 3);
            if (chunk > 480) chunk = 480;
        }
    }
    while (len > 0) {
        size_t n = (len > chunk) ? chunk : len;
        uint32_t t0 = millis();
        while (pcapIndInFlight && (millis() - t0) < 1000) vTaskDelay(pdMS_TO_TICKS(2));
        pcapIndInFlight = true;
        pcapIndSentMs = millis();
        chrPcapData->setValue((uint8_t*)buf, n);
        chrPcapData->indicate((const uint8_t*)buf, n);
        buf += n;
        len -= n;
    }
}

class PcapControlCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override { }
};

#ifdef OUISPY_FPV
class FpvControlCallbacks : public NimBLECharacteristicCallbacks {
    void onWrite(NimBLECharacteristic* chr) override {
        std::string val = chr->getValue();
        fpvCommand((const uint8_t*)val.data(), val.length());
    }
};
static FpvControlCallbacks fpvControlCb;
#endif

static uint32_t s_bootEpoch = 0;
static uint32_t s_bootCount = 0;

static int deviceInfoKeyed(char* info, int len, int cap) {
    len++;
    len += snprintf(info + len, cap - len, "proto=%u", (unsigned)OUISPY_BLE_PROTO_VERSION);
    len++;
    len += snprintf(info + len, cap - len, "epoch=%08lx", (unsigned long)s_bootEpoch);
    len++;
    len += snprintf(info + len, cap - len, "boot=%lu", (unsigned long)s_bootCount);
    len++;
    len += snprintf(info + len, cap - len, "spool=%u", detSpoolStorageOk() ? 1u : 0u);
#if OUISPY_BLE_SECURE
    len++;
    len += snprintf(info + len, cap - len, "pindef=%u", s_blePin == BLE_PIN_DEFAULT ? 1u : 0u);
#endif
    return len;
}

class DeviceInfoCallbacks : public NimBLECharacteristicCallbacks {
    void onRead(NimBLECharacteristic* chr) override {
        char info[160];
        int len = snprintf(info, sizeof(info), "%s", FW_VERSION);
        len++;
        uint8_t mac[6];
        opsecFactoryBtMac(mac);
        len += snprintf(info + len, sizeof(info) - len, "OUISPY-%02X%02X",
                        mac[4], mac[5]);
        len++;
        len += snprintf(info + len, sizeof(info) - len, "%s", OUISPY_BOARD);
        len++;
#ifdef OUISPY_ROLE_MANAGER
        len += snprintf(info + len, sizeof(info) - len, "mgr");
#else
        len += snprintf(info + len, sizeof(info) - len, "node");
#endif
        len++;
        len += snprintf(info + len, sizeof(info) - len, "%u",
                        (unsigned)ESP.getFreeHeap());
        int8_t tc = meshChipTempC();
        if (tc != OUISPY_TEMP_UNKNOWN) {
            len++;
            len += snprintf(info + len, sizeof(info) - len, "%d", (int)tc);
        }
        len = deviceInfoKeyed(info, len, sizeof(info));
        chr->setValue((uint8_t*)info, len + 1);
    }
};

static ServerCallbacks serverCb;
static FoxhunterConfigCallbacks foxhunterConfigCb;
static DetectorConfigCallbacks detectorConfigCb;
static UnipwnCommandCallbacks unipwnCommandCb;
static EngineControlCallbacks engineControlCb;
static GpsReceiveCallbacks gpsReceiveCb;
static HardwareConfigCallbacks hwConfigCb;
static AlertConfigCallbacks alertConfigCb;
static MeshConfigCallbacks meshConfigCb;
static DfuDataCallbacks dfuDataCb;
static SystemControlCallbacks systemControlCb;
static WifiConfigCallbacks wifiConfigCb;
static PcapControlCallbacks pcapControlCb;
static DeviceInfoCallbacks deviceInfoCb;

static void wifiOtaNotifyTrampoline(const uint8_t* data, size_t len) {
    if (chrSystemControl == nullptr) return;
    notifyChr(chrSystemControl, data, len);
}

static void bleHeapStep(const char* step) {
    Serial.printf("[HEAP] %-12s free=%u largest=%u\n", step,
                  (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                  (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL));
}

void bleGattInit(void) {
    Serial.println("[BLE] Initializing NimBLE...");
    bleHeapStep("gatt start");
    if (!chrDetMutex) chrDetMutex = xSemaphoreCreateMutex();
#ifdef OUISPY_ROLE_MANAGER
    mgrAutoPcapLoad();
    mgrNodeRadioLoad();
    mgrChanPlanLoad();
    mgrLoadConfigCaches();
    if (!aggMutex) aggMutex = xSemaphoreCreateMutex();
    if (!pcapReasmMutex) pcapReasmMutex = xSemaphoreCreateMutex();
    if (!pcapBleFlushTaskHandle) {
        xTaskCreate(pcapBleFlushTaskFn, "pcapBleFlush", 4096, NULL, 4, &pcapBleFlushTaskHandle);
    }
#endif

    char devName[24];
    {
#ifdef OUISPY_ROLE_MANAGER
        snprintf(devName, sizeof(devName), "OUI-SPY-MGR");
#else
#if CONFIG_IDF_TARGET_ESP32S3
        snprintf(devName, sizeof(devName), "OUI-SPY-S3");
#elif CONFIG_IDF_TARGET_ESP32C5
        snprintf(devName, sizeof(devName), "OUI-SPY-C5");
#elif CONFIG_IDF_TARGET_ESP32C3
        snprintf(devName, sizeof(devName), "OUI-SPY-C3");
#else
        snprintf(devName, sizeof(devName), "OUI-SPY-32");
#endif
#endif
        for (auto& pe : s_peers) { pe.handle = BLE_HS_CONN_HANDLE_NONE; pe.authed = false; }
#if OUISPY_BLE_SECURE
        bleSecLoadKeys();
#if MYNEWT_VAL(BLE_HOST_BASED_PRIVACY)
        bleSeedHostIrk();
#else
        ble_hs_cfg.store_gen_key_cb = bleSecGenKey;
#endif
        bleStableBtIdentity();
#endif
        bleHeapStep("before nimble");
        NimBLEDevice::init(devName);
        bleHeapStep("nimble init");
        Serial.printf("[BLE] device name: %s\n", devName);
#if OUISPY_BLE_SECURE
        NimBLEDevice::setSecurityAuth(true, true, true);
        NimBLEDevice::setSecurityIOCap(BLE_HS_IO_DISPLAY_ONLY);
        NimBLEDevice::setSecurityPasskey(s_blePin);
        NimBLEDevice::setSecurityInitKey(BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID);
        NimBLEDevice::setSecurityRespKey(BLE_SM_PAIR_KEY_DIST_ENC | BLE_SM_PAIR_KEY_DIST_ID);
        bleUseStableAddress();
        bool rpa = NimBLEDevice::setOwnAddrType(BLE_OWN_ADDR_RPA_RANDOM_DEFAULT);
        if (!rpa) NimBLEDevice::setOwnAddrType(BLE_OWN_ADDR_RPA_PUBLIC_DEFAULT);
        bleRpaReschedule(millis());
        s_pairWindowEndMs = millis() + BLE_PAIR_WINDOW_MS;
        ble_gatts_set_clt_cfg_perm_flags(BLE_ATT_F_READ | BLE_ATT_F_WRITE |
                                         BLE_ATT_F_WRITE_ENC | BLE_ATT_F_WRITE_AUTHEN);
        Serial.printf("[BLE] secure: bonded SC with PIN only, rpa=%d bonds=%d pin=%s\n", (int)rpa,
                      NimBLEDevice::getNumBonds(), s_blePin == BLE_PIN_DEFAULT ? "default" : "set");
#endif
    }
#ifndef OUISPY_STRESS_NOFIX
    NimBLEDevice::getScan()->setMaxResults(0);
#endif
#ifdef OUISPY_DUAL_BAND
    NimBLEDevice::setPower(ESP_PWR_LVL_P20);   // C5 radio TX ceiling (Bruce C5/C6/H2 tier)
#else
    NimBLEDevice::setPower(ESP_PWR_LVL_P9);
#endif
    NimBLEDevice::setMTU(512);

    pServer = NimBLEDevice::createServer();
    pServer->setCallbacks(&serverCb);

    NimBLEService* svc = pServer->createService(SVC_UUID);

    // -- Device Info (READ) --
    chrDeviceInfo = svc->createCharacteristic(
        CHR_DEVICE_INFO,
        NIMBLE_PROPERTY::READ | SEC_R
    );
    s_bootEpoch = esp_random();
    {
        Preferences bp;
        bp.begin("ouispy-boot", false);
        s_bootCount = bp.getULong("count", 0) + 1;
        bp.putULong("count", s_bootCount);
        bp.end();
    }
    {
        char info[160];
        int len = snprintf(info, sizeof(info), "%s", FW_VERSION);
        len++;
        uint8_t mac[6];
        opsecFactoryBtMac(mac);
        len += snprintf(info + len, sizeof(info) - len, "OUISPY-%02X%02X",
                        mac[4], mac[5]);
        len++;
        len += snprintf(info + len, sizeof(info) - len, "%s", OUISPY_BOARD);
        len++;
#ifdef OUISPY_ROLE_MANAGER
        len += snprintf(info + len, sizeof(info) - len, "mgr");
#else
        len += snprintf(info + len, sizeof(info) - len, "node");
#endif
        len = deviceInfoKeyed(info, len, sizeof(info));
        chrDeviceInfo->setValue((uint8_t*)info, len + 1);
    }
    chrDeviceInfo->setCallbacks(&deviceInfoCb);

    // -- Engine Control (READ, WRITE, NOTIFY) --
    chrEngineControl = svc->createCharacteristic(
        CHR_ENGINE_CONTROL,
        NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::NOTIFY | SEC_R | SEC_W
    );
    chrEngineControl->setCallbacks(&engineControlCb);

    // -- Detection Events (NOTIFY) --
    chrDetectionEvents = svc->createCharacteristic(
        CHR_DETECTION_EVENTS,
        NIMBLE_PROPERTY::NOTIFY
    );

    // -- Device Status (READ, NOTIFY) --
    chrDeviceStatus = svc->createCharacteristic(
        CHR_DEVICE_STATUS,
        NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::NOTIFY | SEC_R
    );

    // -- GPS Receive (WRITE, WRITE_NR) --
    chrGpsReceive = svc->createCharacteristic(
        CHR_GPS_RECEIVE,
        NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR | SEC_R | SEC_W
    );
    chrGpsReceive->setCallbacks(&gpsReceiveCb);

    // -- Hardware Config (READ, WRITE) --
    chrHardwareConfig = svc->createCharacteristic(
        CHR_HARDWARE_CONFIG,
        NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::WRITE | SEC_R | SEC_W
    );
    chrHardwareConfig->setCallbacks(&hwConfigCb);

    // -- Alert Config (READ, WRITE) --
    chrAlertConfig = svc->createCharacteristic(
        CHR_ALERT_CONFIG,
        NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::WRITE | SEC_R | SEC_W
    );
    chrAlertConfig->setCallbacks(&alertConfigCb);

    // -- Ignore List (READ, WRITE) — mutes chime/auto-pcap for ignored MAC/OUI/SSID --
    chrIgnoreList = svc->createCharacteristic(
        CHR_IGNORE_LIST,
        NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::WRITE | SEC_R | SEC_W
    );
    chrIgnoreList->setCallbacks(&ignoreListCb);

    svc->createCharacteristic(CHR_MELODY, NIMBLE_PROPERTY::WRITE | SEC_W)->setCallbacks(&melodyCb);

    // -- Node Radio Role (WRITE) — per-node WiFi/BLE/Both for wardrive slicing --
    chrNodeRadio = svc->createCharacteristic(
        CHR_NODE_RADIO,
        NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::WRITE | SEC_R | SEC_W
    );
    chrNodeRadio->setCallbacks(&nodeRadioCb);

    // -- Foxhunter Config (WRITE) --
    chrFoxhunterConfig = svc->createCharacteristic(
        CHR_FOXHUNTER_CONFIG,
        NIMBLE_PROPERTY::WRITE | SEC_W
    );
    chrFoxhunterConfig->setCallbacks(&foxhunterConfigCb);

    NimBLECharacteristic* chrDetectorConfig = svc->createCharacteristic(
        CHR_DETECTOR_CONFIG,
        NIMBLE_PROPERTY::WRITE | SEC_W
    );
    chrDetectorConfig->setCallbacks(&detectorConfigCb);

    // -- Foxhunter RSSI (NOTIFY) --
    chrFoxhunterRssi = svc->createCharacteristic(
        CHR_FOXHUNTER_RSSI,
        NIMBLE_PROPERTY::NOTIFY
    );

    // -- UniPwn Command (WRITE, NOTIFY) --
    chrUnipwnCommand = svc->createCharacteristic(
        CHR_UNIPWN_COMMAND,
        NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::NOTIFY | SEC_W
    );
    chrUnipwnCommand->setCallbacks(&unipwnCommandCb);

    // -- Mesh Config (READ, WRITE) --
    chrMeshConfig = svc->createCharacteristic(
        CHR_MESH_CONFIG,
        NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::WRITE | SEC_R | SEC_W
    );
    chrMeshConfig->setCallbacks(&meshConfigCb);

    // -- Mesh Status (READ, NOTIFY) --
    chrMeshStatus = svc->createCharacteristic(
        CHR_MESH_STATUS,
        NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::NOTIFY | SEC_R
    );

    chrDfuControl = svc->createCharacteristic(
        CHR_DFU_CONTROL,
        NIMBLE_PROPERTY::NOTIFY
    );

    chrDfuData = svc->createCharacteristic(
        CHR_DFU_DATA,
        NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR | SEC_W
    );
    chrDfuData->setCallbacks(&dfuDataCb);

    chrSystemControl = svc->createCharacteristic(
        CHR_SYSTEM_CONTROL,
        NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::NOTIFY | SEC_W
    );
    chrSystemControl->setCallbacks(&systemControlCb);

    chrWifiConfig = svc->createCharacteristic(
        CHR_WIFI_CONFIG,
        NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::WRITE | SEC_R | SEC_W
    );
    chrWifiConfig->setCallbacks(&wifiConfigCb);

    // -- PCAP Control (WRITE) --
    chrPcapControl = svc->createCharacteristic(
        CHR_PCAP_CONTROL,
        NIMBLE_PROPERTY::WRITE | SEC_W
    );
    chrPcapControl->setCallbacks(&pcapControlCb);

    // -- PCAP Stats (NOTIFY) --
    chrPcapStats = svc->createCharacteristic(
        CHR_PCAP_STATS,
        NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::NOTIFY | SEC_R
    );

    // -- PCAP Data (NOTIFY) — chunked file download --
    chrPcapData = svc->createCharacteristic(
        CHR_PCAP_DATA,
        NIMBLE_PROPERTY::INDICATE
    );
    chrPcapData->setCallbacks(&pcapDataCallbacks);

#ifdef OUISPY_FPV
    chrFpvControl = svc->createCharacteristic(
        CHR_FPV_CONTROL,
        NIMBLE_PROPERTY::WRITE | SEC_W
    );
    chrFpvControl->setCallbacks(&fpvControlCb);

    chrFpvState = svc->createCharacteristic(
        CHR_FPV_STATE,
        NIMBLE_PROPERTY::READ | NIMBLE_PROPERTY::NOTIFY | SEC_R
    );
    {
        uint8_t fpvInitial[124];
        size_t n = fpvPackState(fpvInitial, sizeof(fpvInitial));
        chrFpvState->setValue(fpvInitial, n);
    }
#endif

#ifdef OUISPY_USB_LINK
    usbLinkRegister(chrDeviceInfo, &deviceInfoCb);
    usbLinkRegister(chrEngineControl, &engineControlCb);
    usbLinkRegister(chrDetectionEvents, nullptr);
    usbLinkRegister(chrDeviceStatus, nullptr);
    usbLinkRegister(chrGpsReceive, &gpsReceiveCb);
    usbLinkRegister(chrHardwareConfig, &hwConfigCb);
    usbLinkRegister(chrAlertConfig, &alertConfigCb);
    usbLinkRegister(chrIgnoreList, &ignoreListCb);
    usbLinkRegister(svc->getCharacteristic(CHR_MELODY), &melodyCb);
    usbLinkRegister(chrNodeRadio, &nodeRadioCb);
    usbLinkRegister(chrFoxhunterConfig, &foxhunterConfigCb);
    usbLinkRegister(chrDetectorConfig, &detectorConfigCb);
    usbLinkRegister(chrFoxhunterRssi, nullptr);
    usbLinkRegister(chrUnipwnCommand, &unipwnCommandCb);
    usbLinkRegister(chrMeshConfig, &meshConfigCb);
    usbLinkRegister(chrMeshStatus, nullptr);
    usbLinkRegister(chrDfuControl, nullptr);
    usbLinkRegister(chrDfuData, &dfuDataCb);
    usbLinkRegister(chrSystemControl, &systemControlCb);
    usbLinkRegister(chrWifiConfig, &wifiConfigCb);
    usbLinkRegister(chrPcapControl, &pcapControlCb);
    usbLinkRegister(chrPcapStats, nullptr);
    usbLinkRegister(chrPcapData, nullptr);
#ifdef OUISPY_FPV
    usbLinkRegister(chrFpvControl, &fpvControlCb);
    usbLinkRegister(chrFpvState, nullptr);
#endif
#endif

    bleHeapStep("gatt chars");
    otaInit();
    otaSetNotifyCallback(dfuNotifyTrampoline);
    wifiOtaSetNotifyCallback(wifiOtaNotifyTrampoline);
#ifdef OUISPY_ROLE_MANAGER
    meshOtaSetNodeCb(meshFwNodeCb);
#endif

#ifndef OUISPY_NIMBLE2_API
    svc->start();
#endif

#if OUISPY_BLE_SECURE
    strlcpy(s_advName, devName, sizeof(s_advName));
    bleAdvApply(blePairingOpen());
    Serial.printf("[BLE] pairing %s\n", s_advOpen ? "open" : "closed");
#else
    NimBLEAdvertising* adv = NimBLEDevice::getAdvertising();
    adv->addServiceUUID(SVC_UUID);
#ifndef OUISPY_NIMBLE2_API
    adv->setScanResponse(true);
#else
    adv->enableScanResponse(true);
    adv->setName(devName);
#endif
#endif
    if (!bleAdvStart()) {
        Serial.println("[BLE] WARNING: advertising failed to start");
    }
#if OUISPY_BLE_SECURE
    {
        char fp[64];
        snprintf(fp, sizeof(fp), "%s|%s %s", FW_VERSION, __DATE__, __TIME__);
        Preferences p;
        p.begin("ouispy-ble", false);
        if (p.getString("gattfp", "") != fp) {
            ble_svc_gatt_changed(0x0001, 0xffff);
            p.putString("gattfp", fp);
            Serial.println("[BLE] firmware changed: service-changed queued for bonded phones");
        }
        p.end();
    }
#endif
    Serial.println("[BLE] GATT server started");
    bleHeapStep("adv started");
#ifdef OUISPY_USB_LINK
    usbLinkInit();
    bleHeapStep("usb link");
#endif
}

static size_t packDetection(const DetectionEvent* evt, uint8_t* buf) {
    size_t len = 19;
    buf[0] = evt->engine_id;
    memcpy(buf + 1, evt->mac, 6);
    buf[7] = (uint8_t)evt->rssi;
    buf[8] = evt->channel;
    memcpy(buf + 9, &evt->timestamp_ms, 4);
    buf[13] = evt->method;
    memcpy(buf + 14, evt->source_node_id, MESH_NODE_ID_LEN);
    switch ((EngineId)(evt->engine_id & 0x7F)) {
        case ENGINE_FLOCK_BLE:
        case ENGINE_FLOCK_WIFI:
            buf[19] = evt->ext.flock.is_raven;
            memcpy(buf + 20, evt->ext.flock.raven_fw, 16);
            buf[36] = evt->ext.flock.auth_mode;
            memcpy(buf + 37, evt->ext.flock.name, 32);
            buf[69] = evt->ext.flock.sig_mask;
            len = 70;
            break;
        case ENGINE_SKYSPY:
            memcpy(buf + 19, evt->ext.odid.uav_id, 21);
            memcpy(buf + 40, evt->ext.odid.op_id, 21);
            memcpy(buf + 61, &evt->ext.odid.drone_lat, 8);
            memcpy(buf + 69, &evt->ext.odid.drone_lon, 8);
            memcpy(buf + 77, &evt->ext.odid.altitude_msl, 2);
            memcpy(buf + 79, &evt->ext.odid.height_agl, 2);
            memcpy(buf + 81, &evt->ext.odid.speed, 2);
            memcpy(buf + 83, &evt->ext.odid.heading, 2);
            memcpy(buf + 85, &evt->ext.odid.pilot_lat, 8);
            memcpy(buf + 93, &evt->ext.odid.pilot_lon, 8);
            memcpy(buf + 101, evt->ext.odid.self_id, 24);
            memcpy(buf + 125, &evt->ext.odid.altitude_baro, 2);
            memcpy(buf + 127, &evt->ext.odid.vert_speed, 2);
            memcpy(buf + 129, &evt->ext.odid.operator_alt, 2);
            memcpy(buf + 131, &evt->ext.odid.area_count, 2);
            memcpy(buf + 133, &evt->ext.odid.area_radius, 2);
            memcpy(buf + 135, &evt->ext.odid.area_ceiling, 2);
            memcpy(buf + 137, &evt->ext.odid.area_floor, 2);
            memcpy(buf + 139, &evt->ext.odid.loc_timestamp, 2);
            buf[141] = evt->ext.odid.ua_type;
            buf[142] = evt->ext.odid.id_type;
            buf[143] = evt->ext.odid.op_id_type;
            buf[144] = evt->ext.odid.op_location_type;
            buf[145] = evt->ext.odid.classification;
            buf[146] = evt->ext.odid.category_eu;
            buf[147] = evt->ext.odid.class_eu;
            buf[148] = evt->ext.odid.height_type;
            buf[149] = evt->ext.odid.status;
            buf[150] = evt->ext.odid.horiz_acc;
            buf[151] = evt->ext.odid.vert_acc;
            buf[152] = evt->ext.odid.baro_acc;
            buf[153] = evt->ext.odid.speed_acc;
            buf[154] = evt->ext.odid.self_id_type;
            len = 155;
            break;
        case ENGINE_UNIPWN:
            memcpy(buf + 19, evt->ext.unipwn.robot_type, 8);
            buf[27] = evt->ext.unipwn.exploited;
            len = 28;
            break;
        case ENGINE_DETECTOR:
            buf[19] = evt->ext.detector.is_full_mac;
            memcpy(buf + 20, evt->ext.detector.filter_desc, 32);
            buf[52] = evt->ext.detector.confidence;
            buf[53] = evt->ext.detector.evidence;
            len = 54;
            break;
        case ENGINE_WARDRIVE:
            memcpy(buf + 19, evt->ext.wardrive.ssid, 33);
            buf[52] = evt->ext.wardrive.auth_mode;
            memcpy(buf + 53, evt->ext.wardrive.device_name, 21);
            len = 74;
            if ((evt->method == METHOD_BLE_ADV || evt->method == METHOD_WIFI_AP || evt->method == METHOD_802154) &&
                evt->ext.wardrive.adv_len) {
                uint8_t n = evt->ext.wardrive.adv_len;
                if (n > sizeof(evt->ext.wardrive.adv)) n = sizeof(evt->ext.wardrive.adv);
                buf[74] = n;
                memcpy(buf + 75, evt->ext.wardrive.adv, n);
                len = 75 + n;
            } else if (evt->method == METHOD_WIFI_CLIENT) {
                memcpy(buf + 74, evt->ext.wardrive.ap_bssid, 6);
                len = 80;
            }
            break;
        default:
            break;
    }
    return len;
}

static void bleGattNotifyRaw(const uint8_t* data, size_t len) {
    if (chrDetectionEvents == nullptr) return;
    if (chrDetMutex) xSemaphoreTake(chrDetMutex, portMAX_DELAY);
    notifyChr(chrDetectionEvents, data, len);
    if (chrDetMutex) xSemaphoreGive(chrDetMutex);
}

static void streamSpoolToPhone(void) {
    if (!phoneConnected) return;
    uint16_t n = detSpoolCount();
    uint16_t dropped = detSpoolDroppedCount();
    uint32_t now = millis();
    uint8_t hdr[9];
    hdr[0] = 0xFF;
    hdr[1] = (uint8_t)(n & 0xFF);           hdr[2] = (uint8_t)(n >> 8);
    hdr[3] = (uint8_t)(dropped & 0xFF);     hdr[4] = (uint8_t)(dropped >> 8);
    hdr[5] = (uint8_t)(now & 0xFF);         hdr[6] = (uint8_t)((now >> 8) & 0xFF);
    hdr[7] = (uint8_t)((now >> 16) & 0xFF); hdr[8] = (uint8_t)((now >> 24) & 0xFF);
    bleGattNotifyRaw(hdr, sizeof(hdr));
    DetectionEvent evt;
    uint8_t buf[200];
    for (uint16_t i = 0; i < n; i++) {
        if (!phoneConnected) return;
        if (!detSpoolReadSlot(i, &evt, nullptr)) continue;
        size_t len2 = packDetection(&evt, buf);
        bleGattNotifyRaw(buf, len2);
        delay(8);
    }
    uint8_t done = 0xFE;
    bleGattNotifyRaw(&done, 1);
}

void bleGattSpoolFlushPump(void) {
    if (g_spoolFlushPending) {
        g_spoolFlushPending = false;
        streamSpoolToPhone();
    }
}

void bleGattNotifyDetection(const DetectionEvent* evt) {
#ifdef OUISPY_IE_E2E
    if (evt && (evt->engine_id & 0x7F) == ENGINE_DETECTOR) {
        static uint8_t det = 0;
        if (det < 10) {
            det++;
            uint8_t b[200];
            size_t l = packDetection(evt, b);
            Serial.print("[DET-E2E] ");
            for (size_t i = 0; i < l; i++) Serial.printf("%02x", b[i]);
            Serial.println();
        }
    }
    if (evt && evt->engine_id == ENGINE_WARDRIVE && evt->method == METHOD_WIFI_AP) {
        static uint16_t withIe = 0, withoutIe = 0;
        uint16_t& n = evt->ext.wardrive.adv_len ? withIe : withoutIe;
        if (n < (evt->ext.wardrive.adv_len ? 60 : 5)) {
            n++;
            uint8_t b[200];
            size_t l = packDetection(evt, b);
            Serial.print("[IE-E2E] ");
            for (size_t i = 0; i < l; i++) Serial.printf("%02x", b[i]);
            Serial.println();
        }
    }
#endif
    if (!phoneConnected) {
#ifndef OUISPY_ROLE_MANAGER
        if (offlineScanEnabled && evt && engineSpoolable(evt->engine_id) &&
            (!meshManagerJoined() || !meshMgrPhoneConnected())) {
            detSpoolAppend(evt);
        }
        uint32_t wdUtc = 0;
        if (s_wdAwayKept && evt && evt->engine_id == ENGINE_WARDRIVE && hwGpsActive() &&
            millis() - currentGps.timestamp_ms <= WD_AWAY_FIX_MAX_AGE_MS && hwGpsUtc(&wdUtc)) {
            wdLogAppend(evt, wdUtc);
        }
#endif
        return;
    }
    if (chrDetectionEvents == nullptr) return;
    uint8_t buf[200];
    size_t len = packDetection(evt, buf);
    static uint32_t s_retried = 0, s_dropped = 0, s_reportMs = 0;
    if (chrDetMutex) xSemaphoreTake(chrDetMutex, portMAX_DELAY);
    chrDetectionEvents->setValue(buf, len);
    bool sent = chrDetectionEvents->notify(buf, len);
    for (int i = 0; !sent && i < 20 && phoneConnected; i++) {
        vTaskDelay(pdMS_TO_TICKS(5));
        s_retried++;
        sent = chrDetectionEvents->notify(buf, len);
    }
    if (!sent) s_dropped++;
#ifdef OUISPY_USB_LINK
    usbLinkNotify(chrDetectionEvents, buf, len);
#endif
    if (chrDetMutex) xSemaphoreGive(chrDetMutex);
    const uint32_t now = millis();
    if ((s_retried || s_dropped) && now - s_reportMs >= 5000) {
        s_reportMs = now;
        Serial.printf("[BLE] detection notify retried=%u dropped=%u\n", (unsigned)s_retried, (unsigned)s_dropped);
    }
}

void bleGattNotifyFoxhunterRssi(int8_t rssi, uint16_t intervalMs) {
    uint8_t buf[3];
    buf[0] = (uint8_t)rssi;
    buf[1] = intervalMs & 0xFF;
    buf[2] = (intervalMs >> 8) & 0xFF;
    if (!phoneConnected) {
#ifndef OUISPY_ROLE_MANAGER
        if (meshIsEnabled()) meshForwardNotify(RAW_NOTIFY_FOXHUNTER_RSSI, buf, 3);
#endif
        return;
    }
    if (chrFoxhunterRssi == nullptr) return;
    notifyChr(chrFoxhunterRssi, buf, 3);
}

void bleGattNotifyEngineState(void) {
    if (!phoneConnected || chrEngineControl == nullptr) return;

    uint8_t buf[ENGINE_STATUS_LEN];
    packEngineStatus(buf);
    notifyChrExact(chrEngineControl, buf, ENGINE_STATUS_LEN);
}

bool bleGattIsConnected(void) {
    return phoneConnected;
}

#ifdef OUISPY_ENGINE_DIAG
void bleGattDebugForcePhone(bool on) { phoneConnected = on; }
#endif

static size_t meshStatusLimit(size_t cap) {
    size_t lim = 500;
    if (pServer != nullptr) {
        auto peers = pServer->getPeerDevices();
        if (!peers.empty()) {
            uint16_t mtu = pServer->getPeerMTU(peers.front());
            lim = mtu > 23 ? (size_t)(mtu - 3) : 20;
        }
    }
    return lim < cap ? lim : cap;
}

#define MESH_TLV_NODE_GPS 0x07
#define MESH_TLV_NODE_GPS_ENTRY 16

static size_t meshAppendNodeGps(uint8_t* buf, size_t off, size_t limit) {
    static MeshNodeGpsEntry gps[MESH_LIVE_NODES_MAX];
    size_t n = meshGetNodeGps(gps, MESH_LIVE_NODES_MAX, MESH_NODE_GPS_TIMEOUT_MS);
    size_t start = off;
    if (n == 0 || off + 2 > limit) return off;
    buf[off] = MESH_TLV_NODE_GPS;
    off += 2;
    uint32_t now = millis();
    size_t cnt = 0;
    for (size_t i = 0; i < n; i++) {
        if (off + MESH_TLV_NODE_GPS_ENTRY > limit || off - start - 2 + MESH_TLV_NODE_GPS_ENTRY > 255) break;
        uint8_t b[2];
        if (!meshIdToBytes(gps[i].id, b)) continue;
        buf[off++] = b[0];
        buf[off++] = b[1];
        memcpy(buf + off, &gps[i].lat_e7, 4);      off += 4;
        memcpy(buf + off, &gps[i].lon_e7, 4);      off += 4;
        memcpy(buf + off, &gps[i].alt_m, 2);       off += 2;
        memcpy(buf + off, &gps[i].accuracy_dm, 2); off += 2;
        buf[off++] = gps[i].sats;
        uint32_t ageS = ((now - gps[i].rx_ms) / 10000u) * 10u;
        buf[off++] = (uint8_t)(ageS > 255u ? 255u : ageS);
        cnt++;
    }
    if (cnt == 0) return start;
    buf[start + 1] = (uint8_t)(off - start - 2);
    return off;
}

#ifdef OUISPY_ROLE_MANAGER
#define MESH_TLV_NODE_DETAIL 0x01
#define MESH_TLV_DETAIL_ENTRY 15

static size_t meshAppendNodeDetail(uint8_t* buf, size_t off, size_t limit) {
    MeshNodeDetail d[MESH_LIVE_NODES_MAX];
    size_t n = meshGetNodeDetails(d, MESH_LIVE_NODES_MAX, 300000);
    size_t start = off;
    if (n == 0 || off + 2 > limit) return off;
    buf[off] = MESH_TLV_NODE_DETAIL;
    off += 2;
    uint32_t now = millis();
    size_t cnt = 0;
    for (size_t i = 0; i < n; i++) {
        if (off + MESH_TLV_DETAIL_ENTRY > limit) break;
        uint8_t b[2];
        if (!meshIdToBytes(d[i].id, b)) continue;
        uint32_t age10 = (now - d[i].rx_ms) / 10000u;
        buf[off++] = b[0];
        buf[off++] = b[1];
        memcpy(buf + off, &d[i].fw_version, 4); off += 4;
        buf[off++] = d[i].board;
        memcpy(buf + off, &d[i].uptime_s, 4); off += 4;
        buf[off++] = d[i].filter_macs;
        buf[off++] = d[i].filter_uuids;
        buf[off++] = d[i].peer_count;
        buf[off++] = age10 > 255 ? 255 : (uint8_t)age10;
        cnt++;
    }
    if (cnt == 0) return start;
    buf[start + 1] = (uint8_t)(off - start - 2);
    return off;
}

#define MESH_TLV_FILTER_PUSH 0x02
#define MESH_TLV_PUSH_HEADER 5
#define MESH_TLV_PUSH_ENTRY 5

static size_t meshAppendFilterPush(uint8_t* buf, size_t off, size_t limit) {
    MeshFilterPush p;
    if (!meshGetFilterPush(&p)) return off;
    size_t start = off;
    if (off + 2 + MESH_TLV_PUSH_HEADER > limit) return off;
    buf[off] = MESH_TLV_FILTER_PUSH;
    off += 2;
    buf[off++] = p.seq;
    buf[off++] = p.macs;
    buf[off++] = p.uuids;
    buf[off++] = p.expected;
    size_t cntAt = off++;
    uint8_t cnt = 0;
    for (uint8_t i = 0; i < p.count; i++) {
        if (off + MESH_TLV_PUSH_ENTRY > limit) break;
        uint8_t b[2];
        if (!meshIdToBytes(p.acks[i].id, b)) continue;
        buf[off++] = b[0];
        buf[off++] = b[1];
        buf[off++] = p.acks[i].status;
        buf[off++] = p.acks[i].macs;
        buf[off++] = p.acks[i].uuids;
        cnt++;
    }
    buf[cntAt] = cnt;
    buf[start + 1] = (uint8_t)(off - start - 2);
    return off;
}

#define MESH_TLV_FILTER_OP 0x04
#define MESH_TLV_OP_HEADER 4
#define MESH_TLV_OP_ENTRY 8

static size_t meshAppendFilterOp(uint8_t* buf, size_t off, size_t limit) {
    MeshFilterOpState s;
    if (!meshGetFilterOp(&s)) return off;
    size_t start = off;
    if (off + 2 + MESH_TLV_OP_HEADER > limit) return off;
    buf[off] = MESH_TLV_FILTER_OP;
    off += 2;
    buf[off++] = s.seq;
    buf[off++] = s.op;
    buf[off++] = s.expected;
    size_t cntAt = off++;
    uint8_t cnt = 0;
    for (uint8_t i = 0; i < s.count; i++) {
        if (off + MESH_TLV_OP_ENTRY > limit) break;
        uint8_t b[2];
        if (!meshIdToBytes(s.acks[i].id, b)) continue;
        buf[off++] = b[0];
        buf[off++] = b[1];
        buf[off++] = s.acks[i].status;
        buf[off++] = s.acks[i].macs;
        buf[off++] = s.acks[i].uuids;
        buf[off++] = s.acks[i].rules;
        buf[off++] = s.acks[i].changed;
        buf[off++] = s.acks[i].skipped;
        cnt++;
    }
    buf[cntAt] = cnt;
    buf[start + 1] = (uint8_t)(off - start - 2);
    return off;
}

#define MESH_TLV_CHANNEL 0x06
#define MESH_TLV_CHANNEL_HEADER 5
#define MESH_TLV_CHANNEL_ENTRY 3

static size_t meshAppendChannel(uint8_t* buf, size_t off, size_t limit) {
    MeshChanStatus s;
    meshGetChanStatus(&s);
    size_t start = off;
    if (off + 2 + MESH_TLV_CHANNEL_HEADER > limit) return off;
    buf[off] = MESH_TLV_CHANNEL;
    off += 2;
    buf[off++] = s.current;
    buf[off++] = s.state;
    buf[off++] = s.target;
    buf[off++] = s.epoch;
    size_t cntAt = off++;
    uint8_t cnt = 0;
    for (uint8_t i = 0; i < s.n; i++) {
        if (off + MESH_TLV_CHANNEL_ENTRY > limit) break;
        uint8_t b[2];
        if (!meshIdToBytes(s.rows[i].id, b)) continue;
        buf[off++] = b[0];
        buf[off++] = b[1];
        buf[off++] = s.rows[i].flags;
        cnt++;
    }
    buf[cntAt] = cnt;
    buf[start + 1] = (uint8_t)(off - start - 2);
    return off;
}

#define MESH_TLV_ENGINE_EXT 0x05

static size_t meshAppendEngineExt(uint8_t* buf, size_t off, size_t limit) {
    MeshLiveNode live[MESH_LIVE_NODES_MAX];
    size_t n = meshGetLiveNodes(live, MESH_LIVE_NODES_MAX, 30000);
    size_t start = off;
    if (n == 0 || off + 2 > limit) return off;
    buf[off] = MESH_TLV_ENGINE_EXT;
    off += 2;
    size_t cnt = 0;
    for (size_t i = 0; i < n; i++) {
        uint8_t b[2];
        if (live[i].active_ext == 0 || off + 3 > limit || !meshIdToBytes(live[i].id, b)) continue;
        buf[off++] = b[0];
        buf[off++] = b[1];
        buf[off++] = live[i].active_ext;
        cnt++;
    }
    if (cnt == 0) return start;
    buf[start + 1] = (uint8_t)(off - start - 2);
    return off;
}

void bleGattNotifyNodeFilters(const char* id, uint8_t seq, uint8_t page, uint8_t pages, const uint8_t* data, uint8_t len) {
    if (!phoneConnected || chrSystemControl == nullptr) return;
    uint8_t b[2];
    if (!meshIdToBytes(id, b)) return;
    uint8_t frame[6 + MESH_FILTERREPORT_MAX];
    if (len > MESH_FILTERREPORT_MAX) len = MESH_FILTERREPORT_MAX;
    frame[0] = SYS_OP_NODE_FILTERS;
    frame[1] = b[0];
    frame[2] = b[1];
    frame[3] = seq;
    frame[4] = page;
    frame[5] = pages;
    if (len) memcpy(frame + 6, data, len);
    notifyChrExact(chrSystemControl, frame, 6u + len);
}

#define MESH_TLV_NEIGHBORS 0x03

static size_t meshAppendNeighbors(uint8_t* buf, size_t off, size_t limit) {
    static MeshNeighborRow rows[MESH_LIVE_NODES_MAX + 1];
    size_t n = meshGetNeighborRows(rows, MESH_LIVE_NODES_MAX + 1);
    size_t start = off;
    if (n == 0 || off + 2 > limit) return off;
    buf[off] = MESH_TLV_NEIGHBORS;
    off += 2;
    size_t written = 0;
    for (size_t i = 0; i < n; i++) {
        size_t need = 3 + (size_t)rows[i].count * MESH_NBR_ENTRY;
        if (off + need > limit || off - start - 2 + need > 255) break;
        buf[off++] = rows[i].id[0];
        buf[off++] = rows[i].id[1];
        buf[off++] = rows[i].count;
        for (uint8_t k = 0; k < rows[i].count; k++) {
            buf[off++] = rows[i].e[k].id[0];
            buf[off++] = rows[i].e[k].id[1];
            int8_t r = rows[i].e[k].rssi;
            buf[off++] = (uint8_t)(r == MESH_RSSI_UNKNOWN ? r : (int8_t)(r & 0xFC));
        }
        written++;
    }
    if (written == 0) return start;
    buf[start + 1] = (uint8_t)(off - start - 2);
    return off;
}
#endif

void bleGattNotifyMeshStatus(void) {
    if (!phoneConnected || chrMeshStatus == nullptr) return;

    MeshStatus st = meshGetStatus();
    MeshLiveNode live[MESH_LIVE_NODES_MAX];
    size_t liveCount = meshGetLiveNodes(live, MESH_LIVE_NODES_MAX, 30000);

    static uint8_t buf[512];
    buf[0] = st.enabled;
    buf[1] = st.peer_count;
    buf[2] = st.connected_peers;
    memcpy(buf + 3, &st.rx_count, 4);
    memcpy(buf + 7, &st.tx_count, 4);
    buf[11] = (uint8_t)liveCount;
    size_t off = 12;
    for (size_t i = 0; i < liveCount; i++) {
        memcpy(buf + off, live[i].id, MESH_NODE_ID_LEN);
        buf[off + 5] = live[i].role;
        buf[off + 6] = live[i].active_engines;
        memcpy(buf + off + 7, &live[i].fw_version, 4);
        off += 11;
    }
    for (size_t i = 0; i < liveCount; i++) buf[off++] = live[i].board;
    for (size_t i = 0; i < liveCount; i++) buf[off++] = (uint8_t)live[i].temp_c;
    memcpy(buf + off, &st.key_failures, 4);
    off += 4;
    {
        size_t lim = meshStatusLimit(sizeof(buf));
#ifdef OUISPY_ROLE_MANAGER
        if (off < lim) off = meshAppendChannel(buf, off, lim);
        if (off < lim) off = meshAppendFilterPush(buf, off, lim);
        if (off < lim) off = meshAppendFilterOp(buf, off, lim);
        if (off < lim) off = meshAppendNodeDetail(buf, off, lim);
        if (off < lim) off = meshAppendNeighbors(buf, off, lim);
        if (off < lim) off = meshAppendEngineExt(buf, off, lim);
#endif
        if (off < lim) off = meshAppendNodeGps(buf, off, lim);
    }

    static uint8_t lastBuf[sizeof(buf)] = {};
    static size_t  lastLen = 0;
    static uint32_t lastForceMs = 0;
    uint32_t now = millis();
    bool changed = (off != lastLen) || (memcmp(lastBuf, buf, off) != 0);
    bool force = (now - lastForceMs) > 5000u;
    if (!changed && !force) return;
    memcpy(lastBuf, buf, off);
    lastLen = off;
    if (force) lastForceMs = now;

    notifyChr(chrMeshStatus, buf, (uint16_t)off);
}

void bleGattNotifyPcapStats(void) {
    PcapStats st;
    pcapGetStats(&st);
#ifdef OUISPY_ROLE_MANAGER
    bool pcapCommanded = (mgrCommandedMask & ENGINE_BITMASK(ENGINE_PCAP)) != 0;
    bool autoActive = mgrAutoPcapActive();
    st.state = (pcapCommanded || autoActive) ? 1 : 0;
    st.mode = mgrPcapMode;
    st.current_channel = mgrPcapChStart;
    st.auto_enabled = mgrAutoPcapEnabled;
    st.auto_duration_sec = mgrAutoPcapDurationSec;
    st.auto_cooldown_sec = mgrAutoPcapCooldownSec;
    {
        MeshAutoPcapEventPacket ev;
        uint32_t ageMs = 0;
        uint32_t maxAge = (uint32_t)mgrAutoPcapDurationSec * 1000U + 2000U;
        if (meshGetLatestAutoPcapEvent(maxAge, &ev, &ageMs)) {
            uint32_t durMs = (uint32_t)ev.duration_sec * 1000U;
            if (ageMs < durMs) {
                st.auto_trigger_src = ev.trigger_src;
                memcpy(st.auto_trigger_mac, ev.trigger_mac, 6);
                st.auto_remaining_ms = durMs - ageMs;
                if (!pcapCommanded) st.mode = ev.mode;
            }
        }
    }
    st.uptime_ms = (pcapCommanded && mgrPcapStartedMs)
                   ? (uint32_t)(millis() - mgrPcapStartedMs) : 0;
    {
        uint32_t newest = 0;
        int newestIdx = -1;
        if (aggMutex && xSemaphoreTake(aggMutex, pdMS_TO_TICKS(5)) == pdTRUE) {
            for (int i = 0; i < 8; i++) {
                if (!perNode[i].in_use) continue;
                if (perNode[i].last_update_ms >= newest) {
                    newest = perNode[i].last_update_ms;
                    newestIdx = i;
                }
            }
            if (newestIdx >= 0) {
                st.current_channel = perNode[newestIdx].st.current_channel;
            }
            xSemaphoreGive(aggMutex);
        }
    }
    if (aggMutex && xSemaphoreTake(aggMutex, pdMS_TO_TICKS(5)) == pdTRUE) {
        st.beacon_count = 0; st.probe_req_count = 0; st.probe_resp_count = 0;
        st.deauth_count = 0; st.disassoc_count = 0; st.data_count = 0;
        st.ctrl_count = 0; st.mgmt_other_count = 0;
        st.ble_adv_count = 0; st.ble_scan_count = 0;
        st.bytes_written = 0; st.dropped_frames = 0; st.file_size = 0;
        const uint32_t nowAgg = millis();
        for (int i = 0; i < 8; i++) {
            if (perNode[i].in_use &&
                (nowAgg - perNode[i].last_update_ms) > PER_NODE_STATS_TTL_MS) {
                perNode[i].in_use = false;
            }
        }
        for (int i = 0; i < 8; i++) {
            if (!perNode[i].in_use) continue;
            st.beacon_count      += perNode[i].st.beacon_count;
            st.probe_req_count   += perNode[i].st.probe_req_count;
            st.probe_resp_count  += perNode[i].st.probe_resp_count;
            st.deauth_count      += perNode[i].st.deauth_count;
            st.disassoc_count    += perNode[i].st.disassoc_count;
            st.data_count        += perNode[i].st.data_count;
            st.ctrl_count        += perNode[i].st.ctrl_count;
            st.mgmt_other_count  += perNode[i].st.mgmt_other_count;
            st.ble_adv_count     += perNode[i].st.ble_adv_count;
            st.ble_scan_count    += perNode[i].st.ble_scan_count;
            st.bytes_written     += perNode[i].st.bytes_written;
            st.dropped_frames    += perNode[i].st.dropped_frames;
            st.file_size         += perNode[i].st.file_size;
        }
        xSemaphoreGive(aggMutex);
    }
    if (!pcapCommanded && !autoActive) {
        for (int i = 0; i < 8; i++) perNode[i].in_use = false;
    }
#endif
#ifndef OUISPY_ROLE_MANAGER
    if (meshIsEnabled()) {
        meshForwardNotify(RAW_NOTIFY_PCAP_STATS, (const uint8_t*)&st, sizeof(PcapStats));
    }
#endif
    if (!phoneConnected) return;
    if (chrPcapStats == nullptr) return;

    static PcapStats lastSt = {};
    static uint32_t lastPcapForceMs = 0;
    static uint32_t lastPcapNotifyMs = 0;
    uint32_t now = millis();
    PcapStats stCmp = st;
    PcapStats lastCmp = lastSt;
    stCmp.uptime_ms = 0; lastCmp.uptime_ms = 0;
    stCmp.auto_remaining_ms = 0; lastCmp.auto_remaining_ms = 0;
    stCmp.auto_cooldown_remaining_ms = 0; lastCmp.auto_cooldown_remaining_ms = 0;
    bool changed = memcmp(&lastCmp, &stCmp, sizeof(PcapStats)) != 0;
    bool force = (now - lastPcapForceMs) > 2000u;
    bool minGap = (now - lastPcapNotifyMs) >= 250u;
    if (!minGap) return;
    if (!changed && !force) return;
    lastPcapNotifyMs = now;
    lastSt = st;
    if (force) lastPcapForceMs = now;

    notifyChr(chrPcapStats, (const uint8_t*)&st, sizeof(st));
}

#ifdef OUISPY_FPV
void bleGattNotifyFpvState(void) {
    if (!phoneConnected || chrFpvState == nullptr) return;
    uint8_t buf[124];
    size_t n = fpvPackState(buf, sizeof(buf));
    if (n == 0) return;
    notifyChr(chrFpvState, buf, n);
}
#endif

#ifdef OUISPY_PORT_SELFTEST
#include <mbedtls/aes.h>
extern "C" int ble_hs_pvcy_our_irk(const uint8_t** out_irk);
extern "C" int ble_hs_set_rpa_timeout(uint16_t timeout);

#if MYNEWT_VAL(BLE_HOST_BASED_PRIVACY)
static bool pstRpaResolves(const uint8_t a[6], const uint8_t irk[16]) {
    uint8_t key[16], pt[16] = {0}, ct[16];
    for (int i = 0; i < 16; i++) key[i] = irk[15 - i];
    pt[13] = a[5]; pt[14] = a[4]; pt[15] = a[3];
    mbedtls_aes_context aes;
    mbedtls_aes_init(&aes);
    bool ok = mbedtls_aes_setkey_enc(&aes, key, 128) == 0 &&
              mbedtls_aes_crypt_ecb(&aes, MBEDTLS_AES_ENCRYPT, pt, ct) == 0;
    mbedtls_aes_free(&aes);
    return ok && a[0] == ct[15] && a[1] == ct[14] && a[2] == ct[13];
}
#endif

static volatile int s_pstRingStatus = -1;
static void pstRingDone(const uint8_t*, uint8_t status, uint8_t) { s_pstRingStatus = status; }

int bleGattPortSelfTest(void) {
    int fail = 0;
    char d[96];
    auto check = [&](const char* n, bool ok, const char* det = "") {
        Serial.printf("[PST] ble.%s %s %s\n", n, ok ? "PASS" : "FAIL", det);
        if (!ok) fail++;
    };

    char info[160] = {0};
    int len = snprintf(info, sizeof(info), "x");
    len = deviceInfoKeyed(info, len, sizeof(info));
    bool hasProto = false, hasEpoch = false, hasBoot = false, hasSpool = false, hasPk = false;
    bool hasPinFlag = !OUISPY_BLE_SECURE;
    for (int i = 0; i < len; i += strlen(info + i) + 1) {
#if OUISPY_BLE_SECURE
        hasPinFlag |= strcmp(info + i, s_blePin == BLE_PIN_DEFAULT ? "pindef=1" : "pindef=0") == 0;
#endif
        hasProto |= strcmp(info + i, "proto=2") == 0;
        hasEpoch |= strncmp(info + i, "epoch=", 6) == 0 && strlen(info + i) == 14;
        hasBoot |= strncmp(info + i, "boot=", 5) == 0 && s_bootCount > 0;
        hasSpool |= strcmp(info + i, "spool=1") == 0;
        hasPk |= strncmp(info + i, "pk=", 3) == 0;
    }
    snprintf(d, sizeof(d), "boot=%lu epoch=%08lx", (unsigned long)s_bootCount, (unsigned long)s_bootEpoch);
    check("device_info_keyed_fields", hasProto && hasEpoch && hasBoot && hasSpool && !hasPk && hasPinFlag, d);

    DetectionEvent ev = {};
    ev.engine_id = ENGINE_DETECTOR;
    ev.ext.detector.confidence = DET_CONF_VERIFIED;
    ev.ext.detector.is_full_mac = 1;
    ev.ext.detector.evidence = DET_EV_NAME | DET_EV_COMPANY_ID;
    strcpy(ev.ext.detector.filter_desc, "AB");
    uint8_t buf[200];
    size_t pl = packDetection(&ev, buf);
    check("detector_packet_carries_confidence", pl == 54 && buf[52] == DET_CONF_VERIFIED && buf[19] == 1 && buf[20] == 'A');
    check("detector_packet_carries_evidence", buf[53] == (DET_EV_NAME | DET_EV_COMPANY_ID));

#if OUISPY_BLE_SECURE
    int insecure = 0, total = 0;
    NimBLEService* svc = pServer ? pServer->getServiceByUUID(SVC_UUID) : nullptr;
    if (svc) {
        for (NimBLECharacteristic* c : svc->getCharacteristics()) {
            uint16_t p = c->getProperties();
            total++;
            if ((p & NIMBLE_PROPERTY::READ) && !(p & NIMBLE_PROPERTY::READ_ENC)) insecure++;
            if ((p & (NIMBLE_PROPERTY::WRITE | NIMBLE_PROPERTY::WRITE_NR)) &&
                !(p & NIMBLE_PROPERTY::WRITE_ENC)) insecure++;
        }
    }
    snprintf(d, sizeof(d), "%d chars, %d unprotected", total, insecure);
    check("all_characteristics_need_enc", svc && total > 20 && insecure == 0, d);

#if MYNEWT_VAL(BLE_HOST_BASED_PRIVACY)
    NimBLEAddress own = NimBLEDevice::getAddress();
    const uint8_t* v = own.getBase()->val;
    snprintf(d, sizeof(d), "type=%u msb=0x%02x", (unsigned)own.getType(), v[5]);
    check("own_address_is_rpa", own.getType() == BLE_ADDR_RANDOM && (v[5] & 0xC0) == 0x40, d);
#endif
    const uint8_t* hostIrk = nullptr;
    ble_hs_pvcy_our_irk(&hostIrk);
#if MYNEWT_VAL(BLE_HOST_BASED_PRIVACY)
    struct ble_store_key_local_irk lk = {};
    struct ble_store_value_local_irk lv = {};
    ble_hs_id_copy_addr(BLE_ADDR_PUBLIC, lk.addr.val, nullptr);
    lk.addr.type = BLE_ADDR_PUBLIC;
    const uint8_t* irkRef = ble_store_read_local_irk(&lk, &lv) == 0 ? lv.irk : nullptr;
#else
    const uint8_t* irkRef = s_irkReady ? s_irk : nullptr;
#endif
    check("host_irk_is_persisted_irk", hostIrk && irkRef && memcmp(hostIrk, irkRef, 16) == 0);
#if MYNEWT_VAL(BLE_HOST_BASED_PRIVACY)
    check("rpa_resolves_with_irk", irkRef && pstRpaResolves(v, irkRef));
    uint8_t before[6];
    memcpy(before, v, 6);
    ble_hs_set_rpa_timeout(2);
    vTaskDelay(pdMS_TO_TICKS(5000));
    NimBLEAddress own2 = NimBLEDevice::getAddress();
    const uint8_t* v2 = own2.getBase()->val;
    snprintf(d, sizeof(d), "msb 0x%02x -> 0x%02x", before[5], v2[5]);
    check("rpa_rotates_and_still_resolves", memcmp(before, v2, 6) != 0 && (v2[5] & 0xC0) == 0x40 && pstRpaResolves(v2, s_irk), d);
    ble_hs_set_rpa_timeout(CONFIG_BT_NIMBLE_RPA_TIMEOUT);
#endif

    check("irk_persisted", s_irkReady);

    uint8_t irkBefore[16];
    memcpy(irkBefore, s_irk, 16);
    bleSecLoadKeys();
    check("irk_stable_across_load", memcmp(irkBefore, s_irk, 16) == 0);

    check("sc_bonded_pairing_config", ble_hs_cfg.sm_sc_only == 0 && ble_hs_cfg.sm_sc == 1 && ble_hs_cfg.sm_bonding == 1);
    check("pairing_open_rules",
          blePairingOpenFor(0, false, 1000, 0) &&
          blePairingOpenFor(1, true, 1000, 1001) &&
          !blePairingOpenFor(1, true, 1001, 1001) &&
          !blePairingOpenFor(1, false, 1000, 2000) &&
          blePairingOpenFor(1, true, 0xFFFFFFF0UL, 10) &&
          !blePairingOpenFor(1, true, 11, 10));
    check("rpa_timeout_range",
          bleRpaPickTimeout(0) == BLE_RPA_MIN_S &&
          bleRpaPickTimeout(BLE_RPA_MAX_S - BLE_RPA_MIN_S) == BLE_RPA_MAX_S &&
          bleRpaPickTimeout(BLE_RPA_MAX_S - BLE_RPA_MIN_S + 1) == BLE_RPA_MIN_S &&
          bleRpaPickTimeout(0xFFFFFFFFUL) >= BLE_RPA_MIN_S &&
          bleRpaPickTimeout(0xFFFFFFFFUL) <= BLE_RPA_MAX_S);
    bool wasOpen = s_advOpen;
    bleAdvApply(false);
    const std::vector<uint8_t>& closedAdv = NimBLEDevice::getAdvertising()->getAdvertisementData().getPayload();
    snprintf(d, sizeof(d), "adv_len=%u", (unsigned)closedAdv.size());
    check("closed_advert_is_flags_only", closedAdv.size() == 3 && closedAdv[1] == BLE_HS_ADV_TYPE_FLAGS, d);
    bleAdvApply(wasOpen);
#endif

    Preferences hp;
    hp.begin("ouispy-hw", true);
    uint8_t savedPol = hp.getUChar("radio_pol", 0);
    hp.end();
    radioPolicyApply(RADIO_POL_ACTIVE_PROBE | RADIO_POL_PASSIVE_BLE);
    bool on = wifiActiveProbeAllowed() && !bleCoexActiveScanAllowed();
    radioPolicyApply(0);
    bool off = !wifiActiveProbeAllowed() && bleCoexActiveScanAllowed();
    radioPolicyApply(savedPol);
    check("radio_policy_gates", on && off);

    static const uint8_t otaVec[102] = {
        0xe9, 0x4f, 0x55, 0x49, 0x2d, 0x53, 0x50, 0x59, 0x20, 0x4f, 0x54, 0x41, 0x20, 0x73, 0x69, 0x67,
        0x6e, 0x61, 0x74, 0x75, 0x72, 0x65, 0x20, 0x74, 0x65, 0x73, 0x74, 0x20, 0x76, 0x65, 0x63, 0x74,
        0x6f, 0x72, 0x4f, 0x53, 0x47, 0x31, 0xea, 0xe9, 0xe4, 0xfb, 0x1a, 0xef, 0x65, 0x68, 0x59, 0x86,
        0x40, 0x90, 0x63, 0x20, 0x86, 0x37, 0x48, 0x5a, 0x81, 0x55, 0x06, 0x1d, 0xc7, 0xe6, 0x91, 0x0d,
        0x9e, 0x9e, 0x32, 0x5f, 0xd2, 0x34, 0x2c, 0x60, 0xeb, 0x86, 0x89, 0x5c, 0x1f, 0x4e, 0x91, 0xc9,
        0x25, 0xc5, 0x29, 0x44, 0xaa, 0xac, 0x12, 0x09, 0xbe, 0xdb, 0xd5, 0x6b, 0xb8, 0x2a, 0x1a, 0x2d,
        0x1c, 0x18, 0xe8, 0x9a, 0x8b, 0xd0,
    };
    const esp_partition_t* otaPart = esp_ota_get_next_update_partition(NULL);
    auto otaVecAccepted = [&](int flipIndex, uint32_t claimedLen) {
        uint8_t blob[sizeof(otaVec)];
        memcpy(blob, otaVec, sizeof(blob));
        if (flipIndex >= 0) blob[flipIndex] ^= 0x01;
        if (esp_partition_erase_range(otaPart, 0, 4096) != ESP_OK) return false;
        if (esp_partition_write(otaPart, 0, blob, sizeof(blob)) != ESP_OK) return false;
        return otaSigVerifyPartition(otaPart, claimedLen);
    };
    const uint32_t otaVecLen = sizeof(otaVec);
    const bool otaSigok = otaPart && otaVecAccepted(-1, otaVecLen);
    check("ota_sig_accepts_signed", otaSigok);
    check("ota_sig_rejects_changed_image", otaSigok && !otaVecAccepted(5, otaVecLen));
    check("ota_sig_rejects_changed_signature", otaSigok && !otaVecAccepted(otaVecLen - 1, otaVecLen));
    check("ota_sig_rejects_no_trailer", otaSigok && !otaVecAccepted(-1, otaVecLen - 68));
    check("ota_sig_rejects_bad_magic", otaSigok && !otaVecAccepted(34, otaVecLen));
    check("ota_sig_rejects_short_length", otaSigok && !otaVecAccepted(-1, otaVecLen - 1));
    check("ota_sig_rejects_oversize_length", otaSigok && !otaVecAccepted(-1, otaPart->size + 1));
    if (otaPart) esp_partition_erase_range(otaPart, 0, 4096);

    s_pstRingStatus = -1;
    const uint8_t absent[6] = {0xC2, 0x00, 0x00, 0x00, 0x00, 0x01};
    bool started = trackerRingStart(absent, BLE_ADDR_RANDOM, pstRingDone);
    bool busy = started && !trackerRingStart(absent, BLE_ADDR_RANDOM, pstRingDone);
    uint32_t t0 = millis();
    while (s_pstRingStatus < 0 && millis() - t0 < 15000) vTaskDelay(pdMS_TO_TICKS(100));
    snprintf(d, sizeof(d), "status=%d after %lums", s_pstRingStatus, (unsigned long)(millis() - t0));
    check("tracker_ring_absent_tag_no_connect", started && busy && s_pstRingStatus == TRACKER_RING_NO_CONNECT, d);
    return fail;
}
#endif
