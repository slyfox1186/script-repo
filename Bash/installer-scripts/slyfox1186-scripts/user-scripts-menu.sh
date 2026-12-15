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

# One line of 8 to 512 printable ASCII characters; anything else could break
# or inject an HTTP header.
valid_user_agent() {
    [[ $1 =~ ^[[:print:]]{8,512}$ && $1 != *[![:ascii:]]* ]]
}
# Purpose: pick categories of ready-made Bash functions and add them to your shell
# GitHub:  https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/slyfox1186-scripts/user-scripts-menu.sh
# Script version: 2.0

set -Eeuo pipefail

script_ver="2.0"
script_name="user-scripts-menu.sh"
raw_base="https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash"
target="$HOME/.bash_functions.d"
manifest="$target/.installed-by-script-repo"
bashrc="$HOME/.bashrc"
begin_mark="# >>> script-repo bash functions >>>"
end_mark="# <<< script-repo bash functions <<<"
work_dir=""
curl_ua=()

# 13-ai-tools.sh is left out: it drives the author's own AI command-line tools.
categories=(
    "01|01-gui-apps.sh|Desktop apps: open editors, browser and file manager"
    "02|02-filesystem.sh|Files and folders: make, find, count, copy, permissions|Also changes cd: after each change it clears the screen and lists the folder."
    "03|03-text-processing.sh|Text: dedupe lines, search and replace, clean files"
    "04|04-compression.sh|Archives: zip, 7z, tar and extracting"
    "05|05-package-management.sh|Packages: update, search, list, fix the package manager"
    "06|06-system-admin.sh|System: hardware info, temperatures, services, logs"
    "07|07-process-management.sh|Processes: find, monitor and stop programs and ports"
    "08|08-dev-tools.sh|Development: compilers, pip, ShellCheck, build helpers"
    "09|09-file-analysis.sh|Disk usage: biggest files, images and videos"
    "10|10-security.sh|Security: SSH keys and firewall"
    "11|11-networking.sh|Networking: downloads, IP addresses, ports"
    "12|12-multimedia.sh|Media: FFmpeg shortcuts, media info, images"
    "14|14-utilities.sh|Shell helpers: browse your functions, reload settings"
)
# Functions in these categories call functions defined in the listed ones.
declare -A needs=()
needs=([04]="02" [05]="07" [06]="07" [08]="07 14" [11]="05 07" [14]="11 12")
search_files=(function-search.sh function_summaries.txt)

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
${BOLD}Bash function picker${NC} ${DIM}version ${script_ver}${NC}
Adds categories of ready-made Bash functions to your shell. You choose which;
nothing else in your setup is replaced. Run ${CYAN}funcs WORD${NC} afterwards to find
the function you need by name or purpose.

${BOLD}USAGE${NC}
  bash ${script_name} [OPTION]...

${BOLD}OPTIONS${NC}
  ${CYAN}-c${NC}, ${CYAN}--categories LIST${NC}  Install these without asking, for example 02,04,09
                        or all.
  ${CYAN}-l${NC}, ${CYAN}--list${NC}             Show the categories with example functions, then stop.
  ${CYAN}-r${NC}, ${CYAN}--remove${NC}           Remove everything this script installed, then stop.
      ${CYAN}--source DIR${NC}       Install from a local copy of the repository's
                        Bash folder instead of downloading.
  ${CYAN}-h${NC}, ${CYAN}--help${NC}             Show this help and exit.

${BOLD}WHAT IT CHANGES${NC}
  Copies the chosen files into ~/.bash_functions.d and adds one marked block
  to ~/.bashrc that loads them, unless ~/.bashrc already loads that folder.
  Both are backed up first (*.backup-DATE). Categories that need another one
  bring it along. --remove deletes only the files it recorded and the block.

${BOLD}EXAMPLES${NC}
  bash ${script_name}
      Show the categories and pick by number.
  bash ${script_name} --categories 02,04,09
      Install files, archives and disk usage functions.
  bash ${script_name} --remove
      Undo the install.

