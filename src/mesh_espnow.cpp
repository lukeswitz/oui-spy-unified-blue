// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#include "mesh_espnow.h"
#include "opsec_mac.h"
#include "engine_registry.h"
#include "engines/wardrive.h"
#include "ignore_list.h"
#include "engines/detector.h"
#include "engines/enow_hub.h"
#include "wifi_ota_handler.h"
#include "ota_handler.h"
#include "radio_coex.h"
#include "ble_coex.h"
#include <stddef.h>
#include "ble_gatt.h"
#include <Arduino.h>
#include <esp_now.h>
#include <esp_wifi.h>
#include <WiFi.h>
#include <mbedtls/gcm.h>
#include <string.h>
#include <math.h>
#include <esp_ota_ops.h>

extern bool hwGpsActive(void);
#include <Preferences.h>
#ifdef OUISPY_NIMBLE2
#include <freertos/idf_additions.h>
#define MESH_QUEUE_CREATE(n, sz) xQueueCreateWithCaps((n), (sz), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT)
#else
#define MESH_QUEUE_CREATE(n, sz) xQueueCreate((n), (sz))
#endif

volatile MeshConfig meshCurrentConfig = {};
volatile MeshStatus meshCurrentStatus = {};

static mbedtls_gcm_context gcmCtx;
static bool gcmReady = false;
static uint64_t txCounter = 0;
static uint32_t g_meshSessionSalt = 0;
static char localNodeId[MESH_NODE_ID_LEN] = {};
static volatile bool g_mgrPhoneConnected = false;
static volatile uint32_t g_mgrPhoneSeenMs = 0;
#ifdef OUISPY_SPOOL_STRESS
volatile uint32_t g_spoolStressAwayRx = 0;
#endif
static SemaphoreHandle_t meshMutex = NULL;
static SemaphoreHandle_t gcmMutex = NULL;

#define MESH_CMD_PENDING_MAX  16
#define MESH_CMD_RETRY_MS     300
#define MESH_CMD_MAX_RETRIES  20
#define MESH_ACK_DEDUPE_SLOTS 8

struct PendingCmd {
    bool     in_use;
    uint8_t  seq;
    uint8_t  command;
    uint8_t  engine_id;
    uint8_t  payload[32];
    uint8_t  payload_len;
    uint32_t last_send_ms;
    uint8_t  retries_left;
    uint8_t  max_retries;
    bool     acked;
    uint8_t  acks;
    uint8_t  expected;
    uint32_t created_ms;
};
static PendingCmd pendingCmds[MESH_CMD_PENDING_MAX] = {};
static SemaphoreHandle_t pendingMutex = NULL;

#define MESH_CMD_DEAF_THRESHOLD 3
struct CmdHealth {
    char     id[MESH_NODE_ID_LEN];
    uint8_t  misses;
    uint32_t last_ack_ms;
};
static CmdHealth cmdHealth[MESH_LIVE_NODES_MAX] = {};

static CmdHealth* cmdHealthSlot(const char* id) {
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
        if (memcmp(cmdHealth[i].id, id, MESH_NODE_ID_LEN) == 0 && cmdHealth[i].id[0]) {
            return &cmdHealth[i];
        }
    }
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
        if (cmdHealth[i].id[0] == 0) {
            memcpy(cmdHealth[i].id, id, MESH_NODE_ID_LEN);
            return &cmdHealth[i];
        }
    }
    return &cmdHealth[0];
}

static void cmdHealthAck(const char* id) {
    CmdHealth* h = cmdHealthSlot(id);
    if (h->misses >= MESH_CMD_DEAF_THRESHOLD) {
        Serial.printf("[MESH-CMD-HEALTH] node %.4s recovered (was deaf)\n", id);
    }
    h->misses = 0;
    h->last_ack_ms = millis();
}

static bool cmdNodeDeaf(const char* id) {
    CmdHealth* h = cmdHealthSlot(id);
    return h->misses >= MESH_CMD_DEAF_THRESHOLD;
}

static void cmdHealthMiss(const char* id) {
    CmdHealth* h = cmdHealthSlot(id);
    if (h->misses < 255) h->misses++;
    if (h->misses == MESH_CMD_DEAF_THRESHOLD) {
        Serial.printf("[MESH-CMD-HEALTH] node %.4s marked DEAF (%u consec misses) — dropped from ACK expected\n",
                      id, h->misses);
    }
}

volatile uint32_t g_meshCmdRx = 0;
volatile uint32_t g_meshRxWin = 0;
volatile uint32_t g_meshRawRx = 0;
volatile bool g_meshManagerActive = true;
static TaskHandle_t      retryTaskHandle = NULL;
static uint8_t           seqCounter = 0;
static const uint8_t     kBroadcastDst[6] = {0xFF,0xFF,0xFF,0xFF,0xFF,0xFF};

static uint8_t s_meshBand = WIFI_BAND_24 | WIFI_BAND_5;
static uint8_t s_nodeBand = 0;

static void meshApplyNodeBand(const MeshCommandPacket* cmd) {
#ifdef OUISPY_DUAL_BAND
    const uint8_t at = CFG_TGT_OVERHEAD + 14;
    if (cmd->command != 0x10 || cmd->engine_id != ENGINE_WARDRIVE || cmd->payload_len <= at) return;
    if (cmd->payload[0] != CFG_TGT_PREFIX || memcmp(cmd->payload + 1, localNodeId, MESH_NODE_ID_LEN - 1) != 0) return;
    uint8_t band = cmd->payload[at] & (WIFI_BAND_24 | WIFI_BAND_5);
    if (band == s_nodeBand) return;
    s_nodeBand = band;
    Serial.printf("[WARDRIVE] node band 0x%02X (mesh band 0x%02X)\n", band, s_meshBand);
    engineApplyWifiBand(band ? band : s_meshBand);
#else
    (void)cmd;
#endif
}

static void sendAckPacket(const MeshCommandPacket* cmd);
static void nodeStatusIfTargeted(const MeshCommandPacket* cmd);
static void nodeSendFilterAck(uint8_t seq, const uint8_t* data, size_t n);
static void nodeApplyFilterOp(const uint8_t* plain, size_t plainLen);
static void sendOneSweep(const uint8_t* encrypted, size_t encLen);
static void sendOnHome(const uint8_t* data, size_t len);
static void sendOnHomeRestore(const uint8_t* data, size_t len);
static bool sendOnRendezvous(const uint8_t* data, size_t len);
static void retryTaskFn(void* arg);

static volatile bool      pendingInviteApply = false;
static MeshConfig         pendingInviteCfg = {};
static SemaphoreHandle_t  inviteMutex = NULL;
static SemaphoreHandle_t  txMutex = NULL;

#define MESH_RENDEZVOUS_CH      meshChannel()
#define MESH_CHAN_NS            "ouispy-mesh"
#define MESH_CHAN_KEY           "ch"
#define MESH_FOLLOW_HITS        3
#define MESH_FOLLOW_WINDOW_MS   15000UL
static_assert(MESH_NODE_ID_LEN == MESH_CHAN_ID_LEN, "chan id length");
static_assert(MESH_CHAN_ROWS == MESH_LIVE_NODES_MAX, "chan rows");
static_assert(MESH_CHAN_PREPARE == MCP_PREPARE && MESH_CHAN_COMMIT == MCP_COMMIT &&
              MESH_CHAN_CANCEL == MCP_CANCEL, "chan phases");
static_assert(MESH_CHAN_ACK_PREPARED == 0 && MESH_CHAN_ACK_ALREADY == 1, "chan ack codes");

static volatile uint8_t  g_meshCh = 0;
static portMUX_TYPE      g_chanMux = portMUX_INITIALIZER_UNLOCKED;
static MeshChanNode      g_chanNode;
#ifdef OUISPY_ROLE_MANAGER
static MeshChanMgr       g_chanMgr;
#endif
static volatile uint32_t g_mgrHeardMs = 0;
static char g_mgrLastId[MESH_NODE_ID_LEN] = {};
static volatile uint32_t g_healRefMs = 0;
static volatile uint32_t g_healWaitMs = MESH_HEAL_FIRST_MS;
static volatile bool     g_healing = false;
static volatile uint8_t  g_healHit = 0;

static uint8_t meshChanLoad(void) {
    uint8_t v = MESH_CH_DEFAULT;
    Preferences p;
    if (p.begin(MESH_CHAN_NS, false)) {
        v = meshChanClamp(p.getUChar(MESH_CHAN_KEY, MESH_CH_DEFAULT));
        p.end();
    }
    return v;
}

static void meshChanSave(uint8_t ch) {
    Preferences p;
    if (p.begin(MESH_CHAN_NS, false)) {
        if (p.getUChar(MESH_CHAN_KEY, 0) != ch) p.putUChar(MESH_CHAN_KEY, ch);
        p.end();
    }
}

uint8_t meshChannel(void) {
    uint8_t c = g_meshCh;
    if (c) return c;
    c = meshChanLoad();
    g_meshCh = c;
    return c;
}

bool meshHealing(void) { return g_healing; }

static void noteMgrHeard(void) {
    uint32_t now = millis();
    g_mgrHeardMs = now ? now : 1;
    g_healRefMs = now;
    g_healWaitMs = MESH_HEAL_FIRST_MS;
}

#if defined(OUISPY_LOWRAM) || defined(OUISPY_NIMBLE2)
#define MESH_TX_QUEUE_DEPTH     12
#else
#define MESH_TX_QUEUE_DEPTH     128
#endif
#define MESH_TX_MAX_LEN         250
#define MESH_TX_DRAIN_PERIOD_MS 20
#define MESH_TX_DRAIN_BURST     64

#define MESH_TX_DEDUP_SLOTS     128
#define MESH_TX_DEDUP_MS        60000

struct TxDedupSlot {
    uint32_t hash;
    uint32_t ts;
};
static TxDedupSlot txDedup[MESH_TX_DEDUP_SLOTS] = {};

static inline uint32_t fnv1a(const uint8_t* p, size_t n) {
    uint32_t h = 0x811c9dc5u;
    for (size_t i = 0; i < n; i++) { h ^= p[i]; h *= 0x01000193u; }
    return h;
}

void meshResetTxDedup(void) {
    memset(txDedup, 0, sizeof(txDedup));
}

static bool txDedupCheck(uint8_t engine_id, const uint8_t mac[6], uint8_t channel) {
    uint8_t buf[8] = { engine_id, channel, mac[0],mac[1],mac[2],mac[3],mac[4],mac[5] };
    uint32_t h = fnv1a(buf, sizeof(buf));
    uint32_t now = millis();
    uint32_t oldest = 0xFFFFFFFFu;
    int oldestIdx = 0;
    for (int i = 0; i < MESH_TX_DEDUP_SLOTS; i++) {
        if (txDedup[i].hash == h && (now - txDedup[i].ts) < MESH_TX_DEDUP_MS) {
            return true;
        }
        if (txDedup[i].ts < oldest) { oldest = txDedup[i].ts; oldestIdx = i; }
    }
    txDedup[oldestIdx].hash = h;
    txDedup[oldestIdx].ts = now;
    return false;
}

static void txDedupForget(uint8_t engine_id, const uint8_t mac[6], uint8_t channel) {
    uint8_t buf[8] = { engine_id, channel, mac[0],mac[1],mac[2],mac[3],mac[4],mac[5] };
    uint32_t h = fnv1a(buf, sizeof(buf));
    for (int i = 0; i < MESH_TX_DEDUP_SLOTS; i++) {
        if (txDedup[i].hash == h) { txDedup[i].hash = 0; txDedup[i].ts = 0; }
    }
}

struct MeshTxItem {
    uint16_t len;
    uint8_t  data[MESH_TX_MAX_LEN];
};
static QueueHandle_t meshTxQueue = NULL;
static TaskHandle_t  meshTxTaskHandle = NULL;

#ifdef OUISPY_ROLE_MANAGER
#define MGR_BATCH_QUEUE_DEPTH 14
struct MgrBatchItem {
    uint16_t len;
    uint8_t  data[sizeof(MeshDetectionBatchPacket)];
};
static QueueHandle_t mgrBatchQueue = NULL;
#endif
static void meshTxTaskFn(void* arg);
static bool enqueueTx(const uint8_t* data, size_t len);

#ifndef OUISPY_ROLE_MANAGER
#define MESH_DET_BATCH_MAX_FRAMES 16
typedef struct {
    uint8_t mac[6];
    int8_t  rssi;
    uint8_t channel;
    uint8_t method;
    uint8_t auth;
    uint8_t namelen;
    char    name[MESH_DET_REC_NAME_MAX];
    uint8_t ielen;
    uint8_t ie[MESH_DET_REC_ADV_MAX];
} DetRec;
static QueueHandle_t detRecQueue = NULL;
static void flushDetBatches(void);

static bool detRecBacklogHigh(void) {
    if (!detRecQueue) return false;
    UBaseType_t used = uxQueueMessagesWaiting(detRecQueue);
    return used > 0 && uxQueueSpacesAvailable(detRecQueue) <= used;
}
#ifdef OUISPY_NETCOUNT
static void ncInjectTaskFn(void* arg);
#endif
#endif

static MeshAutoPcapEventPacket latestAutoPcapEvent = {};
static uint32_t                latestAutoPcapEventMs = 0;
static SemaphoreHandle_t       autoPcapEventMutex = NULL;

static MeshLiveNode liveNodes[MESH_LIVE_NODES_MAX] = {};
static volatile bool gNewNodeJoined = false;
static SemaphoreHandle_t liveMutex = NULL;

#define MESH_FLEET_MAC_MAX 24
static uint8_t fleetMacs[MESH_FLEET_MAC_MAX][6];
static volatile int fleetMacCount = 0;

void meshAddFleetMac(const uint8_t* mac) {
    if (!mac) return;
    static const uint8_t zero[6]  = {0, 0, 0, 0, 0, 0};
    static const uint8_t bcast[6] = {0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF};
    if (memcmp(mac, zero, 6) == 0 || memcmp(mac, bcast, 6) == 0) return;
    int n = fleetMacCount;
    for (int i = 0; i < n; i++)
        if (memcmp(fleetMacs[i], mac, 6) == 0) return;
    if (n < MESH_FLEET_MAC_MAX) {
        memcpy(fleetMacs[n], mac, 6);
        fleetMacCount = n + 1;
    }
}

bool meshIsFleetMac(const uint8_t* mac) {
    if (!mac) return false;
    int n = fleetMacCount;
    for (int i = 0; i < n; i++)
        if (memcmp(fleetMacs[i], mac, 6) == 0) return true;
    return false;
}

#ifndef OUISPY_ROLE_MANAGER
static portMUX_TYPE g_mgrMacMux = portMUX_INITIALIZER_UNLOCKED;
static uint8_t g_mgrMac[6];
static bool g_mgrMacKnown = false;
static uint32_t g_mgrMacSeenMs = 0;
#define MESH_MGR_MAC_REPIN_MS 10000

static void noteManagerMac(const uint8_t* mac) {
    if (!mac) return;
    const uint32_t now = millis();
    portENTER_CRITICAL(&g_mgrMacMux);
    if (g_mgrMacKnown && memcmp(g_mgrMac, mac, 6) == 0) {
        g_mgrMacSeenMs = now;
    } else if (!g_mgrMacKnown || (uint32_t)(now - g_mgrMacSeenMs) > MESH_MGR_MAC_REPIN_MS) {
        memcpy(g_mgrMac, mac, 6);
        g_mgrMacKnown = true;
        g_mgrMacSeenMs = now;
    }
    portEXIT_CRITICAL(&g_mgrMacMux);
}

static bool managerUnicastDest(uint8_t out[6]) {
    static uint8_t s_peer[6];
    static bool s_havePeer = false;
    portENTER_CRITICAL(&g_mgrMacMux);
    const bool known = g_mgrMacKnown;
    if (known) memcpy(out, g_mgrMac, 6);
    portEXIT_CRITICAL(&g_mgrMacMux);
    if (!known) return false;
    if (s_havePeer && memcmp(s_peer, out, 6) != 0) {
        esp_now_del_peer(s_peer);
        s_havePeer = false;
    }
    if (!esp_now_is_peer_exist(out)) {
        esp_now_peer_info_t p = {};
        memcpy(p.peer_addr, out, 6);
        p.channel = 0;
        p.ifidx = WIFI_IF_STA;
        p.encrypt = false;
        if (esp_now_add_peer(&p) != ESP_OK) return false;
        memcpy(s_peer, out, 6);
        s_havePeer = true;
    }
    return true;
}
#endif

#define MESH_RSSI_SLOTS 16
#define MESH_RSSI_FRESH_MS 4000
#define MESH_RSSI_STALE_MS 15000
struct RssiSlot {
    uint8_t  mac[6];
    int8_t   rssi;
    uint32_t ms;
};
static RssiSlot g_rssiSlots[MESH_RSSI_SLOTS] = {};
static portMUX_TYPE g_rssiMux = portMUX_INITIALIZER_UNLOCKED;

static inline bool WIFI_RX_ATTR macEq6(const uint8_t* a, const uint8_t* b) {
    for (int i = 0; i < 6; i++) if (a[i] != b[i]) return false;
    return true;
}

void WIFI_RX_ATTR meshNoteRssi(const uint8_t* mac, int rssi) {
    if (!mac) return;
    if (rssi < -127) rssi = -127;
    if (rssi > 0) rssi = 0;
    uint32_t now = millis();
    portENTER_CRITICAL_ISR(&g_rssiMux);
    int slot = -1, oldest = 0;
    uint32_t oldestMs = 0xFFFFFFFFu;
    for (int i = 0; i < MESH_RSSI_SLOTS; i++) {
        if (g_rssiSlots[i].ms != 0 && macEq6(g_rssiSlots[i].mac, mac)) { slot = i; break; }
        if (g_rssiSlots[i].ms < oldestMs) { oldestMs = g_rssiSlots[i].ms; oldest = i; }
    }
    if (slot < 0) {
        slot = oldest;
        for (int i = 0; i < 6; i++) g_rssiSlots[slot].mac[i] = mac[i];
        g_rssiSlots[slot].rssi = (int8_t)rssi;
    } else if ((now - g_rssiSlots[slot].ms) < MESH_RSSI_FRESH_MS) {
        g_rssiSlots[slot].rssi = (int8_t)(((int)g_rssiSlots[slot].rssi * 3 + rssi) / 4);
    } else {
        g_rssiSlots[slot].rssi = (int8_t)rssi;
    }
    g_rssiSlots[slot].ms = now ? now : 1;
    portEXIT_CRITICAL_ISR(&g_rssiMux);
}

static int8_t rssiForMac(const uint8_t* mac) {
    if (!mac) return MESH_RSSI_UNKNOWN;
    int8_t r = MESH_RSSI_UNKNOWN;
    uint32_t now = millis();
    portENTER_CRITICAL(&g_rssiMux);
    for (int i = 0; i < MESH_RSSI_SLOTS; i++) {
        if (g_rssiSlots[i].ms != 0 && macEq6(g_rssiSlots[i].mac, mac)) {
            if ((now - g_rssiSlots[i].ms) < MESH_RSSI_FRESH_MS) r = g_rssiSlots[i].rssi;
            break;
        }
    }
    portEXIT_CRITICAL(&g_rssiMux);
    return r;
}

#ifndef OUISPY_NIMBLE2
void WIFI_RX_ATTR meshRxTap(void* buf, int type) {
    if (type != WIFI_PKT_MGMT || !buf) return;
    const wifi_promiscuous_pkt_t* p = (const wifi_promiscuous_pkt_t*)buf;
    const uint8_t* f = p->payload;
    if (p->rx_ctrl.sig_len < 28 || f[0] != 0xD0) return;
    if (f[24] != 127 || f[25] != 0x18 || f[26] != 0xFE || f[27] != 0x34) return;
    const uint8_t* src = f + 10;
    int n = fleetMacCount;
    for (int i = 0; i < n; i++) {
        if (macEq6(fleetMacs[i], src)) { meshNoteRssi(src, p->rx_ctrl.rssi); return; }
    }
}
#endif

static void recordLiveNode(const char* id, uint8_t role, uint8_t engines, uint32_t fw_version = 0,
                           int8_t rssi = MESH_RSSI_UNKNOWN) {
    if (!liveMutex) return;
    if (id[0] == 0) return;
    if (memcmp(id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
    if (role == MESH_ROLE_MANAGER) {
        memcpy(g_mgrLastId, id, MESH_NODE_ID_LEN);
        noteMgrHeard();
    } else if (g_mgrLastId[0] != 0 && memcmp(id, g_mgrLastId, MESH_NODE_ID_LEN) == 0) {
        noteMgrHeard();
    }
    if (xSemaphoreTake(liveMutex, pdMS_TO_TICKS(5)) != pdTRUE) return;
    int freeSlot = -1;
    int oldest = 0;
    uint32_t oldestMs = 0xFFFFFFFFu;
    uint32_t now = millis();
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
        if (liveNodes[i].id[0] == 0) {
            if (freeSlot < 0) freeSlot = i;
            continue;
        }
        if (memcmp(liveNodes[i].id, id, MESH_NODE_ID_LEN) == 0) {
            liveNodes[i].last_ms = now;
            liveNodes[i].role = role;
            liveNodes[i].active_engines = engines;
            if (fw_version) liveNodes[i].fw_version = fw_version;
            if (rssi != MESH_RSSI_UNKNOWN) { liveNodes[i].rssi = rssi; liveNodes[i].rssi_ms = now ? now : 1; }
            xSemaphoreGive(liveMutex);
            return;
        }
        if (liveNodes[i].last_ms < oldestMs) {
            oldestMs = liveNodes[i].last_ms;
            oldest = i;
        }
    }
    int slot = (freeSlot >= 0) ? freeSlot : oldest;
    memcpy(liveNodes[slot].id, id, MESH_NODE_ID_LEN);
    liveNodes[slot].last_ms = now;
    liveNodes[slot].role = role;
    liveNodes[slot].active_engines = engines;
    liveNodes[slot].active_ext = 0;
    liveNodes[slot].fw_version = fw_version;
    liveNodes[slot].board = 0;
    liveNodes[slot].temp_c = OUISPY_TEMP_UNKNOWN;
    liveNodes[slot].rssi = rssi;
    liveNodes[slot].rssi_ms = rssi != MESH_RSSI_UNKNOWN ? (now ? now : 1) : 0;
    gNewNodeJoined = true;
    xSemaphoreGive(liveMutex);
}

bool meshConsumeNewNodeJoined(void) {
    bool v = gNewNodeJoined;
    gNewNodeJoined = false;
    return v;
}

void meshMarkNodesEngine(uint8_t engine, bool on) {
    if (!liveMutex || engine >= ENGINE_COUNT) return;
    const bool ext = engine >= ENGINE_COUNT_V1;
    uint8_t bit = (uint8_t)(1u << (ext ? engine - ENGINE_COUNT_V1 : engine));
    if (xSemaphoreTake(liveMutex, pdMS_TO_TICKS(5)) != pdTRUE) return;
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
        if (liveNodes[i].id[0] == 0) continue;
        if (liveNodes[i].role == MESH_ROLE_MANAGER) continue;
        uint8_t& m = ext ? liveNodes[i].active_ext : liveNodes[i].active_engines;
        if (on) m |= bit;
        else    m &= (uint8_t)~bit;
    }
    xSemaphoreGive(liveMutex);
}

