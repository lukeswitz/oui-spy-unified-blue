// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#ifndef GPS_DATA_H
#define GPS_DATA_H

#include <stdint.h>

typedef struct __attribute__((packed)) {
    double   latitude;
    double   longitude;
    float    altitude;
    float    speed;
    float    heading;
    float    accuracy;
    uint8_t  satellite_count;
    int64_t  timestamp_ms;
} GpsData;

#endif
