// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#include "skyspy.h"
#include "protocol.h"
#include "../mesh_espnow.h"
#include "../radio_coex.h"
#include "../ble_coex.h"
#include "../engine_registry.h"
#include "dedup_ring.h"
#include <Arduino.h>
#include <NimBLEDevice.h>
#include <WiFi.h>
#include <esp_wifi.h>
#include "opendroneid.h"
#include "odid_wifi.h"
#include "skyspy_odid.h"

#define MAX_UAVS 32

#if defined(OUISPY_XIAO_C5) || defined(OUISPY_TDONGLE_C5)
static ODID_UAS_Data* uasBle = nullptr;
static ODID_UAS_Data* uasWifi = nullptr;
static DroneData* drones = nullptr;

template <typename T>
static T* skyspyPsramCalloc(size_t n) {
    void* mem = heap_caps_calloc(n, sizeof(T), MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT);
    if (!mem) mem = heap_caps_calloc(n, sizeof(T), MALLOC_CAP_8BIT);
    return static_cast<T*>(mem);
}
#else
static ODID_UAS_Data uasBleStatic;
static ODID_UAS_Data uasWifiStatic;
static DroneData droneTable[MAX_UAVS];
static ODID_UAS_Data* const uasBle = &uasBleStatic;
static ODID_UAS_Data* const uasWifi = &uasWifiStatic;
static DroneData* const drones = droneTable;
#endif
static DroneData* g_lastBleDrone = nullptr;
static NimBLEScan* bleScan = nullptr;
static bool scanning = false;
static unsigned long lastScanStart = 0;
static uint8_t skyspyRadioMask = 0x03;
static const uint8_t SKYSPY_WIFI_CH = 6;
#ifdef OUISPY_DUAL_BAND
static const uint8_t SKYSPY_DUAL_CH[] = {6, 149, 153, 157, 161, 165};
static uint8_t skyspyDualIdx = 0;
static unsigned long skyspyDualHop = 0;
#endif

static DroneData* findOrAllocDrone(uint8_t* mac) {
    for (int i = 0; i < MAX_UAVS; i++) {
        if (drones[i].active && memcmp(drones[i].mac, mac, 6) == 0)
            return &drones[i];
    }
    for (int i = 0; i < MAX_UAVS; i++) {
        if (!drones[i].active) return &drones[i];
    }
    return &drones[0]; // Overwrite oldest
}

static DroneData* findActiveDroneByMac(const uint8_t* mac) {
    for (int i = 0; i < MAX_UAVS; i++) {
        if (drones[i].active && memcmp(drones[i].mac, mac, 6) == 0)
            return &drones[i];
    }
    return nullptr;
}

static DroneData* findActiveDroneByUavId(const char* uid) {
    if (!uid || uid[0] == '\0') return nullptr;
    for (int i = 0; i < MAX_UAVS; i++) {
        if (drones[i].active && strncmp(drones[i].uavId, uid, ODID_ID_SIZE) == 0)
            return &drones[i];
    }
    return nullptr;
}

