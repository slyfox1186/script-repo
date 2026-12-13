#!/usr/bin/env bash
#
# 06_system_admin.sh
#
# Reports system information, maintains the system, and manages systemd services and Docker.
#

# ==============================================================================
# SYSTEM INFORMATION
# ==============================================================================

this_pc() {
    # A subshell keeps os-release variables such as NAME and ID out of the calling shell.
    (
        # shellcheck source=/etc/os-release
        source /etc/os-release
        printf 'Operating System: %s\n' "${NAME:-Unknown}"
        printf 'Specific Version: %s\n' "${VERSION_ID:-Unknown}"
    )
    printf 'Architecture:     %s\n' "$(uname -m)"
    echo
}

# Advanced system information
sys_info() {
    echo "System Information"
    echo "====================="
    echo

    # Basic system info
    echo "BASIC INFO:"
    echo "  Hostname: $(hostname)"
    echo "  OS: $(grep PRETTY_NAME /etc/os-release | cut -d= -f2- | tr -d '"')"
    echo "  Kernel: $(uname -r)"
    echo "  Architecture: $(uname -m)"
    echo "  Uptime: $(uptime -p)"
    echo

    # Hardware info
    echo "HARDWARE:"
    local cpu_model cpu_cores total_mem
    cpu_model=$(grep "model name" /proc/cpuinfo | head -1 | cut -d: -f2 | xargs)
    cpu_cores=$(nproc)
    total_mem=$(free -h | awk 'NR==2{print $2}')
    echo "  CPU: $cpu_model ($cpu_cores cores)"
    echo "  Memory: $total_mem"
    echo

    # Storage info
    echo "STORAGE:"
    df -h --output=source,size,used,avail,pcent,target | grep -E '^(/dev|tmpfs)' | \
    while read -r source size used avail pcent target; do
        echo "  $target: $used/$size ($pcent)"
    done
    echo

    # Network info
    echo "NETWORK:"
    ip addr show | awk '/inet / && !/127.0.0.1/ {
        iface = $NF
        ip = $2
        printf "  %s: %s\n", iface, ip
    }'
    echo

    # Process count
    echo "PROCESSES:"
    local total_processes running_processes
    total_processes=$(ps aux | wc -l)
    running_processes=$(ps -eo stat= | grep -c '^R')
    echo "  Total: $total_processes"
    echo "  Running: $running_processes"
}

alias sysinfo='sys_info'

# Real-time system monitoring dashboard
sys_monitor() {
    local refresh_rate
    refresh_rate="${1:-2}"

    while true; do
        clear
        echo "SYSTEM MONITOR - Refresh: ${refresh_rate}s (Ctrl+C to exit)"
        echo "================================================================"
        echo

        # System info
        echo "SYSTEM INFO:"
        echo "  Hostname: $(hostname)"
        echo "  Uptime: $(uptime -p)"
        echo "  Load: $(uptime | awk -F'load average:' '{print $2}')"
        echo

        # CPU info
        echo "CPU USAGE:"
        top -bn1 | grep "Cpu(s)" | awk '{printf "  CPU: %s\n", $2}'
        echo

        # Memory info
        echo "MEMORY USAGE:"
        free -h | awk 'NR==2{printf "  Memory: %s/%s (%.1f%%)\n", $3, $2, ($3/$2)*100}'
        free -h | awk 'NR==3{printf "  Swap: %s/%s\n", $3, $2}'
        echo

        # Disk usage
        echo "DISK USAGE:"
        df -h / | awk 'NR==2{printf "  Root: %s/%s (%s)\n", $3, $2, $5}'
        echo

        # Top processes
        echo "TOP PROCESSES (CPU):"
        ps aux --sort=-%cpu | head -6 | tail -5 | awk '{printf "  %-12s %5s%% %s\n", $1, $3, $11}'
        echo

        # Network connections
        echo "NETWORK CONNECTIONS:"
        ss -tunH state established 2>/dev/null | wc -l | awk '{printf "  Active connections: %s\n", $1}'

        sleep "$refresh_rate"
    done
}

