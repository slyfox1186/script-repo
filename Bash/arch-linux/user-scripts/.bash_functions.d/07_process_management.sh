#!/usr/bin/env bash
#
# 07_process_management.sh
#
# Stops and monitors processes, runs commands in the background, and runs Python scripts.
#

# ==============================================================================
# STOP PROCESSES
# ==============================================================================

# Succeeds while PID exists and is not a zombie awaiting collection by its parent.
_pid_alive() {
    local state
    state=$(ps -o stat= -p "$1" 2>/dev/null) || return 1
    [[ -n $state && $state != Z* ]]
}

# Prints "PID<TAB>COMMAND<TAB>PROTOCOL" for each process listening on TCP or bound to UDP PORT.
# Connections to a remote PORT are not listeners and are excluded.
_port_listeners() {
    sudo ss -Hlnptu "sport = :$1" |
        gawk '{
            protocol = toupper($1)
            while (match($0, /\("([^"]+)",pid=([0-9]+)/, found)) {
                print found[2] "\t" found[1] "\t" protocol
                $0 = substr($0, RSTART + RLENGTH)
            }
        }' | sort -u
}

_terminate_pids() {
    local allow_sudo answer pid owner signal tries
    local -a pids=() survivors=()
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
        _pid_alive "$pid" && pids+=("$pid")
    done
    if ((${#pids[@]} == 0)); then
        printf 'No running processes to terminate.\n'
        return 0
    fi

    for signal in TERM KILL; do
        ps -o pid=,user=,args= -p "$(IFS=,; printf '%s' "${pids[*]}")"
        read -r -p "Send SIG$signal to ${#pids[@]} process(es)? [y/N] " answer || answer=
        if [[ $answer != [yY] && $answer != [yY][eE][sS] ]]; then
            printf 'Not sent. %d process(es) still running.\n' "${#pids[@]}"
            return 1
        fi
        for pid in "${pids[@]}"; do
            owner=$(ps -o uid= -p "$pid" 2>/dev/null) || continue
            if ((owner != EUID)) && [[ $allow_sudo == true ]]; then
                sudo kill "-$signal" -- "$pid" || printf 'Failed to signal PID %s.\n' "$pid" >&2
            else
                builtin kill "-$signal" -- "$pid" || printf 'Failed to signal PID %s.\n' "$pid" >&2
            fi
        done
        for ((tries = 0; tries < 50; tries++)); do
            survivors=()
            for pid in "${pids[@]}"; do
                _pid_alive "$pid" && survivors+=("$pid")
            done
            ((${#survivors[@]} == 0)) && break
            sleep 0.1
        done
        if ((${#survivors[@]} == 0)); then
            printf 'All %d process(es) exited after SIG%s.\n' "${#pids[@]}" "$signal"
            return 0
        fi
        pids=("${survivors[@]}")
        printf '%d process(es) survived SIG%s.\n' "${#pids[@]}" "$signal"
    done
    return 1
}

# Usage: kill_process [-f] NAME
# Matches the exact process name; -f matches NAME anywhere in the full command line.
kill_process() {
    local pid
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

    # Never offer this shell or its ancestors, such as the terminal that is running it.
    pid=$$
    while [[ $pid =~ ^[0-9]+$ ]] && ((pid > 1)); do
        protected+=("$pid")
        pid=$(ps -o ppid= -p "$pid" | tr -d '[:space:]')
    done
    while IFS= read -r pid; do
        [[ " ${protected[*]} " == *" $pid "* ]] || targets+=("$pid")
    done < <(pgrep "${pgrep_args[@]}" -- "$1")

    if ((${#targets[@]} == 0)); then
        printf "No running process matches '%s'.\n" "$1"
        return 0
    fi
    _terminate_pids --sudo "${targets[@]}"
}

# Usage: taskkill_pid PORT...
taskkill_pid() {
    local port status
    local -a pids
    status=0

    if (($# == 0)); then
        printf 'Usage: tkpid PORT...\nExample: tkpid 3000 8080\n' >&2
        return 1
    fi

    for port in "$@"; do
        if [[ ! $port =~ ^[0-9]+$ ]] || ((port < 1 || port > 65535)); then
            printf 'Invalid port: %s\n' "$port" >&2
            status=1
            continue
        fi
        mapfile -t pids < <(_port_listeners "$port" | cut -f1 | sort -un)
        if ((${#pids[@]} == 0)); then
            printf 'No process is listening on port %s.\n' "$port"
            continue
        fi
        printf 'Port %s:\n' "$port"
        _terminate_pids --sudo "${pids[@]}" || status=1
    done
    return "$status"
}

alias tkpid='taskkill_pid'

# NOTE: list_loaded_functions() and list_func() used to live here but were dead
# code. 14_utilities.sh defines `alias list_loaded_functions='func_list'`
# and `alias list_func='func_help'`, and aliases always win over same-named
# functions at the prompt, so these bodies were unreachable (and one still
# referenced the no-longer-sourced ~/.bash_functions). Use func_help / func_list
# / func_info for function discovery.
kill_pid() {
    if [[ -z "$1" ]]; then
        echo "Usage: kill_pid <PID>"
        return 1
    fi

    local PID_TO_KILL
    PID_TO_KILL="$1"

    clear
    sudo kill -9 "$PID_TO_KILL"
    echo "Sent kill signal to PID $PID_TO_KILL."
}

killpy() {
    local script_name
    script_name="${1:-app.py}"
    echo "Searching for Python processes running '${script_name}'..."

    # Use pgrep to find PIDs by matching the full command-line (-f).
    # The [a]pp.py pattern avoids pgrep matching its own process.
    local pids
    pids=$(pgrep -f "python.*[ /]${script_name}")

    if [[ -z "$pids" ]]; then
        echo "No running Python processes found for '${script_name}'."
        return 0
    fi

    echo "Found PIDs: ${pids}. Attempting graceful shutdown (SIGTERM)..."
    # Try to kill gracefully first. No signal number means SIGTERM.
    if sudo kill ${pids}; then
        sleep 2
        # Check if processes are still alive
        if pgrep -f "python.*[ /]${script_name}" > /dev/null; then
            echo "Process(es) still running. Forcing shutdown (SIGKILL)..."
            if sudo kill -9 ${pids}; then
                echo "Successfully sent SIGKILL."
            else
                echo "Error: Failed to send SIGKILL." >&2
                return 1
            fi
        else
            echo "Process(es) terminated gracefully."
        fi
    else
        echo "Error: Failed to send SIGTERM. Check permissions." >&2
        return 1
    fi
}


# ==============================================================================
# MONITOR PROCESSES
# ==============================================================================

# Monitor specific process
monitor_process() {
    local process_name refresh_rate
    process_name="$1"
    refresh_rate="${2:-2}"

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

        local pids
        pids=$(pgrep "$process_name")

        if [[ -z "$pids" ]]; then
            echo "Process '$process_name' not found"
            sleep "$refresh_rate"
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

        sleep "$refresh_rate"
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

    local pids confirm
    case "$action" in
        list)
            echo "Running Processes:"
            ps aux --sort=-%cpu | head -20 | awk 'NR==1{print "  " $0} NR>1{printf "  %-8s %5s%% %5s%% %s\n", $1, $3, $4, $11}'
            ;;
        kill)
            if [[ -z "$process_name" ]]; then
                read -rp "Enter process name or PID: " process_name
            fi

            if [[ "$process_name" =~ ^[0-9]+$ ]]; then
                # It's a PID
                echo "Killing process PID: $process_name"
                kill "$process_name"
            else
                # It's a process name
                pids=$(pgrep "$process_name")
                if [[ -n "$pids" ]]; then
                    echo "Found processes: $pids"
                    read -rp "Kill all? (y/N): " confirm
                    if [[ "$confirm" == "y" ]]; then
                        pkill "$process_name"
                        echo "Processes killed"
                    fi
                else
                    echo "No processes found matching '$process_name'"
                fi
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
                ps aux | grep "$process_name" | grep -v grep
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
    # Authenticate in the foreground before the detached command suppresses output.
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
    clear
    if [[ -n "$1" ]]; then
        pytest -v "$@"
        return 0
    else
        printf "\n%s\n" "Please pass a script to the function."
        return 1
    fi
}

myptd() {
    clear
    if [[ -n "$1" ]]; then
        pytest -v --log-cli-level=DEBUG "$@"
            return 0
        else
            printf "\n%s\n" "Please pass a script to the function."
            return 1
        fi
}

# Run Python scripts with options
run_py() {
    local do_clear do_flush
    do_clear=true
    do_flush=false

    # Parse arguments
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

    # Run the appropriate Python script
    if [[ -f "app.py" ]]; then
        python3 app.py
    elif [[ -f "main.py" ]]; then
        python3 main.py
    else
        echo "No app.py or main.py found."
        return 1
    fi
}
