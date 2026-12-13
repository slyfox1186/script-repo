#!/usr/bin/env bash
#
# 02_network.sh
#
# Connectivity checks, open ports, and the NordVPN connection.
#

# ==============================================================================
# CONNECTIVITY & PORTS
# ==============================================================================

alias ping100='clear; ping -c 100'
alias ports='clear; sudo ss -tulanp'


# ==============================================================================
# NORDVPN
# ==============================================================================

alias vpn_on='nordvpn connect'
alias vpn_off='nordvpn disconnect'
