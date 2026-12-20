#!/usr/bin/env bash
#
# 11-networking.sh
#
# Downloads files, checks addresses and ports, and (on JDESKTOP) connects to
# JSERVERPC.
#

# ==============================================================================
# DOWNLOADS
# ==============================================================================

# Start the aria2 daemon in the background.
aria2_on() {
    if aria2c --user-agent="${USER_AGENT:?USER_AGENT is not set}" \
        --conf-path="$HOME/.aria2/aria2.conf" --daemon=true; then
        echo
        echo "Command Executed Successfully"
    else
        echo
        echo "Command Failed"
        return 1
    fi
}

# Stop aria2 daemon
aria2_off() {
    clear
    kill_process -f '(^|/)aria2c .*--daemon(=true)?( |$)'
}

aria2_download() {
    local output_path url user_agent rc bg_job self_pgid fg_pgid out_dir \
        out_file
    local -a cookie_args=()
    output_path=""
    url=""
    user_agent=""
    rc=""

    if [[ -z "${USER_AGENT:-}" ]]; then
        printf 'Error: USER_AGENT is not set (it is exported in ~/.bashrc)\n' >&2
        return 1
    fi
    user_agent="$USER_AGENT"

    while (( $# > 0 )); do
        case "$1" in
            -o)
                if [[ -z "${2:-}" || "${2:0:1}" == "-" ]]; then
                    printf 'Error: -o requires a path argument\n' >&2
                    printf 'Usage: aria2_download -o <output_path> <URL>\n' >&2
                    return 1
                fi
                output_path="$2"
                shift 2
                ;;
            -o=*)
                printf 'Use -o PATH with a space.\n' >&2
                return 2
                ;;
            -o*)
                output_path="${1#-o}"
                shift
                ;;
            -h|--help)
                printf 'Usage: aria2_download -o <output_path> <URL>\n'
                printf '  -o <path>   Output file (relative or absolute). Required.\n'
                printf '  <URL>       Source URL. Required.\n'
                printf '  Existing output files are overwritten; partial downloads restart.\n'
                return 0
                ;;
            --)
                shift
                if [[ -z "$url" && $# -gt 0 ]]; then
                    url="$1"
                    shift
                fi
                ;;
            -*)
                printf 'Error: unknown option: %s\n' "$1" >&2
                printf 'Usage: aria2_download -o <output_path> <URL>\n' >&2
                return 1
                ;;
            *)
                if [[ -z "$url" ]]; then
                    url="$1"
                else
                    printf 'Error: unexpected extra argument: %s\n' "$1" >&2
                    printf 'Usage: aria2_download -o <output_path> <URL>\n' >&2
                    return 1
                fi
                shift
                ;;
        esac
    done

    if [[ -z "$output_path" ]]; then
        printf 'Error: missing required argument -o <output_path>\n' >&2
        printf 'Usage: aria2_download -o <output_path> <URL>\n' >&2
        return 1
    fi

    if [[ -z "$url" ]]; then
        if [[ -t 0 ]]; then
            # Paste-safe: input read here is never shell-parsed, so '&' in URLs
            # is harmless
            read -rep "Enter the URL: " url
        fi
        if [[ -z "$url" ]]; then
            printf 'Error: missing required URL argument\n' >&2
            printf 'Usage: aria2_download -o <output_path> <URL>\n' >&2
            return 1
        fi
    fi

    # Detect being launched as a background job: an unquoted URL containing '&'
    # makes bash split the command there, backgrounding adl with a truncated
    # URL.
    bg_job=0
    if [[ -t 2 ]]; then
        self_pgid=$(ps -o pgid= -p "$BASHPID" 2>/dev/null | tr -d ' ')
        fg_pgid=$(ps -o tpgid= -p "$BASHPID" 2>/dev/null | tr -d ' ')
        if [[ -n "$self_pgid" && -n "$fg_pgid" &&
            "$self_pgid" != "$fg_pgid" ]]; then
            bg_job=1
            printf '\nWARNING: adl is running as a BACKGROUND job.\n' >&2
            printf 'Your URL likely contained an unquoted "&" and bash split the command there.\n' >&2
            printf 'URL as received (possibly truncated): %s\n' "$url" >&2
            printf 'Tip: wrap the URL in single quotes, or run plain "adl -o <file>" and paste the URL at the prompt.\n\n' >&2
        fi
    fi

    if ! command -v aria2c >/dev/null 2>&1; then
        printf 'Error: aria2c is not installed or not in PATH\n' >&2
        return 1
    fi

    if [[ "$output_path" == */* ]]; then
        out_dir="$(dirname -- "$output_path")"
        out_file="$(basename -- "$output_path")"
    else
        out_dir="."
        out_file="$output_path"
    fi

    if [[ ! -d "$out_dir" ]]; then
        if ! mkdir -p -- "$out_dir"; then
            printf 'Error: failed to create output directory: %s\n' \
                "$out_dir" >&2
            return 1
        fi
    fi

    if [[ -f "$HOME/.aria2/cookies.txt" ]]; then
        cookie_args=(--load-cookies="$HOME/.aria2/cookies.txt")
    fi

    clear

    # Keep the original aggressive splitting settings for large single-file
    # downloads. Removing the control file prevents aria2 from resuming despite
    # allow-overwrite.
    aria2c \
        --no-conf=true \
        "${cookie_args[@]}" \
        --dir="$out_dir" \
        --out="$out_file" \
        --max-connection-per-server=16 \
        --split=16 \
        --min-split-size=1M \
        --file-allocation=falloc \
        --enable-mmap=true \
        --disk-cache=64M \
        --continue=false \
        --max-tries=3 \
        --retry-wait=10 \
        --connect-timeout=30 \
        --timeout=60 \
        --max-file-not-found=3 \
        --auto-file-renaming=false \
        --allow-overwrite=true \
        --remove-control-file=true \
        --check-certificate=true \
        --remote-time=true \
        --summary-interval=0 \
        --show-console-readout=true \
        --console-log-level=warn \
        --user-agent="$user_agent" \
        -- "$url"

    rc=$?

    if (( bg_job )); then
        printf '\n[adl] Background download finished (exit %d). Your prompt is free - press Enter.\n' "$rc" >&2
    fi
    return "$rc"
}

# adl differs by PC: JSERVERPC keeps its FILENAME URL form that uses
# ~/.aria2/aria2.conf.
if [[ $HOSTNAME == JSERVERPC ]]; then
    # Usage: adl FILENAME URL
    # Downloads URL with the aria2 configuration in ~/.aria2. A FILENAME
    # without an extension gets .mp4.
    adl() {
        local file url

        if (($# != 2)); then
            echo "Error: Two arguments are required: output file and download URL"
            return 1
        fi
        if ! command -v aria2c &>/dev/null; then
            echo "aria2c is not installed. Install it with: sudo apt -y install aria2"
            return 1
        fi
        if [[ ! -f "$HOME/.aria2/aria2.conf" ]]; then
            echo "The aria2 configuration is missing: $HOME/.aria2/aria2.conf"
            return 1
        fi

        file="$1"
        url="$2"
        [[ "${file##*/}" == *.* ]] || file+=".mp4"
        aria2c --user-agent="${USER_AGENT:?USER_AGENT is not set}" \
            --conf-path="$HOME/.aria2/aria2.conf" --out="$file" "$url"
    }
