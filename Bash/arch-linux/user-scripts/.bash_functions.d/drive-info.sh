# shellcheck shell=bash

driveinfo() (
    local heading reset path device ancestry disks disk name transport sys attr report status
    local -a probe=()
    set -o pipefail
    heading='' reset=''
    if [[ -t 1 && ${TERM:-dumb} != dumb && ! -v NO_COLOR ]]; then
        heading=$'\e[1;36m' reset=$'\e[0m'
    fi

    if (( $# == 1 )) && [[ $1 == -h || $1 == --help ]]; then
        cat <<HELP
${heading}driveinfo  |  Read a drive's hardware and filesystem details${reset}
  driveinfo [--] PATH

${heading}Examples${reset}
  driveinfo /run/media/USER/USB          Mounted USB drive
  driveinfo "/mnt/Backup Disk/photos"   Any existing folder or file
  driveinfo /dev/sdb1                   Partition or whole disk
  driveinfo /dev/nvme0n1                NVMe namespace

${heading}Options${reset}
  -h, --help    Show this guide
  --            Accept a path beginning with a dash

The report includes serial numbers and filesystem IDs. Hardware queries
use existing access or noninteractive sudo. No write or speed test runs.
HELP
        return
    fi
    if [[ ${1-} == -- ]]; then
        shift
    elif [[ ${1-} == -* ]]; then
        printf 'driveinfo: unknown option %q. Try driveinfo --help.\n' "$1" >&2
        return 2
    fi
    if (( $# != 1 )) || [[ -z $1 ]]; then
        printf 'Usage: driveinfo PATH   (see driveinfo --help)\n' >&2
        return 2
    fi

    path=$(realpath -e -- "$1") || return 1
    if [[ -b $path ]]; then
        device=$path
    else
        device=$(findmnt -nvo SOURCE --target "$path") || return 1
        if [[ ! -b $device ]]; then
            printf 'driveinfo: %q is not on a local block device (%q).\n' "$path" "$device" >&2
            return 1
        fi
    fi
    ancestry=$(lsblk -snro KNAME,TYPE,TRAN -- "$device") || return 1
    disks=$(awk '$2 == "disk" && !seen[$1]++ { print $1, $3 }' <<< "$ancestry")
    if [[ -z $disks ]]; then
        printf 'driveinfo: no backing disk found for %q.\n' "$device" >&2
        return 1
    fi

    printf '%sRequested path%s  %q\nBlock device    %s\n' "$heading" "$reset" "$path" "$device"
    if [[ ! -b $path ]]; then
        findmnt -n -o TARGET,FSTYPE,OPTIONS --target "$path"
    fi
    while read -r name transport; do
        disk=/dev/$name
        sys=$(realpath -e "/sys/class/block/$name") || return 1
        printf '\n%sDrive and volumes  %s%s\n' "$heading" "$disk" "$reset"
        lsblk -d -o VENDOR,MODEL,REV,SERIAL,TRAN "$disk" || return 1
        lsblk -p -o NAME,TYPE,SIZE,FSTYPE,FSVER,LABEL,FSAVAIL,FSUSE%,MOUNTPOINTS "$disk" || return 1

        if [[ $transport == usb ]]; then
            printf '\n%sUSB connection%s\n' "$heading" "$reset"
            while [[ $sys == /sys/* && ! -r $sys/idVendor ]]; do
                sys=${sys%/*}
            done
            if [[ -r $sys/speed ]]; then
                printf 'Port %s   Link %s Mb/s   USB %s   Max power %s\n' \
                    "${sys##*/}" "$(<"$sys/speed")" "$(<"$sys/version")" "$(<"$sys/bMaxPower")"
            fi
            udevadm info -q property -n "$disk" | grep -E '^ID_(USB_(DRIVER|INTERFACES)|VENDOR_ID|MODEL_ID|PATH)='
        elif [[ -r $sys/device/device/current_link_speed ]]; then
            printf '\n%sPCIe connection%s\n' "$heading" "$reset"
            for attr in current_link_speed current_link_width max_link_speed max_link_width; do
                printf '  %-22s %s\n' "$attr" "$(<"$sys/device/device/$attr")"
            done
        fi

        probe=(/usr/bin/timeout -k 2s 10s)
        if [[ ! -r $disk ]]; then
            probe=(sudo -n "${probe[@]}")
        fi
        if [[ -x /usr/sbin/sfdisk && -n $(lsblk -dno PTTYPE "$disk") ]]; then
            printf '\n%sPartition gaps%s\n' "$heading" "$reset"
            "${probe[@]}" /usr/sbin/sfdisk --list-free "$disk" || printf 'Unpartitioned space unavailable.\n'
        fi

        printf '\n%sHealth, firmware and device logs%s\n' "$heading" "$reset"
        if [[ ! -x /usr/sbin/smartctl ]]; then
            printf 'SMART unavailable. smartctl is missing.\n'
        else
            status=0
            report=$("${probe[@]}" /usr/sbin/smartctl -x "$disk" 2>&1) || status=$?
            if [[ $transport == usb && $report == *'Unknown USB bridge'* ]]; then
                printf 'Unknown USB bridge. Reading the SCSI information exposed over USB.\n'
                status=0
                report=$("${probe[@]}" /usr/sbin/smartctl -d scsi -x "$disk" 2>&1) || status=$?
            fi
            # Some flash drives return zero temperatures without a sensor.
            if [[ $report =~ SMART\ support\ is:[[:blank:]]+Unavailable ]]; then
                report=$(sed -E '/^(Current Drive|Drive Trip) Temperature:[[:blank:]]+0 C$/d' <<< "$report")
            fi
            printf '%s\n' "$report" | cat -v
            if (( status == 4 )); then
                printf 'Some SMART commands were unsupported or failed (status 4).\n'
            elif (( status == 124 )); then
                printf 'Hardware query timed out or returned SMART status 124.\n'
            elif (( status != 0 )); then
                printf 'Hardware query returned status %d. Check the warnings and missing data above.\n' "$status"
            fi
        fi
        if [[ $transport == nvme && -x /usr/sbin/nvme ]]; then
            printf '\n%sNVMe controller and namespace%s\n' "$heading" "$reset"
            if /usr/sbin/nvme id --help >/dev/null 2>&1; then
                "${probe[@]}" /usr/sbin/nvme id ctrl "$disk" || printf 'Controller data unavailable.\n'
                "${probe[@]}" /usr/sbin/nvme id ns "$disk" || printf 'Namespace data unavailable.\n'
            else
                "${probe[@]}" /usr/sbin/nvme id-ctrl "$disk" || printf 'Controller data unavailable.\n'
                "${probe[@]}" /usr/sbin/nvme id-ns "$disk" || printf 'Namespace data unavailable.\n'
            fi
        fi
        printf '\n%sBlock details  (sizes in bytes, start in 512-byte sectors)%s\n' "$heading" "$reset"
        lsblk -bJO "$disk" | jq -r '
            .blockdevices[] | recurse(.children[]?) |
            "\n\(.path)", (del(.children) | to_entries[] |
            select(.value != null and .value != [] and .value != "") |
            "  " + ((.key + "                  ")[:18]) + (.value | tojson))
        ' || return 1
    done <<< "$disks"
    return 0
)
