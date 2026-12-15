#!/usr/bin/env bash
# Purpose: install GParted with every file system tool it can use on this release
# GitHub:  https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/slyfox1186-scripts/build-gparted.sh
# Script version: 2.0

set -Eeuo pipefail

script_ver="2.0"

# GParted's README (DISTRIBUTION NOTES) names the command packages it uses for
# each file system, LUKS and LVM. Releases differ in which of them they offer:
# Debian 13 has no reiser4progs or hfsutils, Debian keeps hfsprogs in non-free,
# and bcachefs-tools comes and goes. A single apt command naming all of them
# fails on every release that lacks one, so each is checked first.
# mdadm is left out: it recommends a mail server, and apt would configure one.
packages=(
    gparted bcachefs-tools btrfs-progs cryptsetup dmsetup dosfstools e2fsprogs
    exfatprogs f2fs-tools hfsprogs hfsutils jfsutils lvm2 mtools nilfs-tools
    ntfs-3g reiser4progs reiserfsprogs udftools xfsdump xfsprogs
)

# Color only on a terminal, and honor NO_COLOR (https://no-color.org).
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    BOLD=$'\033[1m' DIM=$'\033[2m' GREEN=$'\033[0;32m' YELLOW=$'\033[0;33m'
    RED=$'\033[0;31m' CYAN=$'\033[1;36m' NC=$'\033[0m'
else
    BOLD="" DIM="" GREEN="" YELLOW="" RED="" CYAN="" NC=""
fi

fail() {
    printf '%s[ERROR]%s %s\n' "$RED" "$NC" "$*" >&2
    exit 1
}

show_help() {
    cat <<EOF
${BOLD}GParted installer${NC} ${DIM}version ${script_ver}${NC}
Installs GParted and the file system tools it uses to create, check, resize
and label partitions, skipping any package this release does not offer.

${BOLD}USAGE${NC}
  bash ${0##*/} [OPTION]

${BOLD}OPTIONS${NC}
  ${CYAN}-l${NC}, ${CYAN}--list${NC}   Show what is installed, what would be installed and
               what this release does not offer, then stop.
  ${CYAN}-y${NC}, ${CYAN}--yes${NC}    Install without asking for confirmation.
  ${CYAN}-h${NC}, ${CYAN}--help${NC}   Show this help and exit.

${BOLD}EXAMPLES${NC}
  bash ${0##*/}
      Refresh the package lists, then install everything missing.
  bash ${0##*/} --list
      Preview the result without changing anything.

${BOLD}REQUIREMENTS${NC}
  Debian, Ubuntu or a derivative with apt. Installing needs sudo.
EOF
}

as_root() {
    if [[ "$EUID" -eq 0 ]]; then
        "$@"
    else
        sudo "$@"
    fi
}

is_installed() {
    [[ "$(dpkg-query -W -f='${db:Status-Abbrev}' "$1" 2>/dev/null)" == ii* ]]
}

is_offered() {
    local candidate
    candidate="$(apt-cache policy -- "$1" 2>/dev/null | awk '/Candidate:/ {print $2; exit}')"
    [[ -n "$candidate" && "$candidate" != "(none)" ]]
}

main() {
    local list_only assume_yes pkg
    local -a installed=() missing=() unavailable=() apt_args=()
    list_only=false
    assume_yes=false

    while (( $# > 0 )); do
        case "$1" in
            -l|--list) list_only=true ;;
            -y|--yes) assume_yes=true ;;
            -h|--help) show_help; exit 0 ;;
            --list=*|--yes=*|--help=*) fail "${1%%=*} takes no value." ;;
            *) fail "Unknown option: $1 (see --help)" ;;
        esac
        shift
    done

    if ! command -v apt-cache >/dev/null || ! command -v dpkg-query >/dev/null; then
        fail "This script needs apt, so it runs on Debian, Ubuntu and their derivatives."
    fi

    if [[ "$list_only" == false ]]; then
        printf '%sRefreshing the package lists...%s\n' "$BOLD" "$NC"
        as_root apt update || fail "apt update failed."
        echo
    fi

    for pkg in "${packages[@]}"; do
        if is_installed "$pkg"; then
            installed+=("$pkg")
        elif is_offered "$pkg"; then
            missing+=("$pkg")
        else
            unavailable+=("$pkg")
        fi
    done

    printf '%sAlready installed:%s %s\n' "$GREEN" "$NC" "${installed[*]:-none}"
    printf '%sTo install:%s        %s\n' "$CYAN" "$NC" "${missing[*]:-none}"
    printf '%sNot offered here:%s  %s\n' "$YELLOW" "$NC" "${unavailable[*]:-none}"
    if (( ${#unavailable[@]} > 0 )); then
        printf '%s  GParted greys out only the actions that need those tools.%s\n' "$DIM" "$NC"
    fi
    echo

    if [[ "$list_only" == true ]]; then
        printf '%sRun without --list to refresh the package lists and install.%s\n' "$DIM" "$NC"
        return 0
    fi

    if (( ${#missing[@]} == 0 )); then
        printf 'Nothing to install: GParted and every offered tool are already here.\n'
        return 0
    fi

    apt_args=(install)
    if [[ "$assume_yes" == true ]]; then
        apt_args+=(-y)
    fi
    as_root apt "${apt_args[@]}" "${missing[@]}" || fail "apt could not install: ${missing[*]}"

    printf '\n%sGParted %s is ready.%s Open it from your applications menu.\n' \
        "$GREEN" "$(dpkg-query -W -f='${Version}' gparted)" "$NC"
}

main "$@"
