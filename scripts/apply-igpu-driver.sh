#!/usr/bin/env bash
# apply-igpu-driver.sh — choose which kernel driver runs the Intel iGPU: xe or i915.
#
#   bash ~/config_files/scripts/apply-igpu-driver.sh status    # read-only, no sudo
#   bash ~/config_files/scripts/apply-igpu-driver.sh ask       # prompt, then apply
#   bash ~/config_files/scripts/apply-igpu-driver.sh xe        # pin the newer driver
#   bash ~/config_files/scripts/apply-igpu-driver.sh i915      # pin the older driver
#   bash ~/config_files/scripts/apply-igpu-driver.sh default   # remove the pin
#
# WHY: recent Intel iGPUs are claimed by both modules. Which one is better depends on the
# exact model (see the history in etc/cmdline.d/xe-graphics.conf), so it is a per-machine
# choice. archdesktopinstall.sh asks once at the start and calls this script in section 15;
# run it by hand to switch later.
#
# HOW: writes /etc/cmdline.d/xe-graphics.conf with the two force_probe flags for the PCI
# device ID found on THIS machine, then rebuilds the UKI, which embeds the cmdline. The
# change takes effect on the next boot.
#
# It refuses to pin anything unless BOTH modules list the device. Blocking i915 on a GPU
# that xe does not support would leave the machine with no graphics driver at all.
#
# Idempotent: asking for what is already pinned changes nothing.

set -e

if [ "$EUID" -eq 0 ]; then
    echo "ERROR: do not run this as root/sudo; it will ask for sudo only when it needs to."
    exit 1
fi

REPO="$HOME/config_files"
TEMPLATE="$REPO/etc/cmdline.d/xe-graphics.conf"
PIN_FILE="/etc/cmdline.d/xe-graphics.conf"
STAMP="$(date +%Y%m%d%H%M%S)"

IGPU_ID=""        # PCI device ID without the 0x, e.g. 7d45; empty when there is no Intel GPU
IGPU_IN_USE=""    # driver bound right now
IGPU_BOTH=0       # 1 when both xe and i915 list the device

detect() {
    local dev
    for dev in /sys/bus/pci/devices/*; do
        [ "$(cat "$dev/vendor" 2>/dev/null)" = "0x8086" ] || continue
        case "$(cat "$dev/class" 2>/dev/null)" in
            0x03*)
                IGPU_ID="$(cut -c3- "$dev/device")"
                IGPU_IN_USE="$(basename "$(readlink "$dev/driver" 2>/dev/null)")"
                break
                ;;
        esac
    done
    [ -n "$IGPU_ID" ] || return 0

    # modules.alias is read straight from disk instead of asking modinfo: after a kernel
    # upgrade and before the reboot, the running kernel's module directory is gone and
    # modinfo finds nothing. The installed kernel is also the one the next boot will use.
    local supported
    supported="$(grep -hi "^alias pci:v00008086d0000${IGPU_ID}sv" /usr/lib/modules/*/modules.alias 2>/dev/null \
        | awk '{print $NF}' | sort -u | tr '\n' ' ')"
    if [[ " $supported " == *" xe "* && " $supported " == *" i915 "* ]]; then
        IGPU_BOTH=1
    fi
}

# Prints xe, i915 or nothing, according to the flags line in the installed pin file.
pinned_driver() {
    local line
    line="$(grep -s -- '^[^#]' "$PIN_FILE" || true)"
    case "$line" in
        *"xe.force_probe=!$IGPU_ID"*)   echo i915 ;;
        *"i915.force_probe=!$IGPU_ID"*) echo xe ;;
    esac
}

flags_for() {
    case "$1" in
        xe)   echo "xe.force_probe=$IGPU_ID i915.force_probe=!$IGPU_ID" ;;
        i915) echo "i915.force_probe=$IGPU_ID xe.force_probe=!$IGPU_ID" ;;
    esac
}

require_sudo() {
    if ! sudo -v; then
        echo "ERROR: sudo is needed and could not get a password."
        echo "       Run this from a real terminal."
        exit 1
    fi
}

