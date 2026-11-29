// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#ifndef ENGINE_APPLE_MODEL_H
#define ENGINE_APPLE_MODEL_H

#include <stdint.h>

#define APPLE_MODEL_MAX 24

class NimBLEAdvertisedDevice;

void appleModelConsider(const NimBLEAdvertisedDevice* dev, const uint8_t mac[6]);

#endif
