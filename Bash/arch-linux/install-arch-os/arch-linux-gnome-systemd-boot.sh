#!/usr/bin/env bash

set -euo pipefail
shopt -s inherit_errexit

BOOT_LOADER="systemd-boot"
# The kernel and initramfs live on the EFI partition, because systemd-boot reads
# only that partition and pacman writes every kernel update to /boot.
EFI_DIR="/boot"
EFI_SIZE="1G"
EFI_MIN_MIB=256
REQUIRED_PACKAGES=(
    base
    linux
    networkmanager
    sudo
)
OPTIONAL_PACKAGES=(
    efibootmgr
    linux-firmware
    linux-headers
    nano
    reflector
)

USERNAME=""
USER_PASSWORD=""
ROOT_PASSWORD=""
COMPUTER_NAME=""
TIMEZONE="US/Eastern"
DISK=""
KEYMAP="us"

SWAP_SIZE="2G"
MIN_ROOT_MIB=8192

EFI_MIB=0
SWAP_MIB=0
EXTRA_MIB=()
EXTRA_TYPES=()
PACKAGES=()
SWAP_PARTS=()
ROOT_PART=""
STAGE=""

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

report_failure() {
    local cleanup status
    status=$?
    if (( status != 0 )) && [[ -n "$STAGE" ]]; then
        log "Stopped while $STAGE. The installation is not complete." error
        cleanup="umount -R /mnt"
        if (( ${#SWAP_PARTS[@]} > 0 )); then
            cleanup+="; swapoff ${SWAP_PARTS[*]}"
        fi
        log "Before running this script again: $cleanup" warning
    fi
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
${bold}Arch Linux installer (${BOOT_LOADER})${reset}

Erases one disk and installs Arch Linux on it. Run it as root from the Arch
installation medium, booted in UEFI mode. Nothing is written to the disk until
you confirm the layout.

${bold}USAGE${reset}
  ${0##*/} [options]

${bold}ACCOUNTS${reset}
  -u USERNAME       Non-root user, who can use sudo without a password
  -p USER_PASSWORD  Password for the non-root user
  -r ROOT_PASSWORD  Password for root

${bold}SYSTEM${reset}
  -c COMPUTER_NAME  Hostname
  -t TIMEZONE       Timezone (default: ${TIMEZONE})
  -d DISK           Disk to erase, such as sda or nvme0n1

${bold}HELP${reset}
  -h                Show this help

The script asks for anything you leave out. A password given as an option is
visible in the shell history and the process list, so prefer the prompt.

${bold}EXAMPLES${reset}
  ${0##*/}
  ${0##*/} -u alex -c workstation -d nvme0n1
  ${0##*/} -u alex -c workstation -t Europe/Berlin -d sda
EOF
}

parse_options() {
    local arg opt
    for arg in "$@"; do
        if [[ "$arg" == -[uprctd]=* ]]; then
            fail "Write '${arg%%=*} VALUE', without the equals sign."
        fi
    done
    while getopts ":u:p:r:c:t:d:h" opt; do
        case "$opt" in
            u) USERNAME="$OPTARG" ;;
            p) USER_PASSWORD="$OPTARG" ;;
            r) ROOT_PASSWORD="$OPTARG" ;;
            c) COMPUTER_NAME="$OPTARG" ;;
            t) TIMEZONE="$OPTARG" ;;
            d) DISK="$OPTARG" ;;
            h)
                show_help
                exit 0
                ;;
            :) fail "Option -$OPTARG requires an argument." ;;
            *) fail "Invalid option: -$OPTARG" ;;
        esac
    done
    shift "$((OPTIND - 1))"
    if (( $# > 0 )); then
        fail "Unexpected argument: $1"
    fi
}

require_command() {
    local cmd
    for cmd in "$@"; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            fail "Missing required command: $cmd"
        fi
    done
}

check_environment() {
    if (( EUID != 0 )); then
        fail "Run this script as root (or with sudo)."
    fi
    require_command arch-chroot blkid genfstab loadkeys localectl lsblk mkfs.ext4 mkfs.fat \
        mkswap mountpoint numfmt pacman pacstrap parted partprobe swapon timedatectl udevadm wipefs
    if [[ ! -r /sys/firmware/efi/fw_platform_size || "$(</sys/firmware/efi/fw_platform_size)" != 64 ]]; then
        fail "Boot the installation medium in 64-bit UEFI mode; ${BOOT_LOADER} is installed for UEFI only."
    fi
    if mountpoint -q /mnt; then
        fail "Something is already mounted on /mnt. Unmount it first: umount -R /mnt"
    fi
}

# The ask functions leave the answer in REPLY.
ask() {
    local default prompt
    prompt="$1"
    default="${2:-}"
    if [[ -n "$default" ]]; then
        prompt+=" [$default]"
    fi
    if ! read -r -p "$prompt: "; then
        fail "Input ended before every question was answered."
    fi
    REPLY="${REPLY#"${REPLY%%[![:space:]]*}"}"
    REPLY="${REPLY%"${REPLY##*[![:space:]]}"}"
    REPLY="${REPLY:-$default}"
}

ask_secret() {
    if ! IFS= read -r -s -p "$1: " REPLY; then
        fail "Input ended before every question was answered."
    fi
    echo >&2
}

ask_password() {
    local first
    while true; do
        ask_secret "Enter the password for $1"
        first="$REPLY"
        if [[ -z "$first" ]]; then
            log "The password cannot be empty." warning
            continue
        fi
        ask_secret "Enter it again"
        if [[ "$REPLY" == "$first" ]]; then
            return
        fi
        log "The passwords do not match." warning
    done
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

to_mib() {
    local bytes
    bytes="$(numfmt --from=iec -- "${1^^}" 2>/dev/null)" || return 1
    printf '%s' "$((bytes / 1024 / 1024))"
}

ask_size() {
    local minimum size
    minimum="$3"
    while true; do
        ask "$1" "$2"
        if size="$(to_mib "$REPLY")" && (( size >= minimum )); then
            REPLY="$size"
            return
        fi
        log "Enter a size of at least ${minimum}M, such as 512M or 2G." warning
    done
}

select_keymap() {
    while true; do
        ask "Enter keyboard layout (l to list)" "$KEYMAP"
        if [[ "${REPLY,,}" == l ]]; then
            localectl list-keymaps
            continue
        fi
        # grep reads to the end, because pipefail would report localectl's SIGPIPE after grep -q.
        if localectl list-keymaps | grep -xF -- "$REPLY" >/dev/null; then
            break
        fi
        log "Unknown keyboard layout: $REPLY" warning
    done
    KEYMAP="$REPLY"
    if ! loadkeys "$KEYMAP"; then
        log "Could not load '$KEYMAP' here. The installed system will still use it." warning
    fi
}

select_identity() {
    # An existing account name, such as root or http, would make useradd fail after the disk is erased.
    while [[ ! "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || getent passwd "$USERNAME" >/dev/null; do
        if [[ -n "$USERNAME" ]]; then
            log "Username '$USERNAME' is reserved or invalid. Use lowercase letters, digits, _ and -." warning
        fi
        ask "Enter the non-root username"
        USERNAME="$REPLY"
    done
    if [[ -z "$USER_PASSWORD" ]]; then
        ask_password "$USERNAME"
        USER_PASSWORD="$REPLY"
    fi
    if [[ -z "$ROOT_PASSWORD" ]]; then
        ask_password root
        ROOT_PASSWORD="$REPLY"
    fi
    while [[ ! "$COMPUTER_NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]; do
        if [[ -n "$COMPUTER_NAME" ]]; then
            log "Invalid computer name. Use letters, digits and inner hyphens, 63 at most." warning
        fi
        ask "Enter the computer name"
        COMPUTER_NAME="$REPLY"
    done
    while [[ "$TIMEZONE" == *..* || ! -f "/usr/share/zoneinfo/$TIMEZONE" ]]; do
        log "Unknown timezone: $TIMEZONE" warning
        ask "Enter the timezone, such as America/New_York"
        TIMEZONE="$REPLY"
    done
}

select_disk() {
    local in_use type
    while [[ -z "$DISK" ]]; do
        lsblk -d -o NAME,SIZE,MODEL
        ask "Enter target disk (e.g., sda or nvme0n1)"
        DISK="$REPLY"
    done
    DISK="/dev/${DISK#/dev/}"
    if [[ ! -b "$DISK" ]]; then
        fail "$DISK does not exist or is not a block device."
    fi
    DISK="$(realpath -- "$DISK")"
    type="$(lsblk -dnro TYPE "$DISK")"
    case "$type" in
        disk|loop|raid*) ;;
        *) fail "$DISK is a '$type' device. Give the whole disk, such as sda or nvme0n1." ;;
    esac
    in_use="$(lsblk -nro NAME,MOUNTPOINTS "$DISK" | awk 'NF > 1')"
    if [[ -n "$in_use" ]]; then
        fail "$DISK is in use. Unmount it or turn off its swap first:"$'\n'"$in_use"
    fi
}

select_layout() {
    local count disk_mib free_mib i size
    disk_mib="$(lsblk -bdnro SIZE "$DISK")"
    disk_mib=$((disk_mib / 1024 / 1024))
    if (( disk_mib < MIN_ROOT_MIB + EFI_MIN_MIB + 2 )); then
        fail "$DISK is too small: the root partition alone needs ${MIN_ROOT_MIB}M."
    fi

    while true; do
        ask_size "EFI partition size" "$EFI_SIZE" "$EFI_MIN_MIB"
        EFI_MIB="$REPLY"
        ask_size "Swap partition size" "$SWAP_SIZE" 1
        SWAP_MIB="$REPLY"

        while true; do
            ask "Number of partitions, counting EFI, swap and root" 3
            count="$REPLY"
            if [[ "$count" =~ ^[1-9][0-9]{0,2}$ ]] && (( count >= 3 && count <= 128 )); then
                break
            fi
            log "Enter a number from 3 to 128." warning
        done

        EXTRA_MIB=()
        EXTRA_TYPES=()
        for ((i = 3; i < count; i++)); do
            ask_size "Size of partition $i" 1G 1
            EXTRA_MIB+=("$REPLY")
            while true; do
                ask "Format partition $i as ext4, swap or none" none
                case "${REPLY,,}" in
                    ext4|swap|none) break ;;
                    *) log "Enter ext4, swap or none." warning ;;
                esac
            done
            EXTRA_TYPES+=("${REPLY,,}")
        done

        # 1 MiB is reserved at each end of the disk for alignment and the partition table.
        free_mib=$((disk_mib - 2 - EFI_MIB - SWAP_MIB))
        for size in "${EXTRA_MIB[@]}"; do
            free_mib=$((free_mib - size))
        done
        if (( free_mib >= MIN_ROOT_MIB )); then
            return
        fi
        log "These sizes leave ${free_mib}M for root, which needs at least ${MIN_ROOT_MIB}M." warning
    done
}

microcode_package() {
    local vendor
    vendor="$(awk '/^vendor_id/ { print $3; exit }' /proc/cpuinfo)"
    case "$vendor" in
        GenuineIntel) echo intel-ucode ;;
        AuthenticAMD) echo amd-ucode ;;
        *) log "Unknown CPU vendor '$vendor'; no microcode package is installed." warning ;;
    esac
}

