#!/usr/bin/env bash
# shellcheck shell=bash

# The toggle script and the wired connection
# profiles it switches exist only on JDESKTOP.
if [[ $HOSTNAME == arch7950x ]]; then
fixnet() {
    "$HOME/.local/bin/jdesktop-internet-toggle.sh" "$@"
}
fi
