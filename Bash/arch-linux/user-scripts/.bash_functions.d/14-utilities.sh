#!/usr/bin/env bash
#
# 14-utilities.sh
#
# Lists these functions, reloads shell files, copies to the clipboard, and
# other small tools.
#

# ==============================================================================
# FUNCTION HELP
# ==============================================================================

func_help() {
    case ${1-} in
        -h|--help) funcs --help ;;
        ''|"''")
            if [[ -n ${2-} ]]; then func_cat "$2"; else funcs; fi ;;
        *) func_search "$@" ;;
    esac
}

# Alias for backward compatibility
alias list_func='func_help'

# Simple function list (replaces list_loaded_functions)
func_list() {
    echo "All Available Functions"
    echo "========================="
    declare -F | awk '{print $3}' | sort | nl -w3 -s'. '
    echo
    echo "Total functions: $(declare -F | wc -l)"
}

alias list_loaded_functions='func_list'

func_search() {
    [[ -n ${1-} ]] || { printf 'Usage: func_search TERM...\n' >&2; return 1; }
    funcs -b -- "$@"
}

func_info() (
    local name line file desc
    name=${1-}
    [[ -n $name ]] || { printf 'Usage: func_info NAME\n' >&2; return 1; }
    shopt -s extdebug
    if ! declare -F -- "$name" >/dev/null; then
        printf 'Function not found: %s\n' "$name" >&2
        return 1
    fi
    read -r name line file < <(declare -F -- "$name")
    printf '%s defined at %s:%s\n' "$name" "$file" "$line"
    desc=$(awk -v name="$name" '$1==name {sub(/^[^ ]+ /,"");print;exit}' \
        "$HOME/.bash_functions.d/function_summaries.txt")
    if [[ -n $desc ]]; then printf 'Description: %s\n' "$desc"; fi
    declare -f -- "$name"
)

