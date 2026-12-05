// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT
#pragma once

#include <stddef.h>
#include <stdint.h>
#include <string.h>

static inline uint8_t nameCharClass(uint8_t c) {
    if (c >= '0' && c <= '9') return 1;
    if ((c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c >= 0x80) return 2;
    return 0;
}

static inline bool nameGlued(uint8_t a, uint8_t b) {
    uint8_t ca = nameCharClass(a);
    return ca != 0 && ca == nameCharClass(b);
}

static inline uint8_t nameLowerAscii(uint8_t c) { return (c >= 'A' && c <= 'Z') ? (uint8_t)(c + 32) : c; }

static inline bool nameTokenAt(const uint8_t* s, size_t sl, size_t at, const uint8_t* pat, size_t pl) {
    if (at + pl > sl) return false;
    for (size_t k = 0; k < pl; k++) {
        if (nameLowerAscii(s[at + k]) != nameLowerAscii(pat[k])) return false;
    }
    if (at > 0 && nameGlued(pat[0], s[at - 1])) return false;
    if (at + pl < sl && nameGlued(pat[pl - 1], s[at + pl])) return false;
    return true;
}

static inline bool nameHasWordCi(const uint8_t* s, size_t sl, const uint8_t* pat, size_t pl) {
    if (pl == 0 || pl > sl) return false;
    for (size_t i = 0; i + pl <= sl; i++) {
        if (nameTokenAt(s, sl, i, pat, pl)) return true;
    }
    return false;
}

static inline bool nameHasWordCi(const char* s, const char* pat) {
    if (!s || !pat) return false;
    return nameHasWordCi((const uint8_t*)s, strlen(s), (const uint8_t*)pat, strlen(pat));
}
