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

# System directories
# ------------------------------------------------------------------------------
alias cdt='pushd ~/tmp && cl'
alias cde='pushd /etc && cl'

# Personal directories
# ------------------------------------------------------------------------------

alias cdmd='pushd ~/tmp/docs/markdown/ && cl'
alias cdpy='pushd ~/tmp/docs/python/ && cl'
alias cdsh='pushd ~/tmp/docs/shell/ && cl'

# AI development tools
# ------------------------------------------------------------------------------
alias cdclaude='pushd ~/.claude/ && cl'
alias cdcodex='pushd ~/.codex/ && cl'
alias popd='popd && cl'

# Local LLM projects
# ------------------------------------------------------------------------------
alias cdl='pushd ~/tmp/local_llm_projects/ && cl'
alias cdf='pushd ~/tmp/local_llm_projects/strata-engine/ && cl'
alias cdqi='pushd ~/tmp/local_llm_projects/qwen-image-2.1-gguf/ && cl'

# GitHub projects
# ------------------------------------------------------------------------------
alias cdgh='pushd ~/tmp/github_projects/ && cl'
alias cdff='pushd ~/tmp/github_projects/ffmpeg-build-script/ && cl'
alias cdi='pushd ~/tmp/github_projects/imagemagick-build-script/ && cl'
alias cdsr='pushd ~/tmp/github_projects/script-repo/ && cl'

# Application projects
# ------------------------------------------------------------------------------
alias cdg='pushd ~/tmp/thatsgemma/ && cl'
alias cdT='pushd ~/tmp/tandem-ai/ && cl'


# ==============================================================================
# FILE & DIRECTORY MANAGEMENT
# ==============================================================================

alias mkdir='mkdir -p'                    # Create missing parent directories


# ==============================================================================
# DIRECTORY TREE
# ==============================================================================

alias tree1='tree -L 1'                   # Display one level
alias tree2='tree -L 2'                   # Display two levels
alias tree3='tree -L 3'                   # Display three levels
