// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#include "ble_coex.h"
#include "mesh_espnow.h"
#include <Arduino.h>
#include <string.h>
#include <freertos/semphr.h>
#ifdef USING_NIMBLE_ARDUINO_HEADERS
#include "nimble/porting/nimble/include/nimble/nimble_port.h"
#else
#include "nimble/nimble_port.h"
#endif

static struct ble_npl_event g_stopEv;
static SemaphoreHandle_t g_stopLock = nullptr;
static SemaphoreHandle_t g_stopDone = nullptr;
static volatile bool g_stopClear = false;
static bool g_stopQueued = false;
static portMUX_TYPE g_stopInitMux = portMUX_INITIALIZER_UNLOCKED;

static void scanStopHere(bool clear) {
    NimBLEScan* s = NimBLEDevice::getScan();
    if (s->isScanning()) s->stop();
    if (clear) s->clearResults();
}

static void scanStopOnHost(struct ble_npl_event*) {
    scanStopHere(g_stopClear);
    xSemaphoreGive(g_stopDone);
}

void bleScanStop(bool clearResults) {
    if (!NimBLEDevice::getInitialized()) return;
    if (strcmp(pcTaskGetName(nullptr), "nimble_host") == 0) {
        scanStopHere(clearResults);
        return;
    }
    if (g_stopLock == nullptr) {
        SemaphoreHandle_t lock = xSemaphoreCreateMutex();
        SemaphoreHandle_t done = xSemaphoreCreateBinary();
        portENTER_CRITICAL(&g_stopInitMux);
        if (g_stopLock == nullptr && lock && done) {
            g_stopLock = lock;
            g_stopDone = done;
            lock = nullptr;
            done = nullptr;
        }
        portEXIT_CRITICAL(&g_stopInitMux);
        if (lock) vSemaphoreDelete(lock);
        if (done) vSemaphoreDelete(done);
        if (g_stopLock == nullptr) {
            Serial.println("[BLE-COEX] no memory for scan stop, stopping in place");
            scanStopHere(clearResults);
            return;
        }
    }
    xSemaphoreTake(g_stopLock, portMAX_DELAY);
    if (g_stopQueued) {
        xSemaphoreTake(g_stopDone, portMAX_DELAY);
        g_stopQueued = false;
    }
    g_stopClear = clearResults;
    ble_npl_event_init(&g_stopEv, scanStopOnHost, nullptr);
    ble_npl_eventq_put(nimble_port_get_dflt_eventq(), &g_stopEv);
    if (xSemaphoreTake(g_stopDone, pdMS_TO_TICKS(1000)) != pdTRUE) {
        g_stopQueued = true;
        Serial.println("[BLE-COEX] scan stop still queued on the host after 1 s");
    }
    xSemaphoreGive(g_stopLock);
}

#define BLE_COEX_MAX 8

static NimBLEAdvertisedDeviceCallbacks* g_cbs[BLE_COEX_MAX];
static volatile int g_count = 0;
static bool g_wantActive = false;
static volatile bool g_passiveOnly = false;
static portMUX_TYPE g_mux = portMUX_INITIALIZER_UNLOCKED;

static volatile bool g_passiveRestart = false;

void bleCoexSetPassiveOnly(bool passive) {
    const bool changed = g_passiveOnly != passive;
    g_passiveOnly = passive;
    if (!changed || !passive || !NimBLEDevice::getInitialized()) return;
    NimBLEDevice::getScan()->setActiveScan(false);
    g_passiveRestart = true;
}
bool bleCoexActiveScanAllowed(void) { return !g_passiveOnly; }
volatile uint32_t g_bleRawSeen = 0;
#ifdef OUISPY_STATUS_LOG
static uint8_t g_uniq[64][6];
volatile uint32_t g_bleUniq = 0;
#endif

class BleCoexDispatch : public NimBLEAdvertisedDeviceCallbacks {
  public:
    void onResult(NimBLEAdvertisedDevice* dev) override {
        g_bleRawSeen++;
#ifdef OUISPY_STATUS_LOG
        const uint8_t* a = dev->getAddress().getBase()->val;
        bool seen = false;
        for (uint32_t i = 0; i < g_bleUniq && i < 64; i++)
            if (memcmp(g_uniq[i], a, 6) == 0) { seen = true; break; }
        if (!seen && g_bleUniq < 64) memcpy(g_uniq[g_bleUniq++], a, 6);
#endif
        NimBLEAdvertisedDeviceCallbacks* local[BLE_COEX_MAX];
        portENTER_CRITICAL(&g_mux);
        int n = g_count;
        for (int i = 0; i < n; i++) local[i] = g_cbs[i];
        portEXIT_CRITICAL(&g_mux);
        for (int i = 0; i < n; i++) {
            if (local[i]) local[i]->onResult(dev);
        }
    }
};

static BleCoexDispatch g_dispatch;

NimBLEScan* bleCoexScan(void) {
    return NimBLEDevice::getScan();
}

void bleCoexRegister(NimBLEAdvertisedDeviceCallbacks* cb, bool activeScan) {
    if (!cb) return;
    portENTER_CRITICAL(&g_mux);
    bool found = false;
    for (int i = 0; i < g_count; i++) {
        if (g_cbs[i] == cb) { found = true; break; }
    }
    if (!found && g_count < BLE_COEX_MAX) {
        g_cbs[g_count++] = cb;
    }
    if (activeScan) g_wantActive = true;
    int count = g_count;
    portEXIT_CRITICAL(&g_mux);

    NimBLEScan* s = NimBLEDevice::getScan();
    s->setAdvertisedDeviceCallbacks(&g_dispatch, true);
    if (g_wantActive) s->setActiveScan(!g_passiveOnly);
    Serial.printf("[BLE-COEX] register (count=%d)\n", count);
}

void bleCoexPauseForMesh(void) {
    bleScanStop(false);
}

static volatile bool g_scansHeld = false;
void bleCoexHoldScans(bool hold) { g_scansHeld = hold; }
bool bleCoexScansHeld(void) { return g_scansHeld; }

void bleCoexEnsureScanning(void) {
    if (g_count == 0 || g_scansHeld) return;
#if CONFIG_IDF_TARGET_ESP32
    if (meshIsEnabled() && meshInMeshWindow()) return;
#endif
    NimBLEScan* s = NimBLEDevice::getScan();
    if (g_passiveRestart) {
        g_passiveRestart = false;
        bleScanStop(false);
    }
    if (s->isScanning()) return;
    s->setActiveScan(g_wantActive && !g_passiveOnly);
    s->setInterval(100);
    s->setWindow(99);
#ifdef OUISPY_NIMBLE2_API
    s->start(0, false, false);
#else
    s->start(0, nullptr, false);
#endif
}

void bleCoexUnregister(NimBLEAdvertisedDeviceCallbacks* cb) {
    if (!cb) return;
    portENTER_CRITICAL(&g_mux);
    for (int i = 0; i < g_count; i++) {
        if (g_cbs[i] == cb) {
            for (int j = i; j < g_count - 1; j++) g_cbs[j] = g_cbs[j + 1];
            g_count--;
            g_cbs[g_count] = nullptr;
            break;
        }
    }
    bool empty = (g_count == 0);
    portEXIT_CRITICAL(&g_mux);

    if (empty) {
        g_wantActive = false;
        bleScanStop(false);
        NimBLEDevice::getScan()->setAdvertisedDeviceCallbacks(nullptr, false);
        Serial.println("[BLE-COEX] all unregistered, scan stopped");
    }
}

bool bleCoexActive(void) {
    return g_count > 0;
}
