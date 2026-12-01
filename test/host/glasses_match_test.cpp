// Copyright (c) 2026 Luke Switzer
// SPDX-License-Identifier: MIT
#include <cstdio>
#include <cstring>
#include <initializer_list>
#include "../../src/engines/glasses_match.h"

static int failures = 0;

#define CHECK(cond)                                                                 \
    do {                                                                            \
        if (!(cond)) {                                                              \
            std::printf("FAIL %s:%d %s\n", __FILE__, __LINE__, #cond);              \
            failures++;                                                             \
        }                                                                           \
    } while (0)

static const uint8_t RANDOM_MAC[6] = {0x5A, 0x00, 0x00, 0x00, 0x00, 0x01};
static const uint8_t META_PLATFORMS_MAC[6] = {0xB4, 0x17, 0xA8, 0x00, 0x00, 0x01};
static const uint8_t LUXOTTICA_MAC[6] = {0x98, 0x59, 0x49, 0x00, 0x00, 0x01};

int main() {
    const uint8_t questMfg[] = {0x8E, 0x05, 0x01, 0x02, 0x03, 0x04};
    GlassesEvidence e = glassesEvaluate(RANDOM_MAC, questMfg, sizeof(questMfg), "Quest 3");
    glassesAddId(e, 0xFD5F);
    CHECK(glassesVerdict(e) == GLASSES_META_DEVICE);

    for (uint16_t id : {0xFD5F, 0xFEB7, 0xFEB8}) {
        e = glassesEvaluate(RANDOM_MAC, nullptr, 0, nullptr);
        glassesAddId(e, id);
        CHECK(glassesVerdict(e) == GLASSES_META_DEVICE);
    }
    const uint8_t metaMfg[] = {0xAB, 0x01, 0x10, 0x20};
    e = glassesEvaluate(RANDOM_MAC, metaMfg, sizeof(metaMfg), nullptr);
    CHECK(glassesVerdict(e) == GLASSES_META_DEVICE);

    e = glassesEvaluate(META_PLATFORMS_MAC, nullptr, 0, nullptr);
    CHECK(glassesVerdict(e) == GLASSES_NONE);

    const uint8_t appleMfg[] = {0x4C, 0x00, 0x10, 0x05};
    e = glassesEvaluate(RANDOM_MAC, appleMfg, sizeof(appleMfg), nullptr);
    glassesAddId(e, 0xFEB8);
    CHECK(glassesVerdict(e) == GLASSES_NONE);
    e = glassesEvaluate(RANDOM_MAC, nullptr, 0, nullptr);
    glassesAddId(e, 0xFD5F);
    glassesAddId(e, 0xFD5A);
    CHECK(glassesVerdict(e) == GLASSES_NONE);

    const uint8_t rbMfg[] = {0x8E, 0x05, 'M', 'E', 'T', 'A', '_', 'R', 'B', '_', 'G', 'L', 'A', 'S', 'S'};
    e = glassesEvaluate(RANDOM_MAC, rbMfg, sizeof(rbMfg), nullptr);
    CHECK(glassesVerdict(e) == GLASSES_SPECIFIC && e.metaFingerprint && e.metaId);

    const uint8_t rbMfgOffset[] = {0xAB, 0x01, 0x00, 0x07, 'M', 'E', 'T', 'A', '_', 'R', 'B', '_', 'G', 'L', 'A', 'S', 'S', 0x01};
    e = glassesEvaluate(RANDOM_MAC, rbMfgOffset, sizeof(rbMfgOffset), nullptr);
    CHECK(glassesVerdict(e) == GLASSES_SPECIFIC);

    const uint8_t otherCidTag[] = {0x59, 0x00, 'M', 'E', 'T', 'A', '_', 'R', 'B', '_', 'G', 'L', 'A', 'S', 'S'};
    e = glassesEvaluate(RANDOM_MAC, otherCidTag, sizeof(otherCidTag), nullptr);
    CHECK(glassesVerdict(e) == GLASSES_NONE);

    const uint8_t truncated[] = {0x8E, 0x05, 'M', 'E', 'T', 'A', '_', 'R', 'B', '_', 'G', 'L', 'A', 'S'};
    e = glassesEvaluate(RANDOM_MAC, truncated, sizeof(truncated), nullptr);
    CHECK(glassesVerdict(e) == GLASSES_META_DEVICE);

    const uint8_t luxMfg[] = {0x53, 0x0D, 0x00};
    e = glassesEvaluate(RANDOM_MAC, luxMfg, sizeof(luxMfg), nullptr);
    CHECK(glassesVerdict(e) == GLASSES_SPECIFIC && e.luxotticaCid);

    e = glassesEvaluate(RANDOM_MAC, nullptr, 0, "Ray-Ban Meta 0A1B");
    CHECK(glassesVerdict(e) == GLASSES_SPECIFIC);
    e = glassesEvaluate(RANDOM_MAC, nullptr, 0, "Oakley Meta HSTN");
    CHECK(glassesVerdict(e) == GLASSES_SPECIFIC);
    e = glassesEvaluate(RANDOM_MAC, nullptr, 0, "Oakley Speaker");
    CHECK(glassesVerdict(e) == GLASSES_NONE);

    e = glassesEvaluate(LUXOTTICA_MAC, nullptr, 0, nullptr);
    CHECK(glassesVerdict(e) == GLASSES_SPECIFIC && glassesSpecificCount(e) == 1);

    if (failures) {
        std::printf("glasses_match: %d failures\n", failures);
        return 1;
    }
    std::printf("glasses_match: ok\n");
    return 0;
}