${BOLD}REQUIREMENTS${NC}
  Bash 4.4 or newer and curl. Debian, Ubuntu and Arch get functions written
  for their package manager; other systems get all but the Packages category.
EOF
}

# Prints the library folder for this system and whether the Packages
# category fits it.
pick_library() {
    if command -v pacman >/dev/null; then
        printf 'arch-linux/user-scripts/.bash_functions.d yes\n'
    elif command -v apt >/dev/null; then
        printf 'ubuntu-scripts/resolute-raccoon/user-scripts/.bash_functions.d yes\n'
    else
        printf 'ubuntu-scripts/resolute-raccoon/user-scripts/.bash_functions.d no\n'
    fi
}

fetch_library() {
    local source_dir library file entry
    local -a files=()
    source_dir="$1"
    library="$2"
    files=("${search_files[@]}")
    for entry in "${categories[@]}"; do
        IFS='|' read -r _ file _ <<< "$entry"
        files+=("$file")
    done
    for file in "${files[@]}"; do
        if [[ -n "$source_dir" ]]; then
            cp -- "$source_dir/$library/$file" "$work_dir/$file" || fail "Not found: $source_dir/$library/$file"
        else
            curl -fsSL --retry 2 "${curl_ua[@]}" -o "$work_dir/$file" "$raw_base/$library/$file" ||
                fail "Could not download $file from GitHub (curl's reason is above). Check the internet connection, then run this again."
        fi
    done
}

function_names() {
    grep -oE '^[A-Za-z][A-Za-z0-9_-]*\(\) *\{' -- "$1" | sed 's/().*//'
}

print_categories() {
    local entry number file label note count examples
    for entry in "${categories[@]}"; do
        IFS='|' read -r number file label note <<< "$entry"
        count="$(function_names "$work_dir/$file" | wc -l)"
        examples="$(function_names "$work_dir/$file" | head -6 | paste -sd' ')"
        printf '  %s%s%s  %s %s(%d)%s\n' "$CYAN" "$number" "$NC" "$label" "$DIM" "$count" "$NC"
        printf '      %s%s%s\n' "$DIM" "$examples" "$NC"
        if [[ -n "$note" ]]; then
            printf '      %s%s%s\n' "$YELLOW" "$note" "$NC"
        fi
    done
}

# True when ~/.bashrc already sources ~/.bash_functions.d, directly or
# through ~/.bash_functions, so a second loader would load everything twice.
bashrc_loads_target() {
    [[ -f "$bashrc" ]] || return 1
    grep -qF "$begin_mark" -- "$bashrc" && return 0
    grep -q '\.bash_functions\.d' -- "$bashrc" && return 0
    grep -q '\.bash_functions\b' -- "$bashrc" && [[ -f "$HOME/.bash_functions" ]] &&
        grep -q '\.bash_functions\.d' -- "$HOME/.bash_functions"
}

