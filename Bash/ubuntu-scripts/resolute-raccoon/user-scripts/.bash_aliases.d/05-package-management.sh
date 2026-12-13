#!/usr/bin/env bash
#
# 05_package_management.sh
#
# APT shortcuts, build tools, and installer scripts.
#

# ==============================================================================
# APT
# ==============================================================================

alias install='c; sudo apt -y install'
alias remove='c; sudo apt -y purge --autoremove'
alias search='c; apt search'
alias clean='c; sudo apt -y autoremove; sudo apt autoclean'


# ==============================================================================
# BUILD TOOLS
# ==============================================================================

alias show_gcc='c; gcc -pipe -fno-plt -march=native -E -v - </dev/null 2>&1 | grep cc1'
alias fft='c; ./repo.sh'
alias ffc='c; ./configure --help'


# ==============================================================================
# INSTALLER SCRIPTS
# ==============================================================================

alias gus="bash <(curl -fsSL https://user-scripts.optimizethis.net)"
alias gdl="bash <(curl -fsSL https://mirrors.optimizethis.net)"
