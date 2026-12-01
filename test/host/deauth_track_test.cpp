// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT
#include <cstdio>
#include <cstring>
#include <functional>
#include <vector>
#include "../../src/engines/deauth_track.h"

static int failures = 0;

#define CHECK(cond)                                                                 \
    do {                                                                            \
        if (!(cond)) {                                                              \
            std::printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #cond);              \
            failures++;                                                             \
        }                                                                           \
    } while (0)

static const uint32_t DWELL = 120;
static const uint8_t AP[6] = {0x02, 0x00, 0x00, 0x00, 0x00, 0x01};
static const uint8_t STA[6] = {0x02, 0x00, 0x00, 0x00, 0x00, 0x02};
static const uint8_t BCAST[6] = {0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF};

struct Frame {
    uint32_t t;
    uint8_t fc0;
    uint8_t fc1;
    uint16_t seq;
    uint8_t dst[6];
    uint8_t tx[6];
};

struct Hop {
    uint8_t channel;
    uint32_t dwellMs;
};

struct Radio {
    std::vector<Hop> schedule;
    uint8_t apChannel;
};

static Radio hopper(const std::vector<uint8_t>& chans, uint32_t dwell, uint8_t ap) {
    Radio r;
    for (uint8_t c : chans) r.schedule.push_back({c, dwell});
    r.apChannel = ap;
    return r;
}

struct Result {
    int alerts;
    uint32_t firstAlertMs;
    char desc[32];
};

static void add(std::vector<Frame>& v, uint32_t t, uint8_t fc0, const uint8_t* dst, const uint8_t* tx,
                uint8_t fc1 = 0, uint16_t seq = 0) {
    Frame f;
    f.t = t;
    f.fc0 = fc0;
    f.fc1 = fc1;
    f.seq = seq;
    std::memcpy(f.dst, dst, 6);
    std::memcpy(f.tx, tx, 6);
    v.push_back(f);
}

static Result run(const std::vector<Frame>& frames, const Radio& r) {
    DeauthSender slots[DEAUTH_SENDER_SLOTS];
    std::memset(slots, 0, sizeof(slots));
    Result res = {0, 0, {0}};
    DeauthHopClock clock = {};
    size_t slot = 0;
    uint32_t slotStart = 0;
    bool hopping = !r.schedule.empty();
    if (hopping) deauthHopEnter(clock, r.schedule[0].channel, 1);
    else deauthHopEnter(clock, r.apChannel, 1);
    for (const Frame& f : frames) {
        while (hopping && f.t >= slotStart + r.schedule[slot].dwellMs) {
            slotStart += r.schedule[slot].dwellMs;
            slot = (slot + 1) % r.schedule.size();
            deauthHopEnter(clock, r.schedule[slot].channel, slotStart + 1);
        }
        if (hopping && r.schedule[slot].channel != r.apChannel) continue;
        uint8_t p[26] = {0};
        p[0] = f.fc0;
        p[1] = f.fc1;
        p[22] = (uint8_t)(f.seq & 0xFF);
        p[23] = (uint8_t)(f.seq >> 8);
        std::memcpy(p + 4, f.dst, 6);
        std::memcpy(p + 10, f.tx, 6);
        std::memcpy(p + 16, AP, 6);
        p[24] = 7;
        DeauthSender* s = deauthTrackFrame(slots, DEAUTH_SENDER_SLOTS, p, 26, f.t + 1, clock.seq, DWELL,
                                           deauthStreakGapMs(clock));
        if (s) {
            if (res.alerts == 0) {
                res.firstAlertMs = f.t;
                deauthDescribe(*s, f.t + 1, res.desc, sizeof(res.desc));
            }
            res.alerts++;
        }
    }
    return res;
}

static std::vector<Frame> deautherApTarget(uint32_t periodMs, uint32_t durMs) {
    std::vector<Frame> v;
    for (uint32_t t = 0; t < durMs; t += periodMs) {
        add(v, t, 0xC0, BCAST, AP);
        add(v, t, 0xA0, BCAST, AP);
    }
    return v;
}

