#!/usr/bin/env bash
#
# 03_docker.sh
#
# Docker Compose and container control, logs, and status.
#

# ==============================================================================
# DOCKER COMPOSE
# ==============================================================================

alias dcp='c; docker-compose pull'
alias dci='c; docker-compose up -d'


# ==============================================================================
# CONTAINERS
# ==============================================================================

alias dstart='c; docker start'
alias dstop='c; docker stop'
alias drm='c; docker rm'
alias dlogs='c; docker logs'
alias dps='c; docker ps'
alias dpsa='c; docker ps -a'
