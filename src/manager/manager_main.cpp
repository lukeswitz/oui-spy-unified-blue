// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#include <Arduino.h>
#include <WiFi.h>
#include <esp_wifi.h>
#include <NimBLEDevice.h>
#include "../protocol.h"
#include "../opsec_mac.h"
#include "../det_spool.h"
#include "../ble_gatt.h"
#include "../usb_link.h"
#include "../mesh_espnow.h"
#include "../radio_coex.h"
#include "../wifi_ota_handler.h"
#include "../ota_handler.h"
#include "../ignore_list.h"
#include <Preferences.h>
#include "../engines/detector.h"
#include <freertos/FreeRTOS.h>
#include <freertos/queue.h>
#include <freertos/task.h>

QueueHandle_t detectionQueue = NULL;
uint16_t g_detQueueDepth = 0;
QueueHandle_t engineCmdQueue = NULL;
QueueHandle_t peerStatusQueue = NULL;

volatile GpsData currentGps = {};
volatile bool    gpsValid = false;

bool hwGpsActive(void) { return false; }
volatile bool    hwBuzzerEnabled = false;
volatile uint8_t hwBuzzerVolume = 0;
volatile bool    hwLedEnabled = false;
volatile uint8_t hwNeopixelBrightness = 0;
volatile bool    hwAlertsSuppressed = false;

static void detectionNotifyTask(void*) {
    DetectionEvent evt;
    for (;;) {
        bool batch = meshMgrDrainBatch(bleGattNotifyDetection);
        if (xQueueReceive(detectionQueue, &evt, batch ? 0 : pdMS_TO_TICKS(10)) == pdTRUE) {
            bleGattNotifyDetection(&evt);
#ifdef OUISPY_PCAP_SELFTEST
            Serial.printf("[RELAY] det eng=%u src=%.4s mac=%02x:%02x:%02x:%02x:%02x:%02x -> app(ble=%d)\n",
                evt.engine_id, evt.source_node_id,
                evt.mac[0],evt.mac[1],evt.mac[2],evt.mac[3],evt.mac[4],evt.mac[5],
                bleGattIsConnected() ? 1 : 0);
#endif
        }
    }
}

static void heartbeatTask(void*) {
    uint32_t tick = 0;
    for (;;) {
        vTaskDelay(pdMS_TO_TICKS(1000));
        tick++;
        bleGattMaybeResliceWardrive();
        bleGattReconcileEngines();
        bleGattMgrPersistOfflineTick();
        bleGattSecurityTick();
        detSpoolFlushIfDirty();
        bleGattSpoolFlushPump();
        bleGattMgrDetPushTick();
        if (meshIsEnabled() && meshConsumeNewNodeJoined()) {
            uint8_t ib[256];
            size_t in = ignoreListSerialize(ib, sizeof(ib));
            meshBroadcastIgnoreList(ib, in);
            bleGattRebroadcastConfigs();
            uint8_t db[MESH_IGNORELIST_MAX];
            size_t dn = detectorSerializeWire(db, sizeof(db));
            meshBroadcastDetectorList(db, dn);
        }
        if ((tick % 7) == 0 && meshIsEnabled()) {
            uint8_t ib[256];
            size_t in = ignoreListSerialize(ib, sizeof(ib));
            meshBroadcastIgnoreList(ib, in);
        }
        if ((tick % 7) == 3 && meshIsEnabled()) {
            bleGattRebroadcastConfigs();
        }
        if ((tick % 7) == 5 && meshIsEnabled()) {
            uint8_t db[MESH_IGNORELIST_MAX];
            size_t dn = detectorSerializeWire(db, sizeof(db));
            meshBroadcastDetectorList(db, dn);
        }
        if (bleGattIsConnected()) {
            bleGattNotifyPcapStats();
            bleGattNotifyMeshStatus();
        }
        if ((tick % 5) == 0) {
            MeshStatus s = meshGetStatus();
            MeshLiveNode lv[MESH_LIVE_NODES_MAX];
            size_t lc = meshGetLiveNodes(lv, MESH_LIVE_NODES_MAX, 30000);
            Serial.printf("[MGR] mesh enabled=%u rx=%lu tx=%lu err=%lu live=%u | heap=%u | ble=%d\n",
                s.enabled, (unsigned long)s.rx_count, (unsigned long)s.tx_count,
                (unsigned long)s.rx_errors, (unsigned)lc,
                (unsigned)ESP.getFreeHeap(),
                bleGattIsConnected() ? 1 : 0);
            for (size_t i = 0; i < lc; i++)
                Serial.printf("[MGR]   live[%u] id=%.4s role=%u\n",
                              (unsigned)i, lv[i].id, lv[i].role);
        }
#ifdef OUISPY_SPOOL_STRESS
        if ((tick % 2) == 0) {
            MeshStatus s = meshGetStatus();
            Serial.printf("[SPOOL-STRESS-MGR] awayRx=%lu meshRx=%lu meshErr=%lu heap=%u ble=%d\n",
                (unsigned long)g_spoolStressAwayRx, (unsigned long)s.rx_count,
                (unsigned long)s.rx_errors, (unsigned)ESP.getFreeHeap(),
                bleGattIsConnected() ? 1 : 0);
        }
#endif
    }
}

