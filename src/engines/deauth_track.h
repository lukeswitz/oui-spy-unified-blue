// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT
#pragma once

#include <stdint.h>
#include <string.h>

#define DEAUTH_FC1_RETRY     0x08
#define DEAUTH_FC1_PROTECTED 0x40

static const int DEAUTH_SENDER_SLOTS = 8;
static const uint16_t DEAUTH_BURST_FRAMES = 10;
static const uint16_t DEAUTH_SUSTAIN_VISITS = 3;
static const uint16_t DEAUTH_MIN_REPEATS = 3;
static const uint32_t DEAUTH_ALERT_COOLDOWN_MS = 10000;
static const uint32_t DEAUTH_FIXED_GAP_MS = 1000;

struct DeauthSender {
    uint8_t mac[6];
    uint8_t lastDst[6];
    bool used;
    bool hasDst;
    uint16_t frames;
    uint16_t visitFrames;
    uint16_t visits;
    uint16_t repeats;
    uint32_t streakStart;
    uint32_t lastFrame;
    uint32_t visitStart;
    uint32_t visitSeq;
    uint32_t lastAlert;
};

static inline uint32_t deauthStreakGapMs(bool hopping, int channels, uint32_t dwellMs) {
    return hopping ? (uint32_t)channels * dwellMs * 5 / 2 : DEAUTH_FIXED_GAP_MS;
}

static inline DeauthSender* deauthTrackFrame(DeauthSender* t, int n, const uint8_t* p, int len,
                                             uint32_t now, uint32_t hopSeq, uint32_t dwellMs,
                                             uint32_t gapMs) {
    if (len < 26) return nullptr;
    if (p[0] != 0xC0 && p[0] != 0xA0) return nullptr;
    if (p[1] & (DEAUTH_FC1_RETRY | DEAUTH_FC1_PROTECTED)) return nullptr;
    const uint8_t* dst = &p[4];
    const uint8_t* tx = &p[10];
    int slot = -1, victim = -1;
    for (int i = 0; i < n; i++) {
        if (t[i].used && memcmp(t[i].mac, tx, 6) == 0) { slot = i; break; }
        if (!t[i].used) { if (victim < 0 || t[victim].used) victim = i; }
        else if (victim < 0 || (t[victim].used && t[i].lastFrame < t[victim].lastFrame)) victim = i;
    }
    bool fresh = slot < 0;
    if (fresh) {
        slot = victim;
        memset(&t[slot], 0, sizeof(DeauthSender));
        memcpy(t[slot].mac, tx, 6);
        t[slot].used = true;
    }
    DeauthSender& s = t[slot];
    if (fresh || now - s.lastFrame > gapMs) {
        s.streakStart = now;
        s.frames = 0;
        s.repeats = 0;
        s.visits = 1;
        s.visitFrames = 0;
        s.visitSeq = hopSeq;
        s.visitStart = now;
        s.hasDst = false;
    } else if (hopSeq != s.visitSeq || now - s.visitStart >= dwellMs) {
        if (s.visits < 0xFFFF) s.visits++;
        s.visitSeq = hopSeq;
        s.visitStart = now;
        s.visitFrames = 0;
    }
    if (s.frames < 0xFFFF) s.frames++;
    if (s.visitFrames < 0xFFFF) s.visitFrames++;
    if (s.hasDst && memcmp(s.lastDst, dst, 6) == 0 && s.repeats < 0xFFFF) s.repeats++;
    memcpy(s.lastDst, dst, 6);
    s.hasDst = true;
    s.lastFrame = now;
    if (s.repeats < DEAUTH_MIN_REPEATS) return nullptr;
    if (s.visits < DEAUTH_SUSTAIN_VISITS && s.visitFrames < DEAUTH_BURST_FRAMES) return nullptr;
    if (s.lastAlert != 0 && now - s.lastAlert <= DEAUTH_ALERT_COOLDOWN_MS) return nullptr;
    s.lastAlert = now ? now : 1;
    return &s;
}

static inline char* deauthPutU32(char* o, const char* end, uint32_t v) {
    char tmp[10];
    int k = 0;
    do { tmp[k++] = (char)('0' + v % 10); v /= 10; } while (v && k < 10);
    while (k && o < end) *o++ = tmp[--k];
    return o;
}

static inline void deauthDescribe(const DeauthSender& s, uint32_t now, char* out, size_t cap) {
    if (cap == 0) return;
    char* o = out;
    const char* end = out + cap - 1;
    static const char a[] = " frames in ";
    o = deauthPutU32(o, end, s.frames);
    for (const char* c = a; *c && o < end; c++) *o++ = *c;
    uint32_t secs = (now - s.streakStart + 999) / 1000;
    o = deauthPutU32(o, end, secs ? secs : 1);
    if (o < end) *o++ = 's';
    *o = 0;
}
