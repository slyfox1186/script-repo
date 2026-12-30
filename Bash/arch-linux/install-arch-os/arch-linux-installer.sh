#!/usr/bin/env bash

set -euo pipefail
shopt -s inherit_errexit nullglob

LOG="/var/log/arch-installer.log"
# Answers survive a failed run but not a reboot. Passwords are never saved.
ANSWERS="/run/arch-installer.answers"
ANSWER_NAMES=(KEYMAP USERNAME COMPUTER_NAME TIMEZONE DISK BOOT_LOADER EFI_MIB SWAP_MIB
    EXTRA_MIB EXTRA_USES PACKAGE_CHANGES)

KEYMAP=""
USERNAME=""
USER_PASSWORD=""
ROOT_PASSWORD=""
COMPUTER_NAME=""
TIMEZONE=""
DISK=""
BOOT_LOADER="systemd-boot"
PACKAGE_CHANGES=""

# With systemd-boot the EFI partition also holds every kernel and initramfs.
EFI_MIB=1024
EFI_MIN_MIB=512
SWAP_MIB=2048
ROOT_MIN_MIB=20480
EXTRA_MIB=()
EXTRA_USES=()

PCI_DEVICES="/sys/bus/pci/devices"
IWD_NETWORKS="/var/lib/iwd"
# PCI device IDs of Turing, the oldest generation that nvidia-open supports, start here.
OLDEST_OPEN_GPU=0x1e00

BASE_PACKAGES=(
    base
    base-devel
    curl
    efibootmgr
    gdm
    git
    gnome
    gnome-tweaks
    less
    linux
    linux-firmware
    linux-headers
    nano
    networkmanager
    pipewire
    pipewire-alsa
    pipewire-pulse
    reflector
    sudo
    trash-cli
    wget
    wireplumber
)
REQUIRED_PACKAGES=(base efibootmgr gdm grub linux networkmanager sudo)
PACKAGES=()

DATABASE=""
DISK_IDENTITY=""
DOWNLOAD_SIZE=""
GPU_NAMES=()
NVIDIA_IDS=()
NVIDIA_OLD_IDS=()
SWAP_PARTS=()
ROOT_PART=""
STAGE=""
STEP=0

RED=""
GREEN=""
YELLOW=""
BOLD=""
RESET=""
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    RED=$'\033[1;31m'
    GREEN=$'\033[0;32m'
    YELLOW=$'\033[1;33m'
    BOLD=$'\033[1m'
    RESET=$'\033[0m'
fi

warn() {
    printf '%s%s%s\n' "$YELLOW" "$1" "$RESET" >&2
}

fail() {
    printf '%s%s%s\n' "$RED" "$1" "$RESET" >&2
    exit 1
}

show_help() {
    cat <<EOF
${BOLD}Arch Linux installer with GNOME${RESET}

Erases one disk and installs Arch Linux, GNOME and the graphics driver on it.
Run it as root from the Arch installation medium. It asks for anything you leave
out, and nothing is erased until you type the name of the disk.

${BOLD}USAGE${RESET}
  bash arch-linux-installer.sh [options]

${BOLD}ACCOUNT${RESET}
  -u, --user NAME            Your user name; sudo will not ask for a password
  -p, --password TEXT        Your password
  -r, --root-password TEXT   A separate root password (default: same as yours)

${BOLD}SYSTEM${RESET}
  -k, --keymap NAME          Keyboard layout, such as us, uk or de-latin1
  -c, --computer NAME        Computer name
  -t, --timezone ZONE        Timezone, such as America/New_York
  -d, --disk NAME            Disk to erase, such as sda or nvme0n1
  -b, --boot-loader NAME     systemd-boot (default) or grub

${BOLD}HELP${RESET}
  -h, --help                 Show this help

Passwords given as options stay in the shell history and show in the process
list, so prefer the prompts.

${BOLD}EXAMPLES${RESET}
  bash arch-linux-installer.sh
  bash arch-linux-installer.sh -u alex -c workstation -d nvme0n1
  bash arch-linux-installer.sh --user=alex --timezone=Europe/Berlin -b grub
EOF
}

