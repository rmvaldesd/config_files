#!/usr/bin/env bash
# apply-zswap.sh — switch compressed swap from zram to zswap, or switch it back.
#
#   bash ~/config_files/scripts/apply-zswap.sh            # apply (default)
#   bash ~/config_files/scripts/apply-zswap.sh verify     # read-only check, no sudo
#   bash ~/config_files/scripts/apply-zswap.sh rollback   # back to zram + zswap off
#
# WHY: zram at priority 100 in front of the SSD swapfile filled up, stayed full of the
# oldest pages, and pushed the live working set to the SSD (50-78% of swap-ins came from
# the disk). zswap keeps the pool LRU-ordered and writes only the cold tail to disk. The
# measurements are in etc/systemd/zram-generator.conf.
#
# WHAT 'apply' DOES:
#   1. Creates /swap/swapfile2 (16G) and enables it now and in /etc/fstab. zswap pages
#      still reserve a swapfile slot, so the 8G file alone is too small.
#      Also orders its swap unit after the first swapfile's, or it fails at boot.
#   2. Installs the section-less zram-generator.conf, so no zram device exists next boot.
#   3. Removes 'zswap.enabled=0' from /etc/kernel/cmdline and installs
#      /etc/cmdline.d/zswap.conf.
#   4. Installs /etc/sysctl.d/90-vm-memory.conf and reloads sysctl.
#   5. Rebuilds the UKI, because the cmdline is embedded in it.
#
# It does NOT reboot and does NOT touch the live /dev/zram0: swapping off a full zram
# takes minutes and can run the machine out of memory. Everything takes effect on the
# next boot; reboot when it suits you.
#
# Idempotent: a second run changes nothing. Files it replaces are kept as *.bak.<stamp>.

set -e

if [ "$EUID" -eq 0 ]; then
    echo "ERROR: do not run this as root/sudo; it will ask for sudo only when it needs to."
    exit 1
fi

REPO="$HOME/config_files"
SWAPFILE="/swap/swapfile2"
SWAPFILE_SIZE_G=16
SWAP_PRIORITY=5
SWAP_UNIT="swap-swapfile2.swap"   # systemd's name for $SWAPFILE, generated from fstab
KERNEL_CMDLINE="/etc/kernel/cmdline"
STAMP="$(date +%Y%m%d%H%M%S)"

# Matches the flag as a whole word, wherever it sits in the line.
OLD_FLAG_RE='(^|[[:space:]])zswap\.enabled=0([[:space:]]|$)'

# install_if_changed <repo-relative source> <destination>
# Returns 0 if it installed something, 1 if the destination was already identical.
install_if_changed() {
    local src="$REPO/$1" dst="$2"
    if [ ! -f "$src" ]; then
        echo "ERROR: $src is missing from the repo."
        exit 1
    fi
    if [ -f "$dst" ] && cmp -s "$src" "$dst"; then
        return 1
    fi
    # Explicit failure checks: this function is called from 'if' conditions, where
    # 'set -e' is suspended, so a failed sudo would otherwise fall through and report
    # an install that never happened.
    if [ -f "$dst" ]; then
        sudo cp -p "$dst" "$dst.bak.$STAMP" || { echo "ERROR: could not back up $dst"; exit 1; }
    fi
    sudo install -Dm644 "$src" "$dst" || { echo "ERROR: could not install $dst"; exit 1; }
    echo "-> installed $dst"
    return 0
}

rebuild_uki() {
    echo "-> Rebuilding the UKI so it embeds the new cmdline..."
    if sudo mkinitcpio -P; then
        echo "-> UKI rebuilt."
    else
        echo "ERROR: 'mkinitcpio -P' failed. The machine still boots with the previous UKI,"
        echo "       so nothing is broken, but the change is NOT active. Fix the cause and"
        echo "       run this script again."
        exit 1
    fi
}

swapfile_active() {
    swapon --show=NAME --noheadings 2>/dev/null | grep -qx "$1"
}

