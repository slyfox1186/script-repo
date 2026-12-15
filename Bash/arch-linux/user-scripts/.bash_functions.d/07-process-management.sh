#!/usr/bin/env bash
#
# 07-process-management.sh
#
# Stops and monitors processes, runs commands in the background, and runs
# Python scripts.
#

# ==============================================================================
# STOP PROCESSES
# ==============================================================================

# Linux stat field 22 is the process start time. The name can contain spaces
# and parentheses.
_pid_start() {
    local stat
    local -a fields=()
    { stat=$(<"/proc/$1/stat"); } 2>/dev/null || return 1
    read -r -a fields <<< "${stat##*) }"
    [[ ${fields[0]-} != Z && ${fields[19]-} =~ ^[0-9]+$ ]] || return 1
    printf '%s\n' "${fields[19]}"
}

# Prints "PID<TAB>COMMAND<TAB>PROTOCOL" for each process listening on TCP or
# bound to UDP PORT.
# Connections to a remote PORT are not listeners and are excluded.
_port_listeners() (
    set -o pipefail
    sudo ss -Hlnptu "sport = :$1" |
        gawk '{
            protocol = toupper($1)
            while (match($0, /\("([^"]+)",pid=([0-9]+)/, found)) {
                print found[2] "\t" found[1] "\t" protocol
                $0 = substr($0, RSTART + RLENGTH)
            }
        }' | sort -u
)