static TaskHandle_t g_detNotifyTask = nullptr;
static TaskHandle_t g_hbTask = nullptr;

static void bootHeap(const char* step) {
    Serial.printf("[HEAP] %-12s free=%u largest=%u\n", step,
                  (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL),
                  (unsigned)heap_caps_get_largest_free_block(MALLOC_CAP_INTERNAL));
}

void setup() {
#ifdef OUISPY_USB_LINK
    Serial.setRxBufferSize(USB_LINK_RX_BUFFER);
#endif
    Serial.begin(115200);
    delay(300);
#if CONFIG_IDF_TARGET_ESP32C5
    c5PsramInit();
#endif
    Serial.println();
    Serial.println("========================================");
    Serial.println("  OUI-SPY MANAGER (WROOM) — BLE+mesh");
    Serial.println("========================================");
    Serial.printf("[VERSION] OUI-SPY FW=%s (0x%06X)\n", FW_VERSION, FW_VERSION_NUM);
    Serial.printf("[BOOT] reset reason=%d\n", (int)esp_reset_reason());

    opsecRandomizeBaseMac();

    WiFi.persistent(false);
    WiFi.setAutoReconnect(false);
    WiFi.mode(WIFI_AP_STA);
    WiFi.disconnect(false, false);
    esp_wifi_set_storage(WIFI_STORAGE_RAM);
    esp_wifi_set_ps(WIFI_PS_MIN_MODEM);
    esp_wifi_set_channel(meshChannel(), WIFI_SECOND_CHAN_NONE);

    if (wifiOtaHasPending()) {
        Serial.println("[BOOT] WiFi OTA pending -> OTA-only mode (BLE/mesh off, full heap)");
        wifiOtaRunPendingBlocking();
        Serial.println("[BOOT] WiFi OTA did not complete -> continuing normal boot");
    }

    wifiStaSetEnabled(false);

    g_detQueueDepth = 20;
    detectionQueue  = xQueueCreate(g_detQueueDepth, sizeof(DetectionEvent));
    engineCmdQueue  = xQueueCreate(8,  sizeof(EngineCommand));
    peerStatusQueue = xQueueCreate(MESH_PEER_STATUS_QUEUE_DEPTH, sizeof(MeshStatusPacket));
    if (!detectionQueue || !engineCmdQueue || !peerStatusQueue) {
        Serial.println("[FATAL] queue create FAIL");
        while (1) delay(1000);
    }

    meshInit();

    {
        uint32_t relaySz = 0, relayCrc = 0;
        if (wifiOtaGetRelayPending(&relaySz, &relayCrc)) {
            Serial.printf("[BOOT] fleet relay (heap=%u, BLE off, full heap) -> stream to nodes\n",
                          (unsigned)ESP.getFreeHeap());
            MeshConfig rcfg = {};
            rcfg.enabled = 1;
            rcfg.encryption_enabled = 0;
            rcfg.peer_count = 0;
            meshEnable(&rcfg);
            if (meshOtaInitiatorStart(relaySz, relayCrc, FW_VERSION_NUM)) {
                uint32_t start = millis();
                while (meshOtaInitiatorRunning() && (millis() - start) < 180000) {
                    delay(500);
                }
                Serial.println("[BOOT] fleet relay finished -> reboot to normal");
            } else {
                Serial.printf("[BOOT] meshOtaInitiatorStart FAILED (heap=%u)\n",
                              (unsigned)ESP.getFreeHeap());
            }
            delay(500);
            esp_restart();
        }
    }

    bootHeap("mesh init");
    {
        MeshConfig rcfg = {};
        rcfg.enabled = 1;
        rcfg.encryption_enabled = 0;
        rcfg.peer_count = 0;
        Preferences p;
        bool pend = p.begin("ouispy-mfw", true) && p.getBool("pend", false);
        p.end();
        if (pend) {
            meshEnable(&rcfg);
            if (meshFwRelayRunPending()) {
                Serial.println("[BOOT] node update finished -> reboot to normal");
                delay(500);
                esp_restart();
            }
        }
    }
    melodyInit();
    bootHeap("melody");
    bleGattInit();
    bootHeap("ble gatt");
    ignoreListInit();
    bootHeap("ignore list");

    {
        Preferences p;
        p.begin("ouispy-hw", true);
        bool offlScan = p.getBool("offl_scan", false);
        p.end();
        offlineScanEnabledSetFromPref(offlScan);
    }

    {
        MeshConfig cfg = {};
        cfg.enabled = 1;
        cfg.encryption_enabled = 0;
        cfg.peer_count = 0;
        meshEnable(&cfg);
    }
    bootHeap("mesh enable");

#ifdef OUISPY_MGR_DET_TEST
    offlineScanEnabledSetFromPref(true);
#endif
    bleGattMgrRestoreOffline();
    bootHeap("restore");

    xTaskCreatePinnedToCore(detectionNotifyTask, "det_notify", 4096, NULL, 2, &g_detNotifyTask, 1);
    xTaskCreatePinnedToCore(heartbeatTask,       "hb",         6144, NULL, 1, &g_hbTask, 1);
    bootHeap("tasks");

    uint8_t mac[6];
    esp_read_mac(mac, ESP_MAC_WIFI_STA);
    Serial.printf("[INIT] MAC %02X:%02X:%02X:%02X:%02X:%02X ch=%d heap=%u\n",
        mac[0],mac[1],mac[2],mac[3],mac[4],mac[5], (int)meshChannel(), (unsigned)ESP.getFreeHeap());
    Serial.printf("[INIT] *** MANAGER READY *** reset reason=%d\n", (int)esp_reset_reason());
    Serial.println("[INIT] NOTE: MANAGER is a coordinator/aggregator and does NOT scan or detect on its own.");
    Serial.println("[INIT] For standalone detection flash NODE firmware; MANAGER needs 1+ NODE(s) meshed to it.");
#ifdef OUISPY_WIGLE_OFFLINE_SELFTEST
    bleGattWigleOfflineSelfTest();
#endif
#ifdef OUISPY_E2E_SMOKETEST
    bleGattE2ESmokeStart();
#endif
}