func_stats() (
    local dir file listing
    local -a files=()
    dir="$HOME/.bash_functions.d"
    shopt -s globstar nullglob
    for file in "$dir"/**/*.sh; do files+=("${file#"$dir"/}"); done
    ((${#files[@]})) ||
        { printf 'Total files: 0\nTotal functions: 0\n'; return; }
    listing=$(funcs) || listing=""
    printf '%s\n' "$listing" | awk '
        BEGIN {count=ARGC-1;for (i=1;i<=count;i++) {file[i]=ARGV[i];delete ARGV[i]}}
        NF {split($2,a,":"); n[a[1]]++; total++}
        END {
            for (i=1;i<=count;i++) printf "%-32s %d\n", file[i], n[file[i]]
            printf "Total files: %d\nTotal functions: %d\nAverage functions per file: %.1f\n", ARGC-1, total, total/(ARGC-1)
        }' "${files[@]}"
)

func_cat() {
    [[ -n ${1-} ]] || { printf 'Usage: func_cat CATEGORY\n' >&2; return 1; }
    funcs | TERM_QUERY="$1" awk '
        {path=$2; sub(/:[0-9]+$/, "", path)}
        index(tolower(path),tolower(ENVIRON["TERM_QUERY"])) {print;found=1}
        END {exit !found}'
}


# ==============================================================================
# SHELL FILES
# ==============================================================================

sbrc() {
    # Sourcing ~/.bashrc can cd to $HOME, so put the cwd back afterwards.
    local _pwd status
    status=0
    _pwd="$PWD"
    source "$HOME/.bashrc" || status=$?
    if [[ $PWD != "$_pwd" ]]; then builtin cd -- "$_pwd" || return; fi
    (( status == 0 )) || return "$status"
    clear; ls -1AhFv --color --group-directories-first
}

spro() {
    # shellcheck source=/dev/null
    if source "$HOME/.profile"; then
        clear; ls -1AhFv --color --group-directories-first
        echo "The command was a success!"
    else
        echo "The command failed!"
        return 1
    fi
}

# Clear Bash History, in memory and in the history file.
clearh() {
    history -c && history -w || return 1
    clear; ls -1AhFv
    if [[ -t 1 && ! -v NO_COLOR ]]; then
        printf '\n%bBash History Cleared%b\n' "$GREEN" "$NC"
    else
        printf '\nBash History Cleared\n'
    fi
}


# ==============================================================================
# CLIPBOARD
# ==============================================================================

# USAGE: cfc <file name here>
cfc() {
    clear

    if [[ -z "$1" ]]; then
        clear
        echo "The command syntax is shown below"
        echo "cfc INPUT"
        echo "Example: cfc $PWD"
        echo
        return 1
    else
        xclip -i -rmlastnl -selection clipboard < "$1"
    fi
}

# USAGE: cfp <file name here>
cfp() {
    local pipe
    if [[ -z "$*" ]]; then
        clear
        echo "The command syntax is shown below"
        echo "cfp INPUT"
        echo "Example: cfp $PWD"
        echo
        return 1
    else
        pipe="$*"
    fi

    IFS= read -r -d '' pipe < <(readlink -fz -- "$pipe") || return 1
    printf '%s' "$pipe" | xclip -i -selection clipboard || return
    clear
}

# EXAMPLE: ct This is so cool
# OUTPUT WHEN PASTED: This is so cool
ct() {
    local pipe
    if [[ -z "$*" ]]; then
        echo
        echo "The command syntax is shown below"
        echo "ct INPUT"
        echo "Example: ct $PWD"
        echo
        return 1
    else
        pipe="$*"
    fi
    printf '%s' "$pipe" | xclip -i -selection clipboard
}


# ==============================================================================
# TIME
# ==============================================================================

# Get current time
st() {
    date +%r
}

gettime() {
  local CYAN RESET local_time date_full utc_time epoch day_year week_num tz_name tz_offset up fields
  CYAN='' RESET=''
  if [[ -t 1 && ! -v NO_COLOR && ${TERM:-dumb} != dumb ]]; then
    CYAN=$'\e[36m' RESET=$'\e[0m'
  fi
  printf -v epoch '%(%s)T' -1
  fields=$(date -d "@$epoch" '+%T|%A, %d %B %Y|%j|%V|%Z|%:::z') || return
  IFS='|' read -r local_time date_full day_year week_num tz_name tz_offset <<< "$fields"
  utc_time=$(date -u -d "@$epoch" +%T) || return
  if [[ -z ${TZ-} ]] && command -v timedatectl >/dev/null; then
    if fields=$(timedatectl show -p Timezone --value 2>/dev/null) && [[ -n $fields ]]; then
      tz_name=$fields
    fi
  fi
  up=$(uptime -p) || return
  up=${up#up }

  # Output
  echo -e "${CYAN}Local Time:${RESET}    ${local_time}"
  echo -e "${CYAN}Date:${RESET}          ${date_full}"
  echo -e "${CYAN}Timezone:${RESET}      ${tz_name} (UTC${tz_offset})"
  echo -e "${CYAN}UTC Time:${RESET}      ${utc_time}"
  echo -e "${CYAN}Epoch:${RESET}         ${epoch}"
  echo -e "${CYAN}Day of Year:${RESET}   ${day_year}"
  echo -e "${CYAN}ISO Week #:${RESET}    ${week_num}"
  echo -e "${CYAN}Uptime:${RESET}        ${up}"
}

# Optional shortcut:
alias ti='gettime'


# ==============================================================================
# SCRIPT DOWNLOADS
# ==============================================================================

# pacman and reflector entries make this menu Arch-only.
if [[ -f /etc/arch-release ]]; then
    # GitHub Script-Repo Script Menu
    script_repo() {
      local answer dir opt pkg_name REPLY
      local -a options=()
      echo "Select a script to install:"
      options=(
        [1]="Linux Build Menu"
        [2]="Build All GNU Scripts"
        [3]="Build All GitHub Scripts"
        [4]="Install GCC Latest Version"
        [5]="Install Clang"
        [6]="Install Latest 7-Zip Version"
        [7]="Install ImageMagick 7"
        [8]="Compile FFmpeg from Source"
        [9]="Install OpenSSL Latest Version"
        [10]="Install Rust Programming Language"
        [11]="Install Essential Build Tools"
        [12]="Install Aria2 with Enhanced Configurations"
        [13]="Update Pacman Mirrorlist"
        [14]="Add Bash Function Categories"
        [15]="Install Adobe Source Fonts"
        [16]="Arch Package Downloader"
        [17]="Install Tilix"
        [18]="Install Python 3 (latest release)"
        [19]="Build the Latest WSL2 Kernel"
        [20]="Enhance GParted with Extra Functionality"
        [21]="Quit"
      )

      select opt in "${options[@]}"; do
        [[ -n $opt ]] || { printf 'Invalid option %s\n' "$REPLY"; continue; }
        case $REPLY in
          1) _run_download https://build-menu.optimizethis.net ;;
          2) _run_download https://build-all-gnu.optimizethis.net ;;
          3) _run_download https://build-all-git.optimizethis.net ;;
          4)
            # gcc.optimizethis.net serves install_gcc.py, which runs as your
            # user.
            (
                dir=$(mktemp -d) || exit
                trap 'rm -rf -- "$dir"' EXIT
                _review_download https://gcc.optimizethis.net \
                    "$dir/install_gcc.py" 'Run this script as your user' || exit
                "$HOME/miniconda3/bin/python" "$dir/install_gcc.py"
            ) ;;
          5) _run_download https://build-clang.optimizethis.net user clang ;;
          6) _run_download https://7zip.optimizethis.net ;;
          7|8)
            read -r -p \
                "Fetch the current builder from GitHub and run $opt? [y/N] " \
                answer || return 1
            [[ ${answer,,} == y || ${answer,,} == yes ]] || return 1
            if [[ $REPLY == 7 ]]; then
                _run_media_builder imagemagick-build-script build-magick.py \
                    --build
            else
                ffs
            fi ;;
          9) _run_download https://ossl.optimizethis.net user openssl ;;
          10) _run_download https://sh.rustup.rs ;;
          11) _run_download https://build-tools.optimizethis.net sudo ;;
          12) _run_download https://aria2.optimizethis.net ;;
          13) sudo reflector --latest 20 --sort rate \
                --save /etc/pacman.d/mirrorlist ;;
          14) _run_download https://user-scripts.optimizethis.net ;;
          15) _run_download https://adobe-fonts.optimizethis.net ;;
          16)
            read -rp "Enter a package name: " pkg_name || return 1
            sudo pacman -S -- "$pkg_name" ;;
          17) echo 'Tilix is in the AUR, not the official repositories. Install it with an AUR helper, for example: yay -S tilix' ;;
          18) _run_download https://python3.optimizethis.net user python3 ;;
          19) _run_media_builder wsl2-kernel-build-script build-kernel.sh ;;
          20) _run_download https://gparted.optimizethis.net ;;
          21) return 0 ;;
          *) printf 'Invalid option %s\n' "$REPLY"; continue ;;
        esac
        return $?
      done
    }
