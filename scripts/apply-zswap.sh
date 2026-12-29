#!/usr/bin/env bash
# apply-zswap.sh — switch compressed swap from zram to zswap, or switch it back.
#
#   bash ~/config_files/scripts/apply-zswap.sh            # apply (default)
#   bash ~/config_files/scripts/apply-zswap.sh verify     # read-only check, no sudo
#                                                         # exit 0 ok, 1 wrong, 2 needs reboot
#   bash ~/config_files/scripts/apply-zswap.sh rollback   # back to zram + zswap off
#
# WHY: zram at priority 100 in front of the SSD swapfile filled up, stayed full of the
# oldest pages, and pushed the live working set to the SSD (50-78% of swap-ins came from
# the disk). zswap keeps the pool LRU-ordered and writes only the cold tail to disk. The
# measurements are in etc/systemd/zram-generator.conf.
#
# WHAT 'apply' DOES:
#   1. Makes sure the swapfiles add up to 1.5x RAM (capped at 32G), enabled now and in
#      /etc/fstab.
#      zswap pages still reserve a swapfile slot, so swap capacity is the files alone.
#        - no /swap/swapfile yet (a fresh machine): creates ONE file of the full size
#        - /swap/swapfile exists but is smaller (this laptop: 8G of the 24G target):
#          adds /swap/swapfile2 with the difference, and orders its swap unit after
#          the first one's, or it fails at boot
#      A machine that already has enough is left alone.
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
# Meant to give the same result on any machine: sizes come from the RAM it finds, /swap
# is created if missing (as its own subvolume on btrfs), and a non-btrfs root gets a
# plain swapfile. It assumes what the rest of archdesktopinstall.sh assumes: the kernel
# cmdline is embedded in a UKI built by mkinitcpio.
#
# Idempotent: a second run changes nothing. Files it replaces are kept as *.bak.<stamp>.

set -e

if [ "$EUID" -eq 0 ]; then
    echo "ERROR: do not run this as root/sudo; it will ask for sudo only when it needs to."
    exit 1
fi

REPO="$HOME/config_files"
SWAP_DIR="/swap"
FIRST_SWAPFILE="$SWAP_DIR/swapfile"
SECOND_SWAPFILE="$SWAP_DIR/swapfile2"
SECOND_SWAP_UNIT="swap-swapfile2.swap"   # systemd's name for $SECOND_SWAPFILE (from fstab)
SWAP_PRIORITY=5

# Swap capacity target: 1.5x RAM, with RAM rounded up to whole GiB (15.05G counts as 16).
# On the 16G laptop the workload was measured using 13.7G of swap, so 1x RAM is too
# tight and 24G leaves headroom. The space is only reserved on disk, not used.
RAM_G=$(( ( $(awk '/^MemTotal:/ {print $2}' /proc/meminfo) + 1048575 ) / 1048576 ))
SWAP_TARGET_G=$(( RAM_G * 3 / 2 ))
# Capped: 1.5x only makes sense where RAM is the scarce resource. A 64G machine does not
# need 96G of disk reserved for swap.
SWAP_TARGET_MAX_G=32
if [ "$SWAP_TARGET_G" -gt "$SWAP_TARGET_MAX_G" ]; then
    SWAP_TARGET_G=$SWAP_TARGET_MAX_G
fi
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

# Asks for the sudo password once, up front, and stops cleanly when it cannot be asked
# (no terminal: an IDE task, a pipe, Claude Code's '!' prefix). Without this the script
# fails halfway, at whichever step happens to need sudo first.
require_sudo() {
    if ! sudo -v; then
        echo "ERROR: sudo is needed and could not get a password."
        echo "       Run this from a real terminal: bash $REPO/scripts/apply-zswap.sh"
        exit 1
    fi
}