static std::vector<Frame> deautherStationTarget(uint32_t periodMs, uint32_t durMs) {
    std::vector<Frame> v;
    for (uint32_t t = 0; t < durMs; t += periodMs) {
        add(v, t, 0xC0, STA, AP);
        add(v, t, 0xA0, STA, AP);
        add(v, t, 0xC0, AP, STA);
        add(v, t, 0xA0, AP, STA);
    }
    return v;
}

static std::vector<Frame> aireplayBroadcast(uint32_t durMs) {
    std::vector<Frame> v;
    uint32_t t = 0;
    while (t < durMs) {
        t += 180;
        for (int i = 0; i < 128 && t < durMs; i++) {
            add(v, t, 0xC0, BCAST, AP);
            t += 2;
        }
    }
    return v;
}

static std::vector<Frame> aireplayDirected(uint32_t durMs) {
    std::vector<Frame> v;
    uint32_t t = 0;
    while (t < durMs) {
        t += 180;
        for (int i = 0; i < 64 && t < durMs; i++) {
            add(v, t, 0xC0, STA, AP);
            t += 2;
            add(v, t, 0xC0, AP, STA);
            t += 3;
        }
    }
    return v;
}

static std::vector<Frame> aireplayDirectedOnce() {
    std::vector<Frame> v;
    uint32_t t = 180;
    for (int i = 0; i < 64; i++) {
        add(v, t, 0xC0, STA, AP);
        t += 2;
        add(v, t, 0xC0, AP, STA);
        t += 3;
    }
    return v;
}

static std::vector<Frame> apMassKick(uint32_t durMs) {
    std::vector<Frame> v;
    for (uint32_t t = 0; t < durMs; t += 10000) {
        for (uint8_t c = 0; c < 12; c++) {
            uint8_t sta[6] = {0x02, 0x00, 0x00, 0x00, 0x01, c};
            add(v, t + c * 2, 0xC0, sta, AP);
        }
    }
    return v;
}

static std::vector<Frame> retriedKicks(uint32_t durMs) {
    std::vector<Frame> v;
    for (uint32_t t = 0; t < durMs; t += 5000) {
        add(v, t, 0xC0, STA, AP);
        for (int i = 1; i <= 7; i++) add(v, t + i * 3, 0xC0, STA, AP, DEAUTH_FC1_RETRY);
    }
    return v;
}

static std::vector<Frame> protectedFlood(uint32_t durMs) {
    std::vector<Frame> v;
    for (uint32_t t = 0; t < durMs; t += 50) {
        add(v, t, 0xC0, STA, AP, DEAUTH_FC1_PROTECTED);
        add(v, t, 0xA0, STA, AP, DEAUTH_FC1_PROTECTED);
    }
    return v;
}

static std::vector<Frame> wrongPassword(uint32_t intervalMs, uint32_t durMs) {
    std::vector<Frame> v;
    for (uint32_t t = 0; t < durMs; t += intervalMs) add(v, t, 0xC0, STA, AP);
    return v;
}

static std::vector<Frame> retryFlaggedFlood(uint32_t durMs) {
    std::vector<Frame> v;
    uint16_t seq = 0;
    for (uint32_t t = 0; t < durMs; t += 50) {
        add(v, t, 0xC0, STA, AP, DEAUTH_FC1_RETRY, (uint16_t)(seq++ << 4));
    }
    return v;
}

static std::vector<Frame> rotatingTargets(uint32_t durMs) {
    std::vector<Frame> v;
    uint8_t k = 0;
    for (uint32_t t = 0; t < durMs; t += 25) {
        uint8_t sta[6] = {0x02, 0x00, 0x00, 0x00, 0x02, (uint8_t)(k++ % 6)};
        add(v, t, 0xC0, sta, AP);
    }
    return v;
}

static const std::vector<uint8_t> CH24 = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14};
static const std::vector<uint8_t> CH_DUAL = {1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14,
                                             36, 40, 44, 48, 149, 153, 157, 161, 165};