static void pushDroneDetection(DroneData* d, uint8_t method) {
    uint32_t nowMs = millis();
    if (d->lastPushed != 0 && (nowMs - d->lastPushed) < engineGetRediscoverMs()) return;
    d->lastPushed = nowMs;
    DetectionEvent evt;
    memset(&evt, 0, sizeof(evt));
    evt.engine_id = ENGINE_SKYSPY;
    memcpy(evt.mac, d->mac, 6);
    evt.rssi = d->rssi;
    evt.channel = 0;
    evt.timestamp_ms = millis();
    evt.method = method;

    strncpy(evt.ext.odid.uav_id, d->uavId, 20);
    strncpy(evt.ext.odid.op_id, d->opId, 20);
    evt.ext.odid.drone_lat = d->lat;
    evt.ext.odid.drone_lon = d->lon;
    evt.ext.odid.altitude_msl = d->altMsl;
    evt.ext.odid.height_agl = d->heightAgl;
    evt.ext.odid.speed = d->speed;
    evt.ext.odid.heading = d->heading;
    evt.ext.odid.pilot_lat = d->pilotLat;
    evt.ext.odid.pilot_lon = d->pilotLon;
    strncpy(evt.ext.odid.self_id, d->selfId, ODID_STR_SIZE);
    evt.ext.odid.altitude_baro = d->altBaro;
    evt.ext.odid.vert_speed = d->vertSpeed;
    evt.ext.odid.operator_alt = d->operatorAlt;
    evt.ext.odid.area_count = d->areaCount;
    evt.ext.odid.area_radius = d->areaRadius;
    evt.ext.odid.area_ceiling = d->areaCeiling;
    evt.ext.odid.area_floor = d->areaFloor;
    evt.ext.odid.loc_timestamp = d->locTimestamp;
    evt.ext.odid.ua_type = d->uaType;
    evt.ext.odid.id_type = d->idType;
    evt.ext.odid.op_id_type = d->opIdType;
    evt.ext.odid.op_location_type = d->opLocType;
    evt.ext.odid.classification = d->classification;
    evt.ext.odid.category_eu = d->categoryEu;
    evt.ext.odid.class_eu = d->classEu;
    evt.ext.odid.height_type = d->heightType;
    evt.ext.odid.status = d->status;
    evt.ext.odid.horiz_acc = d->horizAcc;
    evt.ext.odid.vert_acc = d->vertAcc;
    evt.ext.odid.baro_acc = d->baroAcc;
    evt.ext.odid.speed_acc = d->speedAcc;
    evt.ext.odid.self_id_type = d->selfIdType;

    Serial.printf("[SKYSPY] RID %02X%02X%02X%02X%02X%02X rssi=%d m=%u id=%.20s lat=%.5f lon=%.5f\n",
                  d->mac[0], d->mac[1], d->mac[2], d->mac[3], d->mac[4], d->mac[5],
                  d->rssi, method, d->uavId, d->lat, d->lon);

    pushDetection(&evt);
}

static const uint8_t DRONE_VENDOR_OUIS[][3] = {
    {0x38, 0x1D, 0x14},
    {0x04, 0xA8, 0x5A}, {0x0C, 0x9A, 0xE6}, {0x34, 0xD2, 0x62}, {0x48, 0x1C, 0xB9}, {0x4C, 0x43, 0xF6},
    {0x58, 0xB8, 0x58}, {0x60, 0x60, 0x1F}, {0x88, 0x29, 0x85}, {0x8C, 0x58, 0x23}, {0xE4, 0x7A, 0x2C},
};
static const char* const DRONE_VENDOR_NAMES[] = {
    "Skydio (no Remote ID)",
    "DJI device (vendor OUI)", "DJI device (vendor OUI)", "DJI device (vendor OUI)", "DJI device (vendor OUI)",
    "DJI device (vendor OUI)", "DJI device (vendor OUI)", "DJI device (vendor OUI)", "DJI device (vendor OUI)",
    "DJI device (vendor OUI)", "DJI device (vendor OUI)",
};
static_assert(sizeof(DRONE_VENDOR_OUIS) / 3 == sizeof(DRONE_VENDOR_NAMES) / sizeof(DRONE_VENDOR_NAMES[0]),
              "drone vendor tables out of sync");
static DedupRing<16, 60000> droneVendorDedup;
static DedupRingISR<16, 60000> droneVendorDedupISR;

static int IRAM_ATTR droneVendorIndex(const uint8_t* mac) {
    if (mac[0] & 0x02) return -1;
    for (int i = 0; i < (int)(sizeof(DRONE_VENDOR_OUIS) / 3); i++) {
        if (mac[0] == DRONE_VENDOR_OUIS[i][0] && mac[1] == DRONE_VENDOR_OUIS[i][1] &&
            mac[2] == DRONE_VENDOR_OUIS[i][2]) return i;
    }
    return -1;
}

