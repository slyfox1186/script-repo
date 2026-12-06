#!/usr/bin/env bash

# Define WORKSTATION_TRANSFER_SCRIPT in your local environment to enable this shortcut.
if [[ -n ${WORKSTATION_TRANSFER_SCRIPT:-} ]]; then
    alias jdesk='"$WORKSTATION_TRANSFER_SCRIPT"'
fi