select_packages() {
    local database microcode name
    local -a defaults=() requested=()
    local -A required=() selected=()

    defaults=("${REQUIRED_PACKAGES[@]}" "${OPTIONAL_PACKAGES[@]}")
    microcode="$(microcode_package)"
    if [[ -n "$microcode" ]]; then
        defaults+=("$microcode")
    fi
    for name in "${REQUIRED_PACKAGES[@]}"; do
        required["$name"]=1
    done

    # An empty package database resolves the names as pacstrap will, without
    # conflicts from the packages on the installation medium.
    database="$(mktemp -d)"
    # pacman downloads as the unprivileged alpm user, which cannot enter a private directory.
    chmod 0755 "$database"
    log "Downloading the package lists..."
    if ! pacman -Sy --dbpath "$database" --logfile /dev/null >/dev/null; then
        rm -rf -- "$database"
        fail "Could not download the package lists. Check the network connection."
    fi

    while true; do
        selected=()
        for name in "${defaults[@]}"; do
            selected["$name"]=1
        done
        log "Packages: ${defaults[*]}"
        ask "Add packages, or remove them with a leading -, such as: vim -nano (Enter for none)"
        read -r -a requested <<< "$REPLY"
        for name in "${requested[@]}"; do
            if [[ "$name" == - ]]; then
                log "Ignored a - with no package name after it." warning
            elif [[ "$name" != -* ]]; then
                selected["$name"]=1
            elif [[ -v required["${name#-}"] ]]; then
                log "${name#-} is needed by this installer and stays." warning
            else
                unset "selected[${name#-}]"
            fi
        done
        mapfile -t PACKAGES < <(printf '%s\n' "${!selected[@]}" | sort)
        if pacman -Sp --noconfirm --dbpath "$database" --logfile /dev/null --print-format %n \
            -- "${PACKAGES[@]}" >/dev/null; then
            break
        fi
        log "pacman cannot install that selection. Enter it again." warning
    done
    rm -rf -- "$database"
}