static void IRAM_ATTR fillDroneVendorEvt(DetectionEvent* evt, const uint8_t* mac, int rssi, int idx) {
    evt->engine_id = ENGINE_SKYSPY;
    memcpy(evt->mac, mac, 6);
    evt->rssi = (int8_t)rssi;
    evt->timestamp_ms = millis();
    evt->method = METHOD_ODID_VENDOR;
    strncpy(evt->ext.odid.self_id, DRONE_VENDOR_NAMES[idx], sizeof(evt->ext.odid.self_id) - 1);
}

class SkySkyBLECallback : public NimBLEAdvertisedDeviceCallbacks {
    void onResult(NimBLEAdvertisedDevice* dev) override {
        g_engRawSeen++;
        {
            const uint8_t* a = dev->getAddress().getNative();
            if (a) {
                uint8_t m[6];
                bleAddrToMac(a, m);
                int vi = droneVendorIndex(m);
                if (vi >= 0 && !droneVendorDedup.check(m)) {
                    DetectionEvent evt = {};
                    fillDroneVendorEvt(&evt, m, dev->getRSSI(), vi);
                    pushDetection(&evt);
                    Serial.printf("[SKYSPY] vendor OUI drone %02x:%02x:%02x:%02x:%02x:%02x %s\n",
                                  m[0], m[1], m[2], m[3], m[4], m[5], DRONE_VENDOR_NAMES[vi]);
                }
            }
        }
        ODID_UAS_Data& UAS_data = *uasBle;
#ifdef OUISPY_NIMBLE2_API
        const std::vector<uint8_t>& _pl = dev->getPayload();
        int len = (int)_pl.size();
        const uint8_t* payload = _pl.data();
#else
        int len = dev->getPayloadLength();
        uint8_t* payload = dev->getPayload();
#endif
        if (!odidFromBleAdv(payload, len, &UAS_data)) return;

        const uint8_t* native = dev->getAddress().getNative();
        if (!native) return;
        uint8_t mac[6];
        bleAddrToMac(native, mac);

        const int bi = odidBasicIdIndex(&UAS_data);
        DroneData* d = nullptr;
        if (bi >= 0) {
            char uid[ODID_ID_SIZE + 1] = {0};
            strncpy(uid, (char*)UAS_data.BasicID[bi].UASID, ODID_ID_SIZE);
            d = findActiveDroneByUavId(uid);
            if (d != nullptr) {
                memcpy(d->mac, mac, 6);
            } else {
                d = findOrAllocDrone(mac);
                if (!d->active) {
                    memset(d, 0, sizeof(*d));
                    memcpy(d->mac, mac, 6);
                    d->active = true;
                }
            }
            g_lastBleDrone = d;
        } else {
            d = findActiveDroneByMac(mac);
            if (d == nullptr && g_lastBleDrone != nullptr && g_lastBleDrone->active) {
                d = g_lastBleDrone;
            }
        }
        if (d == nullptr) return;
        d->lastSeen = millis();
        d->rssi = dev->getRSSI();
        applyOdidData(d, UAS_data);

        pushDroneDetection(d, METHOD_ODID_BLE);

        Serial.printf("[SKYSPY] BLE drone: %s RSSI:%d alt:%dm\n",
                      d->uavId, d->rssi, d->altMsl);
    }
};

static SkySkyBLECallback bleCb;

