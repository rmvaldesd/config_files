#!/usr/bin/env bash
# Silence three TPM units that fail on every boot since systemd 263.
#
# systemd 263 only initializes its TPM "NvPCRs" from inside the initramfs.
# This machine's initramfs is the BusyBox one (mkinitcpio hooks "base udev"),
# which has no systemd in it, so the NvPCRs are never set up and these units
# fail when they try to use them:
#   systemd-tpm2-setup-early.service   "4 NvPCRs failed to initialize"
#   systemd-pcrproduct.service         "NvPCR 'hardware' is not initialized"
#   systemd-pcrlogin@<uid>.service     "NvPCR 'login' is not initialized"
# mkinitcpio 42.2 does not ship the pieces to do it either (systemd issue
# 45599), so switching to the systemd initramfs would not be a sure fix.
#
# Nothing here uses those measurements: the disk is not encrypted and nothing
# is sealed to the TPM. The failures are noise, and masking the units removes
# it. The regular systemd-tpm2-setup.service is left alone and keeps working.
#
# This is a workaround. Once a mkinitcpio newer than 42.2 is installed, run
# "undo", reboot, and if the units start cleanly leave them unmasked.
#
#   apply   (default) mask the units and clear their failed state
#   undo    unmask them
#   status  show mask and failure state; no sudo
set -euo pipefail

units=(
    systemd-tpm2-setup-early.service
    systemd-pcrproduct.service
    systemd-pcrlogin@.service
)

case "${1:-apply}" in
apply)
    sudo -v || { echo "ERROR: sudo is needed; run this from a terminal."; exit 1; }
    sudo systemctl mask "${units[@]}"
    sudo systemctl reset-failed 'systemd-pcrlogin@*.service' \
        systemd-pcrproduct.service systemd-tpm2-setup-early.service 2>/dev/null || true
    exec "$0" status
    ;;
undo)
    sudo -v || { echo "ERROR: sudo is needed; run this from a terminal."; exit 1; }
    sudo systemctl unmask "${units[@]}"
    echo "-> unmasked. Reboot and check: systemctl --failed"
    ;;
status)
    for u in "${units[@]}"; do
        printf '%-36s %s\n' "$u" "$(systemctl is-enabled "$u" 2>/dev/null || true)"
    done
    echo "mkinitcpio: $(pacman -Q mkinitcpio 2>/dev/null | cut -d' ' -f2)   systemd: $(pacman -Q systemd 2>/dev/null | cut -d' ' -f2)"
    echo "failed units now:"
    systemctl --failed --no-legend --no-pager | sed 's/^/  /'
    [ -z "$(systemctl --failed --no-legend --no-pager)" ] && echo "  none"
    exit 0
    ;;
*)
    echo "usage: $0 [apply|undo|status]"
    exit 2
    ;;
esac
