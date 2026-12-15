#!/usr/bin/env bash
# Purpose: download APT packages and everything they need, to install them on a machine without internet
# GitHub:  https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/slyfox1186-scripts/debian-package-downloader.sh
# Script version: 2.1

set -Eeuo pipefail

script_ver="2.1"
script_name="debian-package-downloader.sh"
default_output="offline-debs"
work_dir=""

# Color only on a terminal, and honor NO_COLOR (https://no-color.org).
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    BOLD=$'\033[1m' DIM=$'\033[2m' GREEN=$'\033[0;32m'
    RED=$'\033[0;31m' CYAN=$'\033[1;36m' NC=$'\033[0m'
else
    BOLD="" DIM="" GREEN="" RED="" CYAN="" NC=""
fi

fail() {
    printf '%s[ERROR]%s %s\n' "$RED" "$NC" "$*" >&2
    exit 1
}

cleanup() {
    if [[ -n "$work_dir" ]]; then
        rm -rf -- "$work_dir"
    fi
}
trap cleanup EXIT

show_help() {
    cat <<EOF
${BOLD}APT package downloader${NC} ${DIM}version ${script_ver}${NC}
Downloads packages and everything they need into one folder, so you can
install them on a Debian or Ubuntu machine that has no internet connection.

${BOLD}USAGE${NC}
  bash ${script_name} --status FILE [OPTION]... PACKAGE...

${BOLD}STEP 1, ON THE OFFLINE MACHINE${NC}
  Copy its package list to a USB drive:  cp /var/lib/dpkg/status /media/usb/
  The script compares against it, so it downloads exactly what that machine
  is missing or has too old, and nothing it already has.

${BOLD}STEP 2, ON A MACHINE WITH INTERNET${NC}
  Same release and architecture as the offline one (for example both Ubuntu
  26.04 on amd64). Run this script with the copied file:
  bash ${script_name} --status /media/usb/status -o /media/usb/debs vlc

${BOLD}STEP 3, BACK ON THE OFFLINE MACHINE${NC}
  Inside the folder:  sudo apt install ./*.deb
  The folder's INSTALL.txt repeats this, with the release it was made for.

${BOLD}OPTIONS${NC}
  ${CYAN}-s${NC}, ${CYAN}--status FILE${NC}    The offline machine's /var/lib/dpkg/status (required).
  ${CYAN}-o${NC}, ${CYAN}--output DIR${NC}     Folder for the .deb files ${DIM}(default: ./${default_output})${NC}
  ${CYAN}-n${NC}, ${CYAN}--no-recommends${NC}  Skip recommended packages, as apt --no-install-recommends
                        does. Smaller, with fewer optional features.
  ${CYAN}-l${NC}, ${CYAN}--list${NC}           Show the packages and total size, download nothing.
  ${CYAN}-h${NC}, ${CYAN}--help${NC}           Show this help and exit.

${BOLD}EXAMPLES${NC}
  bash ${script_name} -s ./status --list gparted
      See what GParted would need on the offline machine.
  bash ${script_name} -s /var/lib/dpkg/status htop
      Keep htop's missing packages for this machine, to install later.
EOF
}

# Prints a key that differs between releases: base-files is versioned per
# release (Debian 13 is 13.x, Ubuntu 24.04 is 13ubuntu*, Ubuntu 26.04 14ubuntu*).
release_key() {
    local version number
    version="$1"
    number="${version%%[!0-9]*}"
    if [[ "$version" == *ubuntu* ]]; then
        printf '%subuntu\n' "$number"
    else
        printf '%s\n' "$number"
    fi
}

# apt warns that its command line is unstable whenever stdout is not a
# terminal; that warning says nothing about this run, so it is dropped.
print_apt_errors() {
    grep -v -e '^WARNING: apt does not have a stable CLI interface' -e '^$' -- "$1" >&2 || true
}

main() {
    local output status_file no_recommends list_only arg uri file size name version arch native
    local total_bytes release i offline_base online_base spec width
    local -a packages=() apt_opts=() files=() sizes=() names=() versions=() arches=() specs=()
    output="$default_output"
    status_file=""
    no_recommends=false
    list_only=false

    while (( $# > 0 )); do
        arg="$1"
        case "$arg" in
            -o|--output|-s|--status)
                (( $# >= 2 )) || fail "$arg needs a value."
                if [[ "$arg" == -o || "$arg" == --output ]]; then
                    output="$2"
                else
                    status_file="$2"
                fi
                shift
                ;;
            --output=*) output="${arg#*=}" ;;
            --status=*) status_file="${arg#*=}" ;;
            -n|--no-recommends) no_recommends=true ;;
            -l|--list) list_only=true ;;
            -h|--help) show_help; exit 0 ;;
            --no-recommends=*|--list=*|--help=*) fail "${arg%%=*} takes no value." ;;
            --) shift; packages+=("$@"); break ;;
            -*) fail "Unknown option: $arg (see --help)" ;;
            *) packages+=("$arg") ;;
        esac
        shift
    done

    if ! command -v apt >/dev/null || ! command -v dpkg >/dev/null; then
        fail "This script needs apt, so it runs on Debian, Ubuntu and their derivatives."
    fi
    [[ -n "$output" ]] || fail "--output needs a folder name."

    if [[ -t 0 && -z "$status_file" ]]; then
        printf 'Copy /var/lib/dpkg/status from the offline machine first (see --help).\n'
        read -rep "Path to that copy: " status_file
    fi
    if (( ${#packages[@]} == 0 )) && [[ -t 0 ]]; then
        read -rp "Packages to download (separated by spaces): " -a packages
    fi
    [[ -n "$status_file" ]] ||
        fail "Give the offline machine's package list: --status FILE (see --help for the steps)."
    (( ${#packages[@]} > 0 )) || fail "Name at least one package to download (see --help)."

    [[ -f "$status_file" && -r "$status_file" ]] || fail "Cannot read the status file: $status_file"
    grep -q '^Package: ' -- "$status_file" || fail "$status_file is not a dpkg status file."
    status_file="$(realpath -- "$status_file")"

    # Packages built for another release would not install there, so refuse
    # rather than fill a USB drive with files that cannot be used.
    offline_base="$(awk '/^Package: / {p = $2} p == "base-files" && /^Version: / {print $2; exit}' "$status_file")"
    online_base="$(dpkg-query -W -f='${Version}' base-files 2>/dev/null)" || online_base=""
    if [[ -n "$offline_base" && -n "$online_base" && "$(release_key "$offline_base")" != "$(release_key "$online_base")" ]]; then
        fail "The offline machine runs a different release (base-files $offline_base, here $online_base). Run this on a machine with the same release."
    fi

    work_dir="$(mktemp -d -- "${TMPDIR:-/tmp}/apt-download.XXXXXXXX")"
    apt_opts=(-o "Dir::State::status=$status_file")
    if [[ "$no_recommends" == true ]]; then
        apt_opts+=(--no-install-recommends)
    fi

    # --print-uris lists every file apt would fetch to install the packages on
    # a machine whose package list is the offline machine's status file.
    if ! apt "${apt_opts[@]}" install --print-uris -qq -- "${packages[@]}" > "$work_dir/uris" 2> "$work_dir/errors"; then
        print_apt_errors "$work_dir/errors"
        if grep -q 'Unable to locate package' -- "$work_dir/errors"; then
            fail "apt does not know a package above. Check the name, or refresh the lists with: sudo apt update"
        fi
        fail "apt could not work out the packages to download."
    fi

    while read -r uri file size _; do
        [[ "$uri" == \'* ]] || continue
        file="${file//%3a/:}"
        files+=("$file")
        sizes+=("$size")
        name="${file%%_*}"
        version="${file#*_}"
        version="${version%_*}"
        arch="${file##*_}"
        names+=("$name")
        versions+=("$version")
        arches+=("${arch%.deb}")
    done < "$work_dir/uris"

    if (( ${#files[@]} == 0 )); then
        printf '%sThe offline machine already has these packages and everything they need.%s\n' "$GREEN" "$NC"
        return 0
    fi

    native="$(dpkg --print-architecture)"
    total_bytes=0
    for i in "${!files[@]}"; do
        total_bytes=$(( total_bytes + sizes[i] ))
        if [[ "${arches[i]}" == "$native" || "${arches[i]}" == all ]]; then
            specs+=("${names[i]}=${versions[i]}")
        else
            specs+=("${names[i]}:${arches[i]}=${versions[i]}")
        fi
    done

    printf '%s%d packages, %s%s to download for: %s\n' "$BOLD" "${#specs[@]}" \
        "$(numfmt --to=iec --suffix=B "$total_bytes")" "$NC" "${packages[*]}"

    if [[ "$list_only" == true ]]; then
        echo
        # printf instead of column(1), which minimal Debian and Ubuntu installs lack.
        width=0
        for spec in "${specs[@]}"; do
            name="${spec%%=*}"
            if (( ${#name} > width )); then
                width=${#name}
            fi
        done
        for spec in "${specs[@]}"; do
            printf '%-*s  %s\n' "$width" "${spec%%=*}" "${spec#*=}"
        done
        printf '\n%sRun without --list to download them.%s\n' "$DIM" "$NC"
        return 0
    fi

    mkdir -p -- "$output" || fail "Cannot create $output"
    output="$(realpath -- "$output")"
    [[ -w "$output" ]] || fail "Cannot write to $output"

    echo
    if ! (cd -- "$output" && apt download -- "${specs[@]}" 2> "$work_dir/errors"); then
        print_apt_errors "$work_dir/errors"
        # Ubuntu Pro keeps its archive login in a file only root can read.
        if grep -q '401  Unauthorized' -- "$work_dir/errors" && [[ "$EUID" -ne 0 ]]; then
            fail "Some packages come from a private archive such as Ubuntu Pro, whose login only root can read. Run the same command with sudo."
        fi
        fail "The download did not finish. Run the same command again to retry."
    fi

    for i in "${!specs[@]}"; do
        name="${specs[i]%%[:=]*}"
        compgen -G "$output/${name}_*.deb" >/dev/null || fail "Missing after download: ${specs[i]}"
    done

    # shellcheck source=/dev/null
    release="$( . /etc/os-release && printf '%s' "${PRETTY_NAME:-this release}")"
    {
        printf 'Packages: %s\n' "${packages[*]}"
        printf 'Made on:  %s (%s), %s\n' "$release" "$native" "$(date +%Y-%m-%d)"
        printf 'Recommended packages: %s\n\n' "$([[ "$no_recommends" == true ]] && echo skipped || echo included)"
        printf 'On the offline machine, run this inside this folder:\n\n'
        if [[ "$no_recommends" == true ]]; then
            printf '    sudo apt install --no-install-recommends ./*.deb\n'
        else
            printf '    sudo apt install ./*.deb\n'
        fi
    } > "$output/INSTALL.txt"

    printf '\n%sDone.%s The packages are in %s\n' "$GREEN" "$NC" "$output"
    printf 'Copy that folder to the offline machine, then run inside it:\n\n'
    if [[ "$no_recommends" == true ]]; then
        printf '    %ssudo apt install --no-install-recommends ./*.deb%s\n\n' "$CYAN" "$NC"
    else
        printf '    %ssudo apt install ./*.deb%s\n\n' "$CYAN" "$NC"
    fi
}

main "$@"