static void recordLiveSeen(const char* id) {
    if (!liveMutex) return;
    if (id[0] == 0) return;
    if (memcmp(id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
    if (xSemaphoreTake(liveMutex, pdMS_TO_TICKS(5)) != pdTRUE) return;
    uint32_t now = millis();
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
        if (liveNodes[i].id[0] == 0) continue;
        if (memcmp(liveNodes[i].id, id, MESH_NODE_ID_LEN) == 0) {
            liveNodes[i].last_ms = now;
            xSemaphoreGive(liveMutex);
            return;
        }
    }
    xSemaphoreGive(liveMutex);
    recordLiveNode(id, 0, 0);  // first sight only — HEARTBEAT fills in role+engines
}

int8_t meshChipTempC(void) {
#if CONFIG_IDF_TARGET_ESP32
    return OUISPY_TEMP_UNKNOWN;
#else
    float c = temperatureRead();
    if (isnan(c) || c < -100.0f || c > 127.0f) return OUISPY_TEMP_UNKNOWN;
    return (int8_t)lroundf(c);
#endif
}

static size_t appendNeighbors(uint8_t* out) {
    out[0] = 0;
    if (!liveMutex || xSemaphoreTake(liveMutex, pdMS_TO_TICKS(5)) != pdTRUE) return 1;
    uint32_t now = millis();
    uint8_t n = 0;
    for (int i = 0; i < MESH_LIVE_NODES_MAX && n < MESH_NBR_MAX; i++) {
        if (liveNodes[i].id[0] == 0 || (now - liveNodes[i].last_ms) > MESH_NODE_TIMEOUT_MS) continue;
        uint8_t* e = out + 1 + n * MESH_NBR_ENTRY;
        if (!meshIdToBytes(liveNodes[i].id, e)) continue;
        bool fresh = liveNodes[i].rssi_ms != 0 && (now - liveNodes[i].rssi_ms) < MESH_RSSI_STALE_MS;
        e[2] = (uint8_t)(fresh ? liveNodes[i].rssi : MESH_RSSI_UNKNOWN);
        n++;
    }
    xSemaphoreGive(liveMutex);
    out[0] = n;
    return 1 + (size_t)n * MESH_NBR_ENTRY;
}

size_t meshGetLiveNodes(MeshLiveNode* out, size_t maxOut, uint32_t ttl_ms) {
    if (!liveMutex || !out || maxOut == 0) return 0;
    if (xSemaphoreTake(liveMutex, pdMS_TO_TICKS(20)) != pdTRUE) return 0;
    uint32_t now = millis();
    size_t n = 0;
    for (int i = 0; i < MESH_LIVE_NODES_MAX && n < maxOut; i++) {
        if (liveNodes[i].id[0] == 0) continue;
        if ((now - liveNodes[i].last_ms) > ttl_ms) {
            memset(&liveNodes[i], 0, sizeof(liveNodes[i]));
            continue;
        }
        out[n++] = liveNodes[i];
    }
    xSemaphoreGive(liveMutex);
    return n;
}

static MeshNodeGpsEntry nodeGpsTable[MESH_LIVE_NODES_MAX] = {};

static void storeNodeGps(const MeshNodeGpsPacket* gp) {
    if (!liveMutex || !gp || !gp->source_node_id[0]) return;
    if (memcmp(gp->source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
    if (xSemaphoreTake(liveMutex, pdMS_TO_TICKS(5)) != pdTRUE) return;
    int slot = -1, oldest = 0;
    uint32_t oldestMs = 0xFFFFFFFFu;
    uint32_t now = millis();
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
        if (nodeGpsTable[i].id[0] == 0) {
            if (slot < 0) slot = i;
            continue;
        }
        if (memcmp(nodeGpsTable[i].id, gp->source_node_id, MESH_NODE_ID_LEN) == 0) {
            slot = i;
            break;
        }
        if (nodeGpsTable[i].rx_ms < oldestMs) {
            oldestMs = nodeGpsTable[i].rx_ms;
            oldest = i;
        }
    }
    if (slot < 0) slot = oldest;
    memcpy(nodeGpsTable[slot].id, gp->source_node_id, MESH_NODE_ID_LEN);
    nodeGpsTable[slot].lat_e7 = gp->lat_e7;
    nodeGpsTable[slot].lon_e7 = gp->lon_e7;
    nodeGpsTable[slot].alt_m = gp->alt_m;
    nodeGpsTable[slot].accuracy_dm = gp->accuracy_dm;
    nodeGpsTable[slot].sats = gp->satellites;
    nodeGpsTable[slot].rx_ms = now ? now : 1;
    xSemaphoreGive(liveMutex);
}

size_t meshGetNodeGps(MeshNodeGpsEntry* out, size_t maxOut, uint32_t ttl_ms) {
    if (!liveMutex || !out || maxOut == 0) return 0;
    if (xSemaphoreTake(liveMutex, pdMS_TO_TICKS(20)) != pdTRUE) return 0;
    uint32_t now = millis();
    size_t n = 0;
    for (int i = 0; i < MESH_LIVE_NODES_MAX && n < maxOut; i++) {
        if (nodeGpsTable[i].id[0] == 0) continue;
        if ((now - nodeGpsTable[i].rx_ms) > ttl_ms) {
            memset(&nodeGpsTable[i], 0, sizeof(nodeGpsTable[i]));
            continue;
        }
        out[n++] = nodeGpsTable[i];
    }
    xSemaphoreGive(liveMutex);
    return n;
}

static uint8_t livePeerCount(uint32_t ttl_ms) {
    if (!liveMutex || xSemaphoreTake(liveMutex, pdMS_TO_TICKS(20)) != pdTRUE) return 0;
    uint32_t now = millis();
    uint8_t n = 0;
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
        if (liveNodes[i].id[0] == 0) continue;
        if ((now - liveNodes[i].last_ms) <= ttl_ms) n++;
    }
    xSemaphoreGive(liveMutex);
    return n;
}

#ifdef OUISPY_ROLE_MANAGER
static MeshNodeDetail nodeDetails[MESH_LIVE_NODES_MAX] = {};
static SemaphoreHandle_t detailMutex = NULL;

static void storeNodeDetail(const MeshNodeStatusPacket* p) {
    if (!detailMutex || xSemaphoreTake(detailMutex, pdMS_TO_TICKS(10)) != pdTRUE) return;
    int slot = -1, oldest = 0;
    uint32_t oldestMs = 0xFFFFFFFFu;
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
        if (nodeDetails[i].id[0] == 0) { if (slot < 0) slot = i; continue; }
        if (memcmp(nodeDetails[i].id, p->source_node_id, MESH_NODE_ID_LEN) == 0) { slot = i; break; }
        if (nodeDetails[i].rx_ms < oldestMs) { oldestMs = nodeDetails[i].rx_ms; oldest = i; }
    }
    if (slot < 0) slot = oldest;
    MeshNodeDetail& d = nodeDetails[slot];
    memcpy(d.id, p->source_node_id, MESH_NODE_ID_LEN);
    d.fw_version = p->fw_version;
    d.uptime_s = p->uptime_s;
    d.rx_ms = millis();
    d.board = p->board;
    d.filter_macs = p->filter_macs;
    d.filter_uuids = p->filter_uuids;
    d.peer_count = p->peer_count;
    xSemaphoreGive(detailMutex);
}

size_t meshGetNodeDetails(MeshNodeDetail* out, size_t maxOut, uint32_t ttl_ms) {
    if (!detailMutex || !out || maxOut == 0) return 0;
    if (xSemaphoreTake(detailMutex, pdMS_TO_TICKS(20)) != pdTRUE) return 0;
    uint32_t now = millis();
    size_t n = 0;
    for (int i = 0; i < MESH_LIVE_NODES_MAX && n < maxOut; i++) {
        if (nodeDetails[i].id[0] == 0) continue;
        if ((now - nodeDetails[i].rx_ms) > ttl_ms) {
            memset(&nodeDetails[i], 0, sizeof(nodeDetails[i]));
            continue;
        }
        out[n++] = nodeDetails[i];
    }
    xSemaphoreGive(detailMutex);
    return n;
}

#define MESH_NBR_ROW_TTL_MS 30000
struct NbrRow {
    char         id[MESH_NODE_ID_LEN];
    uint32_t     ms;
    uint8_t      count;
    MeshNeighbor e[MESH_NBR_MAX];
};
static NbrRow nbrRows[MESH_LIVE_NODES_MAX] = {};

static void storeNeighbors(const char* id, const uint8_t* t, size_t avail) {
    if (avail < 1 || !detailMutex) return;
    uint8_t cnt = t[0];
    if (cnt > MESH_NBR_MAX || avail < 1 + (size_t)cnt * MESH_NBR_ENTRY) return;
    if (xSemaphoreTake(detailMutex, pdMS_TO_TICKS(10)) != pdTRUE) return;
    int slot = -1, oldest = 0;
    uint32_t oldestMs = 0xFFFFFFFFu;
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
        if (nbrRows[i].id[0] == 0) { if (slot < 0) slot = i; continue; }
        if (memcmp(nbrRows[i].id, id, MESH_NODE_ID_LEN) == 0) { slot = i; break; }
        if (nbrRows[i].ms < oldestMs) { oldestMs = nbrRows[i].ms; oldest = i; }
    }
    if (slot < 0) slot = oldest;
    NbrRow& r = nbrRows[slot];
    memcpy(r.id, id, MESH_NODE_ID_LEN);
    r.ms = millis();
    r.count = cnt;
    for (uint8_t i = 0; i < cnt; i++) {
        r.e[i].id[0] = t[1 + i * MESH_NBR_ENTRY];
        r.e[i].id[1] = t[2 + i * MESH_NBR_ENTRY];
        r.e[i].rssi = (int8_t)t[3 + i * MESH_NBR_ENTRY];
    }
    xSemaphoreGive(detailMutex);
}

size_t meshGetNeighborRows(MeshNeighborRow* out, size_t maxOut) {
    if (!out || maxOut == 0) return 0;
    size_t n = 0;
    uint8_t own[1 + MESH_NBR_MAX * MESH_NBR_ENTRY];
    appendNeighbors(own);
    if (meshIdToBytes(localNodeId, out[0].id)) {
        out[0].count = own[0];
        for (uint8_t i = 0; i < own[0]; i++) {
            out[0].e[i].id[0] = own[1 + i * MESH_NBR_ENTRY];
            out[0].e[i].id[1] = own[2 + i * MESH_NBR_ENTRY];
            out[0].e[i].rssi = (int8_t)own[3 + i * MESH_NBR_ENTRY];
        }
        n = 1;
    }
    if (!detailMutex || xSemaphoreTake(detailMutex, pdMS_TO_TICKS(20)) != pdTRUE) return n;
    uint32_t now = millis();
    for (int i = 0; i < MESH_LIVE_NODES_MAX && n < maxOut; i++) {
        if (nbrRows[i].id[0] == 0) continue;
        if ((now - nbrRows[i].ms) > MESH_NBR_ROW_TTL_MS) { memset(&nbrRows[i], 0, sizeof(nbrRows[i])); continue; }
        if (!meshIdToBytes(nbrRows[i].id, out[n].id)) continue;
        out[n].count = nbrRows[i].count;
        for (uint8_t k = 0; k < nbrRows[i].count; k++) out[n].e[k] = nbrRows[i].e[k];
        n++;
    }
    xSemaphoreGive(detailMutex);
    return n;
}

#define MESH_PUSH_OPEN_MS 40000
static uint8_t g_pushSeq = 0;
static uint8_t g_pushMacs = 0, g_pushUuids = 0, g_pushExpected = 0;
static uint32_t g_pushMs = 0;
static bool g_pushOpen = false;
static MeshFilterAck g_pushAcks[MESH_LIVE_NODES_MAX] = {};
static uint8_t g_pushAckCount = 0;

static uint8_t pushTrailerSeq(void) {
    if (!g_pushOpen) return 0;
    if ((millis() - g_pushMs) > MESH_PUSH_OPEN_MS) { g_pushOpen = false; return 0; }
    return g_pushSeq;
}

static void storeFilterAck(const MeshFilterAckPacket* a) {
    if (!detailMutex || xSemaphoreTake(detailMutex, pdMS_TO_TICKS(10)) != pdTRUE) return;
    if (a->push_seq == g_pushSeq) {
        int slot = -1;
        for (int i = 0; i < g_pushAckCount; i++)
            if (memcmp(g_pushAcks[i].id, a->source_node_id, MESH_NODE_ID_LEN) == 0) { slot = i; break; }
        if (slot < 0 && g_pushAckCount < MESH_LIVE_NODES_MAX) slot = g_pushAckCount++;
        if (slot >= 0) {
            memcpy(g_pushAcks[slot].id, a->source_node_id, MESH_NODE_ID_LEN);
            g_pushAcks[slot].status = a->status;
            g_pushAcks[slot].macs = a->filter_macs;
            g_pushAcks[slot].uuids = a->filter_uuids;
        }
        if (g_pushAckCount >= g_pushExpected) g_pushOpen = false;
    }
    xSemaphoreGive(detailMutex);
}

bool meshGetFilterPush(MeshFilterPush* out) {
    if (!detailMutex || !out || xSemaphoreTake(detailMutex, pdMS_TO_TICKS(20)) != pdTRUE) return false;
    bool have = g_pushSeq != 0;
    if (have) {
        out->seq = g_pushSeq;
        out->macs = g_pushMacs;
        out->uuids = g_pushUuids;
        out->expected = g_pushExpected;
        out->count = g_pushAckCount;
        memcpy(out->acks, g_pushAcks, sizeof(out->acks));
    }
    xSemaphoreGive(detailMutex);
    return have;
}

static uint8_t g_opSeq = 0, g_opCode = 0, g_opExpected = 0, g_opCount = 0;
struct MgrFilterOpMem {
    MeshFilterOpResult acks[MESH_LIVE_NODES_MAX];
    struct { char id[MESH_NODE_ID_LEN]; uint8_t seq, page; uint32_t ms; } seen[16];
};
static MgrFilterOpMem* g_opMem = nullptr;

