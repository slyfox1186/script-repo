#!/usr/bin/env bash
set -eu
project=/home/jman/tmp/nvidia-noca

if [[ $# == 1 && $1 == actions && -t 0 && -t 1 && ${TERM:-dumb} != dumb ]]; then
    exec "$project/actions.py"
fi

# NOCA's wizard checks both providers in its own environment, even when the router is already running.
case ${1-} in
    tui | router)
        while IFS= read -r line || [[ -n $line ]]; do
            line=${line%$'\r'}
            case $line in
                OPENAI_API_KEY=*) OPENAI_API_KEY=${line#*=} ;;
                OPENROUTER_API_KEY=*) OPENROUTER_API_KEY=${line#*=} ;;
            esac
        done <"$project/.env"
        export OPENAI_API_KEY OPENROUTER_API_KEY
        ;;
esac
exec "$project/bin/noca" "$@"
