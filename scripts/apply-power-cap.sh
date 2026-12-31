#!/usr/bin/env bash
# Make a sustained package power cap (PL1) permanent on this machine. Why and
# how it works: bin_configs/power-cap. Measure first, the right value depends
# on the cooling of each machine:
#
#   sudo bash scripts/bench-power-caps.sh
#
#   apply WATTS  install the script and unit, write /etc/default/power-cap,
#                apply now (WATTS can be left out when it is already set)
#   verify       report whether the running setup matches the repo; exit 0 or 1
#   remove       disable the unit, delete the setting, restore this boot's limit
#
# Needs sudo, so run it from a real terminal.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
BIN_SRC="$REPO/bin_configs/power-cap";                  BIN_DST=/usr/local/bin/power-cap
UNIT_SRC="$REPO/etc/systemd/system/power-cap.service";  UNIT_DST=/etc/systemd/system/power-cap.service
CONF=/etc/default/power-cap
LIMIT=/sys/class/powercap/intel-rapl:0/constraint_0_power_limit_uw
mode="${1:-apply}"

configured() { [ -r "$CONF" ] && sed -n "s/^PL1_WATTS=//p" "$CONF" | tail -1 || true; }

case "$mode" in
apply)
    [ -f "$LIMIT" ] || { echo "ERROR: this machine has no $LIMIT."; exit 1; }
    watts="${2:-$(configured)}"
    [[ "$watts" =~ ^[0-9]+$ ]] && [ "$watts" -ge 10 ] ||
        { echo "usage: $0 apply WATTS   (whole watts, 10 or more)"; exit 2; }
    sudo -v || { echo "ERROR: sudo is needed; run this from a terminal."; exit 1; }
    # Copied, not linked: root runs these at boot and must not depend on $HOME.
    sudo install -Dm755 "$BIN_SRC" "$BIN_DST"
    sudo install -Dm644 "$UNIT_SRC" "$UNIT_DST"
    echo "PL1_WATTS=$watts" | sudo tee "$CONF" >/dev/null
    sudo systemctl daemon-reload
    sudo systemctl enable power-cap.service >/dev/null
    sudo systemctl restart power-cap.service
    exec bash "$0" verify
    ;;
verify)
    rc=0
    check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; rc=1; fi; }
    want=$(configured)
    now=$(($(cat "$LIMIT" 2>/dev/null || echo 0) / 1000000))
    check "$BIN_DST matches the repo"      'cmp -s "$BIN_SRC" "$BIN_DST"'
    check "$UNIT_DST matches the repo"     'cmp -s "$UNIT_SRC" "$UNIT_DST"'
    check "$CONF sets PL1_WATTS (${want:-unset})" '[ -n "$want" ]'
    check "power-cap.service enabled"      'systemctl is-enabled --quiet power-cap.service'
    check "limit in effect is ${want:-?} W (now $now W)" '[ "$now" = "$want" ]'
    exit "$rc"
    ;;
remove)
    sudo systemctl disable power-cap.service 2>/dev/null || true
    [ -x "$BIN_DST" ] && sudo "$BIN_DST" restore
    sudo rm -f "$CONF"
    echo "-> power cap removed."
    ;;
*)
    echo "usage: $0 [apply WATTS|verify|remove]"
    exit 2
    ;;
esac
