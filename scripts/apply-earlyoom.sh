#!/usr/bin/env bash
# Install and enable earlyoom with the repo configuration (etc/default/earlyoom).
#
#   apply   (default) install the package and config, enable the service
#   verify  report whether the running setup matches the repo; exit 0 or 1
#   remove  stop and disable the service (package and config are left)
#
# Needs sudo, so run it from a real terminal.
set -euo pipefail

REPO="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SRC="$REPO/etc/default/earlyoom"
DST=/etc/default/earlyoom
mode="${1:-apply}"

case "$mode" in
apply)
    sudo -v || { echo "ERROR: sudo is needed; run this from a terminal."; exit 1; }
    if ! pacman -Qq earlyoom >/dev/null 2>&1; then
        sudo pacman -S --needed --noconfirm earlyoom
    fi
    if ! cmp -s "$SRC" "$DST" 2>/dev/null; then
        sudo install -Dm644 "$SRC" "$DST"
        echo "-> $DST installed."
        changed=1
    fi
    sudo systemctl enable earlyoom.service >/dev/null
    if [ -n "${changed:-}" ] || ! systemctl is-active --quiet earlyoom.service; then
        sudo systemctl restart earlyoom.service
    fi
    exec "$0" verify
    ;;
verify)
    rc=0
    check() { if eval "$2"; then echo "ok    $1"; else echo "FAIL  $1"; rc=1; fi; }
    check "earlyoom package installed"      'pacman -Qq earlyoom >/dev/null 2>&1'
    check "$DST matches the repo"           'cmp -s "$SRC" "$DST"'
    check "earlyoom.service enabled"        'systemctl is-enabled --quiet earlyoom.service'
    check "earlyoom.service running"        'systemctl is-active --quiet earlyoom.service'
    journalctl -u earlyoom.service -b -n 3 --no-pager 2>/dev/null | sed 's/^/      /' || true
    exit "$rc"
    ;;
remove)
    sudo systemctl disable --now earlyoom.service
    echo "-> earlyoom stopped and disabled."
    ;;
*)
    echo "usage: $0 [apply|verify|remove]"
    exit 2
    ;;
esac