static bool opMemCreate(void) {
    if (g_opMem) return true;
    void* m = heap_caps_calloc(1, sizeof(MgrFilterOpMem), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (!m) m = heap_caps_calloc(1, sizeof(MgrFilterOpMem), MALLOC_CAP_8BIT);
    g_opMem = (MgrFilterOpMem*)m;
    return g_opMem != nullptr;
}

static void storeFilterOpResult(const MeshFilterResultPacket* a) {
    if (!g_opMem || !detailMutex || xSemaphoreTake(detailMutex, pdMS_TO_TICKS(10)) != pdTRUE) return;
    MeshFilterOpResult* acks = g_opMem->acks;
    if (a->op_seq == g_opSeq) {
        int slot = -1;
        for (int i = 0; i < g_opCount; i++)
            if (memcmp(acks[i].id, a->source_node_id, MESH_NODE_ID_LEN) == 0) { slot = i; break; }
        if (slot < 0 && g_opCount < MESH_LIVE_NODES_MAX) slot = g_opCount++;
        if (slot >= 0) {
            memcpy(acks[slot].id, a->source_node_id, MESH_NODE_ID_LEN);
            acks[slot].status = a->status;
            acks[slot].macs = a->filter_macs;
            acks[slot].uuids = a->filter_uuids;
            acks[slot].rules = a->filter_rules;
            acks[slot].changed = a->changed;
            acks[slot].skipped = a->skipped;
        }
    }
    xSemaphoreGive(detailMutex);
}

bool meshGetFilterOp(MeshFilterOpState* out) {
    if (!g_opMem || !detailMutex || !out || xSemaphoreTake(detailMutex, pdMS_TO_TICKS(20)) != pdTRUE) return false;
    bool have = g_opSeq != 0;
    if (have) {
        out->seq = g_opSeq;
        out->op = g_opCode;
        out->expected = g_opExpected;
        out->count = g_opCount;
        memcpy(out->acks, g_opMem->acks, sizeof(out->acks));
    }
    xSemaphoreGive(detailMutex);
    return have;
}

static void relayFilterReport(const MeshFilterReportPacket* r, size_t plainLen) {
    if (!g_opMem) return;
    auto& seen = g_opMem->seen;
    static uint8_t seenIdx = 0;
    if (plainLen < offsetof(MeshFilterReportPacket, data)) return;
    uint8_t n = r->len;
    if (n > MESH_FILTERREPORT_MAX) n = MESH_FILTERREPORT_MAX;
    if (plainLen < offsetof(MeshFilterReportPacket, data) + n) return;
    uint32_t now = millis();
    for (int i = 0; i < 16; i++) {
        if (seen[i].ms != 0 && now - seen[i].ms < 5000 && seen[i].seq == r->op_seq && seen[i].page == r->page &&
            memcmp(seen[i].id, r->source_node_id, MESH_NODE_ID_LEN) == 0) return;
    }
    memcpy(seen[seenIdx].id, r->source_node_id, MESH_NODE_ID_LEN);
    seen[seenIdx].seq = r->op_seq;
    seen[seenIdx].page = r->page;
    seen[seenIdx].ms = now ? now : 1;
    seenIdx = (seenIdx + 1) % 16;
    bleGattNotifyNodeFilters(r->source_node_id, r->op_seq, r->page, r->pages, r->data, n);
}
#endif

static void deriveNonce(uint8_t nonce[MESH_NONCE_LEN], uint64_t counter) {
    memcpy(nonce, localNodeId, 4);
    memcpy(nonce + 4, &g_meshSessionSalt, 4);
    uint32_t c = (uint32_t)counter;
    memcpy(nonce + 8, &c, 4);
}

static bool encryptPacket(const uint8_t* plain, size_t plainLen,
                          uint8_t* out, size_t* outLen) {
    if (!gcmReady || !meshCurrentConfig.encryption_enabled) {
        memcpy(out, plain, plainLen);
        *outLen = plainLen;
        return true;
    }

    uint8_t nonce[MESH_NONCE_LEN];
    deriveNonce(nonce, txCounter++);

    uint8_t tag[MESH_TAG_LEN];
    memcpy(out, nonce, MESH_NONCE_LEN);

    if (gcmMutex) xSemaphoreTake(gcmMutex, portMAX_DELAY);
    int ret = mbedtls_gcm_crypt_and_tag(
        &gcmCtx, MBEDTLS_GCM_ENCRYPT,
        plainLen,
        nonce, MESH_NONCE_LEN,
        NULL, 0,
        plain,
        out + MESH_NONCE_LEN,
        MESH_TAG_LEN, tag
    );
    if (gcmMutex) xSemaphoreGive(gcmMutex);

    if (ret != 0) {
        Serial.printf("[MESH] Encrypt failed: %d\n", ret);
        return false;
    }

    memcpy(out + MESH_NONCE_LEN + plainLen, tag, MESH_TAG_LEN);
    *outLen = MESH_NONCE_LEN + plainLen + MESH_TAG_LEN;
    return true;
}

static bool decryptPacket(const uint8_t* data, size_t dataLen,
                          uint8_t* out, size_t* outLen) {
    if (!gcmReady || !meshCurrentConfig.encryption_enabled) {
        memcpy(out, data, dataLen);
        *outLen = dataLen;
        return true;
    }

    if (dataLen < MESH_NONCE_LEN + MESH_TAG_LEN + 1) return false;

    const uint8_t* nonce = data;
    size_t cipherLen = dataLen - MESH_NONCE_LEN - MESH_TAG_LEN;
    const uint8_t* cipher = data + MESH_NONCE_LEN;
    const uint8_t* tag = data + MESH_NONCE_LEN + cipherLen;

    if (gcmMutex) xSemaphoreTake(gcmMutex, portMAX_DELAY);
    int ret = mbedtls_gcm_auth_decrypt(
        &gcmCtx,
        cipherLen,
        nonce, MESH_NONCE_LEN,
        NULL, 0,
        tag, MESH_TAG_LEN,
        cipher,
        out
    );
    if (gcmMutex) xSemaphoreGive(gcmMutex);

    if (ret != 0) {
        Serial.printf("[MESH] Decrypt failed: %d\n", ret);
        return false;
    }

    *outLen = cipherLen;
    return true;
}

#ifndef OUISPY_ROLE_MANAGER
// ---- Mesh OTA byte-relay responder (node) ----
#define MESH_OTA_MAX_CHUNKS 16384
static struct {
    bool active;
    esp_ota_handle_t handle;
    const esp_partition_t* part;
    uint32_t total_size;
    uint32_t crc32;
    uint16_t total_chunks;
    uint32_t fw_version;
    uint16_t recv_count;
    uint32_t last_ack_ms;
    uint8_t  bitmap[MESH_OTA_MAX_CHUNKS / 8];
} g_otaRx = {};

static inline bool otaBitTest(uint16_t i) { return g_otaRx.bitmap[i >> 3] & (1 << (i & 7)); }
static inline void otaBitSet(uint16_t i)  { g_otaRx.bitmap[i >> 3] |= (1 << (i & 7)); }
static uint16_t otaFirstMissing(void) {
    for (uint16_t i = 0; i < g_otaRx.total_chunks; i++) if (!otaBitTest(i)) return i;
    return g_otaRx.total_chunks;
}
static void otaRxSendAck(uint8_t status, uint16_t next, uint16_t count) {
    MeshOtaAckPacket a = {};
    a.pkt_type = MESH_PKT_OTA_ACK;
    memcpy(a.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    a.status = status;
    a.next_needed_seq = next;
    a.recv_count = count;
    uint8_t enc[96]; size_t el = 0;
    if (encryptPacket((const uint8_t*)&a, sizeof(a), enc, &el)) enqueueTx(enc, el);
}
static void otaRxBegin(const MeshOtaBeginPacket* b) {
    if (b->total_chunks == 0 || b->total_chunks > MESH_OTA_MAX_CHUNKS) {
        otaRxSendAck(MESH_OTA_ST_ERR, 0, 0); return;
    }
    if (g_otaRx.active && g_otaRx.total_size == b->total_size && g_otaRx.crc32 == b->crc32 &&
        g_otaRx.total_chunks == b->total_chunks) {
        otaRxSendAck(g_otaRx.recv_count ? MESH_OTA_ST_RECEIVING : MESH_OTA_ST_READY, otaFirstMissing(), g_otaRx.recv_count);
        return;
    }
    engineDisableAll();
    esp_wifi_set_channel(MESH_RENDEZVOUS_CH, WIFI_SECOND_CHAN_NONE);
    if (g_otaRx.active && g_otaRx.handle) esp_ota_abort(g_otaRx.handle);
    memset(&g_otaRx, 0, sizeof(g_otaRx));
    g_otaRx.part = esp_ota_get_next_update_partition(NULL);
    if (!g_otaRx.part) { otaRxSendAck(MESH_OTA_ST_ERR, 0, 0); return; }
    esp_err_t e = esp_ota_begin(g_otaRx.part, b->total_size, &g_otaRx.handle);
    if (e != ESP_OK) {
        Serial.printf("[MESH-OTA-RX] esp_ota_begin fail %s\n", esp_err_to_name(e));
        otaRxSendAck(MESH_OTA_ST_ERR, 0, 0); return;
    }
    g_otaRx.active = true;
    g_otaRx.total_size = b->total_size;
    g_otaRx.crc32 = b->crc32;
    g_otaRx.total_chunks = b->total_chunks;
    g_otaRx.fw_version = b->fw_version_num;
    Serial.printf("[MESH-OTA-RX] BEGIN size=%u chunks=%u part=%s\n",
                  (unsigned)b->total_size, b->total_chunks, g_otaRx.part->label);
    otaRxSendAck(MESH_OTA_ST_READY, 0, 0);
}
static void otaRxData(const MeshOtaDataPacket* d) {
    if (!g_otaRx.active) return;
    if (d->seq >= g_otaRx.total_chunks) return;
    if (otaBitTest(d->seq)) return;
    uint8_t n = d->len > MESH_OTA_CHUNK_MAX ? MESH_OTA_CHUNK_MAX : d->len;
    uint32_t off = (uint32_t)d->seq * MESH_OTA_CHUNK_MAX;
    esp_err_t e = esp_ota_write_with_offset(g_otaRx.handle, d->payload, n, off);
    if (e != ESP_OK) {
        Serial.printf("[MESH-OTA-RX] write seq=%u fail %s\n", d->seq, esp_err_to_name(e));
        otaRxSendAck(MESH_OTA_ST_ERR, otaFirstMissing(), g_otaRx.recv_count);
        return;
    }
    otaBitSet(d->seq);
    g_otaRx.recv_count++;
    uint32_t now = millis();
    if (now - g_otaRx.last_ack_ms > 300) {
        g_otaRx.last_ack_ms = now;
        otaRxSendAck(MESH_OTA_ST_RECEIVING, otaFirstMissing(), g_otaRx.recv_count);
    }
}
static void otaRxEnd(const MeshOtaEndPacket* e) {
    if (!g_otaRx.active) return;
    if (g_otaRx.recv_count < g_otaRx.total_chunks) {
        otaRxSendAck(MESH_OTA_ST_RESUME, otaFirstMissing(), g_otaRx.recv_count);
        return;
    }
    esp_err_t er = esp_ota_end(g_otaRx.handle);
    if (er != ESP_OK) {
        Serial.printf("[MESH-OTA-RX] esp_ota_end fail %s\n", esp_err_to_name(er));
        g_otaRx.active = false;
        otaRxSendAck(MESH_OTA_ST_ERR, 0, g_otaRx.recv_count);
        return;
    }
    if (!otaSigVerifyPartition(g_otaRx.part, g_otaRx.total_size)) {
        g_otaRx.active = false;
        otaRxSendAck(MESH_OTA_ST_ERR, 0, g_otaRx.recv_count);
        return;
    }
    if (esp_ota_set_boot_partition(g_otaRx.part) != ESP_OK) {
        g_otaRx.active = false;
        otaRxSendAck(MESH_OTA_ST_ERR, 0, g_otaRx.recv_count);
        return;
    }
    g_otaRx.active = false;
    Serial.println("[MESH-OTA-RX] image complete + verified -> reboot into new firmware");
    otaRxSendAck(MESH_OTA_ST_DONE, 0, g_otaRx.recv_count);
    delay(500);
    esp_restart();
}
static void otaRxAbort(const MeshOtaAbortPacket* a) {
    if (!g_otaRx.active) return;
    if (memcmp(a->target_node_id, localNodeId, MESH_NODE_ID_LEN - 1) != 0) return;
    if (g_otaRx.handle) esp_ota_abort(g_otaRx.handle);
    g_otaRx.active = false;
    Serial.println("[MESH-OTA-RX] aborted by the manager -> restart");
    delay(200);
    esp_restart();
}
#endif

#ifdef OUISPY_ROLE_MANAGER
// ---- Mesh OTA byte-relay initiator (manager) ----
#include <esp_partition.h>
struct OtaNodeProg {
    char id[MESH_NODE_ID_LEN];
    bool seen;
    uint8_t status;
    uint16_t recv;
    uint16_t next;
};
static OtaNodeProg g_otaNodes[MESH_LIVE_NODES_MAX] = {};
static volatile bool g_otaInitRunning = false;
static volatile uint16_t g_otaTotalChunks = 0;
static uint32_t g_otaSize = 0, g_otaCrc = 0, g_otaVer = 0;
static TaskHandle_t g_otaInitTask = NULL;
static void (*g_otaProgCb)(uint8_t phase, uint8_t pct, uint8_t done, uint8_t seen) = nullptr;
void meshOtaSetProgressCb(void (*cb)(uint8_t, uint8_t, uint8_t, uint8_t)) { g_otaProgCb = cb; }

static OtaNodeProg* otaNodeSlot(const char* id) {
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++)
        if (g_otaNodes[i].seen && memcmp(g_otaNodes[i].id, id, MESH_NODE_ID_LEN) == 0)
            return &g_otaNodes[i];
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++)
        if (!g_otaNodes[i].seen) {
            memcpy(g_otaNodes[i].id, id, MESH_NODE_ID_LEN);
            g_otaNodes[i].seen = true;
            return &g_otaNodes[i];
        }
    return NULL;
}
static void otaInitOnAck(const MeshOtaAckPacket* a) {
    OtaNodeProg* s = otaNodeSlot(a->source_node_id);
    if (!s) return;
    s->status = a->status;
    s->recv = a->recv_count;
    s->next = a->next_needed_seq;
    Serial.printf("[MESH-OTA-MGR] ACK %.5s st=%u recv=%u/%u next=%u\n",
        a->source_node_id, a->status, a->recv_count, g_otaTotalChunks, a->next_needed_seq);
}
static void otaSendRawOnHome(const uint8_t* plain, size_t len) {
    uint8_t enc[256]; size_t el = 0;
    if (!encryptPacket(plain, len, enc, &el)) return;
    if (txMutex && xSemaphoreTake(txMutex, pdMS_TO_TICKS(50)) != pdTRUE) return;
    esp_wifi_set_channel(MESH_RENDEZVOUS_CH, WIFI_SECOND_CHAN_NONE);
    for (int r = 0; r < 3; r++) {
        if (esp_now_send(kBroadcastDst, enc, el) == ESP_OK) break;
        vTaskDelay(pdMS_TO_TICKS(2));
    }
    if (txMutex) xSemaphoreGive(txMutex);
}
static void otaSendChunk(const esp_partition_t* src, uint16_t seq) {
    MeshOtaDataPacket d;
    d.pkt_type = MESH_PKT_OTA_DATA;
    memcpy(d.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    d.seq = seq;
    uint32_t off = (uint32_t)seq * MESH_OTA_CHUNK_MAX;
    uint32_t remain = g_otaSize - off;
    uint8_t n = remain >= MESH_OTA_CHUNK_MAX ? MESH_OTA_CHUNK_MAX : (uint8_t)remain;
    d.len = n;
    if (esp_partition_read(src, off, d.payload, n) != ESP_OK) return;
    otaSendRawOnHome((const uint8_t*)&d, offsetof(MeshOtaDataPacket, payload) + n);
}
static void otaInitTaskFn(void* arg) {
    (void)arg;
    const esp_partition_t* src = esp_ota_get_next_update_partition(NULL);
    if (!src) { Serial.println("[MESH-OTA-MGR] no staging partition"); g_otaInitRunning = false; g_otaInitTask = NULL; vTaskDelete(NULL); return; }
    memset(g_otaNodes, 0, sizeof(g_otaNodes));
    uint16_t chunks = (uint16_t)((g_otaSize + MESH_OTA_CHUNK_MAX - 1) / MESH_OTA_CHUNK_MAX);
    g_otaTotalChunks = chunks;
    Serial.printf("[MESH-OTA-MGR] BEGIN size=%u chunks=%u ver=0x%06X\n",
        (unsigned)g_otaSize, chunks, (unsigned)g_otaVer);

    MeshOtaBeginPacket b = {};
    b.pkt_type = MESH_PKT_OTA_BEGIN;
    memcpy(b.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    b.total_size = g_otaSize; b.crc32 = g_otaCrc; b.fw_version_num = g_otaVer; b.total_chunks = chunks;
    for (int i = 0; i < 5; i++) { otaSendRawOnHome((const uint8_t*)&b, sizeof(b)); vTaskDelay(pdMS_TO_TICKS(150)); }
    vTaskDelay(pdMS_TO_TICKS(2500));  // nodes erase + esp_ota_begin
    if (g_otaProgCb) g_otaProgCb(2, 0, 0, 0);

    for (uint16_t seq = 0; seq < chunks; seq++) {
        otaSendChunk(src, seq);
        vTaskDelay(pdMS_TO_TICKS(3));
        if (g_otaProgCb && (seq & 0x1FF) == 0) {
            g_otaProgCb(2, (uint8_t)((uint32_t)seq * 100 / chunks), 0, 0);
        }
    }

    uint8_t doneN = 0, seenN = 0;
    for (int round = 0; round < 10; round++) {
        MeshOtaEndPacket e = {};
        e.pkt_type = MESH_PKT_OTA_END;
        memcpy(e.source_node_id, localNodeId, MESH_NODE_ID_LEN);
        e.crc32 = g_otaCrc;
        for (int i = 0; i < 3; i++) { otaSendRawOnHome((const uint8_t*)&e, sizeof(e)); vTaskDelay(pdMS_TO_TICKS(40)); }
        vTaskDelay(pdMS_TO_TICKS(1500));
        uint16_t minNext = chunks; bool anyPending = false;
        doneN = 0; seenN = 0;
        for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
            if (!g_otaNodes[i].seen) continue;
            seenN++;
            if (g_otaNodes[i].status == MESH_OTA_ST_DONE) { doneN++; continue; }
            anyPending = true;
            if (g_otaNodes[i].next < minNext) minNext = g_otaNodes[i].next;
        }
        if (g_otaProgCb) {
            uint8_t pct = chunks ? (uint8_t)((uint32_t)minNext * 100 / chunks) : 100;
            g_otaProgCb(2, anyPending ? pct : 100, doneN, seenN);
        }
        if (!anyPending) { Serial.println("[MESH-OTA-MGR] all nodes DONE"); break; }
        Serial.printf("[MESH-OTA-MGR] resume round %d from seq=%u\n", round, minNext);
        for (uint16_t seq = minNext; seq < chunks; seq++) {
            otaSendChunk(src, seq);
            vTaskDelay(pdMS_TO_TICKS(3));
        }
    }
    if (g_otaProgCb) g_otaProgCb(3, 100, doneN, seenN);
    Serial.println("[MESH-OTA-MGR] fleet relay finished");
    g_otaInitRunning = false;
    g_otaInitTask = NULL;
    vTaskDelete(NULL);
}
bool meshOtaInitiatorStart(uint32_t size, uint32_t crc, uint32_t fw_version) {
    if (g_otaInitRunning || size == 0) return false;
    g_otaSize = size; g_otaCrc = crc; g_otaVer = fw_version;
    g_otaInitRunning = true;
    if (xTaskCreatePinnedToCore(otaInitTaskFn, "mesh_ota", 4096, NULL, 1, &g_otaInitTask, 0) != pdPASS) {
        g_otaInitRunning = false;
        Serial.printf("[MESH-OTA-MGR] task create FAILED (free heap=%u)\n",
                      (unsigned)ESP.getFreeHeap());
        return false;
    }
    return true;
}
static char g_otaTargets[MESH_FW_MAX_TARGETS][MESH_NODE_ID_LEN];
static uint8_t g_otaTargetN = 0;
static volatile bool g_otaStop = false;
static MeshOtaNodeCb g_otaNodeCb = nullptr;
void meshOtaSetNodeCb(MeshOtaNodeCb cb) { g_otaNodeCb = cb; }
void meshOtaStop(void) { g_otaStop = true; }

static void otaNodeEvent(uint8_t ev, uint8_t idx, const char* id, uint8_t aux, uint16_t recv, uint16_t total) {
    if (g_otaNodeCb) g_otaNodeCb(ev, idx, g_otaTargetN, id, aux, recv, total);
}
static OtaNodeProg* otaFindNode(const char* id) {
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++)
        if (g_otaNodes[i].seen && memcmp(g_otaNodes[i].id, id, MESH_NODE_ID_LEN - 1) == 0) return &g_otaNodes[i];
    return NULL;
}
static void otaSendAbort(const char* id) {
    MeshOtaAbortPacket a = {};
    a.pkt_type = MESH_PKT_OTA_ABORT;
    memcpy(a.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    memcpy(a.target_node_id, id, MESH_NODE_ID_LEN);
    for (int i = 0; i < 3; i++) { otaSendRawOnHome((const uint8_t*)&a, sizeof(a)); vTaskDelay(pdMS_TO_TICKS(40)); }
}
static bool otaWaitStop(uint32_t ms) {
    for (uint32_t t = 0; t < ms && !g_otaStop; t += 50) vTaskDelay(pdMS_TO_TICKS(50));
    return g_otaStop;
}
static uint8_t otaSendOne(const esp_partition_t* src, uint8_t idx, const char* id, uint8_t* aux) {
    memset(g_otaNodes, 0, sizeof(g_otaNodes));
    uint16_t chunks = (uint16_t)((g_otaSize + MESH_OTA_CHUNK_MAX - 1) / MESH_OTA_CHUNK_MAX);
    g_otaTotalChunks = chunks;
    MeshOtaTargetBeginPacket b = {};
    b.begin.pkt_type = MESH_PKT_OTA_BEGIN;
    memcpy(b.begin.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    b.begin.total_size = g_otaSize; b.begin.crc32 = g_otaCrc; b.begin.fw_version_num = g_otaVer; b.begin.total_chunks = chunks;
    memcpy(b.target_node_id, id, MESH_NODE_ID_LEN);
    otaNodeEvent(MESH_FW_EV_NODE_BEGIN, idx, id, 0, 0, chunks);

    OtaNodeProg* s = NULL;
    for (int i = 0; i < 8 && !s; i++) {
        otaSendRawOnHome((const uint8_t*)&b, sizeof(b));
        if (otaWaitStop(1000)) return MESH_FW_FAIL_STOPPED;
        s = otaFindNode(id);
    }
    if (!s) return MESH_FW_FAIL_NO_ANSWER;
    if (s->status == MESH_OTA_ST_ERR) return MESH_FW_FAIL_REFUSED;

    uint32_t lastEv = 0;
    uint16_t from = 0;
    for (int round = 0; round < 10; round++) {
        for (uint16_t seq = from; seq < chunks; seq++) {
            if (g_otaStop) return MESH_FW_FAIL_STOPPED;
            otaSendChunk(src, seq);
            vTaskDelay(pdMS_TO_TICKS(3));
            if (millis() - lastEv >= 500) {
                lastEv = millis();
                otaNodeEvent(MESH_FW_EV_NODE_PROGRESS, idx, id, s->status, s->recv, chunks);
            }
            if ((seq & 1023) == 0) {
                Serial.printf("[MESH-OTA-MGR] seq=%u stack_free=%u heap=%u heap_min=%u largest=%u\n", seq,
                              (unsigned)uxTaskGetStackHighWaterMark(NULL),
                              (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                              (unsigned)heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL),
                              (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL));
            }
        }
        MeshOtaEndPacket e = {};
        e.pkt_type = MESH_PKT_OTA_END;
        memcpy(e.source_node_id, localNodeId, MESH_NODE_ID_LEN);
        e.crc32 = g_otaCrc;
        for (int i = 0; i < 3; i++) { otaSendRawOnHome((const uint8_t*)&e, sizeof(e)); vTaskDelay(pdMS_TO_TICKS(40)); }
        if (otaWaitStop(1500)) return MESH_FW_FAIL_STOPPED;
        otaNodeEvent(MESH_FW_EV_NODE_PROGRESS, idx, id, s->status, s->recv, chunks);
        if (s->status == MESH_OTA_ST_DONE) { *aux = 0; return 0; }
        if (s->status == MESH_OTA_ST_ERR) return MESH_FW_FAIL_REFUSED;
        from = s->status == MESH_OTA_ST_RESUME && s->next < chunks ? s->next : chunks;
    }
    if (s->recv >= chunks) { *aux = 1; return 0; }
    return MESH_FW_FAIL_STALLED;
}
static void (*g_otaNodeResult)(uint8_t i, uint8_t code, uint8_t aux) = nullptr;
static void otaRunTargets(void) {
    const esp_partition_t* src = esp_ota_get_next_update_partition(NULL);
    uint8_t ok = 0, bad = 0;
    for (uint8_t i = 0; i < g_otaTargetN; i++) {
        const char* id = g_otaTargets[i];
        uint8_t aux = 0;
        uint8_t r = src ? otaSendOne(src, i, id, &aux) : MESH_FW_FAIL_NO_IMAGE;
        if (g_otaNodeResult) g_otaNodeResult(i, r, aux);
        if (r == 0) {
            ok++;
            otaNodeEvent(MESH_FW_EV_NODE_DONE, i, id, aux, g_otaTotalChunks, g_otaTotalChunks);
            continue;
        }
        bad++;
        if (r == MESH_FW_FAIL_STOPPED || r == MESH_FW_FAIL_STALLED || r == MESH_FW_FAIL_REFUSED) otaSendAbort(id);
        otaNodeEvent(MESH_FW_EV_NODE_FAIL, i, id, r, 0, g_otaTotalChunks);
        if (r == MESH_FW_FAIL_STOPPED) {
            for (uint8_t j = i + 1; j < g_otaTargetN; j++) {
                if (g_otaNodeResult) g_otaNodeResult(j, r, 0);
                otaNodeEvent(MESH_FW_EV_NODE_FAIL, j, g_otaTargets[j], r, 0, g_otaTotalChunks);
            }
            bad += g_otaTargetN - i - 1;
            break;
        }
    }
    otaNodeEvent(MESH_FW_EV_RUN_END, g_otaTargetN, "    ", ok, bad, g_otaTotalChunks);
    Serial.printf("[MESH-OTA-MGR] targeted send finished ok=%u bad=%u\n", ok, bad);
}
static void otaTargetTaskFn(void* arg) {
    (void)arg;
    otaRunTargets();
    g_otaTargetN = 0;
    g_otaInitRunning = false;
    g_otaInitTask = NULL;
    vTaskDelete(NULL);
}

#ifdef OUISPY_ROLE_MANAGER
#define MESH_FW_RELAY_NS "ouispy-mfw"

bool meshFwRelaySave(const uint8_t* ids4, uint8_t n, uint32_t size, uint32_t crc, uint32_t ver) {
    if (n == 0 || n > MESH_FW_MAX_TARGETS) return false;
    Preferences p;
    if (!p.begin(MESH_FW_RELAY_NS, false)) return false;
    p.putBytes("ids", ids4, (size_t)n * (MESH_NODE_ID_LEN - 1));
    p.putUChar("n", n);
    p.putULong("size", size);
    p.putULong("crc", crc);
    p.putULong("ver", ver);
    p.putBool("pend", true);
    p.remove("res");
    p.end();
    return true;
}

bool meshFwRelayRunPending(void) {
    uint8_t ids[MESH_FW_MAX_TARGETS * (MESH_NODE_ID_LEN - 1)];
    uint8_t n = 0;
    uint32_t size = 0, crc = 0, ver = 0;
    {
        Preferences p;
        if (!p.begin(MESH_FW_RELAY_NS, false)) return false;
        bool pend = p.getBool("pend", false);
        n = p.getUChar("n", 0);
        size = p.getULong("size", 0);
        crc = p.getULong("crc", 0);
        ver = p.getULong("ver", 0);
        size_t got = p.getBytes("ids", ids, sizeof(ids));
        p.putBool("pend", false);
        if (pend) p.putBool("inprog", true);
        p.end();
        if (!pend || n == 0 || n > MESH_FW_MAX_TARGETS || got != (size_t)n * (MESH_NODE_ID_LEN - 1) || size == 0) return false;
    }
    g_otaSize = size; g_otaCrc = crc; g_otaVer = ver;
    for (uint8_t i = 0; i < n; i++) {
        memcpy(g_otaTargets[i], ids + (size_t)i * (MESH_NODE_ID_LEN - 1), MESH_NODE_ID_LEN - 1);
        g_otaTargets[i][MESH_NODE_ID_LEN - 1] = 0;
    }
    g_otaTargetN = n;
    g_otaStop = false;
    g_otaInitRunning = true;
    Serial.printf("[MESH-OTA-MGR] node update with Bluetooth off: %u node(s), %u bytes, heap=%u\n", n,
                  (unsigned)size, (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
    static uint8_t res[MESH_FW_MAX_TARGETS * 6];
    static uint8_t resN = 0;
    resN = n;
    for (uint8_t i = 0; i < n; i++) {
        memcpy(res + i * 6, g_otaTargets[i], MESH_NODE_ID_LEN - 1);
        res[i * 6 + 4] = MESH_FW_FAIL_RESTARTED;
        res[i * 6 + 5] = 0;
    }
    g_otaNodeResult = [](uint8_t i, uint8_t code, uint8_t aux) {
        if (i >= resN) return;
        res[i * 6 + 4] = code;
        res[i * 6 + 5] = aux;
        Preferences rp;
        if (rp.begin(MESH_FW_RELAY_NS, false)) {
            rp.putBytes("res", res, (size_t)resN * 6);
            rp.end();
        }
    };
    otaRunTargets();
    g_otaNodeResult = nullptr;
    Preferences p;
    if (p.begin(MESH_FW_RELAY_NS, false)) {
        p.putBool("inprog", false);
        p.end();
    }
    g_otaTargetN = 0;
    g_otaInitRunning = false;
    return true;
}

uint8_t meshFwRelayTakeResults(uint8_t* res6, uint8_t max) {
    Preferences p;
    if (!p.begin(MESH_FW_RELAY_NS, false)) return 0;
    size_t len = p.getBytesLength("res");
    uint8_t n = 0;
    if (len > 0 && len % 6 == 0 && len / 6 <= max) {
        n = (uint8_t)(len / 6);
        if (p.getBytes("res", res6, len) != len) n = 0;
    }
    if (len > 0) p.remove("res");
    if (n == 0 && p.getBool("inprog", false)) {
        uint8_t ids[MESH_FW_MAX_TARGETS * (MESH_NODE_ID_LEN - 1)];
        uint8_t cnt = p.getUChar("n", 0);
        if (cnt > max) cnt = max;
        if (p.getBytes("ids", ids, sizeof(ids)) >= (size_t)cnt * (MESH_NODE_ID_LEN - 1)) {
            for (uint8_t i = 0; i < cnt; i++) {
                memcpy(res6 + i * 6, ids + (size_t)i * (MESH_NODE_ID_LEN - 1), MESH_NODE_ID_LEN - 1);
                res6[i * 6 + 4] = MESH_FW_FAIL_RESTARTED;
                res6[i * 6 + 5] = 0;
            }
            n = cnt;
        }
    }
    p.putBool("inprog", false);
    p.end();
    return n;
}
#endif
uint8_t meshOtaSendTargets(const uint8_t* ids4, uint8_t n, uint32_t size, uint32_t crc, uint32_t fw_version) {
    if (n == 0 || n > MESH_FW_MAX_TARGETS || size == 0) return MESH_FW_FAIL_ARGS;
    if (g_otaInitRunning) return MESH_FW_FAIL_BUSY;
    g_otaSize = size; g_otaCrc = crc; g_otaVer = fw_version;
    for (uint8_t i = 0; i < n; i++) {
        memcpy(g_otaTargets[i], ids4 + (size_t)i * (MESH_NODE_ID_LEN - 1), MESH_NODE_ID_LEN - 1);
        g_otaTargets[i][MESH_NODE_ID_LEN - 1] = 0;
    }
    g_otaTargetN = n;
    g_otaStop = false;
    g_otaInitRunning = true;
    if (xTaskCreatePinnedToCore(otaTargetTaskFn, "mesh_ota_t", 3072, NULL, 1, &g_otaInitTask, 0) != pdPASS) {
        g_otaInitRunning = false;
        g_otaTargetN = 0;
        Serial.printf("[MESH-OTA-MGR] task create FAILED (free heap=%u)\n", (unsigned)ESP.getFreeHeap());
        return MESH_FW_FAIL_BUSY;
    }
    return 0;
}
bool meshOtaInitiatorRunning(void) { return g_otaInitRunning; }
void meshOtaProgress(uint16_t* total, uint16_t* minRecv, uint8_t* nodesDone, uint8_t* nodesSeen) {
    uint16_t mn = g_otaTotalChunks;
    uint8_t done = 0, seen = 0;
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
        if (!g_otaNodes[i].seen) continue;
        seen++;
        if (g_otaNodes[i].status == MESH_OTA_ST_DONE) { done++; continue; }
        if (g_otaNodes[i].recv < mn) mn = g_otaNodes[i].recv;
    }
    if (total) *total = g_otaTotalChunks;
    if (minRecv) *minRecv = seen ? mn : 0;
    if (nodesDone) *nodesDone = done;
    if (nodesSeen) *nodesSeen = seen;
}
#endif

#ifdef OUISPY_NETCOUNT
#define NC_SET_SLOTS 512
static uint32_t ncSet[NC_SET_SLOTS];
static uint32_t ncSetCount = 0;
static uint32_t ncRxTotal  = 0;
static uint32_t ncFnv6(const uint8_t* m) {
    uint32_t h = 2166136261u;
    for (int i = 0; i < 6; i++) { h ^= m[i]; h *= 16777619u; }
    return h ? h : 1;
}
static void ncRecordWifiMac(const uint8_t mac[6]) {
    ncRxTotal++;
    uint32_t h = ncFnv6(mac);
    uint32_t i = h & (NC_SET_SLOTS - 1);
    for (uint32_t n = 0; n < NC_SET_SLOTS; n++) {
        if (ncSet[i] == 0) { ncSet[i] = h; ncSetCount++; return; }
        if (ncSet[i] == h) return;
        i = (i + 1) & (NC_SET_SLOTS - 1);
    }
}
uint32_t ncUniqueCount(void)  { return ncSetCount; }
uint32_t ncRxTotalCount(void) { return ncRxTotal; }
#endif

static volatile uint8_t g_chanSavePending = 0;

void meshChanPersistTick(void) {
    uint8_t ch = g_chanSavePending;
    if (!ch) return;
    g_chanSavePending = 0;
    meshChanSave(ch);
}

static void meshApplyChannel(uint8_t ch, const char* why) {
    if (!meshChanValid(ch)) return;
    uint8_t old = meshChannel();
    if (ch == old) return;
    g_meshCh = ch;
    g_chanSavePending = ch;
    bool locked = txMutex && xSemaphoreTake(txMutex, pdMS_TO_TICKS(200)) == pdTRUE;
    esp_wifi_set_channel(ch, WIFI_SECOND_CHAN_NONE);
    if (locked) xSemaphoreGive(txMutex);
    Serial.printf("[MESH-CH] channel %u -> %u (%s)\n", old, ch, why);
}

static void sendChanSet(uint8_t phase, uint8_t epoch, uint8_t ch, uint16_t countdownMs) {
    MeshChanSetPacket p = {};
    p.pkt_type = MESH_PKT_CHAN_SET;
    memcpy(p.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    p.epoch = epoch;
    p.phase = phase;
    p.channel = ch;
    p.countdown_ms = countdownMs;
    uint8_t enc[64]; size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&p, sizeof(p), enc, &encLen)) return;
    sendOnHome(enc, encLen);
}

#ifndef OUISPY_ROLE_MANAGER
static void meshChanOnAnnounce(uint8_t ch) {
    static uint8_t s_followCh = 0, s_followHits = 0;
    static uint32_t s_followFirstMs = 0;
    if (!meshChanValid(ch)) return;
    if (g_healing) {
        g_healHit = ch;
        return;
    }
    if (ch == meshChannel()) {
        s_followHits = 0;
        return;
    }
    const uint32_t now = millis();
    if (s_followCh != ch || (uint32_t)(now - s_followFirstMs) > MESH_FOLLOW_WINDOW_MS) {
        s_followCh = ch;
        s_followHits = 0;
        s_followFirstMs = now;
    }
    if (++s_followHits >= MESH_FOLLOW_HITS) {
        s_followHits = 0;
        Serial.printf("[MESH-CH] manager states ch %u, following (was %u)\n", ch, meshChannel());
        meshApplyChannel(ch, "follow");
    }
}
#endif

static void sendChanAck(uint8_t epoch, uint8_t ch, uint8_t status) {
    MeshChanAckPacket a = {};
    a.pkt_type = MESH_PKT_CHAN_ACK;
    memcpy(a.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    a.epoch = epoch;
    a.channel = ch;
    a.status = status;
    uint8_t enc[64]; size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&a, sizeof(a), enc, &encLen)) return;
    sendOnHomeRestore(enc, encLen);
}

static void meshProcessRxPacket(const uint8_t* macAddr, const uint8_t* data, int len) {
    if (!meshCurrentConfig.enabled) return;

    if (macAddr) meshAddFleetMac(macAddr);

    if (len == (int)sizeof(MeshInvitePacket) && data[0] == MESH_PKT_INVITE) {
        MeshInvitePacket inv;
        memcpy(&inv, data, sizeof(inv));
        if (memcmp(inv.source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        bool sameCfg =
            (inv.encryption_enabled == meshCurrentConfig.encryption_enabled) &&
            (memcmp(inv.key, (const void*)meshCurrentConfig.key, MESH_KEY_LEN) == 0);
#ifndef OUISPY_ROLE_MANAGER
        const bool invChOk = meshChanValid(inv.channel);
        if (sameCfg) {
            if (invChOk && inv.channel != meshChannel() && !meshManagerJoined()) {
                Serial.printf("[MESH-INVITE-RX] from=%.5s on ch=%u — following it (was %u)\n",
                              inv.source_node_id, inv.channel, meshChannel());
                meshApplyChannel(inv.channel, "invite");
                if (g_healing) g_healHit = inv.channel;
            } else if (invChOk && g_healing) {
                g_healHit = inv.channel;
            }
            return;
        }
        if (invChOk) meshApplyChannel(inv.channel, "invite");
#else
        if (sameCfg) return;
#endif
        Serial.printf("[MESH-INVITE-RX] from=%.5s enc=%u ch=%u (new cfg)\n",
            inv.source_node_id, inv.encryption_enabled, inv.channel);
        if (inviteMutex && xSemaphoreTake(inviteMutex, pdMS_TO_TICKS(20)) == pdTRUE) {
            MeshConfig newCfg = {};
            newCfg.enabled = 1;
            newCfg.encryption_enabled = inv.encryption_enabled;
            memcpy(newCfg.key, inv.key, MESH_KEY_LEN);
            newCfg.peer_count = 0;
            memcpy(&pendingInviteCfg, &newCfg, sizeof(newCfg));
            pendingInviteApply = true;
            xSemaphoreGive(inviteMutex);
        }
        return;
    }

    uint8_t plainBuf[256];
    size_t plainLen = 0;

    if (!decryptPacket(data, (size_t)len, plainBuf, &plainLen)) {
        if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
            MeshStatus s;
            memcpy(&s, (void*)&meshCurrentStatus, sizeof(MeshStatus));
            s.rx_errors++;
            s.key_failures++;
            memcpy((void*)&meshCurrentStatus, &s, sizeof(MeshStatus));
            xSemaphoreGive(meshMutex);
        }
        return;
    }

    if (plainLen == sizeof(MeshAckPacket) && plainBuf[0] == MESH_PKT_ACK) {
        MeshAckPacket ack;
        memcpy(&ack, plainBuf, sizeof(MeshAckPacket));
        static struct { uint8_t seq; char src[MESH_NODE_ID_LEN]; uint32_t ts; } dedupe[MESH_ACK_DEDUPE_SLOTS] = {};
        uint32_t now = millis();
        bool seen = false;
        for (int i = 0; i < MESH_ACK_DEDUPE_SLOTS; i++) {
            if (dedupe[i].seq == ack.ack_seq &&
                memcmp(dedupe[i].src, ack.source_node_id, MESH_NODE_ID_LEN) == 0 &&
                (now - dedupe[i].ts) < 2000) {
                seen = true; break;
            }
        }
        if (seen) return;
        static int dedupeIdx = 0;
        dedupe[dedupeIdx].seq = ack.ack_seq;
        memcpy(dedupe[dedupeIdx].src, ack.source_node_id, MESH_NODE_ID_LEN);
        dedupe[dedupeIdx].ts = now;
        dedupeIdx = (dedupeIdx + 1) % MESH_ACK_DEDUPE_SLOTS;
        Serial.printf("[MESH-ACK] seq=%u cmd=0x%02x engine=%u from=%.5s\n",
            ack.ack_seq, ack.ack_cmd, ack.ack_engine_id, ack.source_node_id);
        recordLiveSeen(ack.source_node_id);
        cmdHealthAck(ack.source_node_id);
        if (pendingMutex && xSemaphoreTake(pendingMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
            for (int i = 0; i < MESH_CMD_PENDING_MAX; i++) {
                if (pendingCmds[i].in_use && pendingCmds[i].seq == ack.ack_seq) {
                    pendingCmds[i].acks++;
                    if (pendingCmds[i].acks >= pendingCmds[i].expected) {
                        pendingCmds[i].acked = true;
                        pendingCmds[i].in_use = false;
                    }
                    break;
                }
            }
            xSemaphoreGive(pendingMutex);
        }
        if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
            MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
            s.rx_count++;
            memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
            xSemaphoreGive(meshMutex);
        }
        return;
    }

    if (plainLen == sizeof(MeshCommandPacket) && plainBuf[0] == MESH_PKT_COMMAND) {
        MeshCommandPacket cmd;
        memcpy(&cmd, plainBuf, sizeof(MeshCommandPacket));
        static struct { char src[MESH_NODE_ID_LEN]; uint8_t seq; uint32_t ts; }
            cmdDedupe[32] = {};
        static int cmdDedupeIdx = 0;
        const uint32_t nowDedup = millis();
        bool dupe = false;
        for (int i = 0; i < 32; i++) {
            if (cmdDedupe[i].ts == 0) continue;
            if ((nowDedup - cmdDedupe[i].ts) > 5000) continue;
            if (cmdDedupe[i].seq == cmd.seq &&
                memcmp(cmdDedupe[i].src, cmd.source_node_id, MESH_NODE_ID_LEN) == 0) {
                dupe = true; break;
            }
        }
        if (dupe) {
            if (cmd.command == NODE_CTL_STATUS) nodeStatusIfTargeted(&cmd);
            sendAckPacket(&cmd);
            return;
        }
        memcpy(cmdDedupe[cmdDedupeIdx].src, cmd.source_node_id, MESH_NODE_ID_LEN);
        cmdDedupe[cmdDedupeIdx].seq = cmd.seq;
        cmdDedupe[cmdDedupeIdx].ts = nowDedup;
        cmdDedupeIdx = (cmdDedupeIdx + 1) % 32;
        recordLiveNode(cmd.source_node_id, MESH_ROLE_MANAGER, 0);
        g_meshCmdRx++;
        uint8_t rxch = 0; wifi_second_chan_t rxsec;
        esp_wifi_get_channel(&rxch, &rxsec);
        Serial.printf("[MESH-CMD] seq=%u cmd=0x%02x engine=%u plen=%u from=%.5s rxch=%u\n",
            cmd.seq, cmd.command, cmd.engine_id, cmd.payload_len, cmd.source_node_id, rxch);
        if (cmd.command == 0x12) {
            const uint8_t* dp = cmd.payload;
            uint8_t dl = cmd.payload_len;
            if (!bleGattIsConnected() && cfgTgtStrip(&dp, &dl, localNodeId) && dl >= 1) {
                engineSetDenyMask(dp[0]);
                if (dl >= 2) engineSetDenyMaskExt(dp[1]);
                Serial.printf("[MESH-CMD] fan-out deny mask=0x%02x ext=0x%02x\n", dp[0], dl >= 2 ? dp[1] : 0);
            }
            sendAckPacket(&cmd);
            return;
        }
        if (cmd.command >= NODE_CTL_IDENTIFY && cmd.command <= NODE_CTL_REBOOT) {
            nodeCtlApply(cmd.command, cmd.payload, cmd.payload_len);
            sendAckPacket(&cmd);
            return;
        }
        if (cmd.command == NODE_CTL_STATUS) {
            nodeStatusIfTargeted(&cmd);
            sendAckPacket(&cmd);
            return;
        }
        bool targetMatch = true;
        bool targetableEngine = (cmd.engine_id < ENGINE_COUNT)
                                 && kEngineTargetable[cmd.engine_id];
        if (targetableEngine && cmd.command == 0x01) {
            if (cmd.payload_len < MESH_NODE_ID_LEN ||
                memcmp(cmd.payload, localNodeId, MESH_NODE_ID_LEN) != 0) {
                targetMatch = false;
                Serial.printf("[MESH-CMD] ENABLE eng=%u target=%.4s != self=%s — ignored\n",
                              cmd.engine_id,
                              cmd.payload_len >= MESH_NODE_ID_LEN
                                ? (const char*)cmd.payload : "(none)",
                              localNodeId);
            }
        }
        if (targetMatch && !bleGattIsConnected()) {
            meshApplyNodeBand(&cmd);
            EngineCommand ec = {};
            ec.command = cmd.command;
            ec.engine_id = cmd.engine_id;
            ec.payload_len = cmd.payload_len;
            if (ec.payload_len > sizeof(ec.payload)) ec.payload_len = sizeof(ec.payload);
            if (ec.payload_len > sizeof(cmd.payload)) ec.payload_len = sizeof(cmd.payload);
            if (ec.payload_len > 0) memcpy(ec.payload, cmd.payload, ec.payload_len);
            engineProcessCommand(&ec);
        } else if (targetMatch) {
            Serial.printf("[MESH-CMD] phone-owned node — ignoring manager engine cmd 0x%02x eng=%u\n",
                          cmd.command, cmd.engine_id);
        }
        sendAckPacket(&cmd);
        if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
            MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
            s.rx_count++;
            memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
            xSemaphoreGive(meshMutex);
        }
        return;
    }

    if (plainLen == sizeof(MeshHeartbeatPacket) && plainBuf[0] == MESH_PKT_HEARTBEAT) {
        MeshHeartbeatPacket hb;
        memcpy(&hb, plainBuf, sizeof(hb));
        if (memcmp(hb.source_node_id, localNodeId, MESH_NODE_ID_LEN) != 0) {
            recordLiveNode(hb.source_node_id, hb.role, hb.active_engines_mask, hb.fw_version,
                           rssiForMac(macAddr));
            Serial.printf("[HB] rx id=%.4s role=%u eng=0x%02X fw=0x%06X phone=%u\n",
                          hb.source_node_id, hb.role, hb.active_engines_mask,
                          (unsigned)hb.fw_version, hb.phone_connected);
            if (hb.role == MESH_ROLE_MANAGER) {
#ifndef OUISPY_ROLE_MANAGER
                noteManagerMac(macAddr);
#endif
                hwAlertsSuppressed = hb.alerts_suppressed != 0;
                g_mgrPhoneConnected = hb.phone_connected != 0;
                g_mgrPhoneSeenMs = millis();
            }
#ifdef OUISPY_ROLE_MANAGER
            else {
                bleGattMgrSyncNodeEngineState(hb.active_engines_mask);
            }
#endif
        }
        if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
            MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
            s.rx_count++;
            memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
            xSemaphoreGive(meshMutex);
        }
        return;
    }

    if (plainLen == sizeof(MeshEngineExtPacket) && plainBuf[0] == MESH_PKT_ENGINE_EXT) {
        MeshEngineExtPacket ex;
        memcpy(&ex, plainBuf, sizeof(ex));
        if (liveMutex && ex.source_node_id[0] && memcmp(ex.source_node_id, localNodeId, MESH_NODE_ID_LEN) != 0 &&
            xSemaphoreTake(liveMutex, pdMS_TO_TICKS(5)) == pdTRUE) {
            for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
                if (memcmp(liveNodes[i].id, ex.source_node_id, MESH_NODE_ID_LEN) == 0) {
                    liveNodes[i].active_ext = ex.active_ext;
                    break;
                }
            }
            xSemaphoreGive(liveMutex);
        }
        return;
    }

    if (plainLen >= offsetof(MeshNodeInfoPacket, temp_c) && plainBuf[0] == MESH_PKT_NODE_INFO) {
        MeshNodeInfoPacket ni;
        ni.temp_c = OUISPY_TEMP_UNKNOWN;
        memcpy(&ni, plainBuf, plainLen < sizeof(ni) ? plainLen : sizeof(ni));
        if (liveMutex && ni.source_node_id[0] && memcmp(ni.source_node_id, localNodeId, MESH_NODE_ID_LEN) != 0 &&
            xSemaphoreTake(liveMutex, pdMS_TO_TICKS(5)) == pdTRUE) {
            for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
                if (memcmp(liveNodes[i].id, ni.source_node_id, MESH_NODE_ID_LEN) == 0) {
                    liveNodes[i].board = ni.board;
                    liveNodes[i].temp_c = ni.temp_c;
                    break;
                }
            }
            xSemaphoreGive(liveMutex);
        }
