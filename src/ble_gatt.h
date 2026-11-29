// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#ifndef BLE_GATT_H
#define BLE_GATT_H

#include "protocol.h"

// Initialize NimBLE and start advertising
void bleGattInit(void);

// Send a detection event as a BLE notification
void bleGattNotifyDetection(const DetectionEvent* evt);

// Send foxhunter RSSI as a BLE notification
void bleGattNotifyFoxhunterRssi(int8_t rssi, uint16_t intervalMs);

// Send engine state update notification
void bleGattNotifyEngineState(void);

// Check if a phone is connected
bool bleGattIsConnected(void);

void bleGattUsbLinkChanged(bool up);

bool bleGattOfflineScanEnabled(void);
void offlineScanEnabledSetFromPref(bool v);

#ifdef OUISPY_ENGINE_DIAG
void bleGattDebugForcePhone(bool on);
#endif

// Manager: re-slice wardrive channel ranges when the live-node set changes
void bleGattMaybeResliceWardrive(void);

// Manager: re-send desired engines to any node whose reported mask lacks them
void bleGattReconcileEngines(void);
void bleGattMgrSyncNodeEngineState(uint8_t nodeReportedMask);
void bleGattMgrPersistOfflineTick(void);
void bleGattMgrRestoreOffline(void);
#ifdef OUISPY_MGR_DET_TEST
void bleGattMgrCommandDetectorTest(void);
#endif
#ifdef OUISPY_WD_CYCLE_TEST
void bleGattWdCycleTick(void);
#endif

// Apply device-wide config (callable from BLE write or relayed mesh packet)
#define RADIO_POL_ACTIVE_PROBE 0x01
#define RADIO_POL_PASSIVE_BLE  0x02
void radioPolicyApply(uint8_t policy);
void hardwareConfigApply(const uint8_t* data, size_t len);
void alertConfigApply(const uint8_t* data, size_t len);
void autoPcapConfigApply(const uint8_t* data, size_t len);
void foxhunterConfigApply(const uint8_t* data, size_t len);

// Manager: periodically re-broadcast cached device-wide config to all nodes
void bleGattRebroadcastConfigs(void);
#if defined(OUISPY_STOP_SELFTEST) || defined(OUISPY_ENGSTRESS)
void mgrDebugSetCommanded(uint8_t mask);
#endif
#ifdef OUISPY_WIGLE_OFFLINE_SELFTEST
void bleGattWigleOfflineSelfTest(void);
#endif
#ifdef OUISPY_SPOOL_E2E
void bleGattSpoolE2EStart(void);
#endif
#ifdef OUISPY_E2E_SMOKETEST
void bleGattE2ESmokeStart(void);
#endif
void bleGattNodeGraceTick(void);
void bleGattSecurityTick(void);
#ifdef OUISPY_PORT_SELFTEST
int bleGattPortSelfTest(void);
#endif

// Send mesh status notification
void bleGattNotifyMeshStatus(void);
#ifdef OUISPY_ROLE_MANAGER
void bleGattMgrDetPushTick(void);
void bleGattNotifyNodeFilters(const char* id, uint8_t seq, uint8_t page, uint8_t pages, const uint8_t* data, uint8_t len);
#endif

void bleGattNotifyPcapStats(void);
void bleGattNotifyFpvState(void);
void bleGattStreamPcapBytes(const uint8_t* buf, size_t len);
void bleGattDispatchMeshNotify(uint8_t kind, const char source_node_id[5],
                               uint16_t seq, const uint8_t* payload, uint8_t len);
void bleGattStartFleetProgress(void);
void bleGattReportDeviceModel(const uint8_t mac[6], const char* model);
void bleGattSpoolFlushPump(void);

#ifdef OUISPY_NETCOUNT
void bleGattNetcountDrive(void);
#endif

#endif // BLE_GATT_H