fi


# ==============================================================================
# MISCELLANEOUS
# ==============================================================================

box_out_banner() {
    local line message space width
    message="$*"
    width=$((${#message} + 2))
    printf -v space '%*s' "$width" ''
    line=${space// /-}

    if [[ -t 1 ]] && command -v tput &>/dev/null; then
        tput bold
        tput setaf 3
    fi
    printf ' %s\n|%s|\n| ' "$line" "$space"
    if [[ -t 1 ]] && command -v tput &>/dev/null; then
        tput setaf 4
    fi
    printf '%s' "$message"
    if [[ -t 1 ]] && command -v tput &>/dev/null; then
        tput setaf 3
    fi
    printf ' |\n|%s|\n %s\n' "$space" "$line"
    if [[ -t 1 ]] && command -v tput &>/dev/null; then
        tput sgr0
    fi
}

# Reloading Bash leaves deleted functions in memory. Preserve unrelated
# definitions.
if [[ $(declare -f display_help) \
    == *"Calculate the number of downvotes on a Reddit post."* ]]; then
    unset -f display_help
fi

# Reddit Downvote Calculator
rdvc() {
    local total_upvotes upvote_percentage
    total_upvotes='' upvote_percentage=''
    while (($#)); do
        case $1 in
            --upvotes=*|--percentage=*) set -- "${1%%=*}" "${1#*=}" "${@:2}" ;;
        esac
        case $1 in
            -u|--upvotes|-p|--percentage)
                if [[ -z ${2-} || $2 == -* ]]; then
                    printf 'rdvc: %s needs a value\n' "$1" >&2
                    return 2
                fi
                case $1 in
                    -u|--upvotes) total_upvotes=$2 ;;
                    *) upvote_percentage=$2 ;;
                esac
                shift 2 ;;
            -h|--help)
                echo "Usage: rdvc [OPTIONS]"
                echo "Calculate Reddit downvotes based on total upvotes and upvote percentage."
                echo
                echo "Options:"
                echo "  -u, --upvotes       Set the total number of upvotes"
                echo "  -p, --percentage    Set the upvote percentage"
                echo "  -h, --help          Display this help message"
                echo
                return 0
                ;;
            *)
                echo "Error: Unknown option '$1'."
                echo "Use -h or --help for usage information."
                return 1
                ;;
        esac
    done

    if [[ ! $total_upvotes =~ ^[1-9][0-9]*$ ||
        ! $upvote_percentage =~ ^[0-9]+([.][0-9]+)?$ ]]; then
        printf 'rdvc: provide positive upvotes and a percentage up to 100.\n' >&2
        return 2
    fi
    awk -v u="$total_upvotes" -v p="$upvote_percentage" 'BEGIN {
        if (p <= 0 || p > 100) {print "Percentage must be above 0 and at most 100." > "/dev/stderr"; exit 2}
        printf "Upvote percentage ranges for the first %d downvotes:\n", u
        for (i=1; i<u; i++)
            printf "Downvotes %d: %.2f%% to %.2f%%\n", i, u*100/(u+i), u*100/(u+i+1)+0.01
        printf "Downvotes %d: 50.00%% and lower\n", u
        printf "\nTotal upvotes: %d\nUpvote percentage: %s%%\nCalculated downvotes: %d\n", u, p, int(u*100/p+0.5)-u
    }'
}

