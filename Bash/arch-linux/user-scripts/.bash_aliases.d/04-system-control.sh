#!/usr/bin/env bash
#
# 04-system-control.sh
#
# Session and power control, process signals, and hardware monitoring.
#

# ==============================================================================
# SESSION
# ==============================================================================

alias logout='gnome-session-quit --no-prompt'

# ==============================================================================
# POWER
# ==============================================================================

alias shutdown='sudo systemctl poweroff -i'
alias reboot='sudo systemctl reboot -i'
alias reboot-bios='sudo systemctl reboot --firmware-setup'


# ==============================================================================
# PROCESSES
# ==============================================================================

alias k9='sudo kill -9'
alias ka9='sudo killall -9'


# ==============================================================================
# HARDWARE MONITORING
# ==============================================================================

alias wgpu='watch -n 0.5 nvidia-smi'
alias wmem='watch -n 0.5 free -m'

# ==============================================================================
# TERMINAL COMMANDS
# ==============================================================================

alias e='exit'
