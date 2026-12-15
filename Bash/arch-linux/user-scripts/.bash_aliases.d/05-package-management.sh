#!/usr/bin/env bash
#
# 05-package-management.sh
#
# Pacman shortcuts, build tools, installer scripts, and Wine.
#

# ==============================================================================
# PACMAN
# ==============================================================================

# `install` is a function in ~/.bash_functions.d/05-package-management.sh.
alias remove='c; sudo pacman -Rns'
alias search='c; pacman -Ss'
alias clean='_clean_packages'


# ==============================================================================
# BUILD TOOLS
# ==============================================================================

alias show_gcc='c; gcc -pipe -fno-plt -march=native -E -v - </dev/null 2>&1 | grep cc1'
alias fft='c; ./repo.sh'
alias ffc='c; ./configure --help'


# ==============================================================================
# INSTALLER SCRIPTS
# ==============================================================================

alias gus="_run_download https://user-scripts.optimizethis.net --"
# The retired mirror menu used this script for Arch.
alias gdl="_run_download https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/arch-linux/reflector-mirror-speed-test.sh sudo"


# ==============================================================================
# WINE
# ==============================================================================

# A function, because an alias cannot pass "$@" through an environment prefix.
wine32() {
    WINEARCH=win32 WINEPREFIX="$HOME/.wine32" wine "$@"
}
