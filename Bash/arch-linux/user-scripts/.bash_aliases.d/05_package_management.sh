#!/usr/bin/env bash
#
# 05_package_management.sh
#
# Pacman shortcuts, build tools, installer scripts, and Wine.
#

# ==============================================================================
# PACMAN
# ==============================================================================

# `install` is a function in ~/.bash_functions.d/05_package_management.sh.
alias remove='c; sudo pacman -Rns'
alias search='c; pacman -Ss'
alias clean='c; sudo pacman -Rns $(pacman -Qdtq) 2>/dev/null; sudo pacman -Scc --noconfirm'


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


# ==============================================================================
# WINE
# ==============================================================================

# A function, because an alias cannot pass "$@" through an environment prefix.
wine32() {
    WINEARCH=win32 WINEPREFIX="$HOME/.wine32" wine "$@"
}
