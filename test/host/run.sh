#!/usr/bin/env bash
# Copyright (c) 2026 Luke Switzer
# SPDX-License-Identifier: MIT

set -euo pipefail
cd "$(dirname "$0")/../.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
if [ -n "${DRONEID_REPO:-}" ]; then python3 -I test/host/gen_vectors.py "$DRONEID_REPO"; fi
clang -c -Itest/host/stub -Isrc -o "$out/odid.o" src/opendroneid.c
clang -c -Itest/host/stub -Isrc -o "$out/wifi.o" src/wifi.c
clang++ -std=c++17 -Isrc -Itest/host/stub -o "$out/odidtest" test/host/skyspy_odid_test.cpp "$out/odid.o" "$out/wifi.o"
"$out/odidtest"
clang++ -std=c++17 -Wall -Wextra -Isrc -o "$out/zb154test" test/host/ieee802154_test.cpp
"$out/zb154test"
clang++ -std=c++17 -Wall -Wextra -Isrc -o "$out/axeofftest" test/host/axeoff_match_test.cpp
"$out/axeofftest"
clang++ -std=c++17 -Wall -Wextra -Isrc -o "$out/blesnifftest" test/host/blesniff_frame_test.cpp
"$out/blesnifftest"
clang++ -std=c++17 -Wall -Wextra -Isrc -o "$out/meshchantest" test/host/mesh_chan_test.cpp
"$out/meshchantest"
clang++ -std=c++17 -Wall -Wextra -Isrc -o "$out/fpvtest" test/host/fpv_logic_test.cpp
"$out/fpvtest"
clang++ -std=c++17 -Wall -Wextra -Isrc -o "$out/deauthtest" test/host/deauth_track_test.cpp
"$out/deauthtest"
clang++ -std=c++17 -Wall -Wextra -Isrc -o "$out/glassestest" test/host/glasses_match_test.cpp
"$out/glassestest"
clang++ -std=c++17 -Wall -Wextra -Isrc -o "$out/gpstest" test/host/mesh_gps_test.cpp
"$out/gpstest"
tinygps="$(ls -d .pio/libdeps/*/TinyGPSPlus/src 2>/dev/null | head -n 1)"
if [ -z "$tinygps" ]; then echo "gps_nmea: TinyGPSPlus not found; run 'pio run -e v3_app_controlled' once" >&2; exit 1; fi
clang++ -std=c++17 -Wall -Wextra -Isrc -Itest/host/stub_gps -I"$tinygps" -o "$out/nmeatest" test/host/gps_nmea_test.cpp "$tinygps/TinyGPS++.cpp"
"$out/nmeatest"
