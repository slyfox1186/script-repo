#!/usr/bin/env bash
#
# 07_execute_scripts.sh
#
# Reaches another PC through a file transfer script.
#

# ==============================================================================
# FILE TRANSFER
# ==============================================================================

# Define WORKSTATION_TRANSFER_SCRIPT in your local environment to enable this shortcut.
if [[ -n ${WORKSTATION_TRANSFER_SCRIPT:-} ]]; then
    alias jdesk='"$WORKSTATION_TRANSFER_SCRIPT"'
fi