nvme_temp() {
    local device found status
    found=false
    status=0

    for device in /dev/nvme*n1; do
        [[ -b "$device" ]] || continue
        found=true
        printf '\n%s:\n' "$device"
        sudo nvme smart-log "$device" || status=1
    done
    if [[ "$found" == false ]]; then
        printf 'No NVMe namespace devices found.\n' >&2
        return 1
    fi
    return "$status"
}


# ==============================================================================
# MAINTENANCE
# ==============================================================================

# Disables the drive's volatile write cache until the next power cycle.
wcache() {
    local answer choice

    lsblk -d -o NAME,MODEL,SIZE,TRAN
    echo
    read -r -p "Enter the drive id to turn off write caching (sdX w/o /dev/): " choice || return 1
    if [[ ! "$choice" =~ ^[A-Za-z0-9]+$ || ! -b "/dev/$choice" ]]; then
        printf 'Not a block device: /dev/%s\n' "$choice" >&2
        return 1
    fi
    read -r -p "Disable write caching on /dev/$choice? [y/N] " answer || return 1
    [[ $answer == [yY] || $answer == [yY][eE][sS] ]] || return 1
    sudo hdparm -W 0 "/dev/$choice"
}

chostname() {
    local name
    clear

    if [[ -z "${1-}" ]]; then
        read -r -p "Please enter the new hostname: " name || return 1
    else
        name="$1"
    fi
    if [[ -z "$name" ]]; then
        printf 'The hostname cannot be empty.\n' >&2
        return 1
    fi

    sudo nmcli g hostname "$name" || return
    clear
    printf "%s\n\n" "The new hostname is listed below."
    hostname
}

# NOTE: find_large lives in 09_file_analysis.sh (the unified, flag-driven version
# that replaces big_files/big_vids/etc. and is documented in func_help). A second,
# simpler definition used to sit here and shadowed it because this file loads later;
# it has been removed so the canonical version wins.

