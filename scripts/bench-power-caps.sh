#!/usr/bin/env bash
# Find the sustained package power limit (PL1) this chassis can actually cool.
#
# The firmware allows far more sustained power than the heatsink removes, so
# long builds sit at 100 C and lose their time to thermal throttling. This
# script runs the same all-core load under several caps and reports speed,
# real watts, peak temperature and throttled time for each, so the cap can be
# chosen from numbers. Nothing is permanent: the limits that were in place at
# the start are written back on exit, including on Ctrl+C.
#
#   sudo bash scripts/bench-power-caps.sh                 # current, 28, 22, 18, 15 W
#   sudo bash scripts/bench-power-caps.sh current 25 20   # pick the caps
#
# "current" measures without touching anything and is the baseline.
#
# Tuning through the environment:
#   PASSES=9      7z benchmark passes per cap (about 10 s each). Keep the load
#                 well above 30 s: the first ~28 s run at the burst limit (PL2),
#                 which this script leaves alone.
#   COOL_TO=60    start each row once the package is at or below this, in C
#   COOL_MAX=150  ...or after this many seconds, whichever comes first
#
# Takes about 4 minutes per cap. Close heavy programs first (builds, tests,
# containers): anything else using the CPU spoils the comparison.
#
# Needs: 7z (package 7zip). Needs root to read the energy counter and to write
# the limits.
set -euo pipefail

PASSES="${PASSES:-9}"
COOL_TO="${COOL_TO:-60}"
COOL_MAX="${COOL_MAX:-150}"
RAPL="${RAPL:-/sys/class/powercap}"
if [ "$#" -gt 0 ]; then caps=("$@"); else caps=(current 28 22 18 15); fi

command -v 7z >/dev/null || { echo "ERROR: 7z not found (package 7zip)."; exit 1; }
for c in "${caps[@]}"; do
    [[ "$c" == current || "$c" =~ ^[0-9]+$ ]] ||
        { echo "ERROR: '$c' is not a cap. Use whole watts or 'current'."; exit 1; }
    [[ "$c" == current ]] || [ "$c" -ge 5 ] ||
        { echo "ERROR: a $c W cap is too low to be useful."; exit 1; }
done

# The package limit exists twice: through MSRs and through MMIO. The CPU obeys
# the lower of the two, and the firmware moves the MMIO one with the platform
# profile, so both are set and both are read back.
domains=()
for d in "$RAPL"/intel-rapl:0 "$RAPL"/intel-rapl-mmio:0; do
    [ -f "$d/constraint_0_power_limit_uw" ] && domains+=("$d")
done
[ "${#domains[@]}" -gt 0 ] || { echo "ERROR: no package power limit under $RAPL."; exit 1; }

energy_file="${domains[0]}/energy_uj"
energy_max=$(cat "${domains[0]}/max_energy_range_uj" 2>/dev/null || echo 0)
if ! [ -r "$energy_file" ] || ! [ -w "${domains[0]}/constraint_0_power_limit_uw" ]; then
    echo "ERROR: run this with sudo: sudo bash $0 $*"
    exit 1
fi

pkg_zone=""
for z in /sys/class/thermal/thermal_zone*; do
    [ "$(cat "$z/type" 2>/dev/null)" = x86_pkg_temp ] && pkg_zone="$z/temp" && break
done
[ -n "$pkg_zone" ] || { echo "ERROR: no x86_pkg_temp thermal zone."; exit 1; }
temp() { echo $(($(cat "$pkg_zone") / 1000)); }

throttle_file=/sys/devices/system/cpu/cpu0/thermal_throttle/package_throttle_total_time_ms
throttled() { cat "$throttle_file" 2>/dev/null || echo 0; }

fan_file=$(grep -lsv '^0$' /sys/class/hwmon/hwmon*/fan*_input 2>/dev/null | head -1 || true)
fan() { if [ -n "$fan_file" ]; then cat "$fan_file"; else echo "?"; fi; }

# Long-term limit in effect: the lower of the domains, in whole watts.
effective() {
    local low=0 v d
    for d in "${domains[@]}"; do
        v=$(cat "$d/constraint_0_power_limit_uw")
        if [ "$low" -eq 0 ] || [ "$v" -lt "$low" ]; then low=$v; fi
    done
    echo $((low / 1000000))
}

set_cap() {
    local d
    for d in "${domains[@]}"; do
        echo "$(($1 * 1000000))" >"$d/constraint_0_power_limit_uw" 2>/dev/null ||
            echo "WARNING: could not write the limit in $d" >&2
    done
}

