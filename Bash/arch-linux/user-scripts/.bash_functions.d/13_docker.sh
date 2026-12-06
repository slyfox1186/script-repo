#!/usr/bin/env bash
# 13_docker.sh
# Prompts for a Docker container restart policy.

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