do_verify() {
    local ok=0
    echo "== running kernel"
    if [ "$(cat /sys/module/zswap/parameters/enabled 2>/dev/null)" = "Y" ]; then
        echo "  ok    zswap is enabled"
    else
        echo "  WAIT  zswap is not enabled in the running kernel (expected until the reboot)"
        ok=1
    fi
    if grep -q '^/dev/zram' /proc/swaps; then
        echo "  WAIT  a zram swap device is still active (expected until the reboot)"
        ok=1
    else
        echo "  ok    no zram swap device"
    fi
    if swapfile_active "$SWAPFILE"; then
        echo "  ok    $SWAPFILE is active"
    else
        echo "  FAIL  $SWAPFILE is not active"
        ok=1
    fi

    echo "== configuration on disk (what the next boot will use)"
    if grep -Eq "$OLD_FLAG_RE" "$KERNEL_CMDLINE" 2>/dev/null; then
        echo "  FAIL  $KERNEL_CMDLINE still carries zswap.enabled=0"
        ok=1
    else
        echo "  ok    $KERNEL_CMDLINE has no zswap.enabled=0"
    fi
    if cmp -s "$REPO/etc/cmdline.d/zswap.conf" /etc/cmdline.d/zswap.conf; then
        echo "  ok    /etc/cmdline.d/zswap.conf matches the repo"
    else
        echo "  FAIL  /etc/cmdline.d/zswap.conf is missing or differs from the repo"
        ok=1
    fi
    if grep -q '^\[zram' /etc/systemd/zram-generator.conf 2>/dev/null; then
        echo "  FAIL  /etc/systemd/zram-generator.conf still defines a zram device"
        ok=1
    else
        echo "  ok    zram-generator defines no device"
    fi
    if grep -q "^$SWAPFILE[[:space:]]" /etc/fstab; then
        echo "  ok    $SWAPFILE is in /etc/fstab"
    else
        echo "  FAIL  $SWAPFILE is not in /etc/fstab"
        ok=1
    fi

    if cmp -s "$REPO/etc/systemd/system/$SWAP_UNIT.d/10-after-swapfile.conf" \
        "/etc/systemd/system/$SWAP_UNIT.d/10-after-swapfile.conf"; then
        echo "  ok    $SWAP_UNIT is ordered after the first swapfile"
    else
        echo "  FAIL  the ordering drop-in for $SWAP_UNIT is missing (it will fail at boot)"
        ok=1
    fi

    echo "== current state"
    cat /proc/swaps
    grep -iE '^(Zswap|Zswapped|SwapTotal|SwapFree)' /proc/meminfo
    grep -E '^(pswpin|zswpin|zswpout|zswpwb)' /proc/vmstat
    echo
    echo "How to read it once zswap is running: Zswapped is how much data sits compressed in"
    echo "RAM and Zswap is the RAM it costs. zswpin counts swap-ins served from RAM, pswpin"
    echo "the ones that had to read the SSD. A healthy layout keeps zswpin well above pswpin."
    return $ok
}

do_apply() {
    if [ ! -d "$REPO/.git" ]; then
        echo "ERROR: $REPO does not exist (or is not a git repo)."
        exit 1
    fi

    # --- 1. Second swapfile ------------------------------------------------------------
    # Done first: it is the only step that helps right away (more swap capacity), and
    # without it the later steps would leave the next boot with 8G of swap for a workload
    # that was measured using 13.7G.
    if [ -e "$SWAPFILE" ]; then
        echo "-> $SWAPFILE already exists."
    else
        if [ "$(findmnt -no FSTYPE -T /swap 2>/dev/null)" != "btrfs" ] || [ ! -d /swap ]; then
            echo "ERROR: /swap is not a directory on btrfs. This script only knows how to make"
            echo "       a btrfs swapfile; create $SWAPFILE by hand and run it again."
            exit 1
        fi
        avail_g=$(( $(df --output=avail -k /swap | tail -n 1) / 1024 / 1024 ))
        if [ "$avail_g" -lt $(( SWAPFILE_SIZE_G + 20 )) ]; then
            echo "ERROR: only ${avail_g}G free on /swap; need ${SWAPFILE_SIZE_G}G plus 20G of slack."
            exit 1
        fi
        echo "-> Creating $SWAPFILE (${SWAPFILE_SIZE_G}G)..."
        # mkswapfile sets NOCOW and preallocates, which a btrfs swapfile requires.
        sudo btrfs filesystem mkswapfile --size "${SWAPFILE_SIZE_G}g" --uuid clear "$SWAPFILE"
    fi

    if grep -q "^$SWAPFILE[[:space:]]" /etc/fstab; then
        echo "-> $SWAPFILE already in /etc/fstab."
    else
        sudo cp -p /etc/fstab "/etc/fstab.bak.$STAMP"
        echo "$SWAPFILE none swap defaults,pri=$SWAP_PRIORITY,nofail 0 0" | sudo tee -a /etc/fstab > /dev/null
        echo "-> added $SWAPFILE to /etc/fstab"
    fi

    # Two swapfiles on one btrfs filesystem race at boot (btrfs activates one at a time
    # and systemd starts both swap units in parallel); the loser fails with EBUSY. The
    # drop-in orders the second after the first. Details in the file itself.
    if install_if_changed "etc/systemd/system/$SWAP_UNIT.d/10-after-swapfile.conf" \
        "/etc/systemd/system/$SWAP_UNIT.d/10-after-swapfile.conf"; then
        sudo systemctl daemon-reload
    fi

    if swapfile_active "$SWAPFILE"; then
        echo "-> $SWAPFILE already active."
    else
        sudo swapon -p "$SWAP_PRIORITY" "$SWAPFILE"
        echo "-> $SWAPFILE enabled."
    fi

    # --- 2. zram off (from the next boot) ----------------------------------------------
    install_if_changed etc/systemd/zram-generator.conf /etc/systemd/zram-generator.conf || true

    # --- 3. Kernel cmdline -------------------------------------------------------------
    if grep -Eq "$OLD_FLAG_RE" "$KERNEL_CMDLINE" 2>/dev/null; then
        sudo cp -p "$KERNEL_CMDLINE" "$KERNEL_CMDLINE.bak.$STAMP"
        sudo sed -i -E "s/$OLD_FLAG_RE/\1/; s/[[:space:]]+\$//" "$KERNEL_CMDLINE"
        echo "-> removed zswap.enabled=0 from $KERNEL_CMDLINE"
    fi
    install_if_changed etc/cmdline.d/zswap.conf /etc/cmdline.d/zswap.conf || true

    # --- 4. sysctl ---------------------------------------------------------------------
    if install_if_changed etc/sysctl.d/90-vm-memory.conf /etc/sysctl.d/90-vm-memory.conf; then
        if sudo sysctl --system > /dev/null 2>&1; then
            echo "-> sysctl reloaded."
        else
            echo "WARNING: 'sysctl --system' failed; the values apply on the next boot."
        fi
    fi

    # --- 5. UKI ------------------------------------------------------------------------
    # The test is the RUNNING cmdline, not "did a file change in this run": that way a run
    # that died at mkinitcpio is repaired by simply running the script again, and a run
    # after the reboot (when the flag is already live) rebuilds nothing.
    if grep -Eq "$OLD_FLAG_RE" /proc/cmdline || ! grep -qw 'zswap.enabled=1' /proc/cmdline; then
        rebuild_uki
        echo
        echo "DONE. Nothing changes until you reboot. After the reboot, check with:"
        echo "    bash $REPO/scripts/apply-zswap.sh verify"
    else
        echo
        echo "zswap is already active; no reboot needed. Check with:"
        echo "    bash $REPO/scripts/apply-zswap.sh verify"
    fi
}