original=()
for d in "${domains[@]}"; do original+=("$(cat "$d/constraint_0_power_limit_uw")"); done
samples=$(mktemp)
sampler=""
restore() {
    [ -n "$sampler" ] && kill "$sampler" 2>/dev/null
    rm -f "$samples"
    local i
    for i in "${!domains[@]}"; do
        echo "${original[$i]}" >"${domains[$i]}/constraint_0_power_limit_uw" 2>/dev/null || true
    done
    echo "Limits restored: $(effective) W in effect."
}
trap restore EXIT

step() { if [ -t 2 ]; then printf '\r\033[K%s' "$1" >&2; fi; }

echo "CPU:       $(awk -F': ' '/model name/ { print $2; exit }' /proc/cpuinfo) ($(nproc) threads)"
echo "Profile:   $(cat /sys/firmware/acpi/platform_profile 2>/dev/null || echo "?")"
echo "Charger:   $(grep -qs '^1$' /sys/class/power_supply/A*/online && echo connected || echo "not connected")"
for i in "${!domains[@]}"; do
    echo "Limit now: $((original[i] / 1000000)) W long-term, $(($(cat "${domains[$i]}/constraint_1_power_limit_uw" 2>/dev/null || echo 0) / 1000000)) W burst  (${domains[$i]##*/})"
done
echo "Load now:  $(cut -d' ' -f1-3 /proc/loadavg)"
if awk '{ exit !($1 > 2) }' /proc/loadavg; then
    echo "WARNING: the machine is busy. Stop builds and tests first, or the numbers mean little."
fi
echo "Each cap takes up to $(((COOL_MAX + PASSES * 10) / 60 + 1)) minutes; ${#caps[@]} caps in total."
echo
printf '%-8s %7s %7s  %9s  %6s %6s %6s  %9s %8s\n' \
    cap limit_W real_W all_MIPS start_C max_C end_C throt_ms fan_rpm

for cap in "${caps[@]}"; do
    # Cool down at the original limits, so every row starts from the same place.
    for i in "${!domains[@]}"; do
        echo "${original[$i]}" >"${domains[$i]}/constraint_0_power_limit_uw" 2>/dev/null || true
    done
    waited=0
    while [ "$(temp)" -gt "$COOL_TO" ] && [ "$waited" -lt "$COOL_MAX" ]; do
        step "[$cap] cooling down: $(temp) C, waiting for $COOL_TO C (${waited}s of at most ${COOL_MAX}s)..."
        sleep 5
        waited=$((waited + 5))
    done

    [ "$cap" = current ] || set_cap "$cap"
    limit=$(effective)
    start_c=$(temp)

    : >"$samples"
    (while :; do temp >>"$samples"; sleep 1; done) &
    sampler=$!

    step "[$cap] all-core load at $limit W (about $((PASSES * 10))s)..."
    e0=$(cat "$energy_file"); t0=$(date +%s%N); th0=$(throttled)
    all=$(7z b "$PASSES" "-mmt$(nproc)" | awk '/^Tot:/ { print $4 }')
    e1=$(cat "$energy_file"); t1=$(date +%s%N); th1=$(throttled)
    end_c=$(temp); fan_rpm=$(fan)

    kill "$sampler" 2>/dev/null; wait "$sampler" 2>/dev/null || true; sampler=""
    max_c=$(sort -n "$samples" | tail -1)

    de=$((e1 - e0))
    [ "$de" -lt 0 ] && de=$((de + energy_max))   # the counter wrapped
    real_w=$(awk -v e="$de" -v ns="$((t1 - t0))" 'BEGIN { printf "%.1f", e / 1000 / (ns / 1000000) }')

    # The firmware can rewrite the limit under the test; say so if it did.
    after=$(effective)
    note=""
    [ "$after" = "$limit" ] || note="  (limit changed to $after W during the run)"

    step ""
    printf '%-8s %7s %7s  %9s  %6s %6s %6s  %9s %8s%s\n' \
        "$cap" "$limit" "$real_w" "$all" "$start_c" "$max_c" "$end_c" \
        "$((th1 - th0))" "$fan_rpm" "$note"
done

echo
echo "Pick the highest cap whose throt_ms is near zero and whose max_C stays"
echo "clear of 100. If all_MIPS barely drops against 'current', the cap is free."
echo "real_W well under limit_W means heat, not the limit, was holding the CPU back."