void loop() {
    otaTrialTick();
    meshChanPersistTick();
    delay(50);
    static uint32_t stackLogMs = 0;
    if (millis() - stackLogMs >= 60000) {
        stackLogMs = millis();
        static const char* const kTasks[] = {"det_notify", "hb", "nimble_host", "btController", "loopTask",
                                             "meshRxWk", "meshRetry", "meshTx", "meshSched", "usbLink",
                                             "pcapBleFlush", "trkRing", "esp_timer", "wifi"};
        Serial.print("[STACK]");
        for (const char* n : kTasks) {
            TaskHandle_t h = xTaskGetHandle(n);
            if (h) Serial.printf(" %s=%u", n, (unsigned)uxTaskGetStackHighWaterMark(h));
        }
        Serial.printf(" heap_min=%u\n", (unsigned)heap_caps_get_minimum_free_size(MALLOC_CAP_INTERNAL));
    }
#ifdef OUISPY_WD_CYCLE_TEST
    bleGattWdCycleTick();
#endif
#ifdef OUISPY_MGR_DET_TEST
    static bool dtOn = false;
    if (!dtOn && millis() > 8000) {
        MeshLiveNode ln[8];
        if (meshGetLiveNodes(ln, 8, 30000) > 0) {
            dtOn = true;
            bleGattMgrCommandDetectorTest();
        }
    }
#endif
#ifdef OUISPY_PCAP_SELFTEST
    static bool stEnabled = false;
    static bool stDisabled = false;
    static char tgt[MESH_NODE_ID_LEN] = {0};
    if (!stEnabled && millis() > 8000) {
        MeshLiveNode ln[8];
        size_t n = meshGetLiveNodes(ln, 8, 30000);
        if (n > 0) {
            stEnabled = true;
            memcpy(tgt, ln[0].id, MESH_NODE_ID_LEN);
            uint8_t cfg[4] = { 0x01, 0x00, 0x01, 0x0B };
            meshBroadcastCommand(0x10, ENGINE_PCAP, cfg, sizeof(cfg));
            delay(120);
            meshBroadcastCommand(0x01, ENGINE_PCAP, (const uint8_t*)tgt, MESH_NODE_ID_LEN);
            Serial.printf("[SELFTEST] ENABLE pcap target=%.4s — watch its [PCAP-RATE]\n", tgt);
        }
    }
    if (stEnabled && !stDisabled && millis() > 40000) {
        stDisabled = true;
        meshBroadcastCommand(0x00, ENGINE_PCAP, nullptr, 0);
        Serial.println("[SELFTEST] DISABLE pcap");
    }
#endif
#ifdef OUISPY_WD_MGR_SELFTEST
    static bool wdOn = false;
    static uint32_t wdLast = 0;
    if (!wdOn && millis() > 8000) {
        MeshLiveNode ln[8];
        size_t n = meshGetLiveNodes(ln, 8, 30000);
        if (n > 0) {
            wdOn = true;
            uint8_t cfg[11] = {0}; cfg[9] = 1; cfg[10] = 11;
            meshBroadcastCommand(0x10, ENGINE_WARDRIVE, cfg, sizeof(cfg));
            delay(120);
            meshBroadcastCommand(0x01, ENGINE_WARDRIVE, nullptr, 0);
            Serial.printf("[WDMGR] wardrive ENABLE -> %u node(s)\n", (unsigned)n);
        }
    }
    if (wdOn && millis() - wdLast > 5000) {
        wdLast = millis();
        uint8_t cfg[11] = {0}; cfg[9] = 1; cfg[10] = 11;
        meshBroadcastCommand(0x10, ENGINE_WARDRIVE, cfg, sizeof(cfg));
        MeshLiveNode ln[8];
        size_t n = meshGetLiveNodes(ln, 8, 30000);
        Serial.printf("[WDMGR] role keepalive (CONFIG only), live=%u heap=%u\n",
                      (unsigned)n, (unsigned)ESP.getFreeHeap());
    }
#endif
#ifdef OUISPY_STOP_SELFTEST
    static bool stOn = false;
    static bool stStopped = false;
    static uint32_t stT0 = 0;
    static uint32_t stReassert = 0;
    if (!stOn && millis() > 8000) {
        MeshLiveNode ln[8];
        size_t n = meshGetLiveNodes(ln, 8, 30000);
        if (n > 0) {
            stOn = true; stT0 = millis();
            mgrDebugSetCommanded((1u << ENGINE_WARDRIVE) | (1u << ENGINE_FLOCK_BLE));
            uint8_t cfg[11] = {0}; cfg[9] = 1; cfg[10] = 11;
            meshBroadcastCommand(0x10, ENGINE_WARDRIVE, cfg, sizeof(cfg));
            delay(120);
            meshBroadcastCommand(0x01, ENGINE_WARDRIVE, nullptr, 0);
            meshBroadcastCommand(0x01, ENGINE_FLOCK_BLE, nullptr, 0);
            Serial.printf("[STOPTEST] ENABLE wardrive+flock_ble (commanded) -> %u nodes; STOP at +22s\n", (unsigned)n);
        }
    }
    if (stOn && !stStopped && (millis() - stT0) > 22000) {
        stStopped = true;
        Serial.println("[STOPTEST] ===== STOP PRESSED ===== clear commanded + DISABLE_ALL + demote");
        mgrDebugSetCommanded(0);
        meshBroadcastCommand(0x0F, 0, nullptr, 0);
        g_meshManagerActive = false;
    }
#endif
#ifdef OUISPY_NETCOUNT
    static bool ncOn = false;
    static uint32_t ncT0 = 0, ncLastDrive = 0, ncLastLog = 0;
    if (!ncOn && millis() > 10000) {
        MeshLiveNode ln[8];
        size_t n = meshGetLiveNodes(ln, 8, 30000);
        if (n > 0) {
            ncOn = true; ncT0 = millis(); ncLastDrive = millis();
            bleGattNetcountDrive();
            Serial.printf("[NC-MGR] drive wardrive -> %u node(s)\n", (unsigned)n);
        }
    }
    if (ncOn && millis() - ncLastDrive > 30000) {
        ncLastDrive = millis();
        bleGattNetcountDrive();
    }
    if (ncOn && millis() - ncLastLog > 2000) {
        ncLastLog = millis();
        MeshLiveNode ln[8];
        size_t n = meshGetLiveNodes(ln, 8, 30000);
        Serial.printf("[NC-MGR] uniq=%u rx=%u live=%u t=%lu heap=%u\n",
            (unsigned)ncUniqueCount(), (unsigned)ncRxTotalCount(), (unsigned)n,
            (unsigned long)((millis() - ncT0) / 1000), (unsigned)ESP.getFreeHeap());
    }
#endif
#ifdef OUISPY_ENGSTRESS
    static bool esInit = false;
    static uint32_t esT = 0;
    static int esCycle = 0;
    static bool esOn = false;
    const uint8_t ES_MASK = (1u << ENGINE_WARDRIVE) | (1u << ENGINE_FLOCK_BLE) |
                            (1u << ENGINE_FLOCK_WIFI) | (1u << ENGINE_SKYSPY) |
                            (1u << ENGINE_DETECTOR);
    auto esEnableAll = []() {
        uint8_t cfg[11] = {0}; cfg[9] = 1; cfg[10] = 11;
        meshBroadcastCommand(0x10, ENGINE_WARDRIVE, cfg, sizeof(cfg));
        meshBroadcastCommand(0x01, ENGINE_WARDRIVE, nullptr, 0);
        meshBroadcastCommand(0x01, ENGINE_FLOCK_BLE, nullptr, 0);
        meshBroadcastCommand(0x01, ENGINE_FLOCK_WIFI, nullptr, 0);
        meshBroadcastCommand(0x01, ENGINE_SKYSPY, nullptr, 0);
        meshBroadcastCommand(0x01, ENGINE_DETECTOR, nullptr, 0);
    };
    if (!esInit && millis() > 8000) {
        MeshLiveNode ln[8];
        if (meshGetLiveNodes(ln, 8, 30000) > 0) {
            esInit = true; esT = millis(); esOn = true;
            mgrDebugSetCommanded(ES_MASK);
            esEnableAll();
            Serial.println("[ESTRESS] cycle 0 ON (all-4)");
        }
    }
    if (esInit && esCycle < 10) {
        uint32_t onHold = (esCycle < 4) ? 5000 : 2500;
        uint32_t offHold = (esCycle < 4) ? (uint32_t)(3000 - esCycle * 600) : 400;
        if (millis() - esT >= (esOn ? onHold : offHold)) {
            esT = millis(); esOn = !esOn;
            if (esOn) {
                mgrDebugSetCommanded(ES_MASK);
                esEnableAll();
                Serial.printf("[ESTRESS] cycle %d ON\n", esCycle);
            } else {
                mgrDebugSetCommanded(0);
                meshBroadcastCommand(0x0F, 0, nullptr, 0);
                esCycle++;
                Serial.printf("[ESTRESS] cycle %d OFF (DISABLE_ALL, next off=%lums)\n",
                              esCycle, (unsigned long)((esCycle < 4) ? (3000 - esCycle * 600) : 400));
            }
        }
    }
#endif
}