# Quick system cleanup
sys_cleanup() {
    local orphans
    echo "System Cleanup Starting..."
    echo "============================="
    echo

    # Clean orphaned packages
    echo "Removing orphaned packages..."
    orphans=$(pacman -Qdtq 2>/dev/null)
    if [[ -n "$orphans" ]]; then
        # shellcheck disable=SC2086
        sudo pacman -Rns --noconfirm $orphans
    else
        echo "  (no orphaned packages)"
    fi
    sudo pacman -Scc --noconfirm

    # Clean systemd journal logs
    echo "Cleaning old journal logs..."
    sudo journalctl --vacuum-time=7d

    # Clean temporary files
    echo "Cleaning temporary files..."
    sudo find /tmp -type f -atime +7 -delete 2>/dev/null

    # Clean thumbnail cache
    echo "Cleaning thumbnail cache..."
    rm -rf "$HOME/.cache/thumbnails"/*

    # Clean browser caches if they exist. Globs must be outside quotes to expand.
    echo "Cleaning browser caches..."
    [[ -d "$HOME/.cache/google-chrome" ]] && rm -rf "$HOME/.cache/google-chrome/Default/Cache"/*
    [[ -d "$HOME/.cache/mozilla" ]] && rm -rf "$HOME"/.cache/mozilla/firefox/*/cache2/*

    echo
    echo "System cleanup completed!"
    echo "Disk space freed:"
    df -h / | awk 'NR==2{print "  Available: " $4}'
}

# Analyze system logs
analyze_logs() {
    local log_file lines
    log_file="${1:-/var/log/syslog}"
    lines="${2:-100}"

    echo "Log Analysis: $log_file"
    echo "=========================="
    echo "Analyzing last $lines lines"
    echo

    if [[ ! -f "$log_file" ]]; then
        echo "Log file not found: $log_file"
        return 1
    fi

    # Error summary
    echo "ERRORS:"
    tail -n "$lines" "$log_file" | grep -i error | head -5

    echo
    echo "WARNINGS:"
    tail -n "$lines" "$log_file" | grep -i warning | head -5

    echo
    echo "LOG STATISTICS:"
    tail -n "$lines" "$log_file" | awk '{
        errors += gsub(/[Ee]rror/, "")
        warnings += gsub(/[Ww]arning/, "")
        total++
    }
    END {
        printf "  Total lines: %d\n", total
        printf "  Errors: %d\n", errors
        printf "  Warnings: %d\n", warnings
    }'
}


# ==============================================================================
# SYSTEMD SERVICES
# ==============================================================================

# Succeeds when UNIT names an installed unit file; a bare name means NAME.service.
_unit_exists() {
    local unit
    unit="$1"
    [[ "$unit" == *.* ]] || unit+=".service"
    [[ -n $(systemctl list-unit-files --no-legend -- "$unit" 2>/dev/null) ]]
}

# A collection of bash functions to simplify finding, stopping, and starting systemd services.

# Searches for a systemd service by keyword(s).
# Usage: find_service <keyword1> [keyword2] ...
find_service() {
    if [[ $# -eq 0 ]]; then
        echo "Error: Please provide at least one search term." >&2
        echo "Usage: find_service <keyword1> [keyword2] ..." >&2
        return 1
    fi
    # Use '|' as an OR operator for grep to find any of the keywords
    local IFS
    IFS='|'
    systemctl list-units --type=service --all | grep -E --color=always "$*"
}

# Helper function to display usage and best practices for start_service.
_start_service_usage() {
    echo "The 'start_service' command helps you activate and enable systemd services."
    echo ""
    echo "Usage: start_service [-s] [-e] [-h] service1.service [service2.service ...]"
    echo ""
    echo "Arguments:"
    echo "  -s         Start the service(s) for the current session."
    echo "  -e         Enable the service(s) to start automatically on boot."
    echo "  -h         Display this help menu."
    echo ""
    echo "--- Best Practices ---"
    echo "1. Start vs. Enable: What's the difference?"
    echo "   - 'Starting' a service (-s) runs it right now, but it won't restart after a reboot."
    echo "   - 'Enabling' a service (-e) tells the system to run it on the next boot, but it doesn't start it now."
    echo ""
    echo "2. The Most Common Use Case (Do Both):"
    echo "   To make a service persistent and run it immediately, use both flags: 'start_service -e -s your.service'"
    echo "   This is the equivalent of the powerful 'systemctl enable --now' command."
    echo ""
    echo "3. Check Your Work:"
    echo "   You can always verify a service's status with: 'systemctl status your.service'"
    echo "   The command will show if the service is 'active (running)' and 'enabled'."
    echo ""
    echo "4. Idempotency (It's Safe to Re-run):"
    echo "   This script won't cause errors if a service is already active or enabled. It will simply"
    echo "   report the current state, so you can run it without worrying about breaking things."
}

# Starts and optionally enables one or more systemd services.
# Usage: start_service [-s] [-e] [-h] service1.service [service2.service ...]
start_service() {
    local start opt service enable show_help error_occurred OPTIND
    start=false
    enable=false
    show_help=false
    error_occurred=false
    OPTIND=1

    # --- Argument Parsing ---
    while getopts ":seh" opt; do
        case $opt in
            s) start=true ;;
            e) enable=true ;;
            h) show_help=true ;;
            \?) echo "Error: Invalid option -$OPTARG" >&2
                _start_service_usage
                return 1
                ;;
        esac
    done

    # If -h was passed, show the help menu and exit immediately.
    if [[ "$show_help" == true ]]; then
        _start_service_usage
        return 0
    fi

    shift $((OPTIND - 1))

    # --- Argument Validation ---
    if [[ $# -eq 0 ]]; then
        echo "Error: No service names provided." >&2
        _start_service_usage
        return 1
    fi

    # Check if no action flags were provided.
    if [[ "$start" == false && "$enable" == false ]]; then
        echo "No action flags (-s or -e) provided. Nothing to do." >&2
        _start_service_usage
        return 1
    fi

    local started_count enabled_count services_processed
    started_count=0
    enabled_count=0
    services_processed=0

    # --- Service Processing Loop ---
    for service in "$@"; do
        services_processed=$((services_processed + 1))
        echo "--- Processing '$service' ---"

        # 1. Check if the service unit file exists
        if ! _unit_exists "$service"; then
            echo "Warning: Service '$service' does not exist. Skipping."
            continue
        fi

        # 2. Start the service if -s was passed and it's not already active
        if [[ "$start" == true ]]; then
            if ! sudo systemctl is-active --quiet "$service"; then
                echo "Starting service..."
                if sudo systemctl start "$service"; then
                    echo "Successfully started."
                    started_count=$((started_count + 1))
                else
                    echo "Error: Failed to start '$service'." >&2
                    error_occurred=true
                fi
            else
                echo "Service is already active."
            fi
        fi

        # 3. Enable the service if -e was passed and it's not already enabled
        if [[ "$enable" == true ]]; then
            if ! sudo systemctl is-enabled --quiet "$service"; then
                echo "Enabling service..."
                if sudo systemctl enable "$service"; then
                    echo "Successfully enabled."
                    enabled_count=$((enabled_count + 1))
                else
                    echo "Error: Failed to enable '$service'." >&2
                    error_occurred=true
                fi
            else
                echo "Service is already enabled."
            fi
        fi
    done

    # --- Final Summary ---
    echo "========================================"
    echo "Task Complete. Processed $services_processed service(s)."

    if [[ "$start" == true ]]; then
        echo "Started $started_count service(s)."
    fi
    if [[ "$enable" == true ]]; then
        echo "Enabled $enabled_count service(s)."
    fi

    if [[ "$error_occurred" == true ]]; then
        echo "Warning: One or more errors occurred during the operation."
        return 1
    fi
    return 0
}

# Stops and optionally disables one or more systemd services.
# Usage: kill_service [-d] service1.service [service2.service ...]
kill_service() {
    local disable opt service error_occurred OPTIND
    disable=false
    error_occurred=false
    OPTIND=1

    # --- Argument Parsing ---
    while getopts "d" opt; do
        case $opt in
            d) disable=true ;;
            *)
                echo "Error: Invalid option -$OPTARG" >&2
                echo "Usage: kill_service [-d] service1.service [service2.service ...]" >&2
                return 1
                ;;
        esac
    done
    shift $((OPTIND - 1))

    if [[ $# -eq 0 ]]; then
        echo "Error: No service names provided." >&2
        echo "Usage: kill_service [-d] service1.service [service2.service ...]" >&2
        return 1
    fi

    local stopped_count disabled_count services_processed
    stopped_count=0
    disabled_count=0
    services_processed=0

    # --- Service Processing Loop ---
    for service in "$@"; do
        services_processed=$((services_processed + 1))
        echo "--- Processing '$service' ---"

        # 1. Check if the service unit file exists
        if ! _unit_exists "$service"; then
            echo "Warning: Service '$service' does not exist. Skipping."
            continue
        fi

        # 2. Stop the service if it's active
        if sudo systemctl is-active --quiet "$service"; then
            echo "Stopping service..."
            if sudo systemctl stop "$service"; then
                echo "Successfully stopped."
                stopped_count=$((stopped_count + 1))
            else
                echo "Error: Failed to stop '$service'." >&2
                error_occurred=true
            fi
        else
            echo "Service is already inactive."
        fi

        # 3. Disable the service if -d flag was passed
        if [[ "$disable" == true ]]; then
            if sudo systemctl is-enabled --quiet "$service"; then
                echo "Disabling service..."
                if sudo systemctl disable "$service"; then
                    echo "Successfully disabled."
                    disabled_count=$((disabled_count + 1))
                else
                    echo "Error: Failed to disable '$service'." >&2
                    error_occurred=true
                fi
            else
                echo "Service is already disabled."
            fi
        fi
    done

    # --- Final Summary ---
    echo "========================================"
    echo "Task Complete. Processed $services_processed service(s)."
    echo "Confirmation: Successfully stopped $stopped_count service(s)."

    if [[ "$disable" == true ]]; then
        echo "Confirmation: Successfully disabled $disabled_count service(s)."
    fi

    if [[ "$error_occurred" == true ]]; then
        echo "Warning: One or more errors occurred during the operation."
        return 1
    fi
}


# ==============================================================================
# DOCKER
# ==============================================================================

drp() {
    local choice restart_policy
    local -a containers

    if (($# > 0)); then
        containers=("$@")
    else
        docker ps -a --format 'table {{.ID}}\t{{.Names}}\t{{.Status}}' || return
        read -r -a containers -p 'Container name(s) or ID(s): ' || return 1
    fi
    if ((${#containers[@]} == 0)); then
        printf 'No containers selected.\n' >&2
        return 1
    fi

    printf "%s\n\n%s\n%s\n%s\n%s\n\n" \
        "Change the Docker restart policy" \
        "[1] Restart Always" \
        "[2] Restart Unless Stopped " \
        "[3] On Failure" \
        "[4] No"
    read -r -p "Your choices are (1 to 4): " choice || return 1

    case "$choice" in
        1)      restart_policy="always" ;;
        2)      restart_policy="unless-stopped" ;;
        3)      restart_policy="on-failure" ;;
        4)      restart_policy="no" ;;
        *)
                printf "%s\n\n" "Bad user input. Please try again..."
                return 1
                ;;
    esac

    docker update --restart="${restart_policy}" -- "${containers[@]}"
}

# Docker container manager
docker_manager() {
    local containers container_name action
    echo "Docker Container Manager"
    echo "============================"
    echo

    containers=$(docker ps -a --format "table {{.Names}}\t{{.Status}}\t{{.Image}}")

    if [[ $(echo "$containers" | wc -l) -eq 1 ]]; then
        echo "No Docker containers found"
        return 0
    fi

    echo "$containers"
    echo

    read -rp "Enter container name to manage (or 'q' to quit): " container_name

    if [[ "$container_name" == "q" ]]; then
        return 0
    fi

    echo
    echo "Container: $container_name"
    echo "Actions: [s]tart [st]op [r]estart [l]ogs [e]xec [d]elete"
    read -rp "Choose action: " action

    case "$action" in
        s) docker start "$container_name" ;;
        st) docker stop "$container_name" ;;
        r) docker restart "$container_name" ;;
        l) docker logs -f "$container_name" ;;
        e) docker exec -it "$container_name" /bin/bash ;;
        d) docker rm "$container_name" ;;
        *) echo "Invalid action" ;;
    esac
}

# Enhanced Docker cleanup
docker_cleanup() {
    local running
    echo "Docker Cleanup"
    echo "================"
    echo

    # Stop all running containers
    echo "Stopping all running containers..."
    running=$(docker ps -q)
    if [[ -n "$running" ]]; then
        # shellcheck disable=SC2086
        docker stop $running
    else
        echo "  No running containers"
    fi

    # Remove all stopped containers
    echo "Removing stopped containers..."
    docker container prune -f

    # Remove unused images
    echo "Removing unused images..."
    docker image prune -f

    # Remove unused volumes
    echo "Removing unused volumes..."
    docker volume prune -f

    # Remove unused networks
    echo "Removing unused networks..."
    docker network prune -f

    echo
    echo "Docker cleanup completed!"
    echo "Remaining Docker usage:"
    docker system df
}
