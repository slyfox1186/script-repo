#!/usr/bin/env bash
set -euo pipefail
cd -- "$(dirname -- "${BASH_SOURCE[0]}")"

# Treat the settings as data so shell syntax in a key is never executed.
LLM_PROVIDER=
LLM_MODEL_ID=
unset OPENROUTER_API_KEY
while IFS= read -r line || [[ -n $line ]]; do
    line=${line%$'\r'}
    case $line in
        LLM_PROVIDER=*) LLM_PROVIDER=${line#*=} ;;
        LLM_MODEL_ID=*) LLM_MODEL_ID=${line#*=} ;;
        OPENAI_API_KEY=*) OPENAI_API_KEY=${line#*=} ;;
        OPENROUTER_API_KEY=*) OPENROUTER_API_KEY=${line#*=} ;;
    esac
done <.env
unset line

case $LLM_PROVIDER in
    openai)
        : "${OPENAI_API_KEY:?Set OPENAI_API_KEY in the shell or .env}"
        export OPENAI_API_KEY
        unset OPENROUTER_API_KEY
        ;;
    openrouter)
        : "${OPENROUTER_API_KEY:?Set OPENROUTER_API_KEY in .env}"
        export OPENROUTER_API_KEY
        unset OPENAI_API_KEY
        ;;
    *)
        echo 'Set LLM_PROVIDER to openai or openrouter in .env.' >&2
        exit 1
        ;;
esac
if [[ -z $LLM_MODEL_ID || $LLM_MODEL_ID == *[[:space:]]* ]]; then
    echo 'Set LLM_MODEL_ID to a model ID without spaces in .env.' >&2
    exit 1
fi

# The router reads keys from its startup environment. Stop before changing either route.
bin/noca router stop
for route in noca/planning noca/general; do
    bin/noca router route update "$route" --provider "$LLM_PROVIDER" --model "$LLM_MODEL_ID"
done
bin/noca router start
bin/noca router route list
