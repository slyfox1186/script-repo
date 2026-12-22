#!/usr/bin/env bash
#
# 01-filesystem.sh
#
# Filesystem navigation, directory listings, file management,
# directory bookmarks, and directory trees.
#

# ==============================================================================
# TERMINAL & DIRECTORY LISTINGS
# ==============================================================================

alias c='clear'
alias cl='clear && ls'

alias ls='ls -1AFhv --color=auto --group-directories-first'
alias ld='ls -ld -- */ 2>/dev/null'
alias dir='dir --color=auto'
alias vdir='vdir --color=auto'


# ==============================================================================
# DIRECTORY NAVIGATION
# ==============================================================================

# Navigate upward through parent directories.
alias cd..='cd ..'
alias cd...='cd ../..'
alias cd....='cd ../../..'
alias cd.....='cd ../../../..'


# ==============================================================================
# DIRECTORY BOOKMARKS
# ==============================================================================

# Personal & system directories
# ------------------------------------------------------------------------------
alias cdd='pushd ~/Downloads/ && cl'
alias cdt='pushd ~/tmp/ && cl'
alias cde='pushd /etc/ && cl'
alias cdT='pushd ~/tmp/tandem-ai/ && cl'

# AI development tools
# ------------------------------------------------------------------------------
alias cdclaude='pushd ~/.claude/ && cl'
alias ccmd='pushd ~/.claude/commands/ && cl'
alias cdcodex='pushd ~/.codex/ && cl'
alias cskills='pushd ~/.codex/skills/ && cl'
alias popd='popd && cl'

# ==============================================================================
# FILE & DIRECTORY MANAGEMENT
# ==============================================================================

alias mkd='mkdir -p'                      # Create missing parent directories


# ==============================================================================
# DIRECTORY TREE
# ==============================================================================

alias tree1='tree -L 1'                   # Display one level
alias tree2='tree -L 2'                   # Display two levels
alias tree3='tree -L 3'                   # Display three levels


# ==============================================================================
# DF COMMANDS
# ==============================================================================

alias disk_size='clear; df -h /'
alias disk_size_full='clear; df -h'
