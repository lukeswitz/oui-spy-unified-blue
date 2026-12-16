// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#ifndef HW_GPS_FIX_H
#define HW_GPS_FIX_H

#include <TinyGPS++.h>
#include "gps_data.h"

static inline bool hwGpsTakeFix(TinyGPSPlus& gps, int64_t nowMs, GpsData* out) {
    if (!(gps.location.isUpdated() && gps.location.isValid() &&
          !(gps.hdop.isValid() && gps.hdop.hdop() > 20.0))) return false;
    GpsData g = {};
    g.latitude  = gps.location.lat();
    g.longitude = gps.location.lng();
    g.altitude  = gps.altitude.isValid() ? (float)gps.altitude.meters() : 0.0f;
    g.speed     = gps.speed.isValid()    ? (float)gps.speed.mps()        : 0.0f;
    g.heading   = gps.course.isValid()   ? (float)gps.course.deg()        : 0.0f;
    g.accuracy  = gps.hdop.isValid()     ? (float)(gps.hdop.hdop() * 5.0) : 0.0f;
    g.satellite_count = gps.satellites.isValid() ? (uint8_t)gps.satellites.value() : 0;
    g.timestamp_ms = nowMs;
    *out = g;
    return true;
}

#endif