remove_install() {
    local file stamp
    [[ -f "$manifest" ]] || fail "Nothing to remove: $manifest not found."
    while IFS= read -r file; do
        [[ -n "$file" && "$file" != */* ]] || continue
        rm -f -- "${target:?}/$file"
    done < "$manifest"
    rm -f -- "$manifest"
    rmdir -- "$target" 2>/dev/null || true
    log "Removed the installed function files."

    if [[ -f "$bashrc" ]] && grep -qF "$begin_mark" -- "$bashrc"; then
        stamp="$(date +%Y%m%d-%H%M%S)"
        cp -p -- "$bashrc" "$bashrc.backup-$stamp"
        sed -i "/^${begin_mark}\$/,/^${end_mark}\$/d" -- "$bashrc"
        log "Removed the loader block from ~/.bashrc (backup: $bashrc.backup-$stamp)."
    fi
    log "Done. Open a new terminal to finish."
}

main() {
    local selection list_only remove source_dir library packages_fit entry number file label stamp count dep user_agent changed
    local -a chosen=() wanted=() installed=() valid=()
    local -A known=() picked=()
    selection=""
    list_only=false
    remove=false
    source_dir=""

    while (( $# > 0 )); do
        case "$1" in
            -c|--categories|--source)
                (( $# >= 2 )) || fail "$1 needs a value."
                if [[ "$1" == --source ]]; then
                    source_dir="$2"
                else
                    selection="$2"
                fi
                shift
                ;;
            --categories=*) selection="${1#*=}" ;;
            --source=*) source_dir="${1#*=}" ;;
            -l|--list) list_only=true ;;
            -r|--remove) remove=true ;;
            -h|--help) show_help; exit 0 ;;
            --list=*|--remove=*|--help=*) fail "${1%%=*} takes no value." ;;
            *) fail "Unknown option: $1 (see --help)" ;;
        esac
        shift
    done

    (( BASH_VERSINFO[0] > 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] >= 4) )) ||
        fail "The functions need Bash 4.4 or newer."
    [[ "$EUID" -ne 0 ]] || fail "Run this as the user whose shell should get the functions, not as root."

    if [[ "$remove" == true ]]; then
        remove_install
        return 0
    fi

    read -r library packages_fit < <(pick_library)
    for entry in "${categories[@]}"; do
        if [[ "$packages_fit" == no && "$entry" == 05\|* ]]; then
            warn "No apt or pacman found, so the Packages category is left out."
            continue
        fi
        valid+=("$entry")
    done
    categories=("${valid[@]}")
    if [[ -n "$source_dir" ]]; then
        source_dir="$(realpath -- "$source_dir")"
    else
        command -v curl >/dev/null || fail "curl is not installed. Install it with your package manager, then run this again."
        # GitHub serves these files without a browser User-Agent, so a failed
        # lookup is shown and the download continues with curl's own.
        if [[ -n ${USER_AGENT:-} ]]; then
            valid_user_agent "$USER_AGENT" ||
                fail "USER_AGENT is set but is not one line of 8 to 512 printable ASCII characters. Set it to a browser User-Agent string, or unset it to look one up, then run this again."
            curl_ua=(-A "$USER_AGENT")
        elif user_agent=$(chrome_user_agent) && valid_user_agent "$user_agent"; then
            curl_ua=(-A "$user_agent")
        else
            warn "No browser User-Agent is available (see above), so downloads use curl's own, which GitHub accepts."
        fi
    fi

    work_dir="$(mktemp -d -- "${TMPDIR:-/tmp}/bash-functions.XXXXXXXX")"
    fetch_library "$source_dir" "$library"

    printf '%sBash function categories%s\n\n' "$BOLD" "$NC"
    print_categories
    echo
    if [[ "$list_only" == true ]]; then
        printf '%sInstall some with: bash %s --categories 02,04%s\n' "$DIM" "$script_name" "$NC"
        return 0
    fi

    if [[ -z "$selection" ]]; then
        [[ -t 0 ]] || fail "Choose categories with --categories LIST (see --help)."
        read -rp "Numbers to install (for example 2 4 9), or all: " selection
    fi
    [[ -n "${selection// /}" ]] || fail "Nothing chosen."

    for entry in "${categories[@]}"; do
        IFS='|' read -r number _ _ <<< "$entry"
        known["$number"]=1
    done
    if [[ "${selection,,}" == all ]]; then
        wanted=("${!known[@]}")
    else
        read -ra wanted <<< "${selection//,/ }"
    fi
    for number in "${wanted[@]}"; do
        [[ "$number" =~ ^[0-9]+$ ]] || fail "Not a category number: $number"
        printf -v number '%02d' "$((10#$number))"
        [[ -n "${known[$number]:-}" ]] || fail "No category $number. See the list above."
        picked["$number"]=1
    done
    # Follow dependencies until nothing new is added, since they chain.
    changed=true
    while [[ $changed == true ]]; do
        changed=false
        for number in "${!picked[@]}"; do
            for dep in ${needs[$number]:-}; do
                [[ -z "${picked[$dep]:-}" ]] || continue
                if [[ -z "${known[$dep]:-}" ]]; then
                    warn "Category $number uses category $dep, which this system does not offer; a few of its functions will not work."
                    # Marked so the warning is not repeated; only offered categories are installed.
                    picked["$dep"]=unavailable
                    continue
                fi
                picked["$dep"]=1
                changed=true
                log "Category $number needs $dep, so $dep is included."
            done
        done
    done

    stamp="$(date +%Y%m%d-%H%M%S)"
    if [[ -d "$target" && -n "$(ls -A -- "$target")" ]]; then
        cp -a -- "$target" "$target.backup-$stamp"
        log "Backed up your existing ~/.bash_functions.d to $target.backup-$stamp"
    fi
    mkdir -p -- "$target"

    count=0
    for entry in "${categories[@]}"; do
        IFS='|' read -r number file label _ <<< "$entry"
        [[ -n "${picked[$number]:-}" ]] || continue
        install -m 644 -- "$work_dir/$file" "$target/$file"
        installed+=("$file")
        chosen+=("$label")
        count=$(( count + $(function_names "$work_dir/$file" | wc -l) ))
    done
    for file in "${search_files[@]}"; do
        install -m 644 -- "$work_dir/$file" "$target/$file"
        installed+=("$file")
    done
    if [[ -f "$manifest" ]]; then
        mapfile -t -O "${#installed[@]}" installed < "$manifest"
    fi
    printf '%s\n' "${installed[@]}" | sort -u > "$manifest"

    if bashrc_loads_target; then
        log "Your ~/.bashrc already loads ~/.bash_functions.d, so it was left unchanged."
    else
        if [[ -f "$bashrc" ]]; then
            cp -p -- "$bashrc" "$bashrc.backup-$stamp"
            log "Backed up ~/.bashrc to $bashrc.backup-$stamp"
        fi
        cat >> "$bashrc" <<'EOF'

# >>> script-repo bash functions >>>
# Loads ~/.bash_functions.d. Remove with: bash user-scripts-menu.sh --remove
if [[ -d "$HOME/.bash_functions.d" ]]; then
    BLUE='\033[0;34m' CYAN='\033[0;36m' GREEN='\033[0;32m'
    RED='\033[0;31m' YELLOW='\033[0;33m' NC='\033[0m'
    if shopt -q expand_aliases; then
        __sr_aliases=true
        shopt -u expand_aliases
    fi
    for __sr_file in "$HOME/.bash_functions.d"/*.sh; do
        [[ -f "$__sr_file" ]] && source "$__sr_file"
    done
    [[ "${__sr_aliases:-}" == true ]] && shopt -s expand_aliases
    unset __sr_file __sr_aliases
fi
# <<< script-repo bash functions <<<
EOF
        log "Added a loader block to ~/.bashrc."
    fi

    printf '\n%sDone.%s Installed %d functions:\n' "$GREEN" "$NC" "$count"
    printf '  %s\n' "${chosen[@]}"
    printf '\nOpen a new terminal, then try %sfuncs zip%s or %sfuncs --help%s.\n' "$CYAN" "$NC" "$CYAN" "$NC"
    # funcs (function-search.sh) is written for GNU awk; Debian and Ubuntu
    # ship mawk as awk and leave gawk out.
    if ! command -v gawk >/dev/null; then
        if command -v apt >/dev/null; then
            warn "funcs needs GNU awk. Install it with: sudo apt install gawk"
        else
            warn "funcs needs GNU awk (gawk). Install it with your package manager."
        fi
    fi
    printf '%sTo undo: bash %s --remove%s\n' "$DIM" "$script_name" "$NC"
}

main "$@"