confirm_layout() {
    local i
    echo
    lsblk -o NAME,SIZE,FSTYPE,LABEL,MODEL "$DISK"
    echo
    echo "New layout for $DISK:"
    printf '  %-3s %-6s %s\n' 1 EFI "${EFI_MIB}M" 2 swap "${SWAP_MIB}M"
    for i in "${!EXTRA_MIB[@]}"; do
        printf '  %-3s %-6s %s\n' "$((i + 3))" "${EXTRA_TYPES[i]}" "${EXTRA_MIB[i]}M"
    done
    printf '  %-3s %-6s %s\n' "$((${#EXTRA_MIB[@]} + 3))" root "remaining space"
    echo
    log "ALL DATA ON $DISK WILL BE DESTROYED" warning
    if ! prompt_yes_no "Erase $DISK and install Arch Linux"; then
        log "Nothing was changed."
        exit 0
    fi
}

partition_path() {
    if [[ "$DISK" == *[0-9] ]]; then
        printf '%sp%s' "$DISK" "$1"
    else
        printf '%s%s' "$DISK" "$1"
    fi
}

partition_disk() {
    local end i number start
    local -a commands=()

    start=1
    end=$((start + EFI_MIB))
    commands=(mklabel gpt mkpart EFI fat32 "${start}MiB" "${end}MiB" set 1 esp on)
    start="$end"
    end=$((start + SWAP_MIB))
    commands+=(mkpart swap linux-swap "${start}MiB" "${end}MiB" set 2 swap on)

    number=3
    for i in "${!EXTRA_MIB[@]}"; do
        start="$end"
        end=$((start + EXTRA_MIB[i]))
        case "${EXTRA_TYPES[i]}" in
            swap) commands+=(mkpart "extra$number" linux-swap "${start}MiB" "${end}MiB" set "$number" swap on) ;;
            *) commands+=(mkpart "extra$number" ext4 "${start}MiB" "${end}MiB") ;;
        esac
        number=$((number + 1))
    done
    commands+=(mkpart root ext4 "${end}MiB" 100%)

    wipefs --all --quiet "$DISK"
    parted --script "$DISK" "${commands[@]}"
    partprobe "$DISK"
    udevadm settle
    ROOT_PART="$(partition_path "$number")"
}