else
    alias adl='aria2_download'
fi

padl() {
    local clipboard output_file url
    local -a args=()

    # Get the clipboard contents (clipboard text is never shell-parsed, so URLs
    # containing '&' or '?' are safe here - no quoting needed)
    if [[ -n "$WAYLAND_DISPLAY" ]] && command -v wl-paste >/dev/null 2>&1; then
        clipboard=$(wl-paste --no-newline 2>/dev/null)
    elif command -v xclip >/dev/null 2>&1; then
        clipboard=$(xclip -o -selection clipboard 2>/dev/null)
    elif command -v pwsh.exe >/dev/null 2>&1; then
        clipboard=$(pwsh.exe -Command "Get-Clipboard")
    else
        echo "Error: no clipboard tool found (need wl-paste, xclip, or pwsh.exe)"
        return 1
    fi

    # Split the clipboard contents into an array using whitespace as the
    # delimiter
    IFS=' ' read -r -a args <<< "$clipboard"

    # Check if the number of arguments is less than 2
    if [[ ${#args[@]} -lt 2 ]]; then
        echo "Error: Two arguments are required: output file and download URL"
        echo "Clipboard should contain: <output_file> <url>"
        return 1
    fi

    # Extract the first argument as the output file
    output_file="${args[0]}"

    # Extract the remaining arguments as the download URL and remove trailing
    # whitespace
    url=$(echo "${args[@]:1}" | tr -d '[:space:]')

    # Call aria2_download with the output file and URL as separate arguments
    aria2_download -o "$output_file" "$url"
}

dlnow() (
    local url path name temp title heading example reset
    if [[ ${1-} == -h || ${1-} == --help ]]; then
        if (($# != 1)); then
            printf 'Usage: dlnow --help\n' >&2
            return 2
        fi
        title=''
        heading=''
        example=''
        reset=''
        if [[ -t 1 && ! -v NO_COLOR && ${TERM-} != dumb ]]; then
            title=$'\e[1;36m'
            heading=$'\e[1;33m'
            example=$'\e[32m'
            reset=$'\e[0m'
        fi
        cat <<EOF
${title}dlnow${reset}   Download a file from a URL

${heading}Usage${reset}
  ${example}dlnow URL [DESTINATION]${reset}
  ${example}dlnow -h | --help${reset}

${heading}Examples${reset}
  repo=https://raw.githubusercontent.com/slyfox1186/script-repo
  url="\$repo/refs/heads/main/Python/llama_cpp_installer.py"

  ${example}dlnow "\$url"${reset}                      # Keep the URL filename here
  ${example}dlnow "\$url" NAME.py${reset}              # Choose a filename here
  ${example}dlnow "\$url" ./scripts/NAME.py${reset}    # Relative path
  ${example}dlnow "\$url" /tmp/NAME.py${reset}         # Absolute path
  ${example}dlnow "\$url" ./scripts/${reset}           # Keep the URL filename there

The destination directory must exist. Existing files are preserved.
The downloaded file is set to mode 777.
EOF
        return
    fi
    if (($# < 1 || $# > 2)) || [[ -z $1 || ( $# == 2 && -z ${2-} ) ]]; then
        printf 'Usage: dlnow URL [DESTINATION]\nRun dlnow --help for examples.\n' >&2
        return 2
    fi

    url=$1
    name=${2-.}
    if [[ -d $name ]]; then
        path=${url%%[?#]*}
        path=${path#*://}
        if [[ $path != */* || $path == */ ]]; then
            printf 'dlnow: supply an output filename.\n' >&2
            return 2
        fi
        name=${name%/}/${path##*/}
    fi
    if [[ -e $name || -L $name ]]; then
        printf 'dlnow: %s already exists.\n' "$name" >&2
        return 1
    fi

    [[ $name == */* ]] || name=./$name
    temp=$(mktemp -- "${name%/*}/.dlnow.XXXXXXXX") || return
    trap 'rm -f -- "$temp"' EXIT
    curl -q --fail --location --globoff --proto '=http,https' --proto-redir '=https' --user-agent \
        "${USER_AGENT:?USER_AGENT is not set}" \
        --output "$temp" -- "$url" || return
    [[ -s $temp ]] || { echo "dlnow: empty download." >&2; return 1; }
    chmod 777 -- "$temp" || return
    mv -T --update=none-fail -- "$temp" "$name"
)

# WGET command
mywget() {
    local outfile url
    outfile=${1-}
    url=${2-}
    [[ -n $outfile ]] || IFS= read -r -p "Please enter the output file name: " outfile || return 1
    [[ -n $url ]] || IFS= read -r -p "Please enter the URL: " url || return 1
    [[ -n $outfile && -n $url ]] || return 2
    wget --user-agent="${USER_AGENT:?USER_AGENT is not set}" \
        --output-document="$outfile" -- "$url"
}

# Download completely before asking permission to run or install the reviewed
# copy.
_review_download() {
    local url file action answer ua
    url=$1 file=$2 action=$3
    ua=${USER_AGENT:-}
    if [[ -z $ua ]]; then
        # A new shell runs ~/.bashrc, which looks the User-Agent up again; the
        # marker keeps anything ~/.bashrc prints out of the value.
        ua=$(bash -ic 'printf "\n__USER_AGENT__=%s" "${USER_AGENT:-}"' \
            </dev/null 2>/dev/null) || ua=""
        if [[ $ua == *__USER_AGENT__=* ]]; then
            ua=${ua##*__USER_AGENT__=}
        else
            ua=""
        fi
    fi
    if [[ $ua != Mozilla/* || $ua == *$'\n'* ]]; then
        printf 'No browser User-Agent is available: USER_AGENT is unset and the lookup in ~/.bashrc found none. Check the internet connection, then open a new terminal and try again.\n' >&2
        return 1
    fi
    curl -q -fsSL --proto '=https' --proto-redir '=https' --user-agent "$ua" \
        -o "$file" -- "$url" || return
    [[ -s $file ]] ||
        { printf 'Empty download from %s\n' "$url" >&2; return 1; }
    printf 'Downloaded %s\n' "$url"
    sha256sum -- "$file" || return
    head -n 20 -- "$file" | cat -v
    read -r -p "$action? [y/N] " answer || return 1
    [[ ${answer,,} == y || ${answer,,} == yes ]]
}

_run_download() (
    local dir script action args
    local -a command=() options=()
    dir=$(mktemp -d) || return
    trap 'rm -rf -- "$dir"' EXIT
    script=$dir/installer.sh
    action='Run this script as your user'
    if [[ ${2-} == sudo ]]; then
        command=(sudo)
        action='Run this script as root'
    fi
    _review_download "$1" "$script" "$action" || return
    bash -n -- "$script" || return
    if [[ ${2-} == -- ]]; then
        bash "$script" "${@:3}"
        return
    fi
    if [[ ${3-} == clang ]]; then
        "${command[@]}" bash "$script" --help || return
    fi
    if [[ -n ${3-} ]]; then
        read -r -p 'Enter installer arguments: ' args || return
        read -r -a options <<< "$args"
    fi
    "${command[@]}" bash "$script" "${options[@]}"
)

_install_python_tool() (
    local dir
    dir=$(mktemp -d) || return
    trap 'rm -rf -- "$dir"' EXIT
    _review_download "$1" "$dir/tool.py" \
        "Install $2 as root and run it as your user" || return
    "$HOME/miniconda3/bin/python" -I -m py_compile "$dir/tool.py" || return
    sudo install -m 755 -- "$dir/tool.py" "$2"
)

dlmaster() {
    local script
    script=/usr/local/bin/download-master.py
    if [[ ! -s $script ]]; then
        _install_python_tool https://download-master.optimizethis.net \
            "$script" || return
    fi
    "$HOME/miniconda3/bin/python" "$script"
}

# Domain Lookup
dlu() {
    local script url
    local -a domain_list=()
    script="/usr/local/bin/domain_lookup.py"
    url=https://domain-lookup.optimizethis.net
    domain_list=("$@")

    if ((${#domain_list[@]} == 0)); then
        read -r -a domain_list -p "Enter the domain(s) to pass: " || return 1
    fi
    if ((${#domain_list[@]} == 0)); then
        printf 'Usage: dlu DOMAIN...\n' >&2
        return 1
    fi

    if [[ ! -s "$script" ]]; then
        _install_python_tool "$url" "$script" || return
    fi
    "$HOME/miniconda3/bin/python" "$script" "${domain_list[@]}"
}


# ==============================================================================
# ADDRESSES AND PORTS
# ==============================================================================

my_ip() {
    # Efficiently retrieve WAN (public) and LAN (local) IP addresses in Bash.
    # Prioritizes DNS-based methods for WAN to reduce dependencies (e.g., no
    # curl/wget needed if dig is available).
    # Falls back to HTTP if DNS fails, with timeouts for reliability.
    # Uses 'ip' for LAN to target the active outbound interface, avoiding
    # deprecated 'ifconfig'.
    # Handles errors and edge cases like no connectivity or multiple interfaces.

    local wan_ip
    # Try DNS query first (faster, no HTTP overhead; uses OpenDNS for
    # reliability).
    wan_ip=$(dig +short myip.opendns.com @resolver1.opendns.com 2>/dev/null)
    if [[ -z "$wan_ip" ]]; then
        # Fallback to HTTP with curl (common alternative service).
        wan_ip=$(curl --user-agent "${USER_AGENT:?USER_AGENT is not set}" \
            -s --max-time 5 https://ifconfig.me/ip 2>/dev/null)
    fi
    if [[ -z "$wan_ip" ]]; then
        wan_ip="Unavailable (no internet connectivity or resolution failure)"
    fi

    local lan_ip
    # Get LAN IP from the source address of the default route (efficient for
    # primary interface).
    lan_ip=$(ip route get 1.1.1.1 2>/dev/null |
        awk '{for(i=1;i<=NF;i++) if ($i=="src") {print $(i+1); exit}}')
    if [[ -z "$lan_ip" ]]; then
        # Fallback: First global-scope IPv4 address (excludes loopback).
        lan_ip=$(ip -4 addr show scope global 2>/dev/null |
            grep -oP '(?<=inet\s)\d+(\.\d+){3}' | head -n1)
        if [[ -z "$lan_ip" ]]; then
            lan_ip="Unavailable (no active interfaces found)"
        fi
    fi

    # Structured output for easy parsing (e.g., by scripts) while remaining
    # human-readable.
    printf "WAN IP: %s\n" "$wan_ip"
    printf "LAN IP: %s\n" "$lan_ip"
}

myip() {
    echo "LAN: $(ip route get 1.2.3.4 | awk '{ for (i = 1; i < NF; i++) if ($i == "src") { print $(i + 1); exit } }')"
    echo "WAN: $(curl -fsS --user-agent "${USER_AGENT:?}" "https://checkip.amazonaws.com")"
}

# Usage: check_port [PORT]
# Lists the processes listening on PORT and offers to stop them.
check_port() {
    local name pid port protocol listeners
    local -a pids=()
    port="${1-}"

    if [[ -z "$port" ]]; then
        read -r -p 'Enter the port number: ' port || return 1
    fi
    if [[ ! "$port" =~ ^[1-9][0-9]{0,4}$ ]] ||
        ((port < 1 || port > 65535)); then
        printf 'Invalid port: %s\n' "$port" >&2
        return 1
    fi

    printf '\nChecking for processes listening on port %s...\n\n' "$port"
    listeners=$(_port_listeners "$port") || return
    while IFS=$'\t' read -r pid name protocol; do
        printf 'Process: %s (PID: %s) using %s\n' "$name" "$pid" "$protocol"
        pids+=("$pid")
    done < <(printf '%s\n' "$listeners" | sed '/^$/d')

    if ((${#pids[@]} == 0)); then
        printf 'No process is listening on port %s.\n' "$port"
        return 0
    fi
    echo
    mapfile -t pids < <(printf '%s\n' "${pids[@]}" | sort -un)
    _terminate_pids --sudo "${pids[@]}"
}

kill_ports() { taskkill_pid "$@"; }

port_manager() (
    local action port_number verbose backend
    action=""
    port_number=""
    verbose=false

    display_help() {
        local function_name
        function_name="port_manager"
        echo "Usage: $function_name [options] <action> [ports]"
        echo
        echo "Options:"
        echo "  -h, --help          Display this help message and return"
        echo "  -v, --verbose       Enable verbose output"
        echo
        echo "Actions:"
        echo "  list                List listening ports and firewall rules"
        echo "  check <ports>       Check whether ports are listening or allowed in the firewall"
        echo "  open <ports>        Allow ports in the active firewall"
        echo "  close <ports>       Remove selected backend rules (tagged only for iptables) and optionally stop listeners"
        echo
        echo "Ports are comma-separated numbers or ranges, such as 80,443,8000-8010."
        echo
        echo "Examples:"
        echo "  $function_name list"
        echo "  $function_name check 80"
        echo "  $function_name open 80,443"
        echo "  $function_name close 8000-8010"
    }

    log_action() {
        printf '%s: %s\n' "$(date)" "$1" |
            sudo tee -a /var/log/port_manager.log > /dev/null
    }

    # Prints one port per line from a list such as "80,8000-8002"; fails on any
    # invalid item.
    expand_ports() {
        local item first last port
        local -a items=()
        [[ $1 != ,* && $1 != *, && $1 != *,,* ]] || return 1
        IFS=',' read -r -a items <<< "$1"
        ((${#items[@]})) || return 1
        for item in "${items[@]}"; do
            if [[ "$item" =~ ^([1-9][0-9]{0,4})-([1-9][0-9]{0,4})$ ]]; then
                first=${BASH_REMATCH[1]} last=${BASH_REMATCH[2]}
            elif [[ "$item" =~ ^[1-9][0-9]{0,4}$ ]]; then
                first=$item last=$item
            else
                printf 'Invalid port or range: %s\n' "$item" >&2
                return 1
            fi
            if ((first < 1 || last > 65535 || first > last)); then
                printf 'Invalid port or range: %s\n' "$item" >&2
                return 1
            fi
            for ((port = first; port <= last; port++)); do
                printf '%s\n' "$port"
            done
        done
    }

    firewall_backend() {
        local state
        if command -v ufw >/dev/null; then
            state=$(sudo LC_ALL=C ufw status) || return
            case ${state%%$'\n'*} in
                'Status: active') echo ufw; return ;;
                'Status: inactive') ;;
                *) echo "Cannot determine UFW state." >&2; return 1 ;;
            esac
        fi
        if command -v firewall-cmd >/dev/null; then
            if sudo firewall-cmd --state >/dev/null; then
                echo firewalld
                return
            elif (( $? != 252 )); then
                return 1
            fi
        fi
        command -v iptables >/dev/null || { echo "No firewall backend available." >&2; return 1; }
        echo iptables
    }

    managed_rule() {
        sudo iptables "$1" INPUT -p "$2" --dport "$3" -m comment --comment port_manager -j ACCEPT
    }

    firewall_allows() {
        local port rules
        port=$1
        case $backend in
            ufw)
                rules=$(sudo LC_ALL=C ufw status) || return 2
                awk -v p="$port" '$1 ~ ("^" p "(/tcp|/udp)?$") && $2 == "ALLOW" { found=1 } END { exit !found }' <<< "$rules"
                ;;
            firewalld)
                rules=$(sudo firewall-cmd --list-ports) || return 2
                [[ " $rules " == *" $port/tcp "* || " $rules " == *" $port/udp "* ]]
                ;;
            iptables)
                rules=$(sudo iptables -S INPUT) || return 2
                awk -v port="$port" '
                    /-j ACCEPT/ && match($0, /--dports? [0-9,:]+/) {
                        spec = substr($0, RSTART, RLENGTH)
                        sub(/^--dports? /, "", spec)
                        n = split(spec, entries, ",")
                        for (i=1; i<=n; i++) {
                            split(entries[i], range, ":")
                            if (port == range[1] || (port+0 >= range[1]+0 && port+0 <= range[2]+0)) found = 1
                        }
                    }
                    END { exit !found }' <<< "$rules"
                ;;
        esac
    }

    list_ports() {
        if $verbose; then
            echo "Listing all open ports and firewall rules..."
        fi
        echo "Listening ports:"
        sudo ss -Htuln | awk '{ count = split($5, address, ":"); print $1 "\t" address[count] }' |
            sort -t $'\t' -k2,2n -k1,1 -u |
            while IFS=$'\t' read -r protocol port; do
            echo "  $port/$protocol"
        done
        echo

        echo "Firewall rules ($backend):"
        echo
        case $backend in
            iptables) sudo iptables -S INPUT ;;
            ufw) sudo LC_ALL=C ufw status ;;
            firewalld) sudo firewall-cmd --list-ports ;;
        esac
    }

    port_manager_check() {
        local port port_list listeners
        local -a ports=()
        if ! port_list=$(expand_ports "$port_number"); then
            display_help
            return 1
        fi
        mapfile -t ports <<< "$port_list"
        for port in "${ports[@]}"; do
            listeners=$(ss -Htuln "sport = :$port") || return
            if [[ -n $listeners ]]; then
                echo "Port $port is listening."
            elif firewall_allows "$port"; then
                echo "Found a $backend allow rule for port $port. No listener detected."
            else
                (( $? == 1 )) || return 2
                echo "No listener or explicit $backend allow rule found for port $port."
            fi
        done
    }

    open_port() {
        local port port_list protocol
        local -a ports=()
        if ! port_list=$(expand_ports "$port_number"); then
            display_help
            return 1
        fi
        mapfile -t ports <<< "$port_list"
        for port in "${ports[@]}"; do
            if $verbose; then echo "Opening port $port with $backend..."; fi
            case "$backend" in
                ufw)
                    sudo ufw allow "$port" || return
                    ;;
                firewalld)
                    sudo firewall-cmd --permanent --add-port="$port/tcp" \
                        --add-port="$port/udp" || return
                    ;;
                iptables)
                    for protocol in tcp udp; do
                        if managed_rule -C "$protocol" "$port" 2>/dev/null; then
                            continue
                        elif (( $? == 1 )); then
                            managed_rule -A "$protocol" "$port" || return
                        else
                            return 1
                        fi
                    done
                    ;;
            esac
            echo "Configured a $backend allow rule for port $port. Earlier rules may still block it."
            log_action "Configured $backend allow rule for port $port"
        done
        if [[ "$backend" == firewalld ]]; then
            sudo firewall-cmd --reload || return
        elif [[ "$backend" == iptables ]]; then
            echo "Note: raw iptables rules are lost at reboot unless saved, for example with iptables-persistent."
        fi
    }

    close_port() {
        local answer item port port_list protocol listeners
        local -a items=() pids=() confirmed=()
        IFS=',' read -r -a items <<< "$port_number"
        if ! port_list=$(expand_ports "$port_number"); then
            display_help
            return 1
        fi
        [[ -n $port_list ]] || return 1

        for item in "${items[@]}"; do
            read -r -p \
                "Are you sure you want to close port(s) $item? (y/N): " \
                answer || return 1
            if [[ $answer == [yY] || $answer == [yY][eE][sS] ]]; then
                mapfile -t -O "${#confirmed[@]}" confirmed \
                    < <(expand_ports "$item")
            fi
        done
        if ((${#confirmed[@]} == 0)); then
            echo "No ports were closed."
            return 0
        fi

        for port in "${confirmed[@]}"; do
            if $verbose; then echo "Closing port $port..."; fi
            case "$backend" in
                iptables)
                    for protocol in tcp udp; do
                        if managed_rule -C "$protocol" "$port" 2>/dev/null; then
                            managed_rule -D "$protocol" "$port" || return
                        elif (( $? != 1 )); then
                            return 1
                        fi
                    done
                    ;;
                ufw) sudo ufw --force delete allow "$port" || return ;;
                firewalld) sudo firewall-cmd --permanent \
                    --remove-port="$port/tcp" --remove-port="$port/udp" \
                    || return ;;
            esac
            echo "Processed individual $backend rules for port $port."
            log_action "Processed $backend close request for port $port"

            listeners=$(_port_listeners "$port") || return
            mapfile -t pids < <(printf '%s' "$listeners" | cut -f1 | sort -un)
            if ((${#pids[@]} > 0)); then
                echo "Processes listening on port $port:"
                _terminate_pids --sudo "${pids[@]}" &&
                    log_action "Terminated listeners on port $port"
            fi
        done
        if [[ "$backend" == firewalld ]]; then
            sudo firewall-cmd --reload
        fi
    }

    parse_arguments() {
        if (($# == 0)); then
            display_help
            return 1
        fi
        while (($# > 0)); do
            case $1 in
                -h|--help)
                    action=""
                    display_help
                    return 0
                    ;;
                -v|--verbose)
                    verbose=true
                    shift
                    ;;
                list|check|open|close)
                    [[ -z $action ]] ||
                        { printf 'Specify one action.\n' >&2; return 1; }
                    action=$1
                    if [[ $1 != "list" ]]; then
                        [[ -n ${2-} && $2 != -* ]] || {
                            printf '%s needs a port list.\n' "$1" >&2
                            return 1
                        }
                        port_number=$2
                        shift
                    fi
                    shift
                    ;;
                *)
                    echo "Error: Invalid option or action."
                    display_help
                    return 1
                    ;;
            esac
        done

        if [[ -z $action ]]; then
            echo "Error: Action not specified."
            display_help
            return 1
        fi
    }

    main() {
        parse_arguments "$@" || return 1

        # Help exits successfully without requiring firewall tooling.
        [[ -n "$action" ]] || return 0
        if [[ $action != open ]] && ! command -v ss >/dev/null; then
            echo "Missing required tool: ss" >&2
            return 1
        fi
        backend=$(firewall_backend) || return

        if [[ "$verbose" == true ]]; then
            echo "Action: $action"
            [[ -n "$port_number" ]] && echo "Port: $port_number"
        fi

        case $action in
            list)
                list_ports || return
                log_action "Listed ports"
                ;;
            check)
                port_manager_check || return
                log_action "Checked port(s) $port_number"
                ;;
            open) open_port ;;
            close) close_port ;;
        esac
    }

    main "$@"
)

# Quick port scanner
port_scan() {
    local target port_range start_port end_port port
    target="${1:-localhost}"
    port_range="${2:-1-1000}"

    if [[ ! $target =~ ^[[:alnum:].:_-]+$ ||
        ! $port_range =~ ^([1-9][0-9]{0,4})-([1-9][0-9]{0,4})$ ]]; then
        printf 'Invalid host or range.\n' >&2
        return 2
    fi
    start_port=${BASH_REMATCH[1]}
    end_port=${BASH_REMATCH[2]}
    ((start_port <= end_port && end_port <= 65535)) || return 2
    echo "Scanning ports on $target"
    echo "Port range: $port_range"
    echo "=========================="
    echo

    for ((port=start_port; port<=end_port; port++)); do
        if timeout 1 bash -c 'echo >"/dev/tcp/$1/$2"' _ "$target" "$port" \
            2>/dev/null; then
            echo "Port $port: OPEN"
        fi
    done 2>/dev/null

    echo "Scan completed"
}

# Enhanced network information
net_info() {
    echo "Network Information"
    echo "====================="
    echo

    # IP addresses
    echo "IP ADDRESSES:"
    ip addr show | awk '/inet / && !/127.0.0.1/ {
        iface = $NF
        ip = $2
        printf "  %-10s %s\n", iface ":", ip
    }'
    echo

    # Default gateway
    echo "DEFAULT GATEWAY:"
    ip route | awk '/default/ {printf "  Gateway: %s via %s\n", $3, $5}'
    echo

    # DNS servers
    echo "DNS SERVERS:"
    grep nameserver /etc/resolv.conf | awk '{printf "  DNS: %s\n", $2}'
    echo

    # Active connections
    echo "ACTIVE CONNECTIONS:"
    ss -tunH state established 2>/dev/null | wc -l |
        awk '{printf "  TCP connections: %s\n", $1}'

    # Listening ports
    echo
    echo "LISTENING PORTS:"
    ss -tlnpH 2>/dev/null | awk '{
        n = split($4, addr, ":"); port = addr[n]
        proc = ""
        for (i = 6; i <= NF; i++) proc = proc (i > 6 ? " " : "") $i
        printf "  Port %s: %s\n", port, (proc == "" ? "-" : proc)
    }' | sort -n
}

# Network speed test (using curl)
speed_test() {
    echo "Network Speed Test"
    echo "===================="
    echo

    # Test download speed
    echo "Testing download speed..."
    local speed site response_time
    speed=$(curl -q -fsSL --user-agent "${USER_AGENT:?}" -o /dev/null \
        -w '%{speed_download}' \
        'https://speed.cloudflare.com/__down?bytes=10000000') || return
    awk -v speed="$speed" 'BEGIN {printf "Download: %.2f KiB/s (%.2f Mbps)\n", speed/1024, speed*8/1000000}'

    echo
    echo "Testing connectivity..."

    # Test connectivity to common sites
    local -a sites=()
    sites=("google.com" "github.com" "stackoverflow.com")
    for site in "${sites[@]}"; do
        response_time=$(ping -c 1 "$site" 2>/dev/null |
            awk -F'time=' 'NR==2{print $2}' | awk '{print $1}')
        if [[ -n "$response_time" ]]; then
            echo "  $site: ${response_time}ms"
        else
            echo "  $site: unreachable"
        fi
    done
}


# ==============================================================================
# USER AGENT
# ==============================================================================

# Use the installed lookup helper so a remote change cannot execute shell code.
getua() {
    local ua helper
    helper=$HOME/tmp/docs/shell/user-agent-lookup.sh
    if [[ $HOSTNAME == JSERVERPC ]]; then
        helper=$HOME/tmp/github_projects/script-repo/Bash/misc/user-agent-lookup.sh
    fi
    ua=$(timeout 15 bash "$helper" "$@") || return
    if [[ "$ua" != Mozilla/* ]]; then
        printf 'Error: the user agent lookup failed.\n' >&2
        return 1
    fi

    printf '%s\n' "$ua"
}

# Print the Linux version of the user agent.
getuat() {
    getua --linux
}


# ==============================================================================
# JSERVERPC (defined on JDESKTOP only)
# ==============================================================================

if [[ $HOSTNAME == arch7950x ]]; then

# JSERVERPC's address, port, user and key live in the `Host jserverpc` entry in
# ~/.ssh/config. Password auth is disabled server-side, so sss and cssh rely on
# it.
JSERVER_HOST="jserverpc"

# Print the address ~/.ssh/config resolves for JSERVERPC.
_jserver_address() {
    command ssh -G "$JSERVER_HOST" 2>/dev/null </dev/null |
        awk '$1 == "hostname" { print $2; exit }'
}

_cssh_check_route() {
    local server_ip route
    route=""
    server_ip=$(_jserver_address)

    if [[ -z "$server_ip" ]] || ! route=$(ip route get "$server_ip" 2>&1); then
        printf 'cssh: unable to determine route to %s: %s\n' \
            "${server_ip:-$JSERVER_HOST}" "$route" >&2
        return 1
    fi
    if [[ " $route " == *" dev nordlynx "* ]]; then
        printf 'cssh: NordVPN is routing %s through nordlynx; SSH cannot reach the LAN server.\n' "$server_ip" >&2
        printf 'Fix: nordvpn allowlist add subnet %s/32\n' "$server_ip" >&2
        return 1
    fi
}

cssh() {
    _cssh_check_route || return
    clear
    if [[ $# -eq 0 ]]; then
        # No arguments - interactive SSH session
        ssh "$JSERVER_HOST"
    else
        # Arguments provided - run command then stay in interactive shell.
        # printf '%q' shell-quotes each arg, preventing injection via '$' or
        # quotes.
        # sshd runs remote commands via a non-interactive 'bash -c' that never
        # sources ~/.bashrc, so aliases like cdg don't exist in it. Wrapping the
        # command in 'bash -ic' forces an interactive shell that sources
        # ~/.bashrc and expands aliases; 'exec bash' then keeps the session
        # open in whatever directory the command landed in.
        local quoted_cmd remote_cmd
        printf -v quoted_cmd '%q ' "$@"
        printf -v remote_cmd '%q' "${quoted_cmd% }; exec bash"
        ssh -t "$JSERVER_HOST" "bash -ic ${remote_cmd}"
    fi
}

sss() {
    # Helper function for displaying usage instructions.
    _sss_help() {
        local key
        echo "Usage: sss [OPTION] | [DESTINATION_PATH] | delall"
        echo ""
        echo "Syncs screenshots to a remote server using rsync over SSH."
        echo "Swap the leading - for + (e.g. +t) to instead delete the png, jpg and"
        echo "webp files sitting directly in that same remote folder. Subfolders are"
        echo "left alone. Pass delall to do that for every folder listed below."
        echo ""
        echo "Options:"
        while IFS= read -r key; do
            printf '  -%-14s Set destination to %s\n' \
                "$key" "${destinations[$key]}"
        done < <(printf '%s\n' "${!destinations[@]}" | LC_ALL=C sort)
        echo "  delall          Delete those images from every folder above."
        echo "  -h, --help      Display this help message and exit."
        echo ""
        echo "If no option flag is used, a custom DESTINATION_PATH can be provided."
        echo "If no arguments are provided, this help menu is displayed."
    }

    # Folders on JSERVERPC: -x syncs screenshots in, +x deletes the top-level
    # images, delall cleans every folder. _sss_help lists these too.
    local -A destinations=()
    destinations=(
        [f]="$HOME/tmp/local_llm_projects/flux2/"
        [g]="$HOME/tmp/thatsgemma/"
        [t]="$HOME/tmp/"
    )

    local destination show_help delete_images delete_all flag
    destination=""
    show_help=0
    delete_images=0
    delete_all=0

    # Parse command-line arguments.
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                show_help=1
                shift
                ;;
            delall)
                if [[ -n "$destination" || "$delete_all" -eq 1 ]]; then
                    echo "Error: Only one destination can be specified." >&2
                    return 1
                fi
                delete_all=1
                shift
                ;;
            -*|+*)
                flag="${1:1}"
                if [[ -z "$flag" || -z "${destinations[$flag]+set}" ]]; then
                    echo "Error: Unknown option '$1'" >&2
                    echo "Run 'sss --help' to list available options." >&2
                    return 1
                fi
                if [[ -n "$destination" || "$delete_all" -eq 1 ]]; then
                    echo "Error: Only one destination can be specified." >&2
                    return 1
                fi
                destination="${destinations[$flag]}"
                [[ "$1" == +* ]] && delete_images=1
                shift
                ;;
            *) # Handle a positional argument for the destination.
                if [[ -n "$destination" || "$delete_all" -eq 1 ]]; then
                    echo "Error: Cannot specify a path when a destination flag is already used." >&2
                    return 1
                fi
                destination="$1"
                shift
                ;;
        esac
    done

    # Display help if requested or if no destination was provided.
    if [[ "$show_help" -eq 1 ||
        ( -z "$destination" && "$delete_all" -eq 0 ) ]]; then
        # Clear screen only if called with no arguments.
        if [[ "$show_help" -eq 0 ]]; then
            clear
        fi
        _sss_help
        return 0
    fi

    if [[ "$delete_images" -eq 1 || "$delete_all" -eq 1 ]]; then
        # -maxdepth 1 keeps the delete out of subfolders: +t points at ~/tmp,
        # which holds every project. %q quotes the paths for the remote shell.
        local find_images remote_dirs remote_cmd summary deleted count
        find_images="-maxdepth 1 -type f \\( -iname '*.png' -o -iname '*.jpg' -o -iname '*.webp' \\) -print -delete"
        count=0
        if [[ "$delete_all" -eq 1 ]]; then
            # Folders that do not exist on the server are skipped, so a project
            # removed there does not fail the whole run.
            local -a folders=()
            mapfile -t folders < <(printf '%s\n' "${destinations[@]%/}" |
                LC_ALL=C sort)
            printf -v remote_dirs '%q ' "${folders[@]}"
            remote_cmd="rc=0; for d in $remote_dirs; do [ -d \"\$d\" ] || continue; find \"\$d/\" $find_images || rc=1; done; exit \$rc"
            summary="every sss folder"
        else
            printf -v remote_dirs '%q' "${destination%/}/"
            remote_cmd="find $remote_dirs $find_images"
            summary="$destination"
        fi
        deleted=$(ssh -- "$JSERVER_HOST" "${remote_cmd}") || return
        if [[ -n "$deleted" ]]; then
            printf '%s\n' "$deleted"
            count=$(wc -l <<< "$deleted")
        fi
        echo "Deleted $count image(s) from $summary"
        return 0
    fi

    rsync -avz "$HOME/Pictures/Screenshots/" "$JSERVER_HOST:$destination"
}

fi