#ifdef OUISPY_ROLE_MANAGER
        if (plainLen > sizeof(ni) && ni.source_node_id[0] &&
            memcmp(ni.source_node_id, localNodeId, MESH_NODE_ID_LEN) != 0)
            storeNeighbors(ni.source_node_id, plainBuf + sizeof(ni), plainLen - sizeof(ni));
#endif
        return;
    }

    if (plainLen == sizeof(MeshNodeGpsPacket) && plainBuf[0] == MESH_PKT_NODE_GPS) {
        MeshNodeGpsPacket gp;
        memcpy(&gp, plainBuf, sizeof(gp));
        if (gp.lat_e7 < -900000000 || gp.lat_e7 > 900000000 ||
            gp.lon_e7 < -1800000000 || gp.lon_e7 > 1800000000 ||
            (gp.lat_e7 == 0 && gp.lon_e7 == 0)) return;
        storeNodeGps(&gp);
        return;
    }

#ifndef OUISPY_ROLE_MANAGER
    if (plainLen == sizeof(MeshChanSetPacket) && plainBuf[0] == MESH_PKT_CHAN_SET) {
        MeshChanSetPacket cs;
        memcpy(&cs, plainBuf, sizeof(cs));
        if (memcmp(cs.source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        if (cs.phase == MESH_CHAN_ANNOUNCE) {
            meshChanOnAnnounce(cs.channel);
            return;
        }
        recordLiveNode(cs.source_node_id, MESH_ROLE_MANAGER, 0);
        const uint8_t cur = meshChannel();
        uint8_t reply;
        uint8_t pendBefore;
        portENTER_CRITICAL(&g_chanMux);
        pendBefore = g_chanNode.pendEpoch;
        reply = meshChanNodeOnSet(&g_chanNode, cs.phase, cs.epoch, cs.channel, cs.countdown_ms, cur, millis());
        portEXIT_CRITICAL(&g_chanMux);
        static uint8_t s_lastLogEpoch = 0, s_lastLogPhase = 0;
        if (cs.epoch != s_lastLogEpoch || cs.phase != s_lastLogPhase) {
            s_lastLogEpoch = cs.epoch;
            s_lastLogPhase = cs.phase;
            Serial.printf("[MESH-CH] rx %s epoch=%u ch=%u countdown=%ums from=%.4s (on ch %u, pending=%u)\n",
                          cs.phase == MESH_CHAN_PREPARE ? "PREPARE" :
                          cs.phase == MESH_CHAN_COMMIT ? "COMMIT" : "CANCEL",
                          cs.epoch, cs.channel, (unsigned)cs.countdown_ms, cs.source_node_id, cur,
                          (unsigned)pendBefore);
        }
        if (reply != MCN_NO_REPLY)
            sendChanAck(cs.epoch, cs.channel,
                        reply == MCN_REPLY_ALREADY ? MESH_CHAN_ACK_ALREADY : MESH_CHAN_ACK_PREPARED);
        return;
    }
#endif
#ifdef OUISPY_ROLE_MANAGER
    if (plainLen == sizeof(MeshChanAckPacket) && plainBuf[0] == MESH_PKT_CHAN_ACK) {
        MeshChanAckPacket ca;
        memcpy(&ca, plainBuf, sizeof(ca));
        if (memcmp(ca.source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        recordLiveSeen(ca.source_node_id);
        bool fresh;
        uint8_t acked, total;
        portENTER_CRITICAL(&g_chanMux);
        fresh = meshChanMgrOnAck(&g_chanMgr, ca.source_node_id, ca.epoch);
        acked = meshChanMgrAcked(&g_chanMgr);
        total = g_chanMgr.n;
        portEXIT_CRITICAL(&g_chanMux);
        if (fresh)
            Serial.printf("[MESH-CH] confirm %.4s epoch=%u status=%u (%u/%u)\n",
                          ca.source_node_id, ca.epoch, ca.status, acked, total);
        return;
    }
#endif

    if (plainLen >= 7 && plainBuf[0] == MESH_PKT_IGNORELIST) {
        MeshIgnoreListPacket il;
        size_t cp = plainLen <= sizeof(il) ? plainLen : sizeof(il);
        memcpy(&il, plainBuf, cp);
        if (memcmp(il.source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        uint8_t n = il.len;
        if (n > MESH_IGNORELIST_MAX) n = MESH_IGNORELIST_MAX;
        size_t availIl = cp > offsetof(MeshIgnoreListPacket, data)
                           ? cp - offsetof(MeshIgnoreListPacket, data) : 0;
        if (n > availIl) n = (uint8_t)availIl;
        ignoreListSet(il.data, n);
        return;
    }

    if (plainLen >= 7 && plainBuf[0] == MESH_PKT_DETECTORLIST) {
        MeshIgnoreListPacket il;
        size_t cp = plainLen <= sizeof(il) ? plainLen : sizeof(il);
        memcpy(&il, plainBuf, cp);
        if (memcmp(il.source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        uint8_t n = il.len;
        if (n > MESH_IGNORELIST_MAX) n = MESH_IGNORELIST_MAX;
        const size_t trailAt = offsetof(MeshIgnoreListPacket, data) + n;
        size_t availIl = cp > offsetof(MeshIgnoreListPacket, data)
                           ? cp - offsetof(MeshIgnoreListPacket, data) : 0;
        if (n > availIl) n = (uint8_t)availIl;
        const bool explicitPush = plainLen > trailAt && plainBuf[trailAt] != 0;
        if (detectorLocalEdits() && !explicitPush) return;
        if (explicitPush) detectorSetLocalEdits(false);
        detectorSetFilters(il.data, n);
        if (plainLen > trailAt) nodeSendFilterAck(plainBuf[trailAt], il.data, n);
        return;
    }

    if (plainLen >= offsetof(MeshFilterOpPacket, data) && plainBuf[0] == MESH_PKT_FILTER_OP) {
#ifndef OUISPY_ROLE_MANAGER
        nodeApplyFilterOp(plainBuf, plainLen);
#endif
        return;
    }

    if (plainLen >= offsetof(MeshConfigPacket, data) && plainBuf[0] == MESH_PKT_CONFIG) {
        MeshConfigPacket cp;
        size_t c = plainLen <= sizeof(cp) ? plainLen : sizeof(cp);
        memcpy(&cp, plainBuf, c);
        if (memcmp(cp.source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        uint8_t n = cp.len;
        if (n > MESH_CONFIG_MAX) n = MESH_CONFIG_MAX;
        size_t availCfg = c > offsetof(MeshConfigPacket, data)
                            ? c - offsetof(MeshConfigPacket, data) : 0;
        if (n > availCfg) n = (uint8_t)availCfg;
        if (cp.cfg_kind == MESH_CFG_KIND_HW)         hardwareConfigApply(cp.data, n);
        else if (cp.cfg_kind == MESH_CFG_KIND_ALERT) alertConfigApply(cp.data, n);
        else if (cp.cfg_kind == MESH_CFG_KIND_AUTOPCAP) autoPcapConfigApply(cp.data, n);
        else if (cp.cfg_kind == MESH_CFG_KIND_FOXHUNTER) foxhunterConfigApply(cp.data, n);
        else if (cp.cfg_kind == MESH_CFG_KIND_SIGMASK) { if (n >= 1) detectorSetSigMask(cp.data[0] | (n >= 2 ? ((uint16_t)cp.data[1] << 8) : 0)); }
        else if (cp.cfg_kind == MESH_CFG_KIND_WIFIBAND) {
            if (n >= 1) {
                s_meshBand = cp.data[0];
                engineApplyWifiBand(s_nodeBand ? s_nodeBand : s_meshBand);
            }
        }
        else if (cp.cfg_kind == MESH_CFG_KIND_MELODY) {
#ifndef OUISPY_ROLE_MANAGER
            if (n >= 1 && cp.data[0] == MELODY_OP_PREVIEW) melodyPreview(cp.data + 1, n - 1);
            else
#endif
            melodyApply(cp.data, n);
        }
#ifndef OUISPY_ROLE_MANAGER
        else if (cp.cfg_kind == MESH_CFG_KIND_ENGINE) {
            if (!bleGattIsConnected()) engineStateConfigApply(cp.data, n);
        }
#endif
        return;
    }

#ifndef OUISPY_ROLE_MANAGER
    if (plainLen >= offsetof(MeshWifiOtaPacket, data) && plainBuf[0] == MESH_PKT_WIFI_OTA) {
        static bool s_wifiOtaApplied = false;
        MeshWifiOtaPacket wp;
        size_t c = plainLen <= sizeof(wp) ? plainLen : sizeof(wp);
        memcpy(&wp, plainBuf, c);
        if (memcmp(wp.source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        if (s_wifiOtaApplied) return;
        size_t n = wp.len; if (n > MESH_WIFIOTA_MAX) n = MESH_WIFIOTA_MAX;
        size_t availOta = c > offsetof(MeshWifiOtaPacket, data)
                            ? c - offsetof(MeshWifiOtaPacket, data) : 0;
        if (n > availOta) n = availOta;
        size_t off = 0;
        char ssid[33] = {0}, pass[65] = {0}, url[MESH_WIFIOTA_MAX + 1] = {0};
        if (off >= n) return;
        size_t sl = wp.data[off++];
        if (sl > 32 || off + sl > n) return;
        memcpy(ssid, wp.data + off, sl); off += sl;
        if (off >= n) return;
        size_t pl = wp.data[off++];
        if (pl > 64 || off + pl > n) return;
        memcpy(pass, wp.data + off, pl); off += pl;
        if (off >= n) return;
        size_t ul = wp.data[off++];
        if (ul == 0 || off + ul > n) return;
        memcpy(url, wp.data + off, ul);
        char ownUrl[MESH_WIFIOTA_MAX + 32];
        snprintf(ownUrl, sizeof(ownUrl), "%s", url);
        const char* tag = "oui-spy-node-";
        char* seg = strstr(url, tag);
        if (seg) {
            char* boardStart = seg + strlen(tag);
            char* boardEnd = strchr(boardStart, '-');
            if (boardEnd) {
                snprintf(ownUrl, sizeof(ownUrl), "%.*s%s%s",
                         (int)(boardStart - url), url, OUISPY_BOARD, boardEnd);
            }
        }
        s_wifiOtaApplied = true;
        Serial.printf("[MESH-WIFIOTA] creds(%s)+url -> save + reboot to self-update: %s\n", ssid, ownUrl);
        wifiOtaSaveCreds(ssid, pass);
        wifiOtaSetPending(ownUrl);
        delay(200);
        esp_restart();
        return;
    }
    if (plainLen == sizeof(MeshOtaBeginPacket) && plainBuf[0] == MESH_PKT_OTA_BEGIN) {
        MeshOtaBeginPacket b; memcpy(&b, plainBuf, sizeof(b)); otaRxBegin(&b); return;
    }
    if (plainLen == sizeof(MeshOtaTargetBeginPacket) && plainBuf[0] == MESH_PKT_OTA_BEGIN) {
        MeshOtaTargetBeginPacket t; memcpy(&t, plainBuf, sizeof(t));
        if (memcmp(t.target_node_id, localNodeId, MESH_NODE_ID_LEN - 1) == 0) {
            otaRxBegin(&t.begin);
        } else if (g_otaRx.active) {
            if (g_otaRx.handle) esp_ota_abort(g_otaRx.handle);
            g_otaRx.active = false;
            Serial.printf("[MESH-OTA-RX] manager moved on to %.4s -> drop stale session, restart\n",
                          t.target_node_id);
            delay(200);
            esp_restart();
        }
        return;
    }
    if (plainLen == sizeof(MeshOtaAbortPacket) && plainBuf[0] == MESH_PKT_OTA_ABORT) {
        MeshOtaAbortPacket a; memcpy(&a, plainBuf, sizeof(a)); otaRxAbort(&a); return;
    }
    if (plainLen >= offsetof(MeshOtaDataPacket, payload) && plainBuf[0] == MESH_PKT_OTA_DATA) {
        MeshOtaDataPacket d;
        size_t c = plainLen <= sizeof(d) ? plainLen : sizeof(d);
        memcpy(&d, plainBuf, c);
        size_t availChunk = c > offsetof(MeshOtaDataPacket, payload)
                              ? c - offsetof(MeshOtaDataPacket, payload) : 0;
        if (d.len > availChunk) d.len = (uint8_t)availChunk;
        otaRxData(&d); return;
    }
    if (plainLen == sizeof(MeshOtaEndPacket) && plainBuf[0] == MESH_PKT_OTA_END) {
        MeshOtaEndPacket e; memcpy(&e, plainBuf, sizeof(e)); otaRxEnd(&e); return;
    }
#endif
#ifdef OUISPY_ROLE_MANAGER
    if (plainLen == sizeof(MeshOtaAckPacket) && plainBuf[0] == MESH_PKT_OTA_ACK) {
        MeshOtaAckPacket a; memcpy(&a, plainBuf, sizeof(a)); otaInitOnAck(&a); return;
    }
    if (plainLen == sizeof(MeshNodeStatusPacket) && plainBuf[0] == MESH_PKT_NODE_STATUS) {
        MeshNodeStatusPacket ns; memcpy(&ns, plainBuf, sizeof(ns));
        if (memcmp(ns.source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        recordLiveSeen(ns.source_node_id);
        storeNodeDetail(&ns);
        Serial.printf("[MESH-NODESTAT] %.4s fw=0x%06X up=%us filt=%u+%u peers=%u\n",
            ns.source_node_id, (unsigned)ns.fw_version, (unsigned)ns.uptime_s,
            ns.filter_macs, ns.filter_uuids, ns.peer_count);
        return;
    }
    if (plainLen == sizeof(MeshFilterAckPacket) && plainBuf[0] == MESH_PKT_FILTER_ACK) {
        MeshFilterAckPacket fa; memcpy(&fa, plainBuf, sizeof(fa));
        if (memcmp(fa.source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        recordLiveSeen(fa.source_node_id);
        storeFilterAck(&fa);
        Serial.printf("[MESH-FILTER-ACK] %.4s seq=%u status=%u filt=%u+%u\n",
            fa.source_node_id, fa.push_seq, fa.status, fa.filter_macs, fa.filter_uuids);
        return;
    }
    if (plainLen == sizeof(MeshFilterResultPacket) && plainBuf[0] == MESH_PKT_FILTER_RESULT) {
        MeshFilterResultPacket fr; memcpy(&fr, plainBuf, sizeof(fr));
        if (memcmp(fr.source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        recordLiveSeen(fr.source_node_id);
        storeFilterOpResult(&fr);
        Serial.printf("[MESH-FILTER-RESULT] %.4s seq=%u status=%u held=%u+%u+%u changed=%u skipped=%u\n",
            fr.source_node_id, fr.op_seq, fr.status, fr.filter_macs, fr.filter_uuids, fr.filter_rules,
            fr.changed, fr.skipped);
        return;
    }
    if (plainLen >= offsetof(MeshFilterReportPacket, data) && plainBuf[0] == MESH_PKT_FILTER_REPORT) {
        const MeshFilterReportPacket* fp = (const MeshFilterReportPacket*)plainBuf;
        if (memcmp(fp->source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        recordLiveSeen(fp->source_node_id);
        relayFilterReport(fp, plainLen);
        return;
    }
#endif

    if (plainLen == sizeof(MeshAutoPcapEventPacket) && plainBuf[0] == MESH_PKT_AUTOPCAP_EVENT) {
        MeshAutoPcapEventPacket ev;
        memcpy(&ev, plainBuf, sizeof(ev));
        if (memcmp(ev.source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        if (autoPcapEventMutex &&
            xSemaphoreTake(autoPcapEventMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
            memcpy(&latestAutoPcapEvent, &ev, sizeof(ev));
            latestAutoPcapEventMs = millis();
            xSemaphoreGive(autoPcapEventMutex);
        }
        Serial.printf("[MESH-AUTOPCAP-RX] from=%.5s src=%u mac=%02X:%02X:%02X:%02X:%02X:%02X ch=%u dur=%us\n",
            ev.source_node_id, ev.trigger_src,
            ev.trigger_mac[0],ev.trigger_mac[1],ev.trigger_mac[2],
            ev.trigger_mac[3],ev.trigger_mac[4],ev.trigger_mac[5],
            ev.channel, ev.duration_sec);
        if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
            MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
            s.rx_count++;
            memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
            xSemaphoreGive(meshMutex);
        }
        bleGattNotifyPcapStats();
        return;
    }

    if (plainLen >= 10 && plainBuf[0] == MESH_PKT_RAW_NOTIFY) {
        MeshRawNotifyPacket raw;
        size_t copyLen = plainLen <= sizeof(raw) ? plainLen : sizeof(raw);
        memcpy(&raw, plainBuf, copyLen);
        if (memcmp(raw.source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        if (raw.payload_len > MESH_RAW_PAYLOAD_MAX) return;
        size_t availRaw = copyLen > offsetof(MeshRawNotifyPacket, payload)
                            ? copyLen - offsetof(MeshRawNotifyPacket, payload) : 0;
        if (raw.payload_len > availRaw) return;
        bleGattDispatchMeshNotify(raw.kind, raw.source_node_id,
                                  raw.seq, raw.payload, raw.payload_len);
        if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
            MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
            s.rx_count++;
            memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
            xSemaphoreGive(meshMutex);
        }
        return;
    }

    if (plainLen >= offsetof(MeshDetectionBatchPacket, data) &&
        (plainBuf[0] == MESH_PKT_DETECTION_BATCH || plainBuf[0] == MESH_PKT_DETECTION_BATCH_IE)) {
#ifdef OUISPY_ROLE_MANAGER
        MgrBatchItem item;
        item.len = (uint16_t)(plainLen <= sizeof(item.data) ? plainLen : sizeof(item.data));
        memcpy(item.data, plainBuf, item.len);
        const MeshDetectionBatchPacket* hdr = (const MeshDetectionBatchPacket*)item.data;
        if (memcmp(hdr->source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
        recordLiveSeen(hdr->source_node_id);
        if (!mgrBatchQueue || xQueueSend(mgrBatchQueue, &item, 0) != pdTRUE) {
            if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
                MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
                s.rx_errors++;
                memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
                xSemaphoreGive(meshMutex);
            }
        }
#endif
        return;
    }

    if (plainBuf[0] < 0x20) return;
    if (plainLen < sizeof(MeshDetectionPacket)) {
        static unsigned long lastMismatchLog = 0;
        if (plainLen >= MESH_NODE_ID_LEN && millis() - lastMismatchLog > 3000) {
            lastMismatchLog = millis();
            char id[MESH_NODE_ID_LEN + 1] = {0};
            memcpy(id, plainBuf, MESH_NODE_ID_LEN);
            Serial.printf("[MGR] det DROP from %s: %u < %u bytes — node firmware mismatch?\n",
                          id, (unsigned)plainLen, (unsigned)sizeof(MeshDetectionPacket));
        }
        return;
    }

    MeshDetectionPacket pkt;
    memcpy(&pkt, plainBuf, sizeof(MeshDetectionPacket));

    DetectionEvent evt = {};
    memcpy(evt.source_node_id, pkt.source_node_id, MESH_NODE_ID_LEN);
    evt.engine_id = pkt.engine_id;
    memcpy(evt.mac, pkt.mac, 6);
    evt.rssi = pkt.rssi;
    evt.channel = pkt.channel;
    evt.timestamp_ms = pkt.timestamp_ms;
    evt.method = pkt.method;

    if (pkt.ext_len > 0 && pkt.ext_len <= sizeof(evt.ext)) {
        memcpy(&evt.ext, pkt.ext_data, pkt.ext_len);
    }

#ifdef OUISPY_ROLE_MANAGER
    if ((evt.engine_id & 0x7F) == ENGINE_DETECTOR && evt.ext.detector.filter_desc[0] == '\0') {
        const char* dsc = detectorLookupDesc(evt.mac);
        if (dsc && dsc[0]) {
            strncpy(evt.ext.detector.filter_desc, dsc,
                    sizeof(evt.ext.detector.filter_desc) - 1);
        }
    }
#endif

    pushDetection(&evt);
    recordLiveSeen(pkt.source_node_id);
#ifdef OUISPY_NETCOUNT
    if ((evt.engine_id & 0x7F) == ENGINE_WARDRIVE && evt.channel != 0 && evt.method != METHOD_802154) ncRecordWifiMac(evt.mac);
#endif
#ifdef OUISPY_SPOOL_STRESS
    if (evt.engine_id & DET_FLAG_AWAY) g_spoolStressAwayRx++;
#endif

    if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
        MeshStatus s;
        memcpy(&s, (void*)&meshCurrentStatus, sizeof(MeshStatus));
        s.rx_count++;
        memcpy((void*)&meshCurrentStatus, &s, sizeof(MeshStatus));
        xSemaphoreGive(meshMutex);
    }
}

#ifdef OUISPY_ROLE_MANAGER
bool meshMgrDrainBatch(void (*emit)(const DetectionEvent*)) {
    MgrBatchItem item;
    if (!mgrBatchQueue || xQueueReceive(mgrBatchQueue, &item, 0) != pdTRUE) return false;
    const MeshDetectionBatchPacket* b = (const MeshDetectionBatchPacket*)item.data;
    if (item.len < offsetof(MeshDetectionBatchPacket, data)) return true;
    size_t dataLen = item.len - offsetof(MeshDetectionBatchPacket, data);
    if (dataLen > sizeof(b->data)) dataLen = sizeof(b->data);
    const bool withIe = b->pkt_type == MESH_PKT_DETECTION_BATCH_IE;
    size_t off = 0; uint32_t got = 0;
    for (uint8_t i = 0; i < b->count && off + 11 <= dataLen; i++) {
        const uint8_t* p = b->data + off;
        uint8_t nl = p[10];
        if (off + 11 + nl > dataLen) break;
        uint8_t il = 0;
        if (withIe) {
            if (off + 12 + nl > dataLen) break;
            il = p[11 + nl];
            if (off + 12 + nl + il > dataLen) break;
        }
        DetectionEvent evt = {};
        memcpy(evt.source_node_id, b->source_node_id, MESH_NODE_ID_LEN);
        evt.engine_id = ENGINE_WARDRIVE;
        memcpy(evt.mac, p, 6);
        evt.rssi    = (int8_t)p[6];
        evt.channel = p[7];
        evt.method  = p[8];
        evt.ext.wardrive.auth_mode = p[9];
        if (evt.channel == 0) {
            size_t c = nl < sizeof(evt.ext.wardrive.device_name) - 1
                         ? nl : sizeof(evt.ext.wardrive.device_name) - 1;
            memcpy(evt.ext.wardrive.device_name, p + 11, c);
        } else {
            size_t c = nl < sizeof(evt.ext.wardrive.ssid) - 1
                         ? nl : sizeof(evt.ext.wardrive.ssid) - 1;
            memcpy(evt.ext.wardrive.ssid, p + 11, c);
        }
        if (il && evt.method == METHOD_WIFI_AP) {
            uint8_t c = il < sizeof(evt.ext.wardrive.adv) ? il : sizeof(evt.ext.wardrive.adv);
            c -= c % 3;
            memcpy(evt.ext.wardrive.adv, p + 12 + nl, c);
            evt.ext.wardrive.adv_len = c;
        } else if (il && (evt.channel == 0 || evt.method == METHOD_802154)) {
            uint8_t c = il < sizeof(evt.ext.wardrive.adv) ? il : sizeof(evt.ext.wardrive.adv);
            memcpy(evt.ext.wardrive.adv, p + 12 + nl, c);
            evt.ext.wardrive.adv_len = c;
        } else if (il >= 6 && evt.method == METHOD_WIFI_CLIENT) {
            memcpy(evt.ext.wardrive.ap_bssid, p + 12 + nl, 6);
        }
#ifdef OUISPY_NETCOUNT
        if (evt.channel != 0 && evt.method != METHOD_802154) ncRecordWifiMac(evt.mac);
        (void)emit;
#else
        emit(&evt);
#endif
        off += 11 + nl + (withIe ? 1 + il : 0);
        got++;
    }
    if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
        MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
        s.rx_count += got;
        memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
        xSemaphoreGive(meshMutex);
    }
    return true;
}
#endif

#ifndef OUISPY_ROLE_MANAGER
struct MeshRxItem {
    uint8_t  mac[6];
    uint16_t len;
    uint8_t  data[MESH_TX_MAX_LEN];
};
static QueueHandle_t meshRxQueue = NULL;
static TaskHandle_t  meshRxWorkerHandle = NULL;

static void meshRxWorkerFn(void* arg) {
    (void)arg;
    MeshRxItem item;
    for (;;) {
        if (xQueueReceive(meshRxQueue, &item, portMAX_DELAY) == pdTRUE) {
            meshProcessRxPacket(item.mac, item.data, (int)item.len);
        }
    }
}
#endif

#ifdef OUISPY_NIMBLE2
static void onEspNowRecv(const esp_now_recv_info_t* info, const uint8_t* data, int len) {
    const uint8_t* macAddr = info ? info->src_addr : nullptr;
    if (info && info->rx_ctrl && macAddr) meshNoteRssi(macAddr, info->rx_ctrl->rssi);
#else
static void onEspNowRecv(const uint8_t* macAddr, const uint8_t* data, int len) {
#endif
    g_meshRawRx++;
    if (!meshCurrentConfig.enabled) return;
    if (len <= 0 || len > MESH_TX_MAX_LEN) return;
#ifdef OUISPY_ROLE_MANAGER
    meshProcessRxPacket(macAddr, data, len);
#else
    if (!meshRxQueue) return;
    MeshRxItem item;
    if (macAddr) memcpy(item.mac, macAddr, 6);
    else memset(item.mac, 0, 6);
    item.len = (uint16_t)len;
    memcpy(item.data, data, (size_t)len);
    if (xQueueSend(meshRxQueue, &item, 0) != pdTRUE) {
        if (meshMutex && xSemaphoreTake(meshMutex, 0) == pdTRUE) {
            meshCurrentStatus.rx_errors++;
            xSemaphoreGive(meshMutex);
        }
    }
#endif
}

#ifdef OUISPY_NIMBLE2
static void onEspNowSend(const wifi_tx_info_t* macAddr, esp_now_send_status_t status) {
#else
static void onEspNowSend(const uint8_t* macAddr, esp_now_send_status_t status) {
#endif
    (void)macAddr;
    (void)status;
}

#define MESH_RX_WINDOW_MS    300
#define MESH_RX_MIN_MS       100
#define MESH_HOME_MAX_GAP_MS 1500
#define MESH_MGR_SILENCE_FORCE_MS 6000
#define MESH_REACQUIRE_MS 3000
#define MESH_RID_WINDOW_MS 250
#define MESH_RID_SCAN_MS 500
#define MESH_DISCOVER_MS 30000
#define MESH_STANDALONE_PROBE_MS 30000
#define MESH_PROBE_WINDOW_MS 1600
static volatile bool g_meshWindow = false;
static volatile bool g_ridWindow = false;
static volatile uint32_t g_lastHomeMs = 0;
static TaskHandle_t  meshSchedTaskHandle = NULL;
bool meshInMeshWindow(void) { return g_meshWindow; }
bool meshInRidWindow(void) { return g_ridWindow; }

void meshNoteOnHome(void) {
    g_lastHomeMs = millis();
    if (meshTxTaskHandle) xTaskNotifyGive(meshTxTaskHandle);
}

bool meshMgrPhoneConnected(void) {
    if (g_mgrPhoneSeenMs == 0) return false;
    if (millis() - g_mgrPhoneSeenMs > 10000) return false;
    return g_mgrPhoneConnected;
}

bool meshManagerJoined(void) {
    if (!liveMutex) return false;
    if (xSemaphoreTake(liveMutex, pdMS_TO_TICKS(5)) != pdTRUE) return false;
    uint32_t now = millis();
    bool joined = false;
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
        if (liveNodes[i].id[0] == 0) continue;
        if (liveNodes[i].role != MESH_ROLE_MANAGER) continue;
        if ((now - liveNodes[i].last_ms) > MESH_MANAGER_TTL_MS) continue;
        joined = true;
        break;
    }
    xSemaphoreGive(liveMutex);
    return joined;
}

#ifndef OUISPY_ROLE_MANAGER
static uint32_t meshMgrSilenceMs(void) {
    if (!liveMutex) return 0;
    if (xSemaphoreTake(liveMutex, pdMS_TO_TICKS(5)) != pdTRUE) return 0;
    uint32_t now = millis();
    uint32_t best = 0xFFFFFFFFu;
    for (int i = 0; i < MESH_LIVE_NODES_MAX; i++) {
        if (liveNodes[i].id[0] == 0) continue;
        if (liveNodes[i].role != MESH_ROLE_MANAGER) continue;
        uint32_t age = now - liveNodes[i].last_ms;
        if (age < best) best = age;
    }
    xSemaphoreGive(liveMutex);
    return best;
}
#endif

static bool meshNodeHopsWifi(void) {
    uint8_t m = engineGetActiveMask();
    const uint8_t wifiHop = ENGINE_BITMASK(ENGINE_FLOCK_WIFI)
                          | ENGINE_BITMASK(ENGINE_FOXHUNTER)
                          | ENGINE_BITMASK(ENGINE_SKYSPY)
                          | ENGINE_BITMASK(ENGINE_PCAP);
    if (m & wifiHop) return true;
    if (engineGetState(ENGINE_AXEOFF) != ESTATE_DISABLED) return true;
    if ((m & ENGINE_BITMASK(ENGINE_DETECTOR)) && detectorUsesWifi()) return true;
    if ((m & ENGINE_BITMASK(ENGINE_WARDRIVE)) && (wardriveGetRadio() & 0x01)) return true;
    return false;
}

static bool meshSkyspyOwnsChannel(void) {
    uint8_t m = engineGetActiveMask();
    if (!(m & ENGINE_BITMASK(ENGINE_SKYSPY))) return false;
    const uint8_t hoppers = ENGINE_BITMASK(ENGINE_FLOCK_WIFI)
                          | ENGINE_BITMASK(ENGINE_DETECTOR)
                          | ENGINE_BITMASK(ENGINE_FOXHUNTER)
                          | ENGINE_BITMASK(ENGINE_PCAP)
                          | ENGINE_BITMASK(ENGINE_WARDRIVE);
    return (m & hoppers) == 0 && engineGetState(ENGINE_AXEOFF) == ESTATE_DISABLED;
}

static bool meshSkyspyActive(void) {
    return (engineGetActiveMask() & ENGINE_BITMASK(ENGINE_SKYSPY)) != 0;
}

bool meshTimeSlicingActive(void) {
    return meshCurrentConfig.enabled && meshManagerJoined() && meshNodeHopsWifi();
}

static bool meshIsStandalone(void) {
    if (meshManagerJoined()) return false;
    MeshLiveNode ln[MESH_LIVE_NODES_MAX];
    size_t n = meshGetLiveNodes(ln, MESH_LIVE_NODES_MAX, MESH_NODE_TIMEOUT_MS);
    for (size_t i = 0; i < n; i++)
        if (ln[i].role != MESH_ROLE_MANAGER) return false;
    return true;
}

#if defined(OUISPY_AUTOPCAP_SELFTEST) || defined(OUISPY_WATCHDOG_SELFTEST)
void meshDebugForceManager(void) {
    recordLiveNode("MGRX", MESH_ROLE_MANAGER, 0);
}
#endif

#ifdef OUISPY_ROLE_MANAGER
uint8_t meshChanRequest(uint8_t channel, bool force) {
    if (!meshCurrentConfig.enabled) return MCR_MESH_OFF;
    char ids[MESH_CHAN_ROWS * MESH_CHAN_ID_LEN];
    uint8_t n = 0;
    MeshLiveNode ln[MESH_LIVE_NODES_MAX];
    size_t lc = meshGetLiveNodes(ln, MESH_LIVE_NODES_MAX, 30000);
    for (size_t i = 0; i < lc && n < MESH_CHAN_ROWS; i++) {
        if (ln[i].role == MESH_ROLE_MANAGER) continue;
        memcpy(ids + (size_t)n * MESH_CHAN_ID_LEN, ln[i].id, MESH_CHAN_ID_LEN);
        n++;
    }
    const uint8_t cur = meshChannel();
    uint8_t rc, epoch;
    portENTER_CRITICAL(&g_chanMux);
    rc = meshChanMgrStart(&g_chanMgr, cur, channel, force, ids, n, millis());
    epoch = g_chanMgr.epoch;
    portEXIT_CRITICAL(&g_chanMux);
    if (rc == MCR_OK)
        Serial.printf("[MESH-CH] start epoch=%u ch %u -> %u, expecting %u node(s)%s\n",
                      epoch, cur, channel, n, force ? " (forced)" : "");
    else
        Serial.printf("[MESH-CH] request refused rc=%u (ch=%u, now %u)\n", rc, channel, cur);
    return rc;
}

void meshGetChanStatus(MeshChanStatus* out) {
    MeshChanMgr snap;
    portENTER_CRITICAL(&g_chanMux);
    snap = g_chanMgr;
    portEXIT_CRITICAL(&g_chanMux);
    out->current = meshChannel();
    out->state = snap.state;
    out->target = snap.target;
    out->epoch = snap.epoch;
    out->n = snap.n;
    for (uint8_t i = 0; i < snap.n; i++) {
        memcpy(out->rows[i].id, snap.rows[i].id, MESH_CHAN_ID_LEN);
        out->rows[i].flags = (uint8_t)((snap.rows[i].acked ? MESH_CHAN_FLAG_CONFIRMED : 0) |
                                       (snap.rows[i].followed ? MESH_CHAN_FLAG_FOLLOWED : 0));
    }
}

static void meshChanMgrService(void) {
    static uint8_t s_prevState = MCS_IDLE;
    static uint8_t s_doneLogged = 0;
    static uint32_t s_followMs = 0;
    const uint32_t now = millis();
    MeshChanTick t;
    MeshChanMgr snap;
    portENTER_CRITICAL(&g_chanMux);
    t = meshChanMgrTick(&g_chanMgr, now);
    snap = g_chanMgr;
    portEXIT_CRITICAL(&g_chanMux);

    if (snap.state != s_prevState) {
        s_prevState = snap.state;
        const uint8_t acked = meshChanMgrAcked(&snap);
        if (snap.state == MCS_COMMIT) {
            Serial.printf("[MESH-CH] %u/%u confirmed%s — committing to ch %u in %ums\n", acked, snap.n,
                          acked == snap.n ? "" : " (forced)", snap.target, (unsigned)MESH_CHAN_COMMIT_MS);
        } else if (snap.state == MCS_FAILED) {
            Serial.printf("[MESH-CH] aborted: %u of %u confirmed, staying on ch %u; no answer from:", acked,
                          snap.n, meshChannel());
            for (uint8_t i = 0; i < snap.n; i++)
                if (!snap.rows[i].acked) Serial.printf(" %.4s", snap.rows[i].id);
            Serial.println();
        }
    }
    switch (t.act) {
        case MCA_PREPARE: sendChanSet(MESH_CHAN_PREPARE, snap.epoch, snap.target, 0); break;
        case MCA_COMMIT:  sendChanSet(MESH_CHAN_COMMIT, snap.epoch, snap.target, t.countdownMs); break;
        case MCA_CANCEL:  sendChanSet(MESH_CHAN_CANCEL, snap.epoch, snap.target, 0); break;
        case MCA_SWITCH:
            sendChanSet(MESH_CHAN_COMMIT, snap.epoch, snap.target, 0);
            meshApplyChannel(snap.target, "commit");
            s_doneLogged = 0;
            Serial.printf("[MESH-CH] manager now on ch %u (epoch=%u), waiting for %u node(s) to follow\n",
                          snap.target, snap.epoch, snap.n);
            break;
        default: break;
    }
    if (snap.state == MCS_DONE && (uint32_t)(now - s_followMs) >= 500) {
        s_followMs = now;
        MeshLiveNode ln[MESH_LIVE_NODES_MAX];
        size_t lc = meshGetLiveNodes(ln, MESH_LIVE_NODES_MAX, 30000);
        for (size_t i = 0; i < lc; i++) {
            bool fresh;
            uint8_t followed;
            portENTER_CRITICAL(&g_chanMux);
            fresh = meshChanMgrMarkFollowed(&g_chanMgr, ln[i].id, ln[i].last_ms);
            followed = meshChanMgrFollowed(&g_chanMgr);
            portEXIT_CRITICAL(&g_chanMux);
            if (fresh)
                Serial.printf("[MESH-CH] node %.4s followed to ch %u (%u/%u)\n", ln[i].id, snap.target,
                              followed, snap.n);
        }
        if (s_doneLogged != snap.epoch && meshChanMgrFollowed(&snap) == snap.n) {
            s_doneLogged = snap.epoch;
            Serial.printf("[MESH-CH] all %u node(s) on ch %u\n", snap.n, snap.target);
        }
    }
}
#else
static void meshChanNodeService(void) {
    uint8_t ch = 0;
    bool apply;
    portENTER_CRITICAL(&g_chanMux);
    apply = meshChanNodeTick(&g_chanNode, millis(), &ch);
    portEXIT_CRITICAL(&g_chanMux);
    if (apply) {
        Serial.printf("[MESH-CH] commit: switching to ch %u\n", ch);
        meshApplyChannel(ch, "commit");
    }
}

static bool meshHealDueNow(uint32_t now, bool* quick) {
    *quick = false;
    if (!meshCurrentConfig.enabled || g_otaRx.active) return false;
    uint8_t pend;
    portENTER_CRITICAL(&g_chanMux);
    pend = meshChanNodePendingCh(&g_chanNode);
    portEXIT_CRITICAL(&g_chanMux);
    if (pend) {
        const uint32_t heard = g_mgrHeardMs;
        if (heard != 0 && (uint32_t)(now - heard) >= MESH_HEAL_QUICK_SILENCE_MS) {
            *quick = true;
            return true;
        }
        return false;
    }
    if (meshManagerJoined()) return false;
    return meshHealDue(now, g_healRefMs, g_healWaitMs);
}

static void healSetChannel(uint8_t ch) {
    bool locked = txMutex && xSemaphoreTake(txMutex, pdMS_TO_TICKS(50)) == pdTRUE;
    esp_wifi_set_channel(ch, WIFI_SECOND_CHAN_NONE);
    if (locked) xSemaphoreGive(txMutex);
}

static void meshHealPass(bool quick) {
    uint8_t order[MESH_CH_MAX + 1];
    const uint8_t cur = meshChannel();
    uint8_t hint;
    portENTER_CRITICAL(&g_chanMux);
    hint = meshChanNodePendingCh(&g_chanNode);
    portEXIT_CRITICAL(&g_chanMux);
    const uint8_t n = meshHealOrder(order, cur, hint, quick);
    uint8_t found = 0;
    if (n) {
        Serial.printf("[MESH-HEAL] %s pass over %u channel(s), saved ch=%u, hint=%u\n",
                      quick ? "quick" : "full", n, cur, hint);
        g_healHit = 0;
        g_healing = true;
        g_meshWindow = true;
#if CONFIG_IDF_TARGET_ESP32
        bleCoexPauseForMesh();
#endif
        for (uint8_t i = 0; i < n && !found; i++) {
            const uint8_t ch = order[i];
            healSetChannel(ch);
            vTaskDelay(pdMS_TO_TICKS(40));
            g_healHit = 0;
            const uint32_t t0 = millis();
            while ((uint32_t)(millis() - t0) < MESH_HEAL_DWELL_MS) {
                vTaskDelay(pdMS_TO_TICKS(20));
                const uint8_t hit = g_healHit;
                if (hit) { found = hit; break; }
                uint8_t rch = 0; wifi_second_chan_t rsec;
                if (esp_wifi_get_channel(&rch, &rsec) == ESP_OK && rch != ch) healSetChannel(ch);
            }
        }
        g_healing = false;
    }
    if (found) {
        Serial.printf("[MESH-HEAL] fleet found on ch=%u\n", found);
        if (found != meshChannel()) meshApplyChannel(found, "heal");
        else healSetChannel(found);
    } else {
        healSetChannel(meshChannel());
        if (quick) {
            portENTER_CRITICAL(&g_chanMux);
            g_chanNode.pendEpoch = 0;
            g_chanNode.pendCh = 0;
            g_chanNode.haveApply = 0;
            portEXIT_CRITICAL(&g_chanMux);
        }
        g_healRefMs = millis();
        g_healWaitMs = meshHealNextWait(g_healWaitMs);
        Serial.printf("[MESH-HEAL] no fleet heard, back on ch %u, next pass in %lus\n", meshChannel(),
                      (unsigned long)(g_healWaitMs / 1000));
    }
    g_meshWindow = false;
    g_lastHomeMs = millis();
}
#endif

#ifndef OUISPY_ROLE_MANAGER
static void meshSchedTaskFn(void* arg) {
    (void)arg;
    uint32_t discoverStartMs = millis();
    uint32_t lastProbeMs = millis();
    uint8_t lastMask = engineGetActiveMask();
    bool wasJoined = false;
    for (;;) {
        {
            bool healQuick = false;
            if (meshHealDueNow(millis(), &healQuick)) {
                meshHealPass(healQuick);
                continue;
            }
        }
        g_meshWindow = false;
        g_ridWindow = false;
        uint8_t curMask = engineGetActiveMask();
        if (curMask != lastMask) { lastMask = curMask; discoverStartMs = millis(); }
        bool joinedNow = meshManagerJoined();
        if (wasJoined && !joinedNow) discoverStartMs = millis();
        wasJoined = joinedNow;
        bool probe = false;
        if (meshIsStandalone() &&
            (uint32_t)(millis() - discoverStartMs) >= MESH_DISCOVER_MS) {
#ifdef OUISPY_DONGLE
            if (!meshCurrentConfig.enabled || !meshNodeHopsWifi() ||
                (uint32_t)(millis() - lastProbeMs) < MESH_STANDALONE_PROBE_MS) {
                vTaskDelay(pdMS_TO_TICKS(200));
                continue;
            }
            lastProbeMs = millis();
            probe = true;
#else
            vTaskDelay(pdMS_TO_TICKS(200));
            continue;
#endif
        }
        bool ridScan = false;
        if (meshSkyspyOwnsChannel() && txMutex &&
            xSemaphoreTake(txMutex, pdMS_TO_TICKS(50)) == pdTRUE) {
            esp_wifi_set_channel(6, WIFI_SECOND_CHAN_NONE);
            xSemaphoreGive(txMutex);
        } else if (meshSkyspyActive() && txMutex &&
            xSemaphoreTake(txMutex, pdMS_TO_TICKS(50)) == pdTRUE) {
            g_ridWindow = true;
            esp_wifi_set_channel(6, WIFI_SECOND_CHAN_NONE);
            xSemaphoreGive(txMutex);
            vTaskDelay(pdMS_TO_TICKS(MESH_RID_WINDOW_MS));
            g_ridWindow = false;
            ridScan = true;
        }
        vTaskDelay(pdMS_TO_TICKS(ridScan ? MESH_RID_SCAN_MS : 150));
        bool sliceOn = meshTimeSlicingActive();
        bool reacquire =
            !sliceOn && meshCurrentConfig.enabled && meshNodeHopsWifi();
        if (!sliceOn && !reacquire) { g_lastHomeMs = millis(); continue; }
        uint32_t gap = (uint32_t)(millis() - g_lastHomeMs);
        if (sliceOn && gap < MESH_HOME_MAX_GAP_MS &&
            meshMgrSilenceMs() < MESH_MGR_SILENCE_FORCE_MS &&
            !detRecBacklogHigh()) continue;
        if (reacquire && !probe && gap < MESH_REACQUIRE_MS) continue;
        g_meshWindow = true;
        g_meshRxWin++;
        if (txMutex && xSemaphoreTake(txMutex, pdMS_TO_TICKS(50)) == pdTRUE) {
            esp_wifi_set_channel(MESH_RENDEZVOUS_CH, WIFI_SECOND_CHAN_NONE);
            xSemaphoreGive(txMutex);
        }
#if CONFIG_IDF_TARGET_ESP32
        bleCoexPauseForMesh();
#endif
        if (meshTxTaskHandle) xTaskNotifyGive(meshTxTaskHandle);
        uint32_t t0 = millis();
        for (;;) {
            uint32_t el = millis() - t0;
            if (el >= (probe ? MESH_PROBE_WINDOW_MS : MESH_RX_WINDOW_MS)) break;
            if (el >= MESH_RX_MIN_MS && meshTxQueue &&
                uxQueueMessagesWaiting(meshTxQueue) == 0 &&
                (!detRecQueue || uxQueueMessagesWaiting(detRecQueue) == 0) &&
                meshMgrSilenceMs() < MESH_MGR_SILENCE_FORCE_MS) break;
            vTaskDelay(pdMS_TO_TICKS(20));
        }
        g_lastHomeMs = millis();
    }
}
#endif

void meshInit(void) {
    meshMutex = xSemaphoreCreateMutex();
    gcmMutex = xSemaphoreCreateMutex();
    pendingMutex = xSemaphoreCreateMutex();
    inviteMutex = xSemaphoreCreateMutex();
    txMutex = xSemaphoreCreateMutex();
    autoPcapEventMutex = xSemaphoreCreateMutex();
    liveMutex = xSemaphoreCreateMutex();
#ifdef OUISPY_ROLE_MANAGER
    detailMutex = xSemaphoreCreateMutex();
#endif
    memset(liveNodes, 0, sizeof(liveNodes));
    mbedtls_gcm_init(&gcmCtx);
    memset((void*)&meshCurrentConfig, 0, sizeof(MeshConfig));
    memset((void*)&meshCurrentStatus, 0, sizeof(MeshStatus));
    memset(pendingCmds, 0, sizeof(pendingCmds));
    meshChanNodeInit(&g_chanNode);
#ifdef OUISPY_ROLE_MANAGER
    meshChanMgrInit(&g_chanMgr, (uint8_t)(esp_random() & 0xFF));
#endif
    g_healRefMs = millis();
    Serial.printf("[MESH-CH] home channel %u\n", meshChannel());

    uint8_t mac[6];
    opsecFactoryBtMac(mac);
    snprintf(localNodeId, MESH_NODE_ID_LEN, "%02X%02X", mac[4], mac[5]);
    meshAddFleetMac(mac);
    if (esp_read_mac(mac, ESP_MAC_BT) == ESP_OK) meshAddFleetMac(mac);
    if (esp_read_mac(mac, ESP_MAC_WIFI_STA) == ESP_OK) meshAddFleetMac(mac);
    if (esp_read_mac(mac, ESP_MAC_WIFI_SOFTAP) == ESP_OK) meshAddFleetMac(mac);

#ifdef OUISPY_NO_MESH
    Serial.printf("[MESH] disabled for this board, id=%s internalFree=%u\n",
                  localNodeId,
                  (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
    return;
#endif
    meshTxQueue = MESH_QUEUE_CREATE(MESH_TX_QUEUE_DEPTH, sizeof(MeshTxItem));
    if (!meshTxQueue) {
        Serial.println("[MESH] tx queue create FAIL");
    }
#ifdef OUISPY_ROLE_MANAGER
    mgrBatchQueue = xQueueCreate(MGR_BATCH_QUEUE_DEPTH, sizeof(MgrBatchItem));
    if (!mgrBatchQueue) {
        Serial.println("[MESH] mgr batch queue create FAIL");
    }
#endif
#ifndef OUISPY_ROLE_MANAGER
    meshRxQueue = MESH_QUEUE_CREATE(8, sizeof(MeshRxItem));
    if (!meshRxQueue) {
        Serial.println("[MESH] rx queue create FAIL");
    }
#if defined(OUISPY_NIMBLE2)
    detRecQueue = MESH_QUEUE_CREATE(256, sizeof(DetRec));
#elif defined(OUISPY_LOWRAM)
    detRecQueue = MESH_QUEUE_CREATE(24, sizeof(DetRec));
#else
    detRecQueue = xQueueCreate(128, sizeof(DetRec));
#endif
    if (!detRecQueue) {
        Serial.println("[MESH] detRec queue create FAIL");
    }
#ifdef OUISPY_TINYRAM
    xTaskCreate(meshRxWorkerFn, "meshRxWk", 4096, NULL, 4, &meshRxWorkerHandle);
#else
    xTaskCreate(meshRxWorkerFn, "meshRxWk", 6144, NULL, 4, &meshRxWorkerHandle);
#endif
#endif
#ifdef OUISPY_NIMBLE2
    xTaskCreateWithCaps(retryTaskFn, "meshRetry", 4096, NULL, 1, &retryTaskHandle, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    xTaskCreateWithCaps(meshTxTaskFn, "meshTx", 4096, NULL, 3, &meshTxTaskHandle, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
#ifndef OUISPY_ROLE_MANAGER
    xTaskCreatePinnedToCoreWithCaps(meshSchedTaskFn, "meshSched", 4096, NULL, 2, &meshSchedTaskHandle, 0, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
#endif
#else
    xTaskCreate(retryTaskFn, "meshRetry", 4096, NULL, 1, &retryTaskHandle);
    xTaskCreate(meshTxTaskFn, "meshTx", 4096, NULL, 3, &meshTxTaskHandle);
#ifndef OUISPY_ROLE_MANAGER
    xTaskCreatePinnedToCore(meshSchedTaskFn, "meshSched", 4096, NULL, 2, &meshSchedTaskHandle, 0);
#endif
#endif
    Serial.printf("[MESH] queues txd=%d dmaFree=%u internalFree=%u\n",
                  (int)MESH_TX_QUEUE_DEPTH,
                  (unsigned)heap_caps_get_free_size(MALLOC_CAP_DMA),
                  (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
#if defined(OUISPY_NETCOUNT) && !defined(OUISPY_ROLE_MANAGER)
    xTaskCreate(ncInjectTaskFn, "ncInject", 4096, NULL, 1, NULL);
#endif

    Serial.printf("[MESH] Initialized, localNodeId=%s\n", localNodeId);
}

static bool g_meshEverInit = false;
void meshEnable(const MeshConfig* cfg) {
    meshEnableEx(cfg, true);
}

void meshEnableEx(const MeshConfig* cfg, bool sendInvite) {
    if (enowHubActive()) {
        Serial.println("[MESH] enable refused — ESP-NOW hub is running");
        return;
    }
    if (g_meshEverInit) {
        meshDisable();
    }
    g_meshEverInit = true;

    portENTER_CRITICAL(&g_chanMux);
    meshChanNodeInit(&g_chanNode);
#ifdef OUISPY_ROLE_MANAGER
    g_chanMgr.state = MCS_IDLE;
#endif
    portEXIT_CRITICAL(&g_chanMux);

    xSemaphoreTake(meshMutex, portMAX_DELAY);
    memcpy((void*)&meshCurrentConfig, cfg, sizeof(MeshConfig));
    meshCurrentConfig.enabled = 0;

    MeshStatus st = {};
    st.enabled = 1;
    st.peer_count = cfg->peer_count;
    memcpy((void*)&meshCurrentStatus, &st, sizeof(MeshStatus));
    xSemaphoreGive(meshMutex);

    if (cfg->encryption_enabled) {
        if (gcmMutex) xSemaphoreTake(gcmMutex, portMAX_DELAY);
        mbedtls_gcm_free(&gcmCtx);
        mbedtls_gcm_init(&gcmCtx);
        int ret = mbedtls_gcm_setkey(&gcmCtx, MBEDTLS_CIPHER_ID_AES,
                                      cfg->key, 256);
        gcmReady = (ret == 0);
        if (gcmMutex) xSemaphoreGive(gcmMutex);
        if (ret != 0) {
            Serial.printf("[MESH] GCM setkey failed: %d\n", ret);
            return;
        }
        Serial.println("[MESH] AES-256-GCM encryption enabled");
    } else {
        gcmReady = false;
        Serial.println("[MESH] Encryption disabled, plaintext mode");
    }

    txCounter = 0;
    g_meshSessionSalt = esp_random();

#ifdef OUISPY_NIMBLE2
    c5WifiUp();
    esp_wifi_set_ps(WIFI_PS_MIN_MODEM);
    esp_err_t c5ChRc = esp_wifi_set_channel(MESH_RENDEZVOUS_CH, WIFI_SECOND_CHAN_NONE);
    wifi_mode_t c5Md = WIFI_MODE_NULL;
    esp_wifi_get_mode(&c5Md);
    Serial.printf("[MESH] c5 wifi ch rc=0x%x mode=%d\n", (int)c5ChRc, (int)c5Md);
#else
#ifndef OUISPY_DONGLE
    WiFi.mode(WIFI_STA);
    WiFi.disconnect(false, false);
    vTaskDelay(pdMS_TO_TICKS(100));
    esp_wifi_set_storage(WIFI_STORAGE_RAM);
#endif
    esp_wifi_set_ps(WIFI_PS_MIN_MODEM);
#ifdef OUISPY_DONGLE
    esp_err_t startRc = esp_wifi_start();
    esp_err_t chRc = esp_wifi_set_channel(meshChannel(), WIFI_SECOND_CHAN_NONE);
    wifi_mode_t md = WIFI_MODE_NULL;
    esp_wifi_get_mode(&md);
    Serial.printf("[MESH] wifi start rc=0x%x ch rc=0x%x mode=%d\n",
                  (int)startRc, (int)chRc, (int)md);
#else
    esp_wifi_start();
    esp_wifi_set_channel(meshChannel(), WIFI_SECOND_CHAN_NONE);
#endif
#endif
    Serial.printf("[MESH-CH] radio on ch %u\n", meshChannel());

    if (esp_now_init() != ESP_OK) {
        Serial.println("[MESH] ESP-NOW init failed");
        return;
    }

    esp_now_register_recv_cb(onEspNowRecv);
    esp_now_register_send_cb(onEspNowSend);

    {
        static const uint8_t kBroadcast[6] = {0xFF,0xFF,0xFF,0xFF,0xFF,0xFF};
        esp_now_peer_info_t bp = {};
        memcpy(bp.peer_addr, kBroadcast, 6);
        bp.channel = 0;
        bp.ifidx = WIFI_IF_STA;
        bp.encrypt = false;
        if (esp_now_add_peer(&bp) != ESP_OK) {
            Serial.println("[MESH] add broadcast peer failed");
        }
    }

    for (uint8_t i = 0; i < cfg->peer_count && i < MESH_MAX_PEERS; i++) {
        esp_now_peer_info_t peer = {};
        memcpy(peer.peer_addr, cfg->peers[i], 6);
        peer.channel = 0;
        peer.encrypt = false;

        if (esp_now_add_peer(&peer) != ESP_OK) {
            Serial.printf("[MESH] Failed to add peer %d\n", i);
        } else {
            Serial.printf("[MESH] Added peer %02x:%02x:%02x:%02x:%02x:%02x\n",
                          cfg->peers[i][0], cfg->peers[i][1], cfg->peers[i][2],
                          cfg->peers[i][3], cfg->peers[i][4], cfg->peers[i][5]);
        }
    }

    meshCurrentConfig.enabled = cfg->enabled;
    Serial.printf("[MESH] Enabled with %d peers\n", cfg->peer_count);

#ifdef OUISPY_ROLE_MANAGER
    if (sendInvite) {
        for (int i = 0; i < 3; i++) {
            meshSendInvite();
            vTaskDelay(pdMS_TO_TICKS(150));
        }
    }
#else
    (void)sendInvite;
#endif
}

void meshSendInvite(void) {
    if (!meshCurrentConfig.enabled) return;
    MeshInvitePacket inv = {};
    inv.pkt_type = MESH_PKT_INVITE;
    memcpy(inv.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    uint8_t mac[6];
    esp_wifi_get_mac(WIFI_IF_STA, mac);
    memcpy(inv.primary_mac, mac, 6);
    inv.encryption_enabled = meshCurrentConfig.encryption_enabled;
    memcpy(inv.key, (const void*)meshCurrentConfig.key, MESH_KEY_LEN);
    inv.channel = meshChannel();
    sendOneSweep((const uint8_t*)&inv, sizeof(inv));
    Serial.printf("[MESH-INVITE-TX] enc=%u ch=%u\n", inv.encryption_enabled, inv.channel);
}

void meshDisable(void) {
    esp_now_unregister_recv_cb();
    esp_now_unregister_send_cb();
    esp_now_deinit();

    xSemaphoreTake(meshMutex, portMAX_DELAY);
    MeshConfig cfg = {};
    memcpy((void*)&meshCurrentConfig, &cfg, sizeof(MeshConfig));
    MeshStatus st = {};
    memcpy((void*)&meshCurrentStatus, &st, sizeof(MeshStatus));
    xSemaphoreGive(meshMutex);

    gcmReady = false;
    txCounter = 0;
    g_meshSessionSalt = esp_random();

    Serial.println("[MESH] Disabled");
}

void meshBroadcastDetectorList(const uint8_t* data, size_t len) {
    if (!meshCurrentConfig.enabled) return;
    if (len > MESH_IGNORELIST_MAX) len = MESH_IGNORELIST_MAX;
    MeshIgnoreListPacket pkt = {};
    pkt.pkt_type = MESH_PKT_DETECTORLIST;
    memcpy(pkt.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    pkt.len = (uint8_t)len;
    if (len) memcpy(pkt.data, data, len);
    size_t pktSize = offsetof(MeshIgnoreListPacket, data) + len;
    uint8_t raw[sizeof(MeshIgnoreListPacket) + 1];
    memcpy(raw, &pkt, pktSize);
#ifdef OUISPY_ROLE_MANAGER
    uint8_t seq = pushTrailerSeq();
    if (seq) raw[pktSize++] = seq;
#endif
    uint8_t enc[256]; size_t encLen = 0;
    if (!encryptPacket(raw, pktSize, enc, &encLen)) return;
    enqueueTx(enc, encLen);
}

#ifdef OUISPY_ROLE_MANAGER
void meshStartDetectorPush(const uint8_t* data, size_t len) {
    if (!meshCurrentConfig.enabled || !data || len < 1) return;
    MeshLiveNode ln[MESH_LIVE_NODES_MAX];
    size_t lc = meshGetLiveNodes(ln, MESH_LIVE_NODES_MAX, 30000);
    uint8_t expected = 0;
    for (size_t i = 0; i < lc; i++) if (ln[i].role != MESH_ROLE_MANAGER) expected++;
    size_t off = 1 + (size_t)data[0] * 7;
    uint8_t uuids = (off < len) ? data[off] : 0;
    if (detailMutex && xSemaphoreTake(detailMutex, pdMS_TO_TICKS(20)) == pdTRUE) {
        if (++g_pushSeq == 0) g_pushSeq = 1;
        g_pushMacs = data[0];
        g_pushUuids = uuids;
        g_pushExpected = expected;
        g_pushAckCount = 0;
        g_pushMs = millis();
        g_pushOpen = expected > 0;
        xSemaphoreGive(detailMutex);
    }
    Serial.printf("[MESH-FILTER-PUSH] seq=%u filt=%u+%u expecting %u node(s)\n",
        g_pushSeq, data[0], uuids, expected);
    meshBroadcastDetectorList(data, len);
}

bool meshStartNodeFilterOp(const char* target, uint8_t op, const uint8_t* data, size_t len) {
    if (!meshCurrentConfig.enabled || !target || len > MESH_FILTEROP_MAX || !opMemCreate()) return false;
    MeshLiveNode ln[MESH_LIVE_NODES_MAX];
    size_t lc = meshGetLiveNodes(ln, MESH_LIVE_NODES_MAX, 30000);
    uint8_t expected = 0;
    if (target[0] == 0) {
        for (size_t i = 0; i < lc; i++) if (ln[i].role != MESH_ROLE_MANAGER) expected++;
    } else {
        expected = 1;
    }
    uint8_t seq = 0;
    if (detailMutex && xSemaphoreTake(detailMutex, pdMS_TO_TICKS(20)) == pdTRUE) {
        if (++g_opSeq == 0) g_opSeq = 1;
        seq = g_opSeq;
        g_opCode = op;
        g_opExpected = expected;
        g_opCount = 0;
        xSemaphoreGive(detailMutex);
    }
    if (seq == 0) return false;
    MeshFilterOpPacket pkt = {};
    pkt.pkt_type = MESH_PKT_FILTER_OP;
    memcpy(pkt.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    memcpy(pkt.target_node_id, target, MESH_NODE_ID_LEN - 1);
    pkt.op = op;
    pkt.seq = seq;
    pkt.len = (uint8_t)len;
    if (len) memcpy(pkt.data, data, len);
    uint8_t enc[192]; size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&pkt, offsetof(MeshFilterOpPacket, data) + len, enc, &encLen)) return false;
    enqueueTx(enc, encLen);
    enqueueTx(enc, encLen);
    Serial.printf("[MESH-FILTER-OP-TX] seq=%u op=%u target=%.4s len=%u expecting %u node(s)\n",
        seq, op, target[0] ? target : "all", (unsigned)len, expected);
    return true;
}
#endif

void meshBroadcastIgnoreList(const uint8_t* data, size_t len) {
    if (!meshCurrentConfig.enabled) return;
    if (len > MESH_IGNORELIST_MAX) len = MESH_IGNORELIST_MAX;
    MeshIgnoreListPacket pkt = {};
    pkt.pkt_type = MESH_PKT_IGNORELIST;
    memcpy(pkt.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    pkt.len = (uint8_t)len;
    if (len) memcpy(pkt.data, data, len);
    size_t pktSize = offsetof(MeshIgnoreListPacket, data) + len;
    uint8_t enc[256]; size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&pkt, pktSize, enc, &encLen)) return;
    enqueueTx(enc, encLen);
}

void meshBroadcastWifiOta(const uint8_t* data, size_t len) {
    if (!meshCurrentConfig.enabled) return;
    if (len > MESH_WIFIOTA_MAX) len = MESH_WIFIOTA_MAX;
    MeshWifiOtaPacket pkt = {};
    pkt.pkt_type = MESH_PKT_WIFI_OTA;
    memcpy(pkt.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    pkt.len = (uint8_t)len;
    if (len) memcpy(pkt.data, data, len);
    size_t pktSize = offsetof(MeshWifiOtaPacket, data) + len;
    uint8_t enc[256]; size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&pkt, pktSize, enc, &encLen)) return;
    enqueueTx(enc, encLen);
}

void meshBroadcastConfig(uint8_t kind, const uint8_t* data, size_t len) {
    if (!meshCurrentConfig.enabled) return;
    if (len > MESH_CONFIG_MAX) len = MESH_CONFIG_MAX;
    MeshConfigPacket pkt = {};
    pkt.pkt_type = MESH_PKT_CONFIG;
    memcpy(pkt.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    pkt.cfg_kind = kind;
    pkt.len = (uint8_t)len;
    if (len) memcpy(pkt.data, data, len);
    size_t pktSize = offsetof(MeshConfigPacket, data) + len;
    uint8_t enc[256]; size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&pkt, pktSize, enc, &encLen)) return;
    enqueueTx(enc, encLen);
}

void meshEnqueueWardriveRecord(const DetectionEvent* evt) {
#ifndef OUISPY_ROLE_MANAGER
    if (!meshCurrentConfig.enabled) return;
    if (evt->source_node_id[0] != '\0') return;
    if (!detRecQueue) return;
    if (txDedupCheck(evt->engine_id, evt->mac, evt->channel)) return;

    DetRec r = {};
    memcpy(r.mac, evt->mac, 6);
    r.rssi    = evt->rssi;
    r.channel = evt->channel;
    r.method  = evt->method;
    r.auth    = (evt->engine_id == ENGINE_WARDRIVE) ? evt->ext.wardrive.auth_mode : 0;
    const char* nm = "";
    if (evt->engine_id == ENGINE_WARDRIVE)
        nm = (evt->channel == 0) ? evt->ext.wardrive.device_name : evt->ext.wardrive.ssid;
    size_t nl = strnlen(nm, MESH_DET_REC_NAME_MAX);
    r.namelen = (uint8_t)nl;
    memcpy(r.name, nm, nl);
    if (evt->engine_id == ENGINE_WARDRIVE && evt->method == METHOD_WIFI_AP) {
        uint8_t il = evt->ext.wardrive.adv_len;
        if (il > MESH_DET_REC_IE_MAX) il = MESH_DET_REC_IE_MAX;
        il -= il % 3;
        r.ielen = il;
        memcpy(r.ie, evt->ext.wardrive.adv, il);
    } else if (evt->engine_id == ENGINE_WARDRIVE && (evt->channel == 0 || evt->method == METHOD_802154)) {
        uint8_t il = evt->ext.wardrive.adv_len;
        if (il > MESH_DET_REC_ADV_MAX) il = MESH_DET_REC_ADV_MAX;
        r.ielen = il;
        memcpy(r.ie, evt->ext.wardrive.adv, il);
    } else if (evt->engine_id == ENGINE_WARDRIVE && evt->method == METHOD_WIFI_CLIENT) {
        r.ielen = 6;
        memcpy(r.ie, evt->ext.wardrive.ap_bssid, 6);
    }

    if (xQueueSend(detRecQueue, &r, 0) != pdTRUE) {
        txDedupForget(evt->engine_id, evt->mac, evt->channel);
        static uint32_t s_dropped = 0, s_lastLogMs = 0;
        s_dropped++;
        const uint32_t now = millis();
        if (now - s_lastLogMs >= 5000) {
            s_lastLogMs = now;
            Serial.printf("[MESH-TX] wardrive records dropped, queue full: %lu total\n", (unsigned long)s_dropped);
        }
        return;
    }
    if (meshTxTaskHandle) xTaskNotifyGive(meshTxTaskHandle);
#else
    (void)evt;
#endif
}

#ifndef OUISPY_ROLE_MANAGER
static void flushDetBatches(void) {
    if (!detRecQueue || uxQueueMessagesWaiting(detRecQueue) == 0) return;
    DetRec r;
    bool have = (xQueueReceive(detRecQueue, &r, 0) == pdTRUE);
    int frames = 0;
    while (have && frames < MESH_DET_BATCH_MAX_FRAMES) {
        MeshDetectionBatchPacket pkt;
        pkt.pkt_type = MESH_PKT_DETECTION_BATCH_IE;
        memcpy(pkt.source_node_id, localNodeId, MESH_NODE_ID_LEN);
        pkt.count = 0;
        size_t off = 0;
        while (have) {
            size_t recLen = 12 + r.namelen + r.ielen;
            if (off + recLen > MESH_DET_BATCH_BUDGET || pkt.count >= 255) break;
            uint8_t* p = pkt.data + off;
            memcpy(p, r.mac, 6);
            p[6]  = (uint8_t)r.rssi;
            p[7]  = r.channel;
            p[8]  = r.method;
            p[9]  = r.auth;
            p[10] = r.namelen;
            memcpy(p + 11, r.name, r.namelen);
            p[11 + r.namelen] = r.ielen;
            memcpy(p + 12 + r.namelen, r.ie, r.ielen);
            off += recLen;
            pkt.count++;
            have = (xQueueReceive(detRecQueue, &r, 0) == pdTRUE);
        }
        size_t plainLen = offsetof(MeshDetectionBatchPacket, data) + off;
        uint8_t enc[256]; size_t encLen = 0;
        if (encryptPacket((const uint8_t*)&pkt, plainLen, enc, &encLen)) {
            uint8_t dest[6];
            const bool unicast = managerUnicastDest(dest);
            bool queued = false;
            for (int retry = 0; retry < 3 && !queued; retry++) {
                queued = esp_now_send(unicast ? dest : kBroadcastDst, enc, encLen) == ESP_OK;
                if (!queued) vTaskDelay(pdMS_TO_TICKS(1));
            }
            if (!queued && unicast) esp_now_send(kBroadcastDst, enc, encLen);
            if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(5)) == pdTRUE) {
                MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
                s.tx_count += pkt.count;
                memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
                xSemaphoreGive(meshMutex);
            }
        }
        frames++;
    }
    if (have) xQueueSendToFront(detRecQueue, &r, 0);
}
#endif

#if defined(OUISPY_NETCOUNT) && !defined(OUISPY_ROLE_MANAGER)
static void ncInjectTaskFn(void* arg) {
    (void)arg;
    uint32_t counter = 0;
    uint8_t seed = (uint8_t)localNodeId[3];
    for (;;) {
        if (meshCurrentConfig.enabled && millis() > 15000) {
            for (int i = 0; i < 40; i++) {
                DetectionEvent evt = {};
                evt.engine_id = ENGINE_WARDRIVE;
                evt.channel   = 6;
                evt.rssi      = -50;
                evt.method    = 0;
                evt.mac[0] = 0x02;
                evt.mac[1] = seed;
                evt.mac[2] = (uint8_t)(counter >> 24);
                evt.mac[3] = (uint8_t)(counter >> 16);
                evt.mac[4] = (uint8_t)(counter >> 8);
                evt.mac[5] = (uint8_t)(counter);
                snprintf(evt.ext.wardrive.ssid, sizeof(evt.ext.wardrive.ssid), "NC-%lu", (unsigned long)counter);
                meshEnqueueWardriveRecord(&evt);
                counter++;
            }
        }
        vTaskDelay(pdMS_TO_TICKS(100));
    }
}
#endif

void meshBroadcastDetection(const DetectionEvent* evt, bool spooled) {
    if (!meshCurrentConfig.enabled) return;
    if (evt->source_node_id[0] != '\0') return;
    if (!spooled && txDedupCheck(evt->engine_id, evt->mac, evt->channel)) return;

    MeshDetectionPacket pkt = {};
    memcpy(pkt.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    pkt.engine_id = spooled ? (uint8_t)(evt->engine_id | DET_FLAG_AWAY) : evt->engine_id;
    memcpy(pkt.mac, evt->mac, 6);
    pkt.rssi = evt->rssi;
    pkt.channel = evt->channel;
    pkt.timestamp_ms = evt->timestamp_ms;
    pkt.method = evt->method;

    size_t extSize = 0;
    switch ((EngineId)evt->engine_id) {
        case ENGINE_FLOCK_BLE:
        case ENGINE_FLOCK_WIFI:
            extSize = sizeof(evt->ext.flock);
            break;
        case ENGINE_SKYSPY:
            extSize = sizeof(evt->ext.odid);
            break;
        case ENGINE_UNIPWN:
            extSize = sizeof(evt->ext.unipwn);
            break;
        case ENGINE_DETECTOR:
            extSize = sizeof(evt->ext.detector);
            break;
        case ENGINE_WARDRIVE:
            extSize = sizeof(evt->ext.wardrive);
            break;
        default:
            break;
    }
    if (extSize > 0 && extSize <= sizeof(pkt.ext_data)) {
        memcpy(pkt.ext_data, &evt->ext, extSize);
        pkt.ext_len = (uint8_t)extSize;
    }

    uint8_t encrypted[256];
    size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&pkt, sizeof(MeshDetectionPacket),
                       encrypted, &encLen)) {
        return;
    }

    if (!sendOnRendezvous(encrypted, encLen)) {
        if (!spooled) txDedupForget(evt->engine_id, evt->mac, evt->channel);
        return;
    }
    esp_err_t result = ESP_OK;

    if (result == ESP_OK) {
        if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
            MeshStatus s;
            memcpy(&s, (void*)&meshCurrentStatus, sizeof(MeshStatus));
            s.tx_count++;
            memcpy((void*)&meshCurrentStatus, &s, sizeof(MeshStatus));
            xSemaphoreGive(meshMutex);
        }
    }
}

static bool enqueueTx(const uint8_t* data, size_t len) {
    if (!meshTxQueue || len == 0 || len > MESH_TX_MAX_LEN) return false;
    MeshTxItem item;
    item.len = (uint16_t)len;
    memcpy(item.data, data, len);
    BaseType_t ok = xQueueSend(meshTxQueue, &item, 0);
    if (ok != pdTRUE) {
        if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(2)) == pdTRUE) {
            MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
            s.rx_errors++;
            memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
            xSemaphoreGive(meshMutex);
        }
        return false;
    }
    if (meshTxTaskHandle) xTaskNotifyGive(meshTxTaskHandle);
    return true;
}

static bool sendOnRendezvous(const uint8_t* data, size_t len) {
    return enqueueTx(data, len);
}

static void meshTxTaskFn(void* arg) {
    (void)arg;
    MeshTxItem item;
    for (;;) {
        ulTaskNotifyTake(pdTRUE, pdMS_TO_TICKS(MESH_TX_DRAIN_PERIOD_MS));
        if (!meshCurrentConfig.enabled) {
            while (xQueueReceive(meshTxQueue, &item, 0) == pdTRUE) { }
            continue;
        }
        bool haveGeneric = uxQueueMessagesWaiting(meshTxQueue) > 0;
#ifndef OUISPY_ROLE_MANAGER
        bool haveRec = (detRecQueue && uxQueueMessagesWaiting(detRecQueue) > 0);
#else
        bool haveRec = false;
#endif
        if (!haveGeneric && !haveRec) continue;

        if (!txMutex || xSemaphoreTake(txMutex, pdMS_TO_TICKS(50)) != pdTRUE) continue;

        uint8_t cur_ch = 0; wifi_second_chan_t sec;
        esp_wifi_get_channel(&cur_ch, &sec);
#ifdef OUISPY_ROLE_MANAGER
        // Manager has no scan to disrupt — it lives on ch1; force it if drifted.
        if (cur_ch != MESH_RENDEZVOUS_CH) {
            esp_wifi_set_channel(MESH_RENDEZVOUS_CH, WIFI_SECOND_CHAN_NONE);
        }
#else
        if (cur_ch != MESH_RENDEZVOUS_CH) {
            xSemaphoreGive(txMutex);
            continue;
        }
#endif

#ifndef OUISPY_ROLE_MANAGER
        flushDetBatches();
#endif

        int sent = 0;
        while (sent < MESH_TX_DRAIN_BURST) {
            if (xQueueReceive(meshTxQueue, &item, 0) != pdTRUE) break;
            esp_err_t r = ESP_OK;
            for (int retry = 0; retry < 3; retry++) {
                r = esp_now_send(kBroadcastDst, item.data, item.len);
                if (r == ESP_OK) break;
                vTaskDelay(pdMS_TO_TICKS(1));
            }
            if (r != ESP_OK) {
                Serial.printf("[MESH-TX] send FAILED rc=0x%x len=%u ch=%u dma=%u internal=%u\n",
                              (int)r, (unsigned)item.len, (unsigned)cur_ch,
                              (unsigned)heap_caps_get_free_size(MALLOC_CAP_DMA),
                              (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
            }
            sent++;
        }

        xSemaphoreGive(txMutex);
    }
}

static void sendOneSweep(const uint8_t* data, size_t len) {
    if (txMutex && xSemaphoreTake(txMutex, pdMS_TO_TICKS(200)) != pdTRUE) return;
    uint8_t saved_ch = 0; wifi_second_chan_t sec;
    esp_wifi_get_channel(&saved_ch, &sec);
    for (uint8_t ch = 1; ch <= 14; ch++) {
        esp_wifi_set_channel(ch, WIFI_SECOND_CHAN_NONE);
        esp_now_send(kBroadcastDst, data, len);
        vTaskDelay(pdMS_TO_TICKS(6));
    }
    esp_wifi_set_channel(saved_ch != 0 ? saved_ch : meshChannel(), WIFI_SECOND_CHAN_NONE);
    if (txMutex) xSemaphoreGive(txMutex);
}

void meshFlushPendingTxAllChannels(void) {
    if (!meshCurrentConfig.enabled || !meshTxQueue) return;
    if (uxQueueMessagesWaiting(meshTxQueue) == 0) return;
    if (!txMutex || xSemaphoreTake(txMutex, pdMS_TO_TICKS(100)) != pdTRUE) return;
    uint8_t saved_ch = 0; wifi_second_chan_t sec;
    esp_wifi_get_channel(&saved_ch, &sec);
    MeshTxItem item;
    int drained = 0;
    while (drained < MESH_TX_DRAIN_BURST &&
           xQueueReceive(meshTxQueue, &item, 0) == pdTRUE) {
        for (uint8_t ch = 1; ch <= 14; ch++) {
            esp_wifi_set_channel(ch, WIFI_SECOND_CHAN_NONE);
            esp_now_send(kBroadcastDst, item.data, item.len);
            vTaskDelay(pdMS_TO_TICKS(3));
        }
        drained++;
    }
    esp_wifi_set_channel(saved_ch != 0 ? saved_ch : MESH_RENDEZVOUS_CH,
                         WIFI_SECOND_CHAN_NONE);
    xSemaphoreGive(txMutex);
}

static void sendOnHome(const uint8_t* data, size_t len) {
    if (txMutex && xSemaphoreTake(txMutex, pdMS_TO_TICKS(100)) != pdTRUE) return;
    esp_wifi_set_channel(MESH_RENDEZVOUS_CH, WIFI_SECOND_CHAN_NONE);
    esp_now_send(kBroadcastDst, data, len);
    vTaskDelay(pdMS_TO_TICKS(3));
    esp_now_send(kBroadcastDst, data, len);
    if (txMutex) xSemaphoreGive(txMutex);
}

static void sendOnHomeRestore(const uint8_t* data, size_t len) {
    if (txMutex && xSemaphoreTake(txMutex, pdMS_TO_TICKS(200)) != pdTRUE) return;
    uint8_t saved_ch = 0; wifi_second_chan_t sec;
    esp_wifi_get_channel(&saved_ch, &sec);
    esp_wifi_set_channel(MESH_RENDEZVOUS_CH, WIFI_SECOND_CHAN_NONE);
    esp_now_send(kBroadcastDst, data, len);
    vTaskDelay(pdMS_TO_TICKS(3));
    esp_now_send(kBroadcastDst, data, len);
    esp_wifi_set_channel(saved_ch != 0 ? saved_ch : MESH_RENDEZVOUS_CH, WIFI_SECOND_CHAN_NONE);
    if (txMutex) xSemaphoreGive(txMutex);
}

static void sendAckPacket(const MeshCommandPacket* cmd) {
    MeshAckPacket ack = {};
    ack.pkt_type = MESH_PKT_ACK;
    memcpy(ack.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    ack.ack_seq = cmd->seq;
    ack.ack_cmd = cmd->command;
    ack.ack_engine_id = cmd->engine_id;
    uint8_t enc[64];
    size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&ack, sizeof(MeshAckPacket), enc, &encLen)) return;
    sendOnHomeRestore(enc, encLen);
    Serial.printf("[MESH-ACK-TX] seq=%u cmd=0x%02x engine=%u\n",
        ack.ack_seq, ack.ack_cmd, ack.ack_engine_id);
}

static void nodeStatusIfTargeted(const MeshCommandPacket* cmd) {
#ifndef OUISPY_ROLE_MANAGER
    const uint8_t* dp = cmd->payload;
    uint8_t dl = cmd->payload_len;
    if (!cfgTgtStrip(&dp, &dl, localNodeId)) return;
    MeshNodeStatusPacket st = {};
    st.pkt_type = MESH_PKT_NODE_STATUS;
    memcpy(st.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    st.fw_version = FW_VERSION_NUM;
    st.uptime_s = millis() / 1000u;
    st.board = ouispyBoardCode();
    st.filter_macs = (uint8_t)detectorFilterCount();
    st.filter_uuids = (uint8_t)detectorUuidFilterCount();
    st.peer_count = livePeerCount(MESH_NODE_TIMEOUT_MS);
    st.reply_seq = cmd->seq;
    uint8_t enc[96]; size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&st, sizeof(st), enc, &encLen)) return;
    sendOnHomeRestore(enc, encLen);
    Serial.printf("[MESH-NODESTAT-TX] seq=%u filt=%u+%u peers=%u\n",
        st.reply_seq, st.filter_macs, st.filter_uuids, st.peer_count);
#else
    (void)cmd;
#endif
}

static void nodeSendFilterAck(uint8_t seq, const uint8_t* data, size_t n) {
#ifndef OUISPY_ROLE_MANAGER
    if (seq == 0) return;
    MeshFilterAckPacket a = {};
    a.pkt_type = MESH_PKT_FILTER_ACK;
    memcpy(a.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    a.push_seq = seq;
    const uint8_t detBit = ENGINE_BITMASK(ENGINE_DETECTOR);
    if (!(engineGetAvailableMask() & detBit)) a.status = MESH_FILTER_REFUSED_NO_ENGINE;
    else if (engineGetDenyMask() & detBit) a.status = MESH_FILTER_REFUSED_DENIED;
    else if (!detectorHoldsAll(data, n)) a.status = MESH_FILTER_REFUSED_FULL;
    else a.status = MESH_FILTER_ACCEPTED;
    a.filter_macs = (uint8_t)detectorFilterCount();
    a.filter_uuids = (uint8_t)detectorUuidFilterCount();
    uint8_t enc[96]; size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&a, sizeof(a), enc, &encLen)) return;
    sendOnHomeRestore(enc, encLen);
    Serial.printf("[MESH-FILTER-ACK-TX] seq=%u status=%u filt=%u+%u\n",
        a.push_seq, a.status, a.filter_macs, a.filter_uuids);
#else
    (void)seq; (void)data; (void)n;
#endif
}

#ifndef OUISPY_ROLE_MANAGER
static void nodeSendFilterReport(uint8_t seq) {
    uint8_t page[MESH_FILTERREPORT_MAX];
    uint8_t pages = 1;
    detectorReportPage(0, sizeof(page), page, &pages);
    for (uint8_t p = 0; p < pages; p++) {
        uint8_t got = 0;
        uint8_t pg = 0;
        size_t n = detectorReportPage(p, sizeof(page), page, &pg);
        got = (uint8_t)n;
        MeshFilterReportPacket rp = {};
        rp.pkt_type = MESH_PKT_FILTER_REPORT;
        memcpy(rp.source_node_id, localNodeId, MESH_NODE_ID_LEN);
        rp.op_seq = seq;
        rp.page = p;
        rp.pages = pages;
        rp.len = got;
        memcpy(rp.data, page, got);
        uint8_t enc[192]; size_t encLen = 0;
        if (!encryptPacket((const uint8_t*)&rp, offsetof(MeshFilterReportPacket, data) + got, enc, &encLen)) return;
        sendOnHomeRestore(enc, encLen);
        vTaskDelay(pdMS_TO_TICKS(25));
    }
    Serial.printf("[MESH-FILTER-REPORT-TX] seq=%u pages=%u\n", (unsigned)seq, (unsigned)pages);
}
#endif

static void nodeApplyFilterOp(const uint8_t* plain, size_t plainLen) {
#ifndef OUISPY_ROLE_MANAGER
    const MeshFilterOpPacket* fo = (const MeshFilterOpPacket*)plain;
    if (fo->seq == 0 || memcmp(fo->source_node_id, localNodeId, MESH_NODE_ID_LEN) == 0) return;
    if (fo->target_node_id[0] != 0 && memcmp(fo->target_node_id, localNodeId, MESH_NODE_ID_LEN - 1) != 0) return;
    size_t n = fo->len;
    size_t avail = plainLen - offsetof(MeshFilterOpPacket, data);
    if (n > MESH_FILTEROP_MAX) n = MESH_FILTEROP_MAX;
    if (n > avail) n = avail;

    static MeshFilterResultPacket last = {};
    static uint8_t lastSeq = 0;
    static uint32_t lastMs = 0;
    uint32_t now = millis();
    const bool fresh = !(lastSeq == fo->seq && lastMs != 0 && now - lastMs < 3000);
    MeshFilterResultPacket res = {};
    if (fresh) {
        res.pkt_type = MESH_PKT_FILTER_RESULT;
        memcpy(res.source_node_id, localNodeId, MESH_NODE_ID_LEN);
        res.op_seq = fo->seq;
        DetEditResult er = {};
        const uint8_t detBit = ENGINE_BITMASK(ENGINE_DETECTOR);
        uint8_t status;
        if (!(engineGetAvailableMask() & detBit)) status = MESH_FILTER_REFUSED_NO_ENGINE;
        else if (engineGetDenyMask() & detBit) status = MESH_FILTER_REFUSED_DENIED;
        else status = detectorFilterEdit(fo->op, fo->data, n, &er);
        if (status == MESH_FILTER_REFUSED_NO_ENGINE || status == MESH_FILTER_REFUSED_DENIED)
            detectorFilterEdit(MESH_FOP_GET, nullptr, 0, &er);
        res.status = status;
        res.filter_macs = er.macs;
        res.filter_uuids = er.uuids;
        res.filter_rules = er.rules;
        res.changed = er.changed;
        res.skipped = er.skipped;
        last = res;
        lastSeq = fo->seq;
        lastMs = now ? now : 1;
    } else {
        res = last;
    }
    uint8_t enc[96]; size_t encLen = 0;
    if (encryptPacket((const uint8_t*)&res, sizeof(res), enc, &encLen)) sendOnHomeRestore(enc, encLen);
    Serial.printf("[MESH-FILTER-OP] seq=%u op=%u status=%u held=%u+%u+%u changed=%u skipped=%u%s\n",
        res.op_seq, fo->op, res.status, res.filter_macs, res.filter_uuids, res.filter_rules,
        res.changed, res.skipped, fresh ? "" : " (repeat)");
    if (fresh && fo->op == MESH_FOP_GET && res.status == MESH_FILTER_ACCEPTED) nodeSendFilterReport(fo->seq);
#else
    (void)plain; (void)plainLen;
#endif
}

void meshBroadcastCommand(uint8_t command, uint8_t engine_id, const uint8_t* payload, uint8_t payload_len, uint8_t maxRetries) {
    if (!meshCurrentConfig.enabled) return;
    if (command == 0x00 || command == 0x01 || command == 0x0F) maxRetries = 0;

    uint8_t seq;
    if (xSemaphoreTake(pendingMutex, pdMS_TO_TICKS(20)) != pdTRUE) return;
    seq = ++seqCounter;
    int slot = -1;
    for (int i = 0; i < MESH_CMD_PENDING_MAX; i++) {
        if (!pendingCmds[i].in_use) { slot = i; break; }
    }
    if (slot < 0) {
        for (int i = 0; i < MESH_CMD_PENDING_MAX; i++) {
            pendingCmds[i].in_use = false;
        }
        slot = 0;
        Serial.println("[MESH-CMD] pending table full, flushed");
    }
    PendingCmd& p = pendingCmds[slot];
    p.in_use = true;
    p.seq = seq;
    p.command = command;
    p.engine_id = engine_id;
    p.payload_len = (payload && payload_len <= sizeof(p.payload)) ? payload_len : 0;
    if (p.payload_len > 0) memcpy(p.payload, payload, p.payload_len);
    p.last_send_ms = millis();
    p.created_ms = millis();
    p.retries_left = maxRetries;
    p.max_retries = maxRetries;
    p.acked = false;
    p.acks = 0;
    {
        MeshLiveNode ln[MESH_LIVE_NODES_MAX];
        size_t lc = meshGetLiveNodes(ln, MESH_LIVE_NODES_MAX, 30000);
        uint8_t reachable = 0;
        for (size_t i = 0; i < lc; i++) {
            if (ln[i].role == MESH_ROLE_MANAGER) continue;
            if (cmdNodeDeaf(ln[i].id)) continue;
            reachable++;
        }
        p.expected = (reachable == 0) ? 1 : reachable;
    }
    xSemaphoreGive(pendingMutex);

    MeshCommandPacket pkt = {};
    pkt.pkt_type = MESH_PKT_COMMAND;
    memcpy(pkt.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    pkt.command = command;
    pkt.engine_id = engine_id;
    pkt.seq = seq;
    if (p.payload_len > 0) {
        memcpy(pkt.payload, p.payload, p.payload_len);
        pkt.payload_len = p.payload_len;
    }

    uint8_t encrypted[256];
    size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&pkt, sizeof(MeshCommandPacket), encrypted, &encLen)) return;
    sendOnHome(encrypted, encLen);

    Serial.printf("[MESH-CMD-TX] seq=%u cmd=0x%02x engine=%u retries=%u\n",
        seq, command, engine_id, maxRetries);

    if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
        MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
        s.tx_count++;
        memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
        xSemaphoreGive(meshMutex);
    }
}

static void retryTaskFn(void* arg) {
    (void)arg;
    uint32_t lastInviteBeacon = 0;
    uint32_t lastHeartbeat = 0;
    for (;;) {
        vTaskDelay(pdMS_TO_TICKS(50));
        if (!meshCurrentConfig.enabled) continue;
        if (!pendingMutex) continue;

        {
            uint32_t nowHb = millis();
            if (nowHb - lastHeartbeat >= 1500u) {
                uint8_t hbCh = 0; wifi_second_chan_t hbSec;
                esp_wifi_get_channel(&hbCh, &hbSec);
                bool onHomeChannel = !meshTimeSlicingActive() ||
                                     meshInMeshWindow() ||
                                     hbCh == MESH_RENDEZVOUS_CH;
                if (onHomeChannel) {
                    lastHeartbeat = nowHb;
                    meshSendHeartbeat(engineGetActiveMask());
                    Serial.printf("[HB] tx id=%s ch=%u slicing=%d\n",
                                  localNodeId, hbCh, meshTimeSlicingActive() ? 1 : 0);
                }
            }
        }

#ifdef OUISPY_ROLE_MANAGER
        meshChanMgrService();
#else
        meshChanNodeService();
#endif

        if (pendingInviteApply && inviteMutex &&
            xSemaphoreTake(inviteMutex, pdMS_TO_TICKS(20)) == pdTRUE) {
            MeshConfig cfg;
            memcpy(&cfg, &pendingInviteCfg, sizeof(cfg));
            pendingInviteApply = false;
            xSemaphoreGive(inviteMutex);
            Serial.println("[MESH] Applying invite — reconfiguring");
            meshEnableEx(&cfg, false);
            continue;
        }

        uint32_t now = millis();
#ifdef OUISPY_ROLE_MANAGER
        (void)lastInviteBeacon;
#endif
        for (int i = 0; i < MESH_CMD_PENDING_MAX; i++) {
            if (xSemaphoreTake(pendingMutex, pdMS_TO_TICKS(10)) != pdTRUE) break;
            PendingCmd p = pendingCmds[i];
            if (!p.in_use || p.acked) { xSemaphoreGive(pendingMutex); continue; }
            if ((now - p.last_send_ms) < MESH_CMD_RETRY_MS) {
                xSemaphoreGive(pendingMutex);
                continue;
            }
            if (p.retries_left == 0) {
                Serial.printf("[MESH-CMD-TIMEOUT] seq=%u cmd=0x%02x engine=%u — %u/%u nodes acked after %u tries\n",
                    p.seq, p.command, p.engine_id, p.acks, p.expected, p.max_retries);
                pendingCmds[i].in_use = false;
                xSemaphoreGive(pendingMutex);
                MeshLiveNode ln[MESH_LIVE_NODES_MAX];
                size_t lc = meshGetLiveNodes(ln, MESH_LIVE_NODES_MAX, 30000);
                for (size_t k = 0; k < lc; k++) {
                    if (ln[k].role == MESH_ROLE_MANAGER) continue;
                    CmdHealth* h = cmdHealthSlot(ln[k].id);
                    if (h->last_ack_ms < p.created_ms) cmdHealthMiss(ln[k].id);
                }
                continue;
            }
            pendingCmds[i].retries_left -= 1;
            pendingCmds[i].last_send_ms = now;
            uint8_t retries_now = pendingCmds[i].retries_left;
            xSemaphoreGive(pendingMutex);

            MeshCommandPacket pkt = {};
            pkt.pkt_type = MESH_PKT_COMMAND;
            memcpy(pkt.source_node_id, localNodeId, MESH_NODE_ID_LEN);
            pkt.command = p.command;
            pkt.engine_id = p.engine_id;
            pkt.seq = p.seq;
            pkt.payload_len = p.payload_len;
            if (p.payload_len > 0) memcpy(pkt.payload, p.payload, p.payload_len);
            uint8_t enc[256]; size_t encLen = 0;
            if (encryptPacket((const uint8_t*)&pkt, sizeof(MeshCommandPacket), enc, &encLen)) {
                sendOnHome(enc, encLen);
                Serial.printf("[MESH-CMD-RETRY] seq=%u cmd=0x%02x engine=%u retries_left=%u\n",
                    p.seq, p.command, p.engine_id, retries_now);
            }
        }
    }
}

void meshBroadcastAutoPcapEvent(uint8_t trigger_src, const uint8_t mac[6],
                                uint8_t channel, uint16_t duration_sec,
                                uint8_t paused_mask, uint8_t mode) {
    if (!meshCurrentConfig.enabled) return;
    MeshAutoPcapEventPacket ev = {};
    ev.pkt_type = MESH_PKT_AUTOPCAP_EVENT;
    memcpy(ev.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    ev.trigger_src = trigger_src;
    if (mac) memcpy(ev.trigger_mac, mac, 6);
    ev.channel = channel;
    ev.duration_sec = duration_sec;
    ev.paused_mask = paused_mask;
    ev.mode = mode;

    uint8_t enc[256]; size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&ev, sizeof(ev), enc, &encLen)) return;
    sendOnRendezvous(enc, encLen);
    if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
        MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
        s.tx_count++;
        memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
        xSemaphoreGive(meshMutex);
    }
    Serial.printf("[MESH-AUTOPCAP-TX] src=%u ch=%u dur=%us\n",
                  trigger_src, channel, duration_sec);
}

void meshForwardNotify(uint8_t kind, const uint8_t* data, size_t len) {
    if (!meshCurrentConfig.enabled || !data || len == 0) return;
    if (len > MESH_RAW_PAYLOAD_MAX - 1) return;
    static uint16_t seqByKind[8] = {};
    uint8_t kIdx = (kind < 8) ? kind : 0;
    MeshRawNotifyPacket pkt = {};
    pkt.pkt_type = MESH_PKT_RAW_NOTIFY;
    memcpy(pkt.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    pkt.kind = kind;
    pkt.seq = seqByKind[kIdx]++;
    pkt.payload[0] = 0x80;
    memcpy(pkt.payload + 1, data, len);
    pkt.payload_len = (uint8_t)(len + 1);
    size_t wireLen = sizeof(pkt) - MESH_RAW_PAYLOAD_MAX + pkt.payload_len;
    uint8_t enc[256]; size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&pkt, wireLen, enc, &encLen)) return;
    if (!enqueueTx(enc, encLen)) return;
    if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(5)) == pdTRUE) {
        MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
        s.tx_count++;
        memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
        xSemaphoreGive(meshMutex);
    }
}

void meshForwardPcapRecord(const uint8_t* record, size_t len) {
    if (!meshCurrentConfig.enabled || !record || len == 0) return;
    if (len > 32u * (MESH_RAW_PAYLOAD_MAX - 1)) return;
    static uint16_t pcapRecSeq = 0;
    uint16_t recSeq = pcapRecSeq++;
    const size_t fragData = (size_t)MESH_RAW_PAYLOAD_MAX - 1u;
    uint8_t totalFrags = (uint8_t)((len + fragData - 1) / fragData);
    if (totalFrags == 0) totalFrags = 1;
    if (!meshTxQueue) return;
    if (uxQueueSpacesAvailable(meshTxQueue) < totalFrags) return;
    size_t off = 0;
    for (uint8_t idx = 0; idx < totalFrags; idx++) {
        size_t chunk = len - off;
        if (chunk > fragData) chunk = fragData;
        bool isLast = (idx == totalFrags - 1);
        MeshRawNotifyPacket pkt = {};
        pkt.pkt_type = MESH_PKT_RAW_NOTIFY;
        memcpy(pkt.source_node_id, localNodeId, MESH_NODE_ID_LEN);
        pkt.kind = RAW_NOTIFY_PCAP_DATA;
        pkt.seq = recSeq;
        pkt.payload[0] = (uint8_t)((isLast ? 0x80 : 0x00) | (idx & 0x7F));
        memcpy(pkt.payload + 1, record + off, chunk);
        pkt.payload_len = (uint8_t)(chunk + 1);
        size_t wireLen = sizeof(pkt) - MESH_RAW_PAYLOAD_MAX + pkt.payload_len;
        uint8_t enc[256]; size_t encLen = 0;
        if (!encryptPacket((const uint8_t*)&pkt, wireLen, enc, &encLen)) return;
        if (!enqueueTx(enc, encLen)) return;
        off += chunk;
    }
    if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(5)) == pdTRUE) {
        MeshStatus s; memcpy(&s, (void*)&meshCurrentStatus, sizeof(s));
        s.tx_count++;
        memcpy((void*)&meshCurrentStatus, &s, sizeof(s));
        xSemaphoreGive(meshMutex);
    }
}

void meshSendHeartbeat(uint8_t active_engines_mask) {
    if (!meshCurrentConfig.enabled) return;
    MeshHeartbeatPacket hb = {};
    hb.pkt_type = MESH_PKT_HEARTBEAT;
    memcpy(hb.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    hb.uptime_s = millis() / 1000u;
    hb.free_heap = (uint32_t)ESP.getFreeHeap();
#ifdef OUISPY_ROLE_MANAGER
    hb.role = g_meshManagerActive ? 1 : 0;
#else
    hb.role = 0;
#endif
    hb.active_engines_mask = active_engines_mask;
    hb.alerts_suppressed = hwAlertsSuppressed ? 1 : 0;
    hb.fw_version = FW_VERSION_NUM;
    hb.phone_connected = bleGattIsConnected() ? 1 : 0;
    uint8_t enc[128]; size_t encLen = 0;
    if (!encryptPacket((const uint8_t*)&hb, sizeof(hb), enc, &encLen)) return;
    enqueueTx(enc, encLen);
#ifdef OUISPY_ROLE_MANAGER
    if (hb.role) sendChanSet(MESH_CHAN_ANNOUNCE, 0, meshChannel(), 0);
#endif

    static uint8_t s_lastExt = 0;
    uint8_t ext = engineGetActiveMaskExt();
    if (ext != 0 || s_lastExt != 0) {
        MeshEngineExtPacket ex = {};
        ex.pkt_type = MESH_PKT_ENGINE_EXT;
        memcpy(ex.source_node_id, localNodeId, MESH_NODE_ID_LEN);
        ex.active_ext = ext;
        if (encryptPacket((const uint8_t*)&ex, sizeof(ex), enc, &encLen) && enqueueTx(enc, encLen)) s_lastExt = ext;
    }

    static uint8_t s_gpsTick = 0;
    if ((s_gpsTick++ & 3) == 2 && hwGpsActive()) {
        GpsData g;
        memcpy(&g, (const void*)&currentGps, sizeof(g));
        if (isfinite(g.latitude) && isfinite(g.longitude) &&
            g.latitude >= -90.0 && g.latitude <= 90.0 &&
            g.longitude >= -180.0 && g.longitude <= 180.0 &&
            (g.latitude != 0.0 || g.longitude != 0.0)) {
            MeshNodeGpsPacket gp = {};
            gp.pkt_type = MESH_PKT_NODE_GPS;
            memcpy(gp.source_node_id, localNodeId, MESH_NODE_ID_LEN);
            gp.lat_e7 = (int32_t)llround(g.latitude * 1e7);
            gp.lon_e7 = (int32_t)llround(g.longitude * 1e7);
            float alt = isfinite(g.altitude) ? g.altitude : 0.0f;
            if (alt < -32768.0f) alt = -32768.0f;
            if (alt > 32767.0f)  alt = 32767.0f;
            gp.alt_m = (int16_t)lroundf(alt);
            float accDm = (isfinite(g.accuracy) && g.accuracy > 0.0f) ? (g.accuracy * 10.0f) : 0.0f;
            if (accDm > 65535.0f) accDm = 65535.0f;
            gp.accuracy_dm = (uint16_t)lroundf(accDm);
            gp.satellites = g.satellite_count;
            if (encryptPacket((const uint8_t*)&gp, sizeof(gp), enc, &encLen)) {
                enqueueTx(enc, encLen);
            }
        }
    }

    static uint8_t s_infoTick = 0;
    if ((s_infoTick++ & 3) != 0) return;
    MeshNodeInfoPacket ni = {};
    ni.pkt_type = MESH_PKT_NODE_INFO;
    memcpy(ni.source_node_id, localNodeId, MESH_NODE_ID_LEN);
    ni.board = ouispyBoardCode();
    ni.temp_c = meshChipTempC();
    uint8_t raw[sizeof(ni) + 1 + MESH_NBR_MAX * MESH_NBR_ENTRY];
    memcpy(raw, &ni, sizeof(ni));
    size_t rawLen = sizeof(ni) + appendNeighbors(raw + sizeof(ni));
    if (!encryptPacket(raw, rawLen, enc, &encLen)) return;
    enqueueTx(enc, encLen);
}

bool meshGetLatestAutoPcapEvent(uint32_t max_age_ms, MeshAutoPcapEventPacket* out, uint32_t* age_ms_out) {
    if (!out) return false;
    bool ok = false;
    if (autoPcapEventMutex &&
        xSemaphoreTake(autoPcapEventMutex, pdMS_TO_TICKS(10)) == pdTRUE) {
        uint32_t age = millis() - latestAutoPcapEventMs;
        if (latestAutoPcapEventMs != 0 && age <= max_age_ms) {
            memcpy(out, &latestAutoPcapEvent, sizeof(*out));
            if (age_ms_out) *age_ms_out = age;
            ok = true;
        }
        xSemaphoreGive(autoPcapEventMutex);
    }
    return ok;
}

const char* meshGetLocalNodeId(void) { return localNodeId; }

bool meshIsEnabled(void) {
    return meshCurrentConfig.enabled != 0;
}

MeshStatus meshGetStatus(void) {
    MeshStatus s;
    if (xSemaphoreTake(meshMutex, pdMS_TO_TICKS(50)) == pdTRUE) {
        memcpy(&s, (void*)&meshCurrentStatus, sizeof(MeshStatus));
        xSemaphoreGive(meshMutex);
    } else {
        memcpy(&s, (void*)&meshCurrentStatus, sizeof(MeshStatus));
    }
    return s;
}

#ifdef OUISPY_PORT_SELFTEST
int meshChanSelfTest(void) {
    int fail = 0;
    char d[96];
    auto check = [&](const char* n, bool ok, const char* det = "") {
        Serial.printf("[PST] mesh.%s %s %s\n", n, ok ? "PASS" : "FAIL", det);
        if (!ok) fail++;
    };
    check("chan_packet_sizes", sizeof(MeshChanSetPacket) == 11 && sizeof(MeshChanAckPacket) == 9);
    snprintf(d, sizeof(d), "ch=%u", meshChannel());
    check("channel_in_range", meshChanValid(meshChannel()), d);
    {
        const uint8_t orig = meshChannel();
        const uint8_t probe = orig == 6 ? 7 : 6;
        meshChanSave(probe);
        const bool saved = meshChanLoad() == probe;
        meshChanSave(orig);
        check("channel_persists_in_nvs", saved && meshChanLoad() == orig);
    }
    const char ids[2 * MESH_CHAN_ID_LEN] = {'A','B','1','2',0,'C','D','3','4',0};
    {
        MeshChanMgr m;
        meshChanMgrInit(&m, 0);
        bool ok = meshChanMgrStart(&m, 1, 6, false, ids, 2, 1000) == MCR_OK;
        ok = ok && meshChanMgrTick(&m, 1000).act == MCA_PREPARE;
        meshChanMgrOnAck(&m, ids, m.epoch);
        ok = ok && meshChanMgrTick(&m, 1300).act == MCA_PREPARE && m.state == MCS_PREPARE;
        meshChanMgrOnAck(&m, ids + MESH_CHAN_ID_LEN, m.epoch);
        MeshChanTick t = meshChanMgrTick(&m, 1400);
        ok = ok && t.act == MCA_COMMIT && t.countdownMs == MESH_CHAN_COMMIT_MS;
        ok = ok && meshChanMgrTick(&m, 1400 + MESH_CHAN_COMMIT_MS).act == MCA_SWITCH && m.state == MCS_DONE;
        ok = ok && !meshChanMgrMarkFollowed(&m, ids, m.switchMs) && meshChanMgrMarkFollowed(&m, ids, m.switchMs + 1);
        check("chan_mgr_commit_after_all_confirm", ok);
    }
    {
        MeshChanMgr m;
        meshChanMgrInit(&m, 0);
        meshChanMgrStart(&m, 1, 6, false, ids, 2, 0);
        meshChanMgrOnAck(&m, ids, m.epoch);
        bool sw = false, cancel = false;
        for (uint32_t t = 0; t < MESH_CHAN_PREPARE_MS + 3000; t += 50) {
            MeshChanTick k = meshChanMgrTick(&m, t);
            sw = sw || k.act == MCA_SWITCH || k.act == MCA_COMMIT;
            cancel = cancel || k.act == MCA_CANCEL;
        }
        check("chan_mgr_aborts_without_all_confirms", !sw && cancel && m.state == MCS_FAILED);
    }
    {
        MeshChanMgr m;
        meshChanMgrInit(&m, 0);
        meshChanMgrStart(&m, 1, 6, true, ids, 2, 0);
        bool sw = false;
        for (uint32_t t = 0; t < MESH_CHAN_PREPARE_MS + 4000; t += 50)
            sw = sw || meshChanMgrTick(&m, t).act == MCA_SWITCH;
        check("chan_mgr_force_commits_anyway", sw);
    }
    {
        MeshChanNode n;
        meshChanNodeInit(&n);
        uint8_t ch = 0;
        bool ok = meshChanNodeOnSet(&n, MCP_PREPARE, 3, 6, 0, 1, 100) == MCN_REPLY_PREPARED;
        ok = ok && meshChanNodeOnSet(&n, MCP_COMMIT, 3, 6, 500, 1, 200) == MCN_NO_REPLY;
        ok = ok && !meshChanNodeTick(&n, 699, &ch) && meshChanNodeTick(&n, 700, &ch) && ch == 6;
        ok = ok && meshChanNodeOnSet(&n, MCP_PREPARE, 3, 9, 0, 6, 800) == MCN_NO_REPLY;
        check("chan_node_prepare_commit_apply", ok);
        meshChanNodeInit(&n);
        meshChanNodeOnSet(&n, MCP_PREPARE, 4, 6, 0, 1, 0);
        meshChanNodeOnSet(&n, MCP_CANCEL, 4, 6, 0, 1, 10);
        ok = meshChanNodePendingCh(&n) == 0 && !meshChanNodeTick(&n, 100000, &ch);
        meshChanNodeOnSet(&n, MCP_PREPARE, 5, 6, 0, 1, 0);
        ok = ok && !meshChanNodeTick(&n, MESH_CHAN_NODE_TTL_MS, &ch) && meshChanNodePendingCh(&n) == 0;
        check("chan_node_cancel_and_expiry_never_switch", ok);
        meshChanNodeInit(&n);
        check("chan_node_commit_without_prepare_follows",
              meshChanNodeOnSet(&n, MCP_COMMIT, 6, 8, 0, 1, 0) == MCN_NO_REPLY &&
              meshChanNodeTick(&n, 0, &ch) && ch == 8);
    }
    {
        uint8_t o[MESH_CH_MAX + 1];
        uint8_t n = meshHealOrder(o, 4, 9, false);
        bool ok = n == MESH_CH_MAX && o[0] == 9 && o[1] == 4;
        ok = ok && meshHealOrder(o, 4, 9, true) == 1 && o[0] == 9 && meshHealOrder(o, 4, 0, true) == 0;
        ok = ok && meshHealNextWait(MESH_HEAL_FIRST_MS) == 2 * MESH_HEAL_FIRST_MS &&
             meshHealNextWait(MESH_HEAL_MAX_WAIT_MS) == MESH_HEAL_MAX_WAIT_MS;
        check("chan_heal_order_and_backoff", ok);
    }
    return fail;
}
#endif