static void IRAM_ATTR wifiCallback(void* buf, wifi_promiscuous_pkt_type_t type) {
    g_engRawSeen++;
    if (type != WIFI_PKT_MGMT) return;
    ODID_UAS_Data& UAS_data = *uasWifi;

    wifi_promiscuous_pkt_t* pkt = (wifi_promiscuous_pkt_t*)buf;
    uint8_t* payload = pkt->payload;
    int length = (int)pkt->rx_ctrl.sig_len - 4;
    if (length < 24) return;

    {
        int vi = droneVendorIndex(&payload[10]);
        if (vi >= 0 && !droneVendorDedupISR.check(&payload[10])) {
            DetectionEvent evt = {};
            fillDroneVendorEvt(&evt, &payload[10], pkt->rx_ctrl.rssi, vi);
            evt.channel = pkt->rx_ctrl.channel;
            pushDetectionFromISR(&evt);
        }
    }

    // NAN Action Frame
    static const uint8_t nanDest[6] = {0x51, 0x6f, 0x9a, 0x01, 0x00, 0x00};
    if (memcmp(nanDest, &payload[4], 6) == 0) {
        char nanMac[6] = {0};
        if (odid_wifi_receive_message_pack_nan_action_frame(&UAS_data, nanMac, payload, length) == 0) {
            if (!odidIsPlausible(&UAS_data)) return;
            DroneData* d = findOrAllocDrone(&payload[10]);
            if (!d->active) {
                memset(d, 0, sizeof(*d));
                memcpy(d->mac, &payload[10], 6);
                d->active = true;
            }
            d->rssi = pkt->rx_ctrl.rssi;
            d->lastSeen = millis();
            applyOdidData(d, UAS_data);
            pushDroneDetection(d, METHOD_ODID_NAN);
        }
        return;
    }

    // Beacon frame with vendor-specific ODID element
    {
        const int r = odidFromBeacon(payload, length, &UAS_data);
        if (r == 0) return;
        if (r == 1) {
            if (!odidIsPlausible(&UAS_data)) return;
            DroneData* d = findOrAllocDrone(&payload[10]);
            if (!d->active) {
                memset(d, 0, sizeof(*d));
                memcpy(d->mac, &payload[10], 6);
                d->active = true;
            }
            d->rssi = pkt->rx_ctrl.rssi;
            d->lastSeen = millis();
            applyOdidData(d, UAS_data);
            pushDroneDetection(d, METHOD_ODID_BEACON);
            return;
        }
    }
}

static void skyspyInit(void) {
#if defined(OUISPY_XIAO_C5) || defined(OUISPY_TDONGLE_C5)
    if (!drones) drones = skyspyPsramCalloc<DroneData>(MAX_UAVS);
    if (!uasBle) uasBle = skyspyPsramCalloc<ODID_UAS_Data>(1);
    if (!uasWifi) uasWifi = skyspyPsramCalloc<ODID_UAS_Data>(1);
    if (!drones || !uasBle || !uasWifi) {
        Serial.println("[SKYSPY] table alloc failed");
        return;
    }
#endif
    memset(drones, 0, sizeof(DroneData) * MAX_UAVS);
    g_lastBleDrone = nullptr;
    bleScan = NimBLEDevice::getScan();
    bleScan->setActiveScan(bleCoexActiveScanAllowed());
    bleScan->setInterval(100);
    bleScan->setWindow(99);
    bleScan->setDuplicateFilter(false);
    bleScan->setMaxResults(0);
    Serial.println("[SKYSPY] Initialized");
}

static void skyspyStart(void) {
    if (!drones || !uasBle || !uasWifi) {
        Serial.println("[SKYSPY] not started, no drone table");
        return;
    }
    bool wantWifi = (skyspyRadioMask & 0x01) != 0;
    bool wantBle  = (skyspyRadioMask & 0x02) != 0;
    if (wantWifi) {
#ifndef OUISPY_NIMBLE2
        if (!meshIsEnabled()) {
            WiFi.mode(WIFI_STA);
        }
#endif
        wifiSnifferApplyPs();
        wifiApplyRegdomain();
        wifiCoexRegister(wifiCallback, WIFI_PROMIS_FILTER_MASK_MGMT);
        esp_wifi_set_channel(SKYSPY_WIFI_CH, WIFI_SECOND_CHAN_NONE);
    }
    if (wantBle) {
        bleCoexRegister(&bleCb, true);
    }

    scanning = true;
    lastScanStart = 0;
    Serial.printf("[SKYSPY] Started (radio=0x%02X %s%s)\n",
                  skyspyRadioMask, wantBle ? "BLE " : "", wantWifi ? "WiFi" : "");
}

static void skyspyStop(void) {
    bleCoexUnregister(&bleCb);
    if (bleScan) bleScanStop(false);
    wifiCoexUnregister(wifiCallback);
    if (meshIsEnabled()) {
        esp_wifi_set_channel(meshChannel(), WIFI_SECOND_CHAN_NONE);
    }
    scanning = false;
    Serial.println("[SKYSPY] Stopped");
}

