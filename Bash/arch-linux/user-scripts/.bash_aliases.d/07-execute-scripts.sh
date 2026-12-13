#!/usr/bin/env bash
#
# 07-execute-scripts.sh
#
# Closes Discord and reaches JSERVERPC.
#

# ==============================================================================
# DISCORD
# ==============================================================================

alias kdc='sudo bash /home/jman/tmp/docs/shell/kill-discord.sh && echo "Success!"'


# ==============================================================================
# JSERVERPC
# ==============================================================================

# Files and commands: jsrv send|get|run|shell|check (jsrv -h for help)
alias jsrv='/home/jman/tmp/docs/python/transfer_to_jserverpc.py'
alias jssh='clear; bash /home/jman/.local/bin/jssh.sh'