static Radio wardrive24(uint8_t ap) {
    Radio r;
    for (uint8_t c : CH24) r.schedule.push_back({c, (c == 1 || c == 6 || c == 11) ? 300u : 110u});
    r.apChannel = ap;
    return r;
}

static const Radio S3 = hopper(CH24, DWELL, 6);
static const Radio C5 = hopper(CH_DUAL, DWELL, 40);
static const Radio WD_PRI = wardrive24(6);
static const Radio WD_NORM = wardrive24(3);
static const Radio FIXED = {{}, 6};

static void expectAlert(const char* name, const std::vector<Frame>& f, const Radio& r, const char* radio) {
    Result res = run(f, r);
    std::printf("%-34s %-6s alerts=%-3d first=%6ums desc=\"%s\"\n", name, radio, res.alerts,
                (unsigned)res.firstAlertMs, res.desc);
    if (res.alerts == 0) std::printf("FAIL no alert: %s %s\n", name, radio);
    CHECK(res.alerts > 0);
}

static void expectQuiet(const char* name, const std::vector<Frame>& f, const Radio& r, const char* radio) {
    Result res = run(f, r);
    std::printf("%-34s %-6s alerts=%-3d\n", name, radio, res.alerts);
    if (res.alerts != 0) std::printf("FAIL false alert: %s %s\n", name, radio);
    CHECK(res.alerts == 0);
}

int main() {
    const uint32_t MIN = 60000;
    const Radio radios[] = {S3, C5, WD_PRI, WD_NORM, FIXED};
    const char* names[] = {"S3hop", "C5hop", "wd-ch6", "wd-ch3", "fixed"};
    for (int i = 0; i < 5; i++) {
        const Radio& r = radios[i];
        expectAlert("deauther AP target 20/s", deautherApTarget(100, MIN), r, names[i]);
        expectAlert("deauther AP target 10/s", deautherApTarget(200, MIN), r, names[i]);
        expectAlert("deauther station target", deautherStationTarget(50, MIN), r, names[i]);
        expectAlert("aireplay -0 0 broadcast", aireplayBroadcast(MIN), r, names[i]);
        expectAlert("aireplay -0 0 -c directed", aireplayDirected(MIN), r, names[i]);
        expectQuiet("AP kicks 12 clients every 10s", apMassKick(10 * MIN), r, names[i]);
        expectQuiet("AP kick with 7 retries every 5s", retriedKicks(10 * MIN), r, names[i]);
        expectQuiet("PMF protected deauths 40/s", protectedFlood(MIN), r, names[i]);
        expectQuiet("wrong password kick every 3s", wrongPassword(3000, 10 * MIN), r, names[i]);
        expectQuiet("wrong password kick every 1.5s", wrongPassword(1500, 10 * MIN), r, names[i]);
        expectAlert("retry bit forged on every frame", retryFlaggedFlood(MIN), r, names[i]);
        expectAlert("flood rotating over 6 clients", rotatingTargets(MIN), r, names[i]);
    }
    expectAlert("aireplay -0 1 -c single burst", aireplayDirectedOnce(), FIXED, "fixed");

    DeauthSender s = {};
    s.frames = 34;
    s.streakStart = 1000;
    char d[32];
    deauthDescribe(s, 6500, d, sizeof(d));
    CHECK(std::strcmp(d, "34 frames in 6s") == 0);
    deauthDescribe(s, 1000, d, 8);
    CHECK(std::strcmp(d, "34 fram") == 0);

    uint8_t shortFrame[26] = {0xC0};
    DeauthSender slots[DEAUTH_SENDER_SLOTS] = {};
    CHECK(deauthTrackFrame(slots, DEAUTH_SENDER_SLOTS, shortFrame, 25, 1, 0, DWELL, 1000) == nullptr);

    if (failures) {
        std::printf("deauth_track: %d failures\n", failures);
        return 1;
    }
    std::printf("deauth_track: ok\n");
    return 0;
}