parse_options() {
    local assigned option value
    local -A targets=()
    targets=(
        [-u]=USERNAME [--user]=USERNAME
        [-p]=USER_PASSWORD [--password]=USER_PASSWORD
        [-r]=ROOT_PASSWORD [--root-password]=ROOT_PASSWORD
        [-k]=KEYMAP [--keymap]=KEYMAP
        [-c]=COMPUTER_NAME [--computer]=COMPUTER_NAME
        [-t]=TIMEZONE [--timezone]=TIMEZONE
        [-d]=DISK [--disk]=DISK
        [-b]=BOOT_LOADER [--boot-loader]=BOOT_LOADER
    )
    while (( $# > 0 )); do
        option="$1"
        assigned=false
        shift
        if [[ "$option" == --*=* ]]; then
            value="${option#*=}"
            option="${option%%=*}"
            assigned=true
        elif [[ "$option" == -[!-]=* ]]; then
            fail "Write '${option%%=*} VALUE', without the equals sign."
        fi
        if [[ "$option" == -h || "$option" == --help ]]; then
            if [[ "$assigned" == true ]]; then
                fail "$option takes no value."
            fi
            show_help
            exit 0
        fi
        if [[ ! -v targets["$option"] ]]; then
            fail "Unknown option: $option. Use -h for help."
        fi
        if [[ "$assigned" == false ]]; then
            if (( $# == 0 )); then
                fail "$option needs a value."
            fi
            value="$1"
            shift
        fi
        if [[ -z "$value" ]]; then
            fail "$option needs a value."
        fi
        printf -v "${targets["$option"]}" '%s' "$value"
    done
    if [[ "$BOOT_LOADER" != systemd-boot && "$BOOT_LOADER" != grub ]]; then
        fail "The boot loader must be systemd-boot or grub."
    fi
}

save_answers() {
    declare -p "${ANSWER_NAMES[@]}" | sed 's/^declare /declare -g /' \
        | install -m 600 /dev/stdin "$ANSWERS"
}

on_exit() {
    local status
    status="$1"
    trap - EXIT
    set +e
    if [[ -n "$DATABASE" ]]; then
        rm -rf -- "$DATABASE"
    fi
    if (( status == 0 )) || [[ -z "$STAGE" ]]; then
        exit "$status"
    fi

    printf '\n%sThe installation stopped while %s.%s\n\n' "$RED" "$STAGE" "$RESET"
    echo "The last messages were:"
    tail -n 6 "$LOG" | cut -c1-78 | sed 's/^/  /'
    if mountpoint -q /mnt; then
        umount -R /mnt || warn "Some partitions are still mounted. Run: umount -R /mnt"
    fi
    if (( ${#SWAP_PARTS[@]} > 0 )); then
        swapoff "${SWAP_PARTS[@]}" 2>/dev/null
    fi
    cat <<EOF

Treat ${DISK#/dev/} as erased. The new system on it is not complete.
Fix the cause, then run the installer again. It remembers your answers except
passwords, and erases ${DISK#/dev/} again only after you confirm.

Full log: $LOG   (read it with: less $LOG)
EOF
    exit "$status"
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
        fail "Input ended before the installation was confirmed."
    fi
    REPLY="${REPLY#"${REPLY%%[![:space:]]*}"}"
    REPLY="${REPLY%"${REPLY##*[![:space:]]}"}"
    REPLY="${REPLY:-$default}"
}

ask_secret() {
    if ! IFS= read -r -s -p "$1: " REPLY; then
        fail "Input ended before the installation was confirmed."
    fi
    echo
}

ask_number() {
    while true; do
        ask "$1" "${4:-}"
        if [[ "$REPLY" =~ ^(0|[1-9][0-9]{0,3})$ ]] && (( REPLY >= $2 && REPLY <= $3 )); then
            return
        fi
        warn "Type a number from $2 to $3."
    done
}

heading() {
    printf '\n%s%s%s\n' "$BOLD" "$1" "$RESET"
}

check_environment() {
    local cmd
    if (( EUID != 0 )); then
        fail "Run this installer as root, from the Arch installation medium."
    fi
    for cmd in arch-chroot blkid genfstab jq localectl lsblk lspci mkfs.ext4 mkfs.fat mkswap \
        mountpoint numfmt pacman pacstrap parted partprobe stdbuf swapon timedatectl udevadm wipefs; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            fail "'$cmd' is missing. Run this installer from the Arch installation medium."
        fi
    done
    if [[ ! -r /sys/firmware/efi/fw_platform_size || "$(</sys/firmware/efi/fw_platform_size)" != 64 ]]; then
        fail "This computer was started in legacy BIOS mode. Restart it, open the boot menu and choose the USB stick's UEFI entry."
    fi
    if mountpoint -q /mnt; then
        fail "Something is mounted on /mnt. Unmount it first: umount -R /mnt"
    fi
}

# An empty package database resolves names as pacstrap will, without conflicts from
# the packages on the installation medium.
download_package_lists() {
    echo "Checking the network and downloading the package lists..."
    timedatectl set-ntp true
    DATABASE="$(mktemp -d)"
    # pacman downloads as the unprivileged alpm user, which cannot enter a private directory.
    chmod 0755 "$DATABASE"
    if pacman -Sy --dbpath "$DATABASE" --logfile /dev/null >"$LOG" 2>&1; then
        return
    fi
    tail -n 3 "$LOG" >&2
    cat >&2 <<'EOF'

The package lists could not be downloaded. Most often the network is not connected.

  Cable:  plug it in and wait a few seconds.
  Wi-Fi:  type iwctl, then these lines, with your own network's name:
            device list
            station wlan0 connect "My Network"
            exit

Then run this installer again.
EOF
    exit 1
}

ask_keymap() {
    local -a found=()
    heading "Keyboard"
    echo "Common layouts: us, uk, de, fr, es, it, br-abnt2, pt-latin1, sv-latin1, dvorak"
    while true; do
        ask "Keyboard layout, or part of its name to search" "${KEYMAP:-us}"
        if use_keymap "$REPLY"; then
            KEYMAP="$REPLY"
            return
        fi
        mapfile -t found < <(localectl list-keymaps | grep -iF -- "$REPLY")
        if (( ${#found[@]} == 0 )); then
            warn "No layout has '$REPLY' in its name."
        else
            echo "Layouts with '$REPLY' in the name:"
            printf '%s\n' "${found[@]:0:60}" | column -c 78
        fi
    done
}

# localectl also finds the matching layout for the GNOME login screen.
use_keymap() {
    # grep reads to the end, because pipefail would report localectl's SIGPIPE after grep -q.
    localectl list-keymaps | grep -xF -- "$1" >/dev/null && localectl set-keymap "$1"
}

valid_username() {
    # An existing name, such as root or http, would make useradd fail after the disk is erased.
    [[ "$USERNAME" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] \
        && ! getent passwd "$USERNAME" >/dev/null && ! getent group "$USERNAME" >/dev/null
}

ask_username() {
    heading "Your account"
    while true; do
        ask "User name, in lowercase" "$USERNAME"
        USERNAME="$REPLY"
        if valid_username; then
            return
        fi
        warn "Use up to 32 lowercase letters, digits, - or _, starting with a letter."
        warn "Names the system uses, such as root, are taken."
        USERNAME=""
    done
}

ask_password() {
    while true; do
        ask_secret "Password for $USERNAME (nothing shows while you type)"
        USER_PASSWORD="$REPLY"
        if [[ -z "$USER_PASSWORD" ]]; then
            warn "The password cannot be empty."
            continue
        fi
        ask_secret "Same password again"
        if [[ "$REPLY" == "$USER_PASSWORD" ]]; then
            return
        fi
        warn "The two passwords are different. Try again."
    done
}

valid_computer_name() {
    [[ "$COMPUTER_NAME" =~ ^[A-Za-z0-9]([A-Za-z0-9-]{0,61}[A-Za-z0-9])?$ ]]
}

ask_computer_name() {
    heading "Computer name"
    while true; do
        ask "Name of this computer on the network" "${COMPUTER_NAME:-archlinux}"
        COMPUTER_NAME="$REPLY"
        if valid_computer_name; then
            return
        fi
        warn "Use letters, digits and hyphens, 63 at most, with no hyphen at either end."
        COMPUTER_NAME=""
    done
}

valid_timezone() {
    # grep reads to the end, because pipefail would report timedatectl's SIGPIPE after grep -q.
    timedatectl list-timezones | grep -xF -- "$TIMEZONE" >/dev/null
}

ask_timezone() {
    local i query
    local -a exact=() found=()
    heading "Timezone"
    while true; do
        ask "Type a big city near you, such as New York or Berlin"
        query="${REPLY// /_}"
        if [[ -z "$query" ]]; then
            continue
        fi
        mapfile -t exact < <(timedatectl list-timezones | grep -ixF -- "$query")
        mapfile -t found < <(timedatectl list-timezones | grep -iF -- "$query")
        if (( ${#exact[@]} == 1 )); then
            found=("${exact[0]}")
        fi
        if (( ${#found[@]} == 0 )); then
            warn "No match. Try a bigger city in the same timezone, or UTC."
        elif (( ${#found[@]} > 15 )); then
            warn "${#found[@]} places match. Type more of the name."
        elif (( ${#found[@]} == 1 )); then
            TIMEZONE="${found[0]}"
            echo "Timezone: $TIMEZONE"
            return
        else
            for i in "${!found[@]}"; do
                printf '  %2d  %s\n' "$((i + 1))" "${found[i]}"
            done
            ask_number "Number of your timezone, or 0 to search again" 0 "${#found[@]}"
            if (( REPLY > 0 )); then
                TIMEZONE="${found[REPLY - 1]}"
                return
            fi
        fi
    done
}

disk_json() {
    lsblk -J -b -o NAME,TYPE,RO,SIZE,MODEL,SERIAL,WWN,FSTYPE,LABEL,MOUNTPOINTS "$1" \
        | jq '.blockdevices[0]'
}

# Prints why a disk cannot be used, or nothing when it can.
disk_problem() {
    if [[ ! -b "$1" ]]; then
        echo "does not exist"
        return
    fi
    disk_json "$1" | jq -r --argjson min "$(((ROOT_MIN_MIB + EFI_MIB + SWAP_MIB + 2) * 1048576))" '
        [.. | objects | .mountpoints[]? | select(. != null)] as $mounts
        | if .type != "disk" then "is not a whole disk"
          elif .fstype == "iso9660" or any($mounts[]; startswith("/run/archiso"))
              then "is the installation medium"
          elif ($mounts | length) > 0 or any(.children[]?; .type != "part" or has("children"))
              then "is in use"
          elif .ro then "is read-only"
          elif .size < $min then "is too small"
          else empty end'
}

describe_disk() {
    local contents model serial size
    local -a details=()
    mapfile -t details < <(disk_json "$1" | jq -r '
        def tidy: tostring | gsub("[[:cntrl:]]"; "?") | sub("^ +"; "") | sub(" +$"; "");
        def kind: if . == "ntfs" or . == "BitLocker" then "Windows " + .
                  else . // "unformatted" end;
        def part: (.fstype | kind) + (if .label then " \"" + (.label | tidy) + "\"" else "" end);
        .size,
        (.model // "unknown model" | tidy),
        (.serial // "" | tidy | .[-6:]),
        (if .children then [.children[] | part] | join(", ")
         elif .fstype then part else "nothing" end)')
    size="$(numfmt --to=si --round=nearest --suffix=B "${details[0]}")"
    model="${details[1]}"
    serial="${details[2]}"
    contents="${details[3]}"
    printf '%s  %s  %s%s\n' "${1#/dev/}" "$size" "${model:0:30}" "${serial:+  serial ...$serial}"
    printf 'Now on it: %s\n' "${contents:0:120}"
}

disk_identity() {
    # DISK-SEQ changes when a disk is unplugged, even if an identical one takes its name.
    lsblk -dnb -o SIZE,MODEL,SERIAL,WWN,DISK-SEQ "$1"
}

use_disk() {
    local problem
    problem="$(disk_problem "$1")"
    if [[ -n "$problem" ]]; then
        warn "$1 $problem."
        return 1
    fi
    # Partition names cannot be built from an alias such as /dev/disk/by-id/...
    DISK="$(readlink -e "$1")"
    DISK_IDENTITY="$(disk_identity "$DISK")"
}

ask_disk() {
    local candidate i problem
    local -a found=() skipped=()
    heading "Disk"
    for candidate in $(lsblk -dnpo NAME,TYPE | awk '$2 == "disk" { print $1 }'); do
        problem="$(disk_problem "$candidate")"
        if [[ -z "$problem" ]]; then
            found+=("$candidate")
        elif [[ "$candidate" != /dev/zram* ]]; then
            skipped+=("${candidate#/dev/} $problem")
        fi
    done
    if (( ${#found[@]} == 0 )); then
        printf '  %s\n' "${skipped[@]}" >&2
        fail "No disk can be used. Arch with GNOME needs an unused disk of 25GB or more."
    fi

    echo "Arch Linux takes over one whole disk. Everything on that disk is erased, and"
    echo "your other disks are left alone."
    echo
    for i in "${!found[@]}"; do
        describe_disk "${found[i]}" | sed "1s/^/  $((i + 1))  /; 2s/^/     /"
    done
    if (( ${#skipped[@]} > 0 )); then
        echo
        printf '  Not offered: %s\n' "${skipped[@]}"
    fi
    echo
    while true; do
        ask_number "Number of the disk to erase" 1 "${#found[@]}"
        if use_disk "${found[REPLY - 1]}"; then
            return
        fi
    done
}

to_mib() {
    local bytes
    bytes="$(numfmt --from=iec -- "${1^^}" 2>/dev/null)" || return 1
    printf '%s' "$((bytes / 1048576))"
}

ask_size() {
    local size
    while true; do
        ask "$1" "$2"
        if size="$(to_mib "$REPLY")" && (( size >= $3 )); then
            REPLY="$size"
            return
        fi
        warn "Type a size of at least ${3}M, such as 512M or 2G."
    done
}

root_mib() {
    local free size
    free="$(lsblk -bdnro SIZE "$DISK")"
    # 1 MiB is reserved at each end of the disk for alignment and the partition table.
    free=$((free / 1048576 - 2 - EFI_MIB - SWAP_MIB))
    for size in "${EXTRA_MIB[@]}"; do
        free=$((free - size))
    done
    echo "$free"
}

valid_partition_use() {
    local used
    case "$1" in
        none|swap) return 0 ;;
        *//*|*/.|*/..|*/./*|*/../*) return 1 ;;
        /home/*) return 1 ;;
        /bin*|/boot*|/dev*|/etc*|/lib*|/mnt*|/proc*|/run*|/sbin*|/sys*|/tmp*|/usr*|/var*) return 1 ;;
    esac
    if [[ ! "$1" =~ ^(/[A-Za-z0-9._-]+)+$ ]]; then
        return 1
    fi
    for used in "${EXTRA_USES[@]}"; do
        if [[ "$1" == "$used" ]]; then
            return 1
        fi
    done
}

ask_partitions() {
    local count i
    heading "Partitions"
    echo "Root gets whatever space is left. Sizes look like 512M or 40G."
    ask_size "EFI partition" "${EFI_MIB}M" "$EFI_MIN_MIB"
    EFI_MIB="$REPLY"
    ask_size "Swap partition" "${SWAP_MIB}M" 1
    SWAP_MIB="$REPLY"
    ask_number "Extra partitions" 0 100 0
    count="$REPLY"
    EXTRA_MIB=()
    EXTRA_USES=()
    for ((i = 1; i <= count; i++)); do
        ask_size "Size of extra partition $i" 20G 1
        EXTRA_MIB+=("$REPLY")
        while true; do
            ask "Use it as a folder such as /home or /data, as swap, or none" /home
            if valid_partition_use "$REPLY"; then
                break
            fi
            warn "Type swap, none, or an unused folder outside the system folders."
        done
        EXTRA_USES+=("$REPLY")
    done
}

detect_graphics() {
    local class device id vendor
    mapfile -t GPU_NAMES < <(lspci -d ::03xx | sed 's/^[^ ]* [^:]*: //; s/ (rev [^)]*)$//')
    for device in "$PCI_DEVICES"/*; do
        vendor="$(<"$device/vendor")"
        class="$(<"$device/class")"
        if [[ "$vendor" == 0x10de && "$class" == 0x03* ]]; then
            id="$(<"$device/device")"
            NVIDIA_IDS+=("$id")
            if (( id < OLDEST_OPEN_GPU )); then
                NVIDIA_OLD_IDS+=("$id")
            fi
        fi
    done
}

# nvidia-utils blocks the open nouveau driver, so an old card is only left without a
# driver when a newer NVIDIA card in the same computer needs nvidia-open.
use_nvidia_driver() {
    (( ${#NVIDIA_IDS[@]} > ${#NVIDIA_OLD_IDS[@]} ))
}

describe_graphics() {
    if use_nvidia_driver; then
        echo "NVIDIA driver: nvidia-open"
        if (( ${#NVIDIA_OLD_IDS[@]} > 0 )); then
            echo "The older NVIDIA card will not work with it."
        fi
    elif (( ${#NVIDIA_IDS[@]} > 0 )); then
        echo "Driver: nouveau (this card is too old for nvidia-open)"
    fi
}

choose_packages() {
    local kernel name
    local -a changes=() headers=() kernels=() nvidia=()
    local -A required=() selected=()

    for name in "${BASE_PACKAGES[@]}"; do
        selected["$name"]=1
    done
    if [[ "$BOOT_LOADER" == grub ]]; then
        selected[grub]=1
        selected[os-prober]=1
    fi
    case "$(awk '/^vendor_id/ { print $3; exit }' /proc/cpuinfo)" in
        GenuineIntel) selected[intel-ucode]=1 ;;
        AuthenticAMD) selected[amd-ucode]=1 ;;
        *) ;;
    esac
    for name in "${REQUIRED_PACKAGES[@]}"; do
        required["$name"]=1
    done

    read -r -a changes <<< "$PACKAGE_CHANGES"
    for name in "${changes[@]}"; do
        if [[ "$name" == */* ]]; then
            warn "Ignored $name. Type the name without the repository."
        elif [[ "$name" == - ]]; then
            warn "Ignored a - with no package name after it."
        elif [[ "$name" != -* ]]; then
            selected["$name"]=1
        elif [[ -v required["${name#-}"] && -v selected["${name#-}"] ]]; then
            warn "${name#-} is needed and stays."
        else
            unset "selected[${name#-}]"
        fi
    done

    if use_nvidia_driver; then
        for kernel in linux linux-lts linux-zen linux-hardened linux-rt linux-rt-lts; do
            if [[ -v selected["$kernel"] ]]; then
                kernels+=("$kernel")
                headers+=("$kernel-headers")
            fi
        done
        # The prebuilt module fits only the standard kernel.
        nvidia=(nvidia-open)
        if (( ${#kernels[@]} > 1 )); then
            nvidia=(nvidia-open-dkms "${headers[@]}")
        fi
        for name in "${nvidia[@]}" nvidia-settings nvidia-utils; do
            selected["$name"]=1
        done
    fi
    mapfile -t PACKAGES < <(printf '%s\n' "${!selected[@]}" | sort)
}

# Finds package mistakes now, while the disk is still untouched.
check_packages() {
    local sizes
    choose_packages
    if ! sizes="$(pacman -Sp --noconfirm --dbpath "$DATABASE" --logfile /dev/null \
        --print-format %s -- "${PACKAGES[@]}")"; then
        return 1
    fi
    DOWNLOAD_SIZE="$(awk '{ total += $1 } END { printf "%.0f", total }' <<< "$sizes" \
        | numfmt --to=si --round=nearest --suffix=B)"
}

ask_packages() {
    heading "Packages"
    printf '%s ' "${PACKAGES[@]}" | fold -s -w 78
    printf '\n\n'
    echo "Add packages by name, or remove one with a - in front, such as: firefox -nano"
    while true; do
        ask "Changes (Enter for the standard set)"
        PACKAGE_CHANGES="$REPLY"
        if check_packages; then
            return
        fi
        warn "pacman cannot install that selection."
    done
}

wifi_profiles() {
    printf '%s\n' "$IWD_NETWORKS"/*.psk "$IWD_NETWORKS"/*.open
}

describe_network() {
    local -a profiles=()
    mapfile -t profiles < <(wifi_profiles | sed '/^$/d')
    if (( ${#profiles[@]} > 0 )); then
        echo "This Wi-Fi connection will be set up on the new system too"
    else
        echo "Wired, or set up Wi-Fi in GNOME after the first login"
    fi
}

show_review() {
    local extras i root
    local -a disk_lines=() graphics=()
    extras=""
    for i in "${!EXTRA_MIB[@]}"; do
        extras+=", ${EXTRA_MIB[i]}M ${EXTRA_USES[i]}"
    done
    root="$(root_mib)"
    mapfile -t disk_lines < <(describe_disk "$DISK")
    mapfile -t graphics < <(describe_graphics)

    if [[ -t 1 ]]; then
        clear
    fi
    heading "Review your installation"
    echo
    echo "  1  Keyboard     $KEYMAP"
    if [[ -n "$ROOT_PASSWORD" ]]; then
        echo "  2  Account      $USERNAME, administrator; root has its own password"
    else
        echo "  2  Account      $USERNAME, administrator; root has the same password"
    fi
    echo "  3  Computer     $COMPUTER_NAME"
    echo "  4  Timezone     $TIMEZONE"
    echo "  5  Boot loader  $BOOT_LOADER"
    echo "  6  Packages     GNOME desktop${PACKAGE_CHANGES:+, $PACKAGE_CHANGES}; $DOWNLOAD_SIZE to download"
    echo "  7  Partitions   ${EFI_MIB}M EFI, ${SWAP_MIB}M swap$extras, ${root}M root"
    echo "  8  ${RED}ERASE DISK${RESET}   ${disk_lines[0]}"
    echo "                  ${disk_lines[1]}"
    echo
    for i in "${!GPU_NAMES[@]}"; do
        echo "     Graphics     ${GPU_NAMES[i]:0:60}"
    done
    for i in "${!graphics[@]}"; do
        echo "                  ${graphics[i]}"
    done
    echo "     Network      $(describe_network)"
    echo
    if (( root < ROOT_MIN_MIB )); then
        warn "Root needs at least ${ROOT_MIN_MIB}M. Change line 7 or 8."
        return 1
    fi
    echo "${RED}Everything on ${DISK#/dev/} will be destroyed.${RESET} Nothing has been changed yet."
}

review() {
    local name ready
    while true; do
        ready=true
        if ! show_review; then
            ready=false
        fi
        name="${DISK#/dev/}"
        echo "Type a number to change that line, or q to quit."
        if [[ "$ready" == true ]]; then
            ask "Type $name to erase that disk and install"
        else
            ask "Number"
        fi
        case "$REPLY" in
            1) ask_keymap ;;
            2)
                ask_username
                ask_password
                ;;
            3) ask_computer_name ;;
            4) ask_timezone ;;
            5)
                heading "Boot loader"
                echo "  1  systemd-boot: simple, right for most computers"
                echo "  2  grub: also looks for other systems on your other disks"
                ask_number "Number" 1 2 1
                BOOT_LOADER="systemd-boot"
                if (( REPLY == 2 )); then
                    BOOT_LOADER="grub"
                fi
                if ! check_packages; then
                    ask_packages
                fi
                ;;
            6) ask_packages ;;
            7) ask_partitions ;;
            8) ask_disk ;;
            q|Q)
                echo "Nothing was changed."
                exit 0
                ;;
            "$name")
                if [[ "$ready" == true ]]; then
                    return
                fi
                ;;
            *) ;;
        esac
    done
}

step() {
    STEP=$((STEP + 1))
    STAGE="$2"
    printf '%s[%d/5]%s %s\n' "$GREEN" "$STEP" "$RESET" "$1"
    printf '\n=== %s ===\n' "$1" >> "$LOG"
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
        if [[ "${EXTRA_USES[i]}" == swap ]]; then
            commands+=(mkpart "extra$number" linux-swap "${start}MiB" "${end}MiB" set "$number" swap on)
        else
            commands+=(mkpart "extra$number" ext4 "${start}MiB" "${end}MiB")
        fi
        number=$((number + 1))
    done
    commands+=(mkpart root ext4 "${end}MiB" 100%)

    wipefs --all "$DISK"
    parted --script "$DISK" "${commands[@]}"
    partprobe "$DISK"
    udevadm settle
    ROOT_PART="$(partition_path "$number")"
    # A file system left at the same offset by an earlier install makes mkfs.ext4 stop and ask.
    for ((i = 1; i <= number; i++)); do
        if [[ ! -b "$(partition_path "$i")" ]]; then
            fail "Partition $(partition_path "$i") did not appear."
        fi
        wipefs --all "$(partition_path "$i")"
    done
}

format_and_mount() {
    local efi_dir folder i part
    local -A folders=()

    efi_dir="/boot"
    if [[ "$BOOT_LOADER" == grub ]]; then
        efi_dir="/boot/efi"
    fi

    mkfs.fat -F 32 "$(partition_path 1)"
    mkfs.ext4 -q "$ROOT_PART"
    SWAP_PARTS=("$(partition_path 2)")
    for i in "${!EXTRA_USES[@]}"; do
        part="$(partition_path "$((i + 3))")"
        case "${EXTRA_USES[i]}" in
            none) ;;
            swap) SWAP_PARTS+=("$part") ;;
            *)
                mkfs.ext4 -q "$part"
                folders["${EXTRA_USES[i]}"]="$part"
                ;;
        esac
    done
    for part in "${SWAP_PARTS[@]}"; do
        mkswap "$part"
    done

    mount "$ROOT_PART" /mnt
    # Only root may read the EFI partition, which holds the boot loader's random seed.
    mount --mkdir -o umask=0077 "$(partition_path 1)" "/mnt$efi_dir"
    # Sorted, so /data is mounted before /data/photos.
    if (( ${#folders[@]} > 0 )); then
        while IFS= read -r folder; do
            mount --mkdir "${folders["$folder"]}" "/mnt$folder"
        done < <(printf '%s\n' "${!folders[@]}" | sort)
    fi
    swapon "${SWAP_PARTS[@]}"

    # mkinitcpio reads the console layout while the packages are installed.
    install -D -m 644 /etc/vconsole.conf /mnt/etc/vconsole.conf
    if [[ -f /etc/X11/xorg.conf.d/00-keyboard.conf ]]; then
        install -D -m 644 /etc/X11/xorg.conf.d/00-keyboard.conf /mnt/etc/X11/xorg.conf.d/00-keyboard.conf
    fi
}

show_package_progress() {
    awk '
        /^Packages \(/ { split($0, part, /[()]/); total = part[2]; next }
        total && / downloading\.\.\.$/ && got < total { got++; line = "Downloading " got " of " total }
        total && /^installing / && done < total { done++; line = "Installing " done " of " total }
        line != "" { printf "\r      %-40s", line; fflush(); line = "" }
        END { printf "\r      %-40s\n", total ? total " packages" : "" }'
}

install_packages() {
    # Without stdbuf, pacman holds back its messages and the screen looks frozen.
    while ! LC_ALL=C stdbuf -oL pacstrap -K /mnt "${PACKAGES[@]}" 2>&1 | tee -a "$LOG" \
        | show_package_progress; do
        warn "The packages could not be installed. The last messages were:"
        tail -n 4 "$LOG" | cut -c1-78 | sed 's/^/  /'
        echo "Check the network. Packages that were already downloaded are kept."
        ask "Press Enter to try again, or type q to stop"
        if [[ "$REPLY" == q ]]; then
            return 1
        fi
    done
}

# iwd's files and NetworkManager's use the same escapes, so passwords are copied as they are.
keep_wifi() {
    local count file name psk ssid
    count=0
    while IFS= read -r file; do
        count=$((count + 1))
        name="${file##*/}"
        name="${name%.*}"
        # iwd writes a name with unusual characters as = and its bytes in hexadecimal.
        if [[ "$name" == =* ]]; then
            ssid="$(sed 's/^=//; s/../\\x&/g' <<< "$name")"
            ssid="$(printf '%b' "$ssid" | od -An -v -tu1 -w1 | tr -d ' ' | tr '\n' ';')"
            name="Wi-Fi $count"
        else
            ssid="$(printf '%s' "$name" | od -An -v -tu1 -w1 | tr -d ' ' | tr '\n' ';')"
        fi
        psk=""
        if [[ "$file" == *.psk ]]; then
            psk="$(sed -n 's/^Passphrase=//p' "$file")"
            if [[ -z "$psk" ]]; then
                psk="$(sed -n 's/^PreSharedKey=//p' "$file")"
            fi
            if [[ -z "$psk" ]]; then
                echo "No password found in $file; skipped."
                continue
            fi
        fi
        {
            printf '[connection]\nid=%s\ntype=wifi\n\n[wifi]\nmode=infrastructure\nssid=%s\n' "$name" "$ssid"
            if [[ -n "$psk" ]]; then
                printf '\n[wifi-security]\nkey-mgmt=wpa-psk\npsk=%s\n' "$psk"
            fi
        } | install -D -m 600 /dev/stdin "/mnt/etc/NetworkManager/system-connections/wifi-$count.nmconnection"
        echo "Wi-Fi network $count copied."
    done < <(wifi_profiles | sed '/^$/d')
}

configure_system() {
    genfstab -U /mnt > /mnt/etc/fstab
    keep_wifi
    arch-chroot /mnt /usr/bin/env \
        USERNAME="$USERNAME" \
        TIMEZONE="$TIMEZONE" \
        COMPUTER_NAME="$COMPUTER_NAME" \
        /bin/bash -s <<'EOF'
set -euo pipefail

ln -sf "/usr/share/zoneinfo/$TIMEZONE" /etc/localtime
hwclock --systohc

echo 'en_US.UTF-8 UTF-8' > /etc/locale.gen
locale-gen
echo 'LANG=en_US.UTF-8' > /etc/locale.conf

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

systemctl enable NetworkManager gdm
EOF
    # Standard input keeps the passwords out of the process list.
    printf '%s:%s\n' "$USERNAME" "$USER_PASSWORD" root "${ROOT_PASSWORD:-$USER_PASSWORD}" \
        | arch-chroot /mnt chpasswd
}

# The recovery entries skip the graphics driver and GNOME and stop at a text login.
install_systemd_boot() {
    local partuuid
    partuuid="$(blkid -s PARTUUID -o value "$ROOT_PART")"
    # Only -S lets bootctl see the partition. Without it, the firmware boot entry is missing or
    # points to an empty partition ID.
    arch-chroot -S /mnt bootctl install --esp-path=/boot
    arch-chroot /mnt /usr/bin/env ROOT_PARTUUID="$partuuid" /bin/bash -s <<'EOF'
set -euo pipefail

cat > /boot/loader/loader.conf <<'LOADER'
default arch-linux.conf
timeout 5
editor no
LOADER

entry() {
    cat > "/boot/loader/entries/$1.conf" <<ENTRY
title   $2
linux   /vmlinuz-$3
initrd  /initramfs-$3.img
options root=PARTUUID=$ROOT_PARTUUID rw loglevel=3$4
ENTRY
}

for image in /boot/vmlinuz-*; do
    kernel="${image#/boot/vmlinuz-}"
    title="Arch Linux"
    if [[ "$kernel" != linux ]]; then
        title="Arch Linux ($kernel)"
    fi
    entry "arch-$kernel" "$title" "$kernel" ""
    entry "arch-$kernel-recovery" "$title - recovery, text login" "$kernel" \
        " nomodeset systemd.unit=multi-user.target"
done

systemctl enable systemd-boot-update.service
EOF
}

install_grub() {
    arch-chroot /mnt /bin/bash -s <<'EOF'
set -euo pipefail

# With GRUB, the systemd initramfs hooks that Arch ships by default can hang at
# "Loading initial ramdisk", so the busybox and udev hooks are used instead.
sed -i 's/^HOOKS=.*/HOOKS=(base udev autodetect microcode modconf kms keyboard keymap consolefont block filesystems fsck)/' /etc/mkinitcpio.conf
mkinitcpio -P

sed -i -E '/^#?GRUB_(CMDLINE_LINUX_DEFAULT|CMDLINE_LINUX_RECOVERY|DISABLE_(OS_PROBER|RECOVERY|SUBMENU))=/d' /etc/default/grub
cat >> /etc/default/grub <<'SETTINGS'

GRUB_CMDLINE_LINUX_DEFAULT="loglevel=3"
GRUB_CMDLINE_LINUX_RECOVERY="nomodeset systemd.unit=multi-user.target"
GRUB_DISABLE_RECOVERY=false
GRUB_DISABLE_SUBMENU=y
GRUB_DISABLE_OS_PROBER=false
GRUB_TOP_LEVEL="/boot/vmlinuz-linux"
SETTINGS

grub-install --target=x86_64-efi --bootloader-id=Arch --efi-directory=/boot/efi
# Firmware that loses its boot entries still starts this fallback path.
install -D /boot/efi/EFI/Arch/grubx64.efi /boot/efi/EFI/BOOT/BOOTX64.EFI
grub-mkconfig -o /boot/grub/grub.cfg
EOF
}

# pacman reports success even when a driver module fails to build, so look for the results.
check_installation() {
    local kernel modules
    local -a found=()
    for modules in /mnt/usr/lib/modules/*/pkgbase; do
        kernel="$(<"$modules")"
        if [[ ! -s "/mnt/boot/vmlinuz-$kernel" || ! -s "/mnt/boot/initramfs-$kernel.img" ]]; then
            fail "The boot files for the kernel '$kernel' are missing."
        fi
        if use_nvidia_driver; then
            mapfile -t found < <(find "${modules%/pkgbase}" -name 'nvidia-drm.ko*')
            if (( ${#found[@]} == 0 )); then
                fail "The NVIDIA driver was not built for the kernel '$kernel'."
            fi
        fi
    done
    arch-chroot /mnt systemctl is-enabled gdm NetworkManager
}

install_arch() {
    local identity problem
    # Unplugging or adding a drive can give the chosen name to a different disk.
    problem="$(disk_problem "$DISK")"
    identity="$(disk_identity "$DISK")"
    if [[ -n "$problem" || "$identity" != "$DISK_IDENTITY" ]]; then
        fail "$DISK changed since you chose it. Nothing was erased. Run the installer again."
    fi
    save_answers

    printf '\nInstalling. This needs no more answers. Details go to %s\n\n' "$LOG"
    step "Preparing ${DISK#/dev/}" "preparing the disk"
    partition_disk >> "$LOG" 2>&1
    format_and_mount >> "$LOG" 2>&1

    step "Downloading and installing Arch Linux and GNOME" "installing packages"
    echo "      The count can stand still for a few minutes while a large package downloads."
    install_packages

    step "Setting up your account and settings" "setting up your account and settings"
    configure_system >> "$LOG" 2>&1

    step "Installing the boot loader" "installing the boot loader"
    if [[ "$BOOT_LOADER" == grub ]]; then
        install_grub >> "$LOG" 2>&1
    else
        install_systemd_boot >> "$LOG" 2>&1
    fi

    step "Checking the result" "checking the result"
    check_installation >> "$LOG" 2>&1
    install -m 600 "$LOG" /mnt/var/log/arch-installer.log
    umount -R /mnt
    swapoff "${SWAP_PARTS[@]}"
    STAGE=""
    rm -f -- "$ANSWERS"
}

main() {
    if [[ -r "$ANSWERS" ]]; then
        # shellcheck source=/dev/null
        source "$ANSWERS"
    fi
    parse_options "$@"
    check_environment

    heading "Arch Linux with GNOME"
    echo "This installs Arch Linux on one whole disk and erases that disk. You can check"
    echo "and change every answer before anything is erased. Press Ctrl+C to quit."
    echo
    download_package_lists
    detect_graphics

    if [[ -z "$KEYMAP" ]] || ! use_keymap "$KEYMAP"; then
        ask_keymap
    fi
    if ! valid_username; then
        ask_username
    fi
    if [[ -z "$USER_PASSWORD" ]]; then
        ask_password
    fi
    if ! valid_computer_name; then
        ask_computer_name
    fi
    if ! valid_timezone; then
        ask_timezone
    fi
    if [[ -z "$DISK" ]] || ! use_disk "/dev/${DISK#/dev/}"; then
        ask_disk
    fi
    if ! check_packages; then
        ask_packages
    fi

    review
    install_arch

    heading "Arch Linux is installed."
    echo "Sign in as $USERNAME with your password after the restart."
    echo "Take the USB stick out when the screen goes black."
    echo
    ask "Press Enter to restart, or type q to stay here"
    if [[ "$REPLY" != q ]]; then
        reboot
    fi
}

trap 'on_exit "$?"' EXIT
if [[ -f "${BASH_SOURCE[0]:-}" ]]; then
    main "$@"
else
    # Piped into bash, the script itself occupies standard input.
    main "$@" </dev/tty
fi