perf_snapshot() {
    echo "System Performance Snapshot"
    echo "==============================="
    echo "Timestamp: $(date)"
    echo

    # CPU usage
    echo "CPU Usage:"
    LC_ALL=C top -bn1 | LC_ALL=C awk -F'[ ,]+' '/Cpu\(s\)/ {
            for (i=2; i<=NF; i++) if ($i == "id") {
                printf "  %.1f%%\n", 100 - $(i-1)
                found=1
            }
        } END { if (!found) print "  CPU usage unavailable" }'

    # Memory usage
    echo
    echo "Memory Usage:"
    free -m | awk 'NR==2{printf "  Memory: %s/%s MiB (%.1f%%)\n", $3, $2, ($2 ? $3*100/$2 : 0)}'

    # Load average
    echo
    echo "Load Average:"
    uptime | awk -F'load average:' '{printf "  %s\n", $2}'

    # Disk I/O
    echo
    echo "Disk Usage:"
    df -h / | awk 'NR==2{printf "  Root: %s/%s (%s)\n", $3, $2, $5}'

    # Top processes by CPU
    echo
    echo "Top CPU Processes:"
    ps aux --sort=-%cpu | head -n 6 | tail -n 5 |
        awk '{printf "  %-12s %5s%% %s\n", $1, $3, $11}'

    # Top processes by memory
    echo
    echo "Top Memory Processes:"
    ps aux --sort=-%mem | head -n 6 | tail -n 5 |
        awk '{printf "  %-12s %5s%% %s\n", $1, $4, $11}'
}

watch_log() (
    local line color
    local -a reader=()
    if [[ -n ${1-} ]]; then
        reader=(tail -f -- "$1")
    else
        reader=(journalctl -f --no-pager)
    fi
    set -o pipefail
    "${reader[@]}" | while IFS= read -r line; do
        color=''
        if [[ -t 1 && ! -v NO_COLOR && ${TERM:-dumb} != dumb ]]; then
            case ${line,,} in
                *error*) color=31 ;;
                *warning*) color=33 ;;
                *info*) color=32 ;;
            esac
        fi
        if [[ $color ]]; then
            printf '\033[%sm%s\033[0m\n' "$color" "$line"
        else
            printf '%s\n' "$line"
        fi
    done
)

# Expand common Conda, Git, and Pip shortcuts at the start of a command line.
_command_shortcut_completion() {
    case "${COMP_WORDS[0]}" in
        ca)    COMPREPLY=('conda activate ') ;;
        ci)    COMPREPLY=('conda install ') ;;
        cel)   COMPREPLY=('conda env list ') ;;
        cc)    COMPREPLY=('conda create --name ') ;;
        crm)   COMPREPLY=('conda env remove --name ') ;;
        cr)    COMPREPLY=('conda run --name ') ;;
        cu)    COMPREPLY=('conda update ') ;;
        gad)   COMPREPLY=('git add ') ;;
        gc)    COMPREPLY=('git clone ') ;;
        gcm)   COMPREPLY=('git commit --message ') ;;
        gp)    COMPREPLY=('git pull ') ;;
        gps)   COMPREPLY=('git push ') ;;
        gst)   COMPREPLY=('git status --short --branch ') ;;
        pipc)  COMPREPLY=('pip check ') ;;
        pipf)  COMPREPLY=('pip freeze ') ;;
        pipi)  COMPREPLY=('pip install ') ;;
        plist) COMPREPLY=('pip list ') ;;
        preq)  COMPREPLY=('pip install --requirement ') ;;
        pshow) COMPREPLY=('pip show ') ;;
        pipun) COMPREPLY=('pip uninstall ') ;;
        pipiu) COMPREPLY=('pip install --upgrade ') ;;
        *)     COMPREPLY=(); return 0 ;;
    esac

    compopt -o noquote -o nospace
}

# Keep Bash's normal command and filename completion as the fallback.
complete -o bashdefault -o default -F _command_shortcut_completion -I