static void skyspyScanComplete(NimBLEScanResults results) { (void)results; }

static void skyspyLoop(void) {
    if (meshIsEnabled() && meshInMeshWindow()) return;
    if (!scanning) return;

    if ((skyspyRadioMask & 0x01) && wifiCoexShouldHop(ENGINE_SKYSPY)) {
#ifdef OUISPY_DUAL_BAND
        if (millis() - skyspyDualHop >= 50) {
            int g = 0;
            do {
                skyspyDualIdx = (skyspyDualIdx + 1) % (uint8_t)sizeof(SKYSPY_DUAL_CH);
            } while (!wifiChanEnabled(SKYSPY_DUAL_CH[skyspyDualIdx]) &&
                     ++g < (int)sizeof(SKYSPY_DUAL_CH));
            esp_wifi_set_channel(SKYSPY_DUAL_CH[skyspyDualIdx], WIFI_SECOND_CHAN_NONE);
            skyspyDualHop = millis();
        }
#else
        uint8_t pri = 0;
        wifi_second_chan_t sec = WIFI_SECOND_CHAN_NONE;
        if (esp_wifi_get_channel(&pri, &sec) == ESP_OK && pri != SKYSPY_WIFI_CH) {
            esp_wifi_set_channel(SKYSPY_WIFI_CH, WIFI_SECOND_CHAN_NONE);
        }
#endif
    }

    if ((skyspyRadioMask & 0x02) &&
        engineGetState(ENGINE_WARDRIVE) == ESTATE_DISABLED) {
        bleCoexEnsureScanning();
    }

    // Expire old drones (30s timeout)
    for (int i = 0; i < MAX_UAVS; i++) {
        if (drones[i].active && millis() - drones[i].lastSeen > 30000) {
            drones[i].active = false;
            if (&drones[i] == g_lastBleDrone) g_lastBleDrone = nullptr;
        }
    }
}

static void skyspyConfig(const uint8_t* payload, uint8_t len) {
    if (len < 1) return;
    const char* self = meshGetLocalNodeId();
    if (!cfgTgtStrip(&payload, &len, self)) return;
    if (len < 1) return;
    uint8_t mask = payload[0] & 0x03;
    if (mask == 0) mask = 0x03;
    uint8_t prev = skyspyRadioMask;
    skyspyRadioMask = mask;
    Serial.printf("[SKYSPY] Config radio mask=0x%02x\n", skyspyRadioMask);
    if (scanning && mask != prev) {
        Serial.printf("[SKYSPY] radio 0x%02x->0x%02x while running — restart\n", prev, mask);
        skyspyStop();
        skyspyStart();
    }
}

const EngineCallbacks skyspyCallbacks = {
    .init   = skyspyInit,
    .start  = skyspyStart,
    .stop   = skyspyStop,
    .loop   = skyspyLoop,
    .config = skyspyConfig,
    .name   = "Sky Spy"
};

#ifdef OUISPY_PORT_SELFTEST
int skyspyPortSelfTest(void) {
    int fail = 0;
    auto check = [&](const char* n, bool ok) {
        Serial.printf("[PST] skyspy.%s %s\n", n, ok ? "PASS" : "FAIL");
        if (!ok) fail++;
    };
    const uint8_t skydio[6] = {0x38, 0x1D, 0x14, 0x01, 0x02, 0x03};
    const uint8_t la[6] = {0x3A, 0x1D, 0x14, 0x01, 0x02, 0x03};
    check("skydio_oui", droneVendorIndex(skydio) == 0);
    check("locally_administered_ignored", droneVendorIndex(la) < 0);
    DetectionEvent e = {};
    fillDroneVendorEvt(&e, skydio, -55, 0);
    check("vendor_event_method_3", e.engine_id == ENGINE_SKYSPY && e.method == METHOD_ODID_VENDOR &&
                                   strncmp(e.ext.odid.self_id, "Skydio", 6) == 0);
    return fail;
}
#endif
