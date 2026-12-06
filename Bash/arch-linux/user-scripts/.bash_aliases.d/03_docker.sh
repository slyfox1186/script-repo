#!/usr/bin/env bash
# 03_docker.sh
# Controls Docker Compose and containers and displays logs and status.

alias dcp='c; docker-compose pull' 
alias dci='c; docker-compose up -d'
alias dstart='c; docker start'
alias dstop='c; docker stop'
alias drm='c; docker rm'
alias dlogs='c; docker logs'
alias dps='c; docker ps'
alias dpsa='c; docker ps -a'
