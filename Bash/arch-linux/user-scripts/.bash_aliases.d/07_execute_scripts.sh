#!/usr/bin/env bash
# 07_execute_scripts.sh
# Closes Discord and provides file transfer and command shortcuts for JSERVERPC.

alias kdc='sudo bash /home/jman/tmp/docs/shell/kill_discord.sh && echo "Success!"'

# Files and commands on JSERVERPC: jsrv send|get|run|shell|check (jsrv -h for help)
alias jsrv='/home/jman/tmp/docs/python/transfer_to_jserverpc.py'
alias jssh='clear; bash /home/jman/.local/bin/jssh.sh'
