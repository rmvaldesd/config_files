#!/usr/bin/env bash
# Compare power profiles on this machine with numbers instead of guesses:
# idle temperature, then sustained all-core speed, then single-thread speed.
#
# Use it to decide AC_PROFILE in bin_configs/power-profile-sync, or whether
# thermald helps: run it once without thermald and once with it.
#
#   bash scripts/bench-power-profiles.sh                  # balanced vs performance
#   bash scripts/bench-power-profiles.sh balanced power-saver
#
# Tuning through the environment:
#   ROUNDS=2      times each profile is measured (alternating, to spread drift)
#   COOLDOWN=75   seconds to settle after switching profile, before measuring
#   PASSES=6      7z benchmark passes for the all-core load (about 10 s each)
#
# Takes about 8 minutes with the defaults and heats the machine. Close heavy
# programs first and keep the charger state fixed: plugging or unplugging runs
# power-profile-sync, which changes the profile under the test. The profile
# that was active at the start is restored on exit, including on Ctrl+C.
#
# Needs: 7z (package 7zip) and powerprofilesctl. No sudo.
set -euo pipefail

ROUNDS="${ROUNDS:-2}"
COOLDOWN="${COOLDOWN:-75}"
PASSES="${PASSES:-6}"
if [ "$#" -gt 0 ]; then profiles=("$@"); else profiles=(balanced performance); fi

for tool in 7z powerprofilesctl; do
    command -v "$tool" >/dev/null || { echo "ERROR: $tool not found."; exit 1; }
done
for p in "${profiles[@]}"; do
    powerprofilesctl list | grep -qE "^[* ] +$p:" ||
        { echo "ERROR: profile '$p' is not available here."; exit 1; }
done

# Package temperature: the x86_pkg_temp thermal zone, in whole degrees.
pkg_zone=""
for z in /sys/class/thermal/thermal_zone*; do
    [ "$(cat "$z/type" 2>/dev/null)" = x86_pkg_temp ] && pkg_zone="$z/temp" && break
done
temp() { if [ -n "$pkg_zone" ]; then echo $(($(cat "$pkg_zone") / 1000)); else echo "?"; fi; }

# First fan that reports a speed, if any.
fan_file=$(grep -lsv '^0$' /sys/class/hwmon/hwmon*/fan*_input 2>/dev/null | head -1 || true)
fan() { if [ -n "$fan_file" ]; then cat "$fan_file"; else echo "?"; fi; }

# Average current frequency over all CPUs, in MHz.
freq() {
    cat /sys/devices/system/cpu/cpufreq/policy*/scaling_cur_freq |
        awk '{ s += $1 } END { printf "%d", s / NR / 1000 }'
}

# Time the package has spent thermally throttled, in ms (0 if not exposed).
throttle_file=/sys/devices/system/cpu/cpu0/thermal_throttle/package_throttle_total_time_ms
throttled() { cat "$throttle_file" 2>/dev/null || echo 0; }

epp() {
    cat /sys/devices/system/cpu/cpufreq/policy0/energy_performance_preference 2>/dev/null ||
        echo "?"
}

mips() { 7z b "$1" "-mmt$2" | awk '/^Tot:/ { print $4 }'; }

# Progress on one line that is overwritten, so the wait is not silent. It goes
# to stderr and only to a terminal, so redirected output stays a clean table.
step() { if [ -t 2 ]; then printf '\r\033[K%s' "$1" >&2; fi; }

original=$(powerprofilesctl get)
trap 'powerprofilesctl set "$original"; echo "Profile restored: $original"' EXIT

echo "CPU:      $(awk -F': ' '/model name/ { print $2; exit }' /proc/cpuinfo) ($(nproc) threads)"
echo "Kernel:   $(uname -r)"
echo "Charger:  $(grep -qs '^1$' /sys/class/power_supply/A*/online && echo connected || echo "not connected")"
echo "thermald: $(systemctl is-active thermald 2>/dev/null || true)"
echo "Load now: $(cut -d' ' -f1-3 /proc/loadavg)"
echo "Each row takes about $(((COOLDOWN + 15 + PASSES * 10 + 50) / 60 + 1)) minutes; $((ROUNDS * ${#profiles[@]})) rows in total."
echo
printf '%-12s %5s  %8s %8s %8s %6s  %10s %8s %10s  %10s\n' \
    profile round idle_C idle_MHz fan_rpm epp all_MIPS end_C throt_ms one_MIPS

for round in $(seq 1 "$ROUNDS"); do
    for p in "${profiles[@]}"; do
        tag="[$p, round $round of $ROUNDS]"
        powerprofilesctl set "$p"
        step "$tag settling for ${COOLDOWN}s..."
        sleep "$COOLDOWN"
        step "$tag measuring idle (15s)..."

        # Idle: average of five samples.
        t_sum=0; f_sum=0
        for _ in 1 2 3 4 5; do
            t=$(temp); [ "$t" = "?" ] && t=0
            t_sum=$((t_sum + t)); f_sum=$((f_sum + $(freq)))
            sleep 3
        done
        idle_c=$((t_sum / 5)); idle_mhz=$((f_sum / 5)); idle_fan=$(fan)

        step "$tag all-core load (about $((PASSES * 10))s)..."
        before=$(throttled)
        all=$(mips "$PASSES" "$(nproc)")
        end_c=$(temp)
        throt=$(($(throttled) - before))

        step "$tag single-thread test (about 50s)..."
        sleep 15
        one=$(mips 1 1)
        step ""

        printf '%-12s %5s  %8s %8s %8s %6s  %10s %8s %10s  %10s\n' \
            "$p" "$round" "$idle_c" "$idle_mhz" "$idle_fan" "$(epp | cut -c1-6)" \
            "$all" "$end_c" "$throt" "$one"
    done
done

echo
echo "all_MIPS and one_MIPS: higher is faster. A profile only earns its heat if"
echo "it is faster by clearly more than the spread between rounds."
