#!/usr/bin/env bash
set -uo pipefail

# Default path to the Squid access log
LOG_FILE=/var/log/squid/access.log
SHOW_400=false

# Function to show usage information
usage() {
    printf 'Usage: %s [OPTION]\n' "${0##*/}"
    printf '%s\n' 'Monitor Squid proxy logs in real time.'
    printf '\n%s\n' 'Options:'
    printf '%s\n' '  -h, --help         Display this help message'
    printf '%s\n' '  -4, --show-400     Show only HTTP status codes from 400 through 409'
}

# Parse command-line options before checking the log file, so --help always works
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
        usage
        exit 0
        ;;
        -4|--show-400)
        SHOW_400=true
        shift
        ;;
        *)
        printf 'Error: Invalid option: %s\n' "$1" >&2
        usage >&2
        exit 2
        ;;
    esac
done

# Ensure the log file exists
if [[ ! -f "$LOG_FILE" ]]; then
    printf 'Error: Log file does not exist: %s\n' "$LOG_FILE" >&2
    exit 1
fi

# Tail the log file and optionally filter for HTTP status codes from 400 through 409
if [[ "$SHOW_400" == true ]]; then
    tail -f "$LOG_FILE" | grep --line-buffered -E 'HTTP/1\.[01]" 40[0-9]'
else
    tail -f "$LOG_FILE"
fi