do_rollback() {
    echo "-> Restoring zram and turning zswap back off..."

    # The zram section is written from here and not from the repo: the repo file is the
    # section-less one, and a rollback must work without first reverting the commit.
    if [ -f /etc/systemd/zram-generator.conf ]; then
        sudo cp -p /etc/systemd/zram-generator.conf "/etc/systemd/zram-generator.conf.bak.$STAMP"
    fi
    sudo tee /etc/systemd/zram-generator.conf > /dev/null <<'EOF'
# Restored by scripts/apply-zswap.sh rollback. The repo file disables zram; this one
# brings back the device that was in use before the switch to zswap.
[zram0]
zram-size = min(ram / 2, 12288)
compression-algorithm = zstd
swap-priority = 100
EOF
    echo "-> restored the [zram0] section in /etc/systemd/zram-generator.conf"

    if [ -f /etc/cmdline.d/zswap.conf ]; then
        sudo rm /etc/cmdline.d/zswap.conf
        echo "-> removed /etc/cmdline.d/zswap.conf"
    fi

    # zswap and zram must not run together, and this kernel defaults to zswap ON, so the
    # explicit 'off' flag has to come back.
    if ! grep -Eq "$OLD_FLAG_RE" "$KERNEL_CMDLINE"; then
        sudo cp -p "$KERNEL_CMDLINE" "$KERNEL_CMDLINE.bak.$STAMP"
        sudo sed -i -E '1 s/[[:space:]]*$/ zswap.enabled=0/' "$KERNEL_CMDLINE"
        echo "-> added zswap.enabled=0 back to $KERNEL_CMDLINE"
    fi

    rebuild_uki

    echo
    echo "DONE. Reboot to get zram back. $SWAPFILE is left in place on purpose: extra swap"
    echo "capacity is harmless with zram too."
    echo
    echo "NOTE: the repo still describes the zswap layout, so the next run of this script or"
    echo "of archdesktopinstall.sh would switch to zswap again. To make the rollback stick,"
    echo "revert the commit that introduced scripts/apply-zswap.sh."
}

case "${1:-apply}" in
    apply)    do_apply ;;
    verify)   do_verify ;;
    rollback) do_rollback ;;
    *)
        echo "usage: $0 [apply|verify|rollback]"
        exit 2
        ;;
esac