rebuild_uki() {
    if [ -n "${APPLY_IGPU_SKIP_UKI:-}" ]; then
        # archdesktopinstall.sh sets this: it rebuilds the UKI once itself.
        echo "-> UKI rebuild left to the caller (APPLY_IGPU_SKIP_UKI is set)."
        return 0
    fi
    if ! grep -qs '^[[:space:]]*[A-Za-z_]*_uki=' /etc/mkinitcpio.d/*.preset; then
        echo "WARNING: this machine does not build a UKI, so the kernel cmdline is set in the"
        echo "         bootloader and $PIN_FILE is not read at boot."
        echo "         Add the flags there by hand: $1"
        return 0
    fi
    echo "-> Rebuilding the UKI so it embeds the new cmdline..."
    if ! sudo mkinitcpio -P; then
        echo "ERROR: 'mkinitcpio -P' failed. The machine still boots with the previous UKI,"
        echo "       so the driver did not change. Fix the cause and run this script again."
        exit 1
    fi
    echo "-> UKI rebuilt. Reboot for the driver change to take effect."
}

do_status() {
    if [ -z "$IGPU_ID" ]; then
        echo "No Intel GPU found; there is nothing to choose."
        return 0
    fi
    local pinned
    pinned="$(pinned_driver)"
    echo "Intel GPU:        8086:$IGPU_ID"
    echo "Driver in use:    ${IGPU_IN_USE:-none}"
    echo "Pinned for boot:  ${pinned:-nothing (kernel default)}"
    if [ "$IGPU_BOTH" -eq 1 ]; then
        echo "Choice:           xe and i915 both support this GPU"
    else
        echo "Choice:           only one driver supports this GPU; nothing to pin"
    fi
    if [ -n "$pinned" ] && [ "$pinned" != "$IGPU_IN_USE" ]; then
        echo "NOTE: the pin and the driver in use differ. Reboot, or the UKI was not rebuilt."
    fi
}

# Prints the menu on stderr and the choice (xe|i915|default) on stdout.
do_ask() {
    local pinned default answer
    pinned="$(pinned_driver)"
    default="${pinned:-xe}"
    {
        echo "The Intel GPU (8086:$IGPU_ID) can run on two kernel drivers."
        echo "In use now: ${IGPU_IN_USE:-none}.  Pinned: ${pinned:-nothing}."
        echo "  xe       the newer driver"
        echo "  i915     the older driver"
        echo "  default  pin neither; the kernel decides"
    } >&2
    if [ ! -t 0 ]; then
        echo "No terminal to ask on; using '$default'." >&2
        echo "$default"
        return 0
    fi
    while true; do
        read -r -p "Driver [$default]: " answer
        answer="${answer:-$default}"
        case "$answer" in
            xe|i915|default) echo "$answer"; return 0 ;;
            *) echo "Type xe, i915 or default." >&2 ;;
        esac
    done
}

do_apply() {
    local want="$1" pinned flags tmp
    if [ -z "$IGPU_ID" ]; then
        echo "-> No Intel GPU found; nothing to do."
        return 0
    fi
    pinned="$(pinned_driver)"

    if [ "$want" = "default" ]; then
        if [ ! -e "$PIN_FILE" ]; then
            echo "-> No driver is pinned; nothing to do."
            return 0
        fi
        require_sudo
        sudo mv "$PIN_FILE" "$PIN_FILE.bak.$STAMP"
        echo "-> removed $PIN_FILE (kept as $PIN_FILE.bak.$STAMP); the kernel decides the driver."
        rebuild_uki "(none: remove any xe.force_probe / i915.force_probe)"
        return 0
    fi

    if [ "$IGPU_BOTH" -ne 1 ]; then
        echo "-> 8086:$IGPU_ID is supported by only one driver (in use: ${IGPU_IN_USE:-none})."
        echo "   Pinning '$want' could leave the machine without graphics, so nothing is changed."
        return 0
    fi
    if [ ! -f "$TEMPLATE" ]; then
        echo "ERROR: $TEMPLATE is missing from the repo."
        exit 1
    fi

    flags="$(flags_for "$want")"
    tmp="$(mktemp)"
    # The template is comments only; the flags line is the single active line.
    { grep '^#' "$TEMPLATE"; echo "$flags"; } > "$tmp"

    if [ -f "$PIN_FILE" ] && cmp -s "$tmp" "$PIN_FILE"; then
        rm -f "$tmp"
        echo "-> $want is already pinned for 8086:$IGPU_ID."
        # A pin that is on disk but not in the running cmdline means the UKI is stale
        # (or the reboot is still pending); rebuilding is cheap and makes a rerun repair it.
        if ! grep -qF "$flags" /proc/cmdline; then
            require_sudo
            rebuild_uki "$flags"
        fi
        return 0
    fi

    require_sudo
    if [ -f "$PIN_FILE" ]; then
        sudo cp -p "$PIN_FILE" "$PIN_FILE.bak.$STAMP"
    fi
    sudo install -Dm644 "$tmp" "$PIN_FILE"
    rm -f "$tmp"
    echo "-> pinned $want for 8086:$IGPU_ID in $PIN_FILE (was: ${pinned:-nothing})"
    rebuild_uki "$flags"
}

detect

case "${1:-status}" in
    status)          do_status ;;
    ask)
        if [ -z "$IGPU_ID" ] || [ "$IGPU_BOTH" -ne 1 ]; then
            do_status
            exit 0
        fi
        do_apply "$(do_ask)"
        ;;
    xe|i915|default) do_apply "$1" ;;
    *)
        echo "usage: $0 [status|ask|xe|i915|default]"
        exit 2
        ;;
esac
