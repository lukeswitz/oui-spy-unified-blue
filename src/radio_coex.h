// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#pragma once
#include <stdint.h>
#include "esp_wifi.h"
#include "esp_attr.h"

#ifdef CONFIG_IDF_TARGET_ESP32
#define WIFI_RX_ATTR
#else
#define WIFI_RX_ATTR IRAM_ATTR
#endif

typedef void (*WifiRxParser)(void* buf, wifi_promiscuous_pkt_type_t type);

void wifiCoexRegister(WifiRxParser parser, uint32_t filterMask);
void wifiCoexUnregister(WifiRxParser parser);
#ifdef OUISPY_NIMBLE2
void c5WifiInitNetif(void);
void c5WifiUp(void);
#if CONFIG_IDF_TARGET_ESP32C5
void c5PsramInit(void);
#endif
#endif
void wifiNoteStartedOutsideArduino(void);
bool wifiStaModeOn(void);
bool wifiCoexActive(void);
void wifiCoexPause(void);
void wifiCoexResume(void);
bool wifiCoexReassert(WifiRxParser owner);
bool wifiCoexCycleRadio(WifiRxParser owner, uint8_t channel);
bool wifiRadioExternallyOwned(void);
bool wifiCoexShouldHop(int engineId);

void wifiSnifferApplyPs(void);
void wifiSetActiveProbe(bool on);
bool wifiActiveProbeAllowed(void);

#define WIFI_BAND_24 0x01
#define WIFI_BAND_5  0x02

void    wifiSetBandMask(uint8_t mask);
uint8_t wifiGetBandMask(void);
bool    wifiChanEnabled(uint8_t ch);
void    wifiApplyRegdomain(void);
