#!/usr/bin/env bash

chrome_user_agent() {
    local source_path lookup_path script_text
    source_path=$(realpath -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null) || source_path=""
    lookup_path="${source_path%/Bash/*}/Bash/misc/user-agent-lookup.sh"
    if [[ $source_path == */Bash/* && -f $lookup_path ]]; then
        bash "$lookup_path"
    else
        script_text=$(curl -qfsS -m 2 'https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user-agent-lookup.sh') || return 1
        [[ $script_text == '#!/usr/bin/env bash'* ]] || { echo 'Invalid User-Agent helper.' >&2; return 1; }
        bash -c "$script_text" user-agent-lookup.sh
    fi
}

## GitHub: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/github-projects/build-adobe-fonts.sh
## Purpose: Install Adobe's Source Sans 3, Source Serif 4 and Source Code Pro fonts
## Created: 03.19.24
## Script version: 2.0

set -Eeuo pipefail

script_ver="2.0"
script_name="build-adobe-fonts.sh"
work_dir=""

# Pinned to tested releases: each archive's layout (an OTF folder one level
# down) is what the extraction below relies on. Ubuntu packages only Source
# Sans 3, so Serif 4 and Code Pro are otherwise hard to get on Linux.
fonts=(
    "adobe-sans|Source Sans 3|https://github.com/adobe-fonts/source-sans/archive/refs/tags/3.052R.tar.gz"
    "adobe-serif|Source Serif 4|https://github.com/adobe-fonts/source-serif/archive/refs/tags/4.005R.tar.gz"
    "adobe-pro|Source Code Pro|https://github.com/adobe-fonts/source-code-pro/archive/refs/tags/2.042R-u/1.062R-i/1.026R-vf.tar.gz"
)
system_root="/usr/local/share/fonts"
user_root="${XDG_DATA_HOME:-$HOME/.local/share}/fonts"

# Color only on a terminal, and honor NO_COLOR (https://no-color.org).
if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    BOLD=$'\033[1m' DIM=$'\033[2m' GREEN=$'\033[0;32m' YELLOW=$'\033[0;33m'
    RED=$'\033[0;31m' CYAN=$'\033[1;36m' NC=$'\033[0m'
else
    BOLD="" DIM="" GREEN="" YELLOW="" RED="" CYAN="" NC=""
fi

log() { printf '%s[INFO]%s %s\n' "$GREEN" "$NC" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$YELLOW" "$NC" "$*" >&2; }
fail() { printf '%s[ERROR]%s %s\n' "$RED" "$NC" "$*" >&2; exit 1; }

cleanup() {
    if [[ -n "$work_dir" ]]; then
        rm -rf -- "$work_dir"
    fi
}
trap cleanup EXIT

show_help() {
    cat <<EOF
${BOLD}Adobe Source fonts installer${NC} ${DIM}version ${script_ver}${NC}
Installs Source Sans 3, Source Serif 4 and Source Code Pro (a popular coding
font) from Adobe's official releases, as OpenType (.otf) desktop fonts.

${BOLD}USAGE${NC}
  bash ${script_name} [OPTION]...

${BOLD}OPTIONS${NC}
  ${CYAN}-s${NC}, ${CYAN}--system${NC}   Install for every user in ${system_root} (uses sudo).
                 ${DIM}Without it the fonts go to ${user_root} for you only.${NC}
  ${CYAN}-r${NC}, ${CYAN}--remove${NC}   Remove the fonts this script installed, then stop.
  ${CYAN}-h${NC}, ${CYAN}--help${NC}     Show this help and exit.

${BOLD}EXAMPLES${NC}
  bash ${script_name}
      Install the fonts for your account. No sudo needed.
  bash ${script_name} --system
      Install them for every account on this PC.
  bash ${script_name} --system --remove
      Undo a system-wide install.

${BOLD}REQUIREMENTS${NC}
  Any Linux desktop with curl, tar and fontconfig (fc-cache). Running it again
  replaces the fonts with a fresh copy. Restart open apps to see new fonts.
EOF
}

as_owner() {
    if [[ "$system" == true && "$EUID" -ne 0 ]]; then
        sudo "$@"
    else
        "$@"
    fi
}

main() {
    local system remove root entry dir label url user_agent archive count total
    local -a curl_args=() stale=()
    system=false
    remove=false

    while (( $# > 0 )); do
        case "$1" in
            -s|--system) system=true ;;
            -r|--remove) remove=true ;;
            -h|--help) show_help; exit 0 ;;
            --system=*|--remove=*|--help=*) fail "${1%%=*} takes no value." ;;
            *) fail "Unknown option: $1 (see --help)" ;;
        esac
        shift
    done

    if [[ "$system" == true ]]; then
        root="$system_root"
    else
        [[ "$EUID" -ne 0 ]] || fail "As root, add --system, or run it as the user who should get the fonts."
        root="$user_root"
    fi
    command -v fc-cache >/dev/null || fail "fc-cache not found. Install fontconfig first."

    if [[ "$remove" == true ]]; then
        for entry in "${fonts[@]}"; do
            dir="${entry%%|*}"
            if [[ -d "$root/$dir" ]]; then
                as_owner rm -rf -- "${root:?}/$dir"
                log "Removed $root/$dir"
            fi
        done
        as_owner fc-cache -f "$root" 2>/dev/null || true
        log "Done. Restart open apps so they stop listing the fonts."
        return 0
    fi

    command -v curl >/dev/null || fail "curl not found. Install curl first."
    command -v tar >/dev/null || fail "tar not found. Install tar first."

    user_agent="${USER_AGENT:-}"
    if [[ -z "$user_agent" ]] && ! user_agent="$(chrome_user_agent)"; then
        user_agent=""
        warn "No browser User-Agent is available (see above), so the downloads use curl's own. GitHub accepts that."
    fi
    curl_args=(-fL --retry 2 --connect-timeout 20)
    if [[ -n "$user_agent" ]]; then
        curl_args+=(-A "$user_agent")
    fi

    work_dir="$(mktemp -d -- "${TMPDIR:-/tmp}/adobe-fonts.XXXXXXXX")"
    as_owner mkdir -p -- "$root"
    total=0

    for entry in "${fonts[@]}"; do
        IFS='|' read -r dir label url <<< "$entry"
        archive="$work_dir/$dir.tar.gz"
        log "Downloading $label..."
        curl "${curl_args[@]}" -sS -o "$archive" "$url" || fail "Could not download $label from $url (curl's reason is above). Check the internet connection, then run this again."

        mkdir -p -- "$work_dir/$dir"
        tar -xzf "$archive" -C "$work_dir/$dir" --strip-components 2 --wildcards '*/OTF/*.otf' ||
            fail "$label: the archive has no OTF folder. Its layout may have changed."
        count="$(find "$work_dir/$dir" -maxdepth 1 -name '*.otf' | wc -l)"
        (( count > 0 )) || fail "$label: no .otf files found in the archive."

        as_owner rm -rf -- "${root:?}/$dir"
        as_owner mkdir -p -- "$root/$dir"
        as_owner install -m 644 -t "$root/$dir" -- "$work_dir/$dir"/*.otf
        log "Installed $count $label fonts in $root/$dir"
        total=$(( total + count ))
    done

    log "Updating the font cache..."
    as_owner fc-cache -f "$root"

    printf '\n%sDone.%s %d fonts installed. Restart open apps to see them.\n' "$GREEN" "$NC" "$total"
    printf '%sIn editors and terminals, pick "Source Code Pro".%s\n' "$DIM" "$NC"

    if [[ "$system" == false ]]; then
        for entry in "${fonts[@]}"; do
            dir="${entry%%|*}"
            if [[ -d "$system_root/$dir" ]]; then
                stale+=("$system_root/$dir")
            fi
        done
        if (( ${#stale[@]} > 0 )); then
            warn "A system-wide copy also exists in: ${stale[*]}"
            warn "Apps may list each font twice. Remove it with: bash ${script_name} --system --remove"
        fi
    fi
}

main "$@"