format_partitions() {
    local i number part
    # A file system left at the same offset by an earlier install makes mkfs.ext4 stop and ask.
    for ((number = 1; number <= ${#EXTRA_MIB[@]} + 3; number++)); do
        part="$(partition_path "$number")"
        if [[ ! -b "$part" ]]; then
            fail "Partition $part did not appear."
        fi
        wipefs --all --quiet "$part"
    done

    mkfs.fat -F 32 "$(partition_path 1)"
    SWAP_PARTS=("$(partition_path 2)")
    for i in "${!EXTRA_TYPES[@]}"; do
        part="$(partition_path "$((i + 3))")"
        case "${EXTRA_TYPES[i]}" in
            ext4)
                mkfs.ext4 -q "$part"
                log "$part is formatted but not mounted. Add it to /etc/fstab to use it." warning
                ;;
            swap) SWAP_PARTS+=("$part") ;;
            *) log "$part is left unformatted." ;;
        esac
    done
    for part in "${SWAP_PARTS[@]}"; do
        mkswap "$part"
    done
    mkfs.ext4 -q "$ROOT_PART"
}

mount_partitions() {
    mount "$ROOT_PART" /mnt
    # Only root may read the EFI partition, which holds the boot loader's random seed.
    mount --mkdir -o umask=0077 "$(partition_path 1)" "/mnt$EFI_DIR"
    swapon "${SWAP_PARTS[@]}"
}

