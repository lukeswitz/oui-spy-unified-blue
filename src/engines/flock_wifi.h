// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#ifndef ENGINE_FLOCK_WIFI_H
#define ENGINE_FLOCK_WIFI_H
#include "engine_registry.h"
extern const EngineCallbacks flockWifiCallbacks;
void flockWifiSetRadioGate(bool on);
void flockWifiHostSuspend(bool suspend);
void flockSetExtendedOui(bool en);
bool flockGetExtendedOui(void);
#define FLOCK_OUI_ONLY_DEFAULT true
void flockSetAllowOuiOnly(bool on);
bool flockGetAllowOuiOnly(void);
void flockLoadPrefs(void);

#endif