_terminate_pids() {
    local allow_sudo answer pid owner signal tries
    local -a pids=() survivors=()
    local -A started=()
    allow_sudo=false

    if [[ ${1-} == --sudo ]]; then
        allow_sudo=true
        shift
    fi
    for pid in "$@"; do
        if [[ ! $pid =~ ^[1-9][0-9]*$ ]]; then
            printf 'Invalid PID: %s\n' "$pid" >&2
            return 2
        fi
        if started[$pid]=$(_pid_start "$pid"); then pids+=("$pid"); fi
    done
    if ((${#pids[@]} == 0)); then
        printf 'No running processes to terminate.\n'
        return 0
    fi

    for signal in TERM KILL; do
        ps -o pid=,user=,args= -p "$(IFS=,; printf '%s' "${pids[*]}")" || return
        read -r -p \
            "Send SIG$signal to ${#pids[@]} process(es)? [y/N] " answer ||
            answer=
        if [[ $answer != [yY] && $answer != [yY][eE][sS] ]]; then
            printf 'Not sent. %d process(es) still running.\n' "${#pids[@]}"
            return 1
        fi
        for pid in "${pids[@]}"; do
            owner=$(ps -o uid= -p "$pid" 2>/dev/null) || continue
            if ((owner != EUID)) && [[ $allow_sudo == true ]]; then
                sudo -v || return
            fi
            if [[ $(_pid_start "$pid") != "${started[$pid]}" ]]; then
                printf 'Original process %s has exited. Skipping.\n' "$pid" >&2
                continue
            fi
            if ((owner != EUID)) && [[ $allow_sudo == true ]]; then
                sudo -n kill "-$signal" -- "$pid" ||
                    printf 'Failed to signal PID %s.\n' "$pid" >&2
            else
                builtin kill "-$signal" -- "$pid" ||
                    printf 'Failed to signal PID %s.\n' "$pid" >&2
            fi
        done
        for ((tries = 0; tries < 50; tries++)); do
            survivors=()
            for pid in "${pids[@]}"; do
                [[ $(_pid_start "$pid") == "${started[$pid]}" ]] &&
                    survivors+=("$pid")
            done
            ((${#survivors[@]} == 0)) && break
            sleep 0.1
        done
        if ((${#survivors[@]} == 0)); then
            printf 'All %d process(es) exited after SIG%s.\n' \
                "${#pids[@]}" "$signal"
            return 0
        fi
        pids=("${survivors[@]}")
        printf '%d process(es) survived SIG%s.\n' "${#pids[@]}" "$signal"
    done
    return 1
}

# Usage: kill_process [-f] NAME
# Matches the exact process name; -f matches NAME anywhere in the full command
# line.
kill_process() {
    local pid matches
    local -a pgrep_args=() protected=() targets=()
    pgrep_args=(-x)

    if [[ ${1-} == -f ]]; then
        pgrep_args=(-f)
        shift
    fi
    if (($# != 1)) || [[ -z $1 ]]; then
        printf 'Usage: kill_process [-f] NAME\n' >&2
        return 1
    fi

    # Never offer this shell or its ancestors, such as the terminal that is
    # running it.
    pid=$$
    while [[ $pid =~ ^[0-9]+$ ]] && ((pid > 1)); do
        protected+=("$pid")
        pid=$(ps -o ppid= -p "$pid" | tr -d '[:space:]')
    done
    matches=$(pgrep "${pgrep_args[@]}" -- "$1") || [[ $? == 1 ]] || return 1
    while IFS= read -r pid; do
        [[ -n $pid ]] || continue
        [[ " ${protected[*]} " == *" $pid "* ]] || targets+=("$pid")
    done <<< "$matches"

    if ((${#targets[@]} == 0)); then
        printf "No running process matches '%s'.\n" "$1"
        return 0
    fi
    _terminate_pids --sudo "${targets[@]}"
}

# Usage: taskkill_pid PORT...
taskkill_pid() {
    local port status listeners
    local -a pids=()
    status=0

    if (($# == 0)); then
        printf 'Usage: tkpid PORT...\nExample: tkpid 3000 8080\n' >&2
        return 1
    fi

    for port in "$@"; do
        if [[ ! $port =~ ^[1-9][0-9]{0,4}$ ]] ||
            ((port < 1 || port > 65535)); then
            printf 'Invalid port: %s\n' "$port" >&2
            status=1
            continue
        fi
        listeners=$(_port_listeners "$port") || { status=1; continue; }
        mapfile -t pids < <(printf '%s' "$listeners" | cut -f1 | sort -un)
        if ((${#pids[@]} == 0)); then
            printf 'No process is listening on port %s.\n' "$port"
            continue
        fi
        printf 'Port %s:\n' "$port"
        _terminate_pids --sudo "${pids[@]}" || { status=1; continue; }
        listeners=$(_port_listeners "$port") || { status=1; continue; }
        if [[ -n $listeners ]]; then
            printf 'Port %s still has listeners:\n%s\n' "$port" "$listeners" >&2
            status=1
        fi
    done
    return "$status"
}

alias tkpid='taskkill_pid'

kill_pid() {
    if (($# != 1)) || [[ ! $1 =~ ^[1-9][0-9]*$ ]]; then
        printf 'Usage: kill_pid PID\n' >&2
        return 2
    fi
    _terminate_pids --sudo "$1"
}

# Match a Python interpreter and its script operand, never text in another
# program's arguments.
killpy() {
    local script pid arg skip
    local -a argv=() targets=()
    script=${1:-app.py}
    while read -r pid; do
        mapfile -d '' -t argv 2>/dev/null < "/proc/$pid/cmdline" || continue
        ((${#argv[@]})) || continue
        [[ ${argv[0]##*/} =~ ^python([0-9]+([.][0-9]+)?)?$ ]] || continue
        skip=false
        for arg in "${argv[@]:1}"; do
            if $skip; then skip=false; continue; fi
            case $arg in
                -X|-W|--check-hash-based-pycs) skip=true; continue ;;
                -X?*|-W?*|-u|-B|-O|-OO|-I|-s|-S|-E|--) continue ;;
                -*) break ;;
            esac
            if [[ $arg == "$script" || ${arg##*/} == "$script" ]]; then
                targets+=("$pid")
            fi
            break
        done
    done < <(pgrep -f -- '^([^ ]*/)?python([0-9]+([.][0-9]+)?)?( |$)')
    _terminate_pids --sudo "${targets[@]}"
}

_valid_interval() {
    [[ $1 =~ ^([0-9]+([.][0-9]+)?|[.][0-9]+)$ && $1 == *[1-9]* ]] && return 0
    printf 'Expected a positive refresh interval in seconds.\n' >&2
    return 2
}

# Monitor specific process
monitor_process() {
    local process_name refresh_rate pids line
    process_name=${1-}
    refresh_rate=${2-2}
    _valid_interval "$refresh_rate" || return

    if [[ -z "$process_name" ]]; then
        echo "Usage: monitor_process <process_name> [refresh_rate]"
        return 1
    fi

    while true; do
        clear
        echo "Monitoring Process: $process_name"
        echo "======================================"
        echo "Refresh rate: ${refresh_rate}s (Ctrl+C to exit)"
        echo

        pids=$(pgrep -d, -- "$process_name") || [[ $? == 1 ]] || return 1

        if [[ -z "$pids" ]]; then
            echo "Process '$process_name' not found"
            sleep "$refresh_rate" || return
            continue
        fi

        echo "Process Statistics:"
        ps -p "$pids" -o pid,ppid,pcpu,pmem,etime,cmd --no-headers | \
        while read -r line; do
            echo "  $line"
        done

        echo
        echo "Resource Usage Over Time:"
        ps -p "$pids" -o pcpu,pmem --no-headers | \
        awk '{printf "  CPU: %s%%  Memory: %s%%\n", $1, $2}'

        sleep "$refresh_rate" || return
    done
}

# Enhanced process management
proc_manager() {
    local action process_name
    action="$1"
    process_name="$2"

    if [[ -z "$action" ]]; then
        echo "Process Manager"
        echo "=================="
        echo "Actions: list, kill, monitor, info"
        read -rp "Choose action: " action
    fi

    case "$action" in
        list)
            echo "Running Processes:"
            ps aux --sort=-%cpu | head -n 20 |
                awk 'NR==1{print "  " $0} NR>1{printf "  %-8s %5s%% %5s%% %s\n", $1, $3, $4, $11}'
            ;;
        kill)
            if [[ -z "$process_name" ]]; then
                read -rp "Enter process name or PID: " process_name
            fi

            if [[ "$process_name" =~ ^[0-9]+$ ]]; then
                kill_pid "$process_name"
            else
                kill_process "$process_name"
            fi
            ;;
        monitor)
            if [[ -z "$process_name" ]]; then
                read -rp "Enter process name: " process_name
            fi
            monitor_process "$process_name"
            ;;
        info)
            if [[ -z "$process_name" ]]; then
                read -rp "Enter process name or PID: " process_name
            fi

            echo "Process Information: $process_name"
            echo "===================================="

            if [[ "$process_name" =~ ^[0-9]+$ ]]; then
                ps -p "$process_name" -o pid,ppid,user,pcpu,pmem,etime,cmd
            else
                pgrep -af -- "$process_name"
            fi
            ;;
        *)
            echo "Invalid action. Use: list, kill, monitor, info"
            ;;
    esac
}

alias procman='proc_manager'


# ==============================================================================
# BACKGROUND JOBS
# ==============================================================================

nhe() {
    if (($# == 0)); then
        printf 'Usage: nhe COMMAND [ARGUMENTS...]\n' >&2
        return 1
    fi
    nohup "$@" &>/dev/null &
    return 0
}

nhse() {
    if (($# == 0)); then
        printf 'Usage: nhse COMMAND [ARGUMENTS...]\n' >&2
        return 1
    fi
    # Authenticate in the foreground before the detached command suppresses
    # output.
    sudo -v || return
    nhe sudo -n -- "$@"
}

nh() {
    nhe "$@" || return
    echo
    ls -1AvhF --color --group-directories-first
}

nhs() {
    nhse "$@" || return
    echo
    ls -1AvhF --color --group-directories-first
}


# ==============================================================================
# PYTHON SCRIPTS
# ==============================================================================

# Test Python scripts
mypt() {
    (($#)) || { printf 'Usage: mypt SCRIPT [OPTIONS...]\n' >&2; return 1; }
    pytest -v "$@"
}

myptd() {
    (($#)) || { printf 'Usage: myptd SCRIPT [OPTIONS...]\n' >&2; return 1; }
    mypt --log-cli-level=DEBUG "$@"
}

# Run Python scripts with options
run_py() {
    local do_clear do_flush
    do_clear=true
    do_flush=false

    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            -v|--verbose)
                do_clear=false
                ;;
            -f|--flush)
                do_flush=true
                ;;
            -h|--help)
                echo "Usage: run_py [OPTIONS]"
                echo "Options:"
                echo "  -v, --verbose   Run without clearing the screen"
                echo "  -f, --flush     Run 'redis-cli flushall' before execution"
                echo "  -h, --help      Show this help menu"
                return 0
                ;;
            *)
                echo "Unknown option: $1"
                echo "Use -h or --help for usage information."
                return 1
                ;;
        esac
        shift
    done

    $do_clear && clear
    if $do_flush; then
        redis-cli flushall || return 1
    fi

    if [[ -f "app.py" ]]; then
        python3 app.py
    elif [[ -f "main.py" ]]; then
        python3 main.py
    else
        echo "No app.py or main.py found."
        return 1
    fi
}
