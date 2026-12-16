// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT

#ifndef MESH_ID_H
#define MESH_ID_H

#include <stdint.h>
#include <stdbool.h>

#define MESH_NODE_ID_LEN     5

static inline bool meshIdToBytes(const char* id, uint8_t out[2]) {
    for (int i = 0; i < 2; i++) {
        int v = 0;
        for (int j = 0; j < 2; j++) {
            char c = id[i * 2 + j];
            int d = (c >= '0' && c <= '9') ? c - '0'
                  : (c >= 'A' && c <= 'F') ? c - 'A' + 10
                  : (c >= 'a' && c <= 'f') ? c - 'a' + 10 : -1;
            if (d < 0) return false;
            v = (v << 4) | d;
        }
        out[i] = (uint8_t)v;
    }
    return true;
}

#endif
