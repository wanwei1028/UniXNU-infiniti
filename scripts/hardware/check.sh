#!/usr/bin/env bash
# SPDX-License-Identifier: BSD-2-Clause-Patent
set -euo pipefail

tests=$(cd "$(dirname "$0")" && pwd)
device=$(cd "$tests/../.." && pwd)
soc=${1:-"$device/../UniXNU-sm8850-common"}
cc=${CC:-clang}
cxx=${CXX:-clang++}
out=$(mktemp -d "${TMPDIR:-/tmp}/infiniti-hardware.XXXXXXXX")
trap 'rm -rf -- "$out"' EXIT

common=(-O1 -Wall -Wextra -Werror -fsanitize=address,undefined -fno-sanitize-recover=all)
board=(-I"$device/package" -I"$device/package/sensors" -I"$tests/fixtures")

check_cpp() {
    local test=$1
    shift
    "$cxx" -std=c++17 -pthread "${common[@]}" "${board[@]}" "$tests/$test.cpp" "$@" -o "$out/$test"
    "$out/$test"
}

for test in \
    test-battery-guards test-board-thermal-trips test-cpu-demand test-cpu-dvfs \
    test-cpu-pdp test-infiniti-cadence test-infiniti-dpu-direct test-infiniti-gpu-busy \
    test-infiniti-llcc test-infiniti-mdp test-infiniti-refresh test-infiniti-rpmh-tcs \
    test-mini-clpc-trace test-panel-evidence test-perf-evidence test-perf-query test-perf-responses \
    test-plk110-cpu-observability test-scmi-ceiling test-subboard-thermal test-subboard-vadc \
    test-usb-power-policy test_cpu_counters test_cpu_load test_panel_dma_retry \
    test_panel_mdp_recovery test_sensor_sample_ring test_tsens; do
    check_cpp "$test"
done
CXX="$cxx" TMPDIR="$out" python3 "$tests/test-plk110-contact-replay.py"

if [ -d "$soc" ] || [ "$#" -gt 0 ]; then
    "$cc" -std=c11 "${common[@]}" -c "$soc/spmi/Sm8850SpmiV8.c" -o "$out/spmi.o"
    "$cc" -std=c11 "${common[@]}" -c "$soc/soccp/QcomSmp2p.c" -o "$out/smp2p.o"
    check_cpp test-subboard-lease -I"$soc/spmi"
    check_cpp test-subboard-spmi -I"$soc/spmi" "$out/spmi.o"
    check_cpp test_apss_see -I"$soc/soccp" "$out/smp2p.o"
    check_cpp test-infiniti-gpu-controller -I"$soc/gpu"
    check_cpp test-infiniti-gpu-diagnostics -I"$soc/gpu"
else
    printf '%s\n' 'Skipped 5 cross-repository checks. Pass the SM8850 source directory as the first argument.'
fi
