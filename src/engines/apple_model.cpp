// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#include "apple_model.h"
#include "../ble_coex.h"
#include "../ble_gatt.h"
#include <Arduino.h>
#include <NimBLEDevice.h>
#include <esp_timer.h>
#include <freertos/semphr.h>
#ifdef OUISPY_NIMBLE2
#include <freertos/idf_additions.h>
#endif

#define APPLE_MODEL_SEEN     64
#define APPLE_MODEL_QUEUE    8
#define APPLE_MODEL_GAP_MS   3000
#define APPLE_MODEL_TIMEOUT  4000
#define APPLE_MODEL_IDLE_WAIT 3000
#define APPLE_MODEL_SESSION_MS 2000
#define APPLE_MODEL_ITVL 12
#define APPLE_MODEL_SUPERVISION 100

struct ModelJob {
    uint8_t mac[6];
    NimBLEAddress addr;
};

static QueueHandle_t s_queue = nullptr;
static TaskHandle_t s_task = nullptr;
static uint8_t s_seen[APPLE_MODEL_SEEN][6];
static uint8_t s_seenNext = 0;
static uint8_t s_seenCount = 0;
static portMUX_TYPE s_mux = portMUX_INITIALIZER_UNLOCKED;
static SemaphoreHandle_t s_dlLock = nullptr;
static esp_timer_handle_t s_dlTimer = nullptr;
static NimBLEClient* s_dlClient = nullptr;
static bool s_dlHit = false;

static void sessionDeadline(void*) {
    xSemaphoreTake(s_dlLock, portMAX_DELAY);
    if (s_dlClient) {
        s_dlHit = true;
        s_dlClient->disconnect();
    }
    xSemaphoreGive(s_dlLock);
}

static bool readModel(const ModelJob& job, char out[APPLE_MODEL_MAX + 1]) {
    out[0] = 0;
    bleCoexHoldScans(true);
    NimBLEScan* scan = NimBLEDevice::getScan();
    const uint32_t waitStart = millis();
    while (scan->isScanning() && millis() - waitStart < APPLE_MODEL_IDLE_WAIT) vTaskDelay(pdMS_TO_TICKS(20));
    if (scan->isScanning()) bleCoexPauseForMesh();
    const uint32_t t0 = millis();
    NimBLEClient* c = NimBLEDevice::createClient();
    bool connected = false;
    bool cutOff = false;
    if (c) {
        c->setConnectTimeout(APPLE_MODEL_TIMEOUT);
        c->setConnectionParams(APPLE_MODEL_ITVL, APPLE_MODEL_ITVL, 0, APPLE_MODEL_SUPERVISION);
        connected = c->connect(job.addr, true, false, false);
        if (connected) {
            xSemaphoreTake(s_dlLock, portMAX_DELAY);
            s_dlClient = c;
            s_dlHit = false;
            xSemaphoreGive(s_dlLock);
            esp_timer_start_once(s_dlTimer, (uint64_t)APPLE_MODEL_SESSION_MS * 1000ULL);
            NimBLERemoteService* s = c->getService(NimBLEUUID((uint16_t)0x180A));
            NimBLERemoteCharacteristic* ch = s ? s->getCharacteristic(NimBLEUUID((uint16_t)0x2A24)) : nullptr;
            if (ch && ch->canRead()) {
                std::string v = ch->readValue();
                size_t n = 0;
                for (size_t i = 0; i < v.size() && n < APPLE_MODEL_MAX; i++) {
                    char k = v[i];
                    if (k == 0) break;
                    if (k >= 0x20 && k < 0x7F) out[n++] = k;
                }
                out[n] = 0;
            }
            esp_timer_stop(s_dlTimer);
            xSemaphoreTake(s_dlLock, portMAX_DELAY);
            s_dlClient = nullptr;
            cutOff = s_dlHit;
            xSemaphoreGive(s_dlLock);
            c->disconnect();
        }
        NimBLEDevice::deleteClient(c);
    }
    bleCoexHoldScans(false);
    bleCoexEnsureScanning();
    Serial.printf("[MODEL] %02x:%02x:%02x:%02x:%02x:%02x connected=%d model=%s ms=%lu cutoff=%d\n",
                  job.mac[0], job.mac[1], job.mac[2], job.mac[3], job.mac[4], job.mac[5],
                  connected ? 1 : 0, out[0] ? out : "-", (unsigned long)(millis() - t0), cutOff ? 1 : 0);
    return out[0] != 0;
}

static void modelTask(void*) {
    ModelJob job;
    uint32_t last = 0;
    for (;;) {
        if (xQueueReceive(s_queue, &job, portMAX_DELAY) != pdTRUE) continue;
        uint32_t since = millis() - last;
        if (last != 0 && since < APPLE_MODEL_GAP_MS) vTaskDelay(pdMS_TO_TICKS(APPLE_MODEL_GAP_MS - since));
        if (!bleCoexActiveScanAllowed() || !bleCoexActive()) continue;
        char model[APPLE_MODEL_MAX + 1];
        bool ok = readModel(job, model);
        last = millis();
        if (last == 0) last = 1;
        if (ok) bleGattReportDeviceModel(job.mac, model);
    }
}

static bool modelTaskEnsure(void) {
    if (s_task) return true;
    if (!s_queue) s_queue = xQueueCreate(APPLE_MODEL_QUEUE, sizeof(ModelJob));
    if (!s_queue) return false;
    if (!s_dlLock) s_dlLock = xSemaphoreCreateMutex();
    if (!s_dlLock) return false;
    if (!s_dlTimer) {
        esp_timer_create_args_t ta = {};
        ta.callback = sessionDeadline;
        ta.name = "modelDl";
        if (esp_timer_create(&ta, &s_dlTimer) != ESP_OK) {
            s_dlTimer = nullptr;
            return false;
        }
    }
#ifdef OUISPY_NIMBLE2
    BaseType_t rc = xTaskCreatePinnedToCoreWithCaps(modelTask, "appleModel", 6144, NULL, 2, &s_task, 0,
                                                    MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
#else
    BaseType_t rc = xTaskCreate(modelTask, "appleModel", 6144, NULL, 2, &s_task);
#endif
    if (rc != pdPASS) {
        s_task = nullptr;
        Serial.printf("[MODEL] task create failed rc=%d internalFree=%u\n", (int)rc,
                      (unsigned)heap_caps_get_free_size(MALLOC_CAP_INTERNAL));
        return false;
    }
    return true;
}

void appleModelConsider(const NimBLEAdvertisedDevice* dev, const uint8_t mac[6]) {
    if (!dev || !bleCoexActiveScanAllowed()) return;
    if (!dev->isConnectable() || !dev->haveManufacturerData()) return;
    std::string md = dev->getManufacturerData();
    if (md.size() < 3 || (uint8_t)md[0] != 0x4C || (uint8_t)md[1] != 0x00) return;
    bool seen = false;
    portENTER_CRITICAL(&s_mux);
    for (uint8_t i = 0; i < s_seenCount; i++) {
        if (memcmp(s_seen[i], mac, 6) == 0) { seen = true; break; }
    }
    if (!seen) {
        memcpy(s_seen[s_seenNext], mac, 6);
        s_seenNext = (uint8_t)((s_seenNext + 1) % APPLE_MODEL_SEEN);
        if (s_seenCount < APPLE_MODEL_SEEN) s_seenCount++;
    }
    portEXIT_CRITICAL(&s_mux);
    if (seen || !modelTaskEnsure()) return;
    ModelJob job;
    memcpy(job.mac, mac, 6);
    job.addr = dev->getAddress();
    xQueueSend(s_queue, &job, 0);
}
