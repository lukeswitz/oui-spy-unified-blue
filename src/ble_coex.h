// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#pragma once
#include <NimBLEDevice.h>

void bleCoexRegister(NimBLEAdvertisedDeviceCallbacks* cb, bool activeScan);
void bleCoexUnregister(NimBLEAdvertisedDeviceCallbacks* cb);
NimBLEScan* bleCoexScan(void);
bool bleCoexActive(void);
void bleCoexEnsureScanning(void);
void bleCoexPauseForMesh(void);
void bleCoexSetPassiveOnly(bool passive);
bool bleCoexActiveScanAllowed(void);
void bleScanStop(bool clearResults);
void bleCoexHoldScans(bool hold);
bool bleCoexScansHeld(void);