configure_system() {
    arch-chroot /mnt /usr/bin/env \
        USERNAME="$USERNAME" \
        TIMEZONE="$TIMEZONE" \
        COMPUTER_NAME="$COMPUTER_NAME" \
        KEYMAP="$KEYMAP" \
        /bin/bash -s <<'EOF'
set -euo pipefail

ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
hwclock --systohc

echo 'en_US.UTF-8 UTF-8' > /etc/locale.gen
locale-gen
echo 'LANG=en_US.UTF-8' > /etc/locale.conf
echo "KEYMAP=$KEYMAP" > /etc/vconsole.conf

echo "$COMPUTER_NAME" > /etc/hostname
cat > /etc/hosts <<HOSTS
127.0.0.1   localhost
::1         localhost
127.0.1.1   ${COMPUTER_NAME}.localdomain ${COMPUTER_NAME}
HOSTS

useradd -m -G wheel -s /bin/bash "$USERNAME"
echo '%wheel ALL=(ALL:ALL) NOPASSWD: ALL' > /etc/sudoers.d/10-wheel
chmod 0440 /etc/sudoers.d/10-wheel
visudo -cq

systemctl enable NetworkManager
EOF
    # Standard input keeps the passwords out of the process list.
    printf '%s:%s\n' "$USERNAME" "$USER_PASSWORD" root "$ROOT_PASSWORD" | arch-chroot /mnt chpasswd
}

install_boot_loader() {
    local root_partuuid
    root_partuuid="$(blkid -s PARTUUID -o value "$ROOT_PART")"
    # Only -S lets bootctl see the partition. Without it, the firmware boot entry is missing or
    # points to an empty partition ID.
    arch-chroot -S /mnt bootctl install --esp-path=/boot
    arch-chroot /mnt /usr/bin/env ROOT_PARTUUID="$root_partuuid" /bin/bash -s <<'EOF'
set -euo pipefail

mkinitcpio -P

cat > /boot/loader/loader.conf <<'LOADER'
default arch.conf
timeout 20
editor no
LOADER

# nomodeset lets the first boot work without a GPU driver. The post-reboot script removes it.
cat > /boot/loader/entries/arch.conf <<ENTRY
title   Arch Linux
linux   /vmlinuz-linux
initrd  /initramfs-linux.img
options root=PARTUUID=$ROOT_PARTUUID rw loglevel=3 nomodeset
ENTRY

systemctl enable systemd-boot-update.service
EOF
}

finish() {
    if prompt_yes_no "Installation complete. Unmount the partitions now"; then
        umount -R /mnt
        swapoff "${SWAP_PARTS[@]}"
    fi
    if prompt_yes_no "Reboot now"; then
        reboot
    fi
}

main() {
    parse_options "$@"
    check_environment
    trap report_failure EXIT

    select_keymap
    select_identity
    select_disk
    select_layout
    log "Synchronizing the system clock..."
    timedatectl set-ntp true
    select_packages
    confirm_layout

    STAGE="partitioning $DISK"
    log "Partitioning $DISK..."
    partition_disk
    format_partitions
    mount_partitions

    STAGE="installing packages"
    log "Installing packages..."
    pacstrap -K /mnt "${PACKAGES[@]}"
    genfstab -U /mnt > /mnt/etc/fstab

    STAGE="configuring the new system"
    log "Configuring the new system..."
    configure_system

    STAGE="installing $BOOT_LOADER"
    log "Installing $BOOT_LOADER..."
    install_boot_loader

    STAGE=""
    finish
}

main "$@"
