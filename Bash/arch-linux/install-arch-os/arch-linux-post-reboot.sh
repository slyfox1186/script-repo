#!/usr/bin/env bash

set -euo pipefail
shopt -s inherit_errexit

PCI_DEVICES="/sys/bus/pci/devices"
KERNEL_MODULES="/usr/lib/modules"
# PCI device IDs of Turing, the oldest generation that nvidia-open supports, start here.
OLDEST_OPEN_GPU=0x1e00

PACKAGES=(
    base-devel
    gdm
    git
    gnome
    gnome-tweaks
    less
    pipewire
    pipewire-alsa
    pipewire-pulse
    reflector
    trash-cli
    wireplumber
)
NVIDIA_PACKAGES=()

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

log() {
    local color label
    color="$GREEN"
    label="[LOG]"
    case "${2:-info}" in
        error)
            color="$RED"
            label="[ERROR]"
            ;;
        warning)
            color="$YELLOW"
            label="[WARN]"
            ;;
    esac
    printf '%b%s%b %s\n' "$color" "$label" "$NC" "$1" >&2
}

fail() {
    log "$1" error
    exit 1
}

show_help() {
    local bold reset
    bold=""
    reset=""
    if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
        bold=$'\033[1m'
        reset=$'\033[0m'
    fi
    cat <<EOF
${bold}Arch Linux post-reboot setup${reset}

Updates the system, then installs GNOME and, when the GPU supports it, the
NVIDIA driver. Run it as root after the first boot into the installed system.

${bold}USAGE${reset}
  ${0##*/} [-h]

${bold}OPTIONS${reset}
  -h    Show this help
EOF
}

# The answer is left in REPLY.
ask() {
    if ! read -r -p "$1: "; then
        fail "Input ended before every question was answered."
    fi
}

prompt_yes_no() {
    while true; do
        ask "$1 (y/n)"
        case "${REPLY,,}" in
            y|yes) return 0 ;;
            n|no) return 1 ;;
            *) log "Please answer y or n." warning ;;
        esac
    done
}

select_nvidia_packages() {
    local class device file id kernel supported vendor
    local -a headers=() ids=()

    supported=0
    for device in "$PCI_DEVICES"/*; do
        vendor="$(<"$device/vendor")"
        class="$(<"$device/class")"
        if [[ "$vendor" == 0x10de && "$class" == 0x03* ]]; then
            id="$(<"$device/device")"
            ids+=("$id")
            if (( id >= OLDEST_OPEN_GPU )); then
                supported=1
            fi
        fi
    done

    if (( ${#ids[@]} == 0 )); then
        log "No NVIDIA GPU found; skipping its driver."
        return
    fi
    if (( supported == 0 )); then
        log "This NVIDIA GPU (${ids[*]}) is older than Turing, which nvidia-open does not support." warning
        log "The open nouveau driver will be used. For NVIDIA's own driver, find the AUR package" warning
        log "for your card at https://wiki.archlinux.org/title/NVIDIA" warning
        return
    fi

    NVIDIA_PACKAGES=(nvidia-open)
    for file in "$KERNEL_MODULES"/*/pkgbase; do
        kernel="$(<"$file")"
        headers+=("$kernel-headers")
        if [[ "$kernel" != linux ]]; then
            NVIDIA_PACKAGES=(nvidia-open-dkms)
        fi
    done
    if [[ "${NVIDIA_PACKAGES[0]}" == nvidia-open-dkms ]]; then
        NVIDIA_PACKAGES+=("${headers[@]}")
    fi
    NVIDIA_PACKAGES+=(nvidia-settings nvidia-utils)
    log "NVIDIA GPU found (${ids[*]}); adding ${NVIDIA_PACKAGES[*]}."
}

select_packages() {
    local name
    local -a requested=()
    local -A selected=()

    PACKAGES+=("${NVIDIA_PACKAGES[@]}")
    log "Packages: ${PACKAGES[*]}"
    for name in "${PACKAGES[@]}"; do
        selected["$name"]=1
    done
    ask "Add packages, or remove them with a leading -, such as: firefox -trash-cli (Enter for none)"
    read -r -a requested <<< "$REPLY"
    for name in "${requested[@]}"; do
        case "$name" in
            -) log "Ignored a - with no package name after it." warning ;;
            -gdm) log "gdm is needed to start GNOME and stays." warning ;;
            -*) unset "selected[${name#-}]" ;;
            *) selected["$name"]=1 ;;
        esac
    done
    mapfile -t PACKAGES < <(printf '%s\n' "${!selected[@]}" | sort)
}

# The installers boot with nomodeset, which keeps every GPU driver from setting the display mode.
remove_nomodeset() {
    local entry
    if [[ -f /etc/default/grub ]] && grep -q nomodeset /etc/default/grub; then
        sed -i -E '/^GRUB_CMDLINE_LINUX/s/ ?\bnomodeset\b//g' /etc/default/grub
        grub-mkconfig -o /boot/grub/grub.cfg
        log "Removed nomodeset from the GRUB configuration."
    fi
    for entry in /boot/loader/entries/*.conf; do
        if [[ -f "$entry" ]] && grep -q nomodeset "$entry"; then
            sed -i -E '/^options/s/ ?\bnomodeset\b//g' "$entry"
            log "Removed nomodeset from $entry."
        fi
    done
}

main() {
    case "${1:-}" in
        "") ;;
        -h)
            show_help
            exit 0
            ;;
        *) fail "Unexpected argument: $1" ;;
    esac
    if (( EUID != 0 )); then
        fail "Run this script as root (or with sudo)."
    fi

    select_nvidia_packages
    select_packages

    log "Installing packages..."
    pacman -Syu --needed --noconfirm "${PACKAGES[@]}"

    remove_nomodeset
    systemctl enable gdm.service

    log "Setup complete. GNOME starts after a reboot."
    if (( ${#NVIDIA_PACKAGES[@]} > 0 )); then
        log "Plug the monitor into the NVIDIA card before the reboot."
    fi
    if prompt_yes_no "Reboot now"; then
        reboot
    fi
}

main "$@"