# True when mkinitcpio builds a UKI here, i.e. when /etc/kernel/cmdline and
# /etc/cmdline.d are what the kernel actually boots with. On a machine whose bootloader
# holds the cmdline (GRUB, plain systemd-boot entries) those files are ignored.
builds_uki() {
    grep -qs '^[[:space:]]*[A-Za-z_]*_uki=' /etc/mkinitcpio.d/*.preset
}

rebuild_uki() {
    if ! builds_uki; then
        echo "WARNING: this machine does not build a UKI, so the kernel cmdline is set in the"
        echo "         bootloader and the files this script edits are not read at boot."
        echo "         Set the zswap.enabled flag there by hand ($1), then reboot."
        return 0
    fi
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

# Size of a file in whole GiB (rounded to nearest); works without read permission.
file_size_g() {
    echo $(( ( $(stat -c %s "$1") + 536870912 ) / 1073741824 ))
}

# make_swapfile <path> <size in GiB>
make_swapfile() {
    local path="$1" size_g="$2" avail_g
    avail_g=$(( $(df --output=avail -k "$SWAP_DIR" | tail -n 1) / 1024 / 1024 ))
    if [ "$avail_g" -lt $(( size_g + 20 )) ]; then
        echo "ERROR: only ${avail_g}G free on $SWAP_DIR; need ${size_g}G plus 20G of slack."
        exit 1
    fi
    echo "-> Creating $path (${size_g}G)..."
    if [ "$(findmnt -no FSTYPE -T "$SWAP_DIR")" = "btrfs" ]; then
        # mkswapfile sets NOCOW and preallocates, which a btrfs swapfile requires.
        sudo btrfs filesystem mkswapfile --size "${size_g}g" --uuid clear "$path"
    else
        sudo fallocate -l "${size_g}G" "$path"
        sudo chmod 600 "$path"
        sudo mkswap "$path" > /dev/null
    fi
}

ensure_in_fstab() {
    if grep -q "^$1[[:space:]]" /etc/fstab; then
        echo "-> $1 already in /etc/fstab."
    else
        [ -e "/etc/fstab.bak.$STAMP" ] || sudo cp -p /etc/fstab "/etc/fstab.bak.$STAMP"
        echo "$1 none swap defaults,pri=$SWAP_PRIORITY,nofail 0 0" | sudo tee -a /etc/fstab > /dev/null
        echo "-> added $1 to /etc/fstab"
    fi
}

ensure_active() {
    if swapfile_active "$1"; then
        echo "-> $1 already active."
    else
        sudo swapon -p "$SWAP_PRIORITY" "$1"
        echo "-> $1 enabled."
    fi
}

do_verify() {
    # fail = something is wrong and needs 'apply'; pending = right on disk, needs a reboot.
    local fail=0 pending=0 f total_g
    echo "== running kernel"
    if [ "$(cat /sys/module/zswap/parameters/enabled 2>/dev/null)" = "Y" ]; then
        echo "  ok    zswap is enabled"
    else
        echo "  WAIT  zswap is not enabled in the running kernel (expected until the reboot)"
        pending=1
    fi
    if grep -q '^/dev/zram' /proc/swaps; then
        echo "  WAIT  a zram swap device is still active (expected until the reboot)"
        pending=1
    else
        echo "  ok    no zram swap device"
    fi
    for f in "$FIRST_SWAPFILE" "$SECOND_SWAPFILE"; do
        [ -e "$f" ] || continue
        if swapfile_active "$f"; then
            echo "  ok    $f is active"
        else
            echo "  FAIL  $f exists but is not active"
            fail=1
        fi
    done
    total_g=$(( ( $(awk '$2 == "file" {s += $3} END {print s + 0}' /proc/swaps) + 524288 ) / 1048576 ))
    if [ "$total_g" -ge "$SWAP_TARGET_G" ]; then
        echo "  ok    ${total_g}G of swapfile capacity (target ${SWAP_TARGET_G}G)"
    else
        echo "  FAIL  ${total_g}G of swapfile capacity, below the ${SWAP_TARGET_G}G target"
        fail=1
    fi

    echo "== configuration on disk (what the next boot will use)"
    if grep -Eq "$OLD_FLAG_RE" "$KERNEL_CMDLINE" 2>/dev/null; then
        echo "  FAIL  $KERNEL_CMDLINE still carries zswap.enabled=0"
        fail=1
    else
        echo "  ok    $KERNEL_CMDLINE has no zswap.enabled=0"
    fi
    if cmp -s "$REPO/etc/cmdline.d/zswap.conf" /etc/cmdline.d/zswap.conf; then
        echo "  ok    /etc/cmdline.d/zswap.conf matches the repo"
    else
        echo "  FAIL  /etc/cmdline.d/zswap.conf is missing or differs from the repo"
        fail=1
    fi
    if grep -q '^\[zram' /etc/systemd/zram-generator.conf 2>/dev/null; then
        echo "  FAIL  /etc/systemd/zram-generator.conf still defines a zram device"
        fail=1
    else
        echo "  ok    zram-generator defines no device"
    fi
    for f in "$FIRST_SWAPFILE" "$SECOND_SWAPFILE"; do
        [ -e "$f" ] || continue
        if grep -q "^$f[[:space:]]" /etc/fstab; then
            echo "  ok    $f is in /etc/fstab"
        else
            echo "  FAIL  $f is not in /etc/fstab"
            fail=1
        fi
    done
    if cmp -s "$REPO/etc/sysctl.d/90-vm-memory.conf" /etc/sysctl.d/90-vm-memory.conf; then
        echo "  ok    /etc/sysctl.d/90-vm-memory.conf matches the repo"
    else
        echo "  FAIL  /etc/sysctl.d/90-vm-memory.conf is missing or differs from the repo"
        fail=1
    fi
    # The ordering drop-in only matters when there are two files to race each other.
    if [ -e "$SECOND_SWAPFILE" ]; then
        if cmp -s "$REPO/etc/systemd/system/$SECOND_SWAP_UNIT.d/10-after-swapfile.conf" \
            "/etc/systemd/system/$SECOND_SWAP_UNIT.d/10-after-swapfile.conf"; then
            echo "  ok    $SECOND_SWAP_UNIT is ordered after the first swapfile"
        else
            echo "  FAIL  the ordering drop-in for $SECOND_SWAP_UNIT is missing (it will fail at boot)"
            fail=1
        fi
    fi

    echo "== current state"
    cat /proc/swaps
    grep -iE '^(Zswap|Zswapped|SwapTotal|SwapFree)' /proc/meminfo
    grep -E '^(pswpin|zswpin|zswpout|zswpwb)' /proc/vmstat
    echo
    echo "How to read it once zswap is running: Zswapped is how much data sits compressed in"
    echo "RAM and Zswap is the RAM it costs. zswpin counts swap-ins served from RAM, pswpin"
    echo "the ones that had to read the SSD. A healthy layout keeps zswpin well above pswpin."
    echo
    if [ "$fail" -eq 1 ]; then
        echo "RESULT: not applied correctly. Run: bash $REPO/scripts/apply-zswap.sh"
        return 1
    elif [ "$pending" -eq 1 ]; then
        echo "RESULT: applied on disk, waiting for a reboot."
        return 2
    fi
    echo "RESULT: all good."
    return 0
}

do_apply() {
    if [ ! -d "$REPO/.git" ]; then
        echo "ERROR: $REPO does not exist (or is not a git repo)."
        exit 1
    fi
    require_sudo

    # --- 1. Swapfiles ------------------------------------------------------------------
    # Done first: it is the only step that helps right away (more swap capacity), and
    # without it the later steps would remove zram and leave the next boot short of swap.
    echo "-> RAM ${RAM_G}G, swapfile target ${SWAP_TARGET_G}G."

    if [ ! -d "$SWAP_DIR" ]; then
        if [ "$(findmnt -no FSTYPE -T /)" = "btrfs" ]; then
            # Its own subvolume, so a snapshot of the root subvolume never includes the
            # swapfile (btrfs refuses to activate a swapfile that is part of a snapshot).
            sudo btrfs subvolume create "$SWAP_DIR"
        else
            sudo mkdir "$SWAP_DIR"
        fi
        echo "-> created $SWAP_DIR"
    fi

    if [ ! -e "$FIRST_SWAPFILE" ]; then
        # Fresh machine: one file of the full size. No second file, no boot race.
        make_swapfile "$FIRST_SWAPFILE" "$SWAP_TARGET_G"
    elif [ ! -e "$SECOND_SWAPFILE" ]; then
        # A swapfile is already there. It is topped up with a second file rather than
        # replaced: replacing means swapping it off, which can run a loaded machine out
        # of memory. A gap under 2G is not worth a file.
        local missing_g
        missing_g=$(( SWAP_TARGET_G - $(file_size_g "$FIRST_SWAPFILE") ))
        if [ "$missing_g" -ge 2 ]; then
            make_swapfile "$SECOND_SWAPFILE" "$missing_g"
        else
            echo "-> $FIRST_SWAPFILE already covers the target."
        fi
    fi

    ensure_in_fstab "$FIRST_SWAPFILE"
    if [ -e "$SECOND_SWAPFILE" ]; then
        ensure_in_fstab "$SECOND_SWAPFILE"
        # Two swapfiles on one btrfs filesystem race at boot (btrfs activates one at a
        # time and systemd starts both swap units in parallel); the loser fails with
        # EBUSY. The drop-in orders the second after the first. Details in the file.
        if install_if_changed "etc/systemd/system/$SECOND_SWAP_UNIT.d/10-after-swapfile.conf" \
            "/etc/systemd/system/$SECOND_SWAP_UNIT.d/10-after-swapfile.conf"; then
            sudo systemctl daemon-reload
        fi
    fi

    ensure_active "$FIRST_SWAPFILE"
    if [ -e "$SECOND_SWAPFILE" ]; then
        ensure_active "$SECOND_SWAPFILE"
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
    if [ -n "${APPLY_ZSWAP_SKIP_UKI:-}" ]; then
        # archdesktopinstall.sh sets this: it rebuilds the UKI once itself, right after
        # this script, together with its other cmdline change.
        echo
        echo "-> UKI rebuild left to the caller (APPLY_ZSWAP_SKIP_UKI is set)."
    elif grep -Eq "$OLD_FLAG_RE" /proc/cmdline || ! grep -qw 'zswap.enabled=1' /proc/cmdline; then
        rebuild_uki "zswap.enabled=1, and remove any zswap.enabled=0"
        echo
        echo "DONE. Nothing changes until you reboot. After the reboot, check with:"
        echo "    bash $REPO/scripts/apply-zswap.sh verify"
    elif grep -q '^/dev/zram' /proc/swaps; then
        echo
        echo "DONE. zswap is on, but a zram device is still active: reboot to drop it."
    else
        echo
        echo "zswap is already active; no reboot needed. Check with:"
        echo "    bash $REPO/scripts/apply-zswap.sh verify"
    fi
}

do_rollback() {
    require_sudo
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
    if [ -f "$KERNEL_CMDLINE" ] && ! grep -Eq "$OLD_FLAG_RE" "$KERNEL_CMDLINE"; then
        sudo cp -p "$KERNEL_CMDLINE" "$KERNEL_CMDLINE.bak.$STAMP"
        sudo sed -i -E '1 s/[[:space:]]*$/ zswap.enabled=0/' "$KERNEL_CMDLINE"
        echo "-> added zswap.enabled=0 back to $KERNEL_CMDLINE"
    fi

    rebuild_uki "zswap.enabled=0"

    echo
    echo "DONE. Reboot to get zram back. The swapfiles are left in place on purpose: extra"
    echo "swap capacity is harmless with zram too."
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
