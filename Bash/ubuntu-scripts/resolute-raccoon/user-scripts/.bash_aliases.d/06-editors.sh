#!/usr/bin/env bash
#
# 06-editors.sh
#
# Opens shell, SSH, sudoers, and crontab files in nano, GNOME Text Editor, or cat.
#

# ==============================================================================
# NANO
# ==============================================================================

alias nba='c; nano ~/.bash_aliases.d/*.sh && cl'
alias nbf='c; nano ~/.bash_functions.d/*.sh && cl'
alias nbrc='c; nano ~/.bashrc && cl'
alias npro='c; nano ~/.profile && cl'
alias nnano='c; sudo nano /etc/nanorc && cl'
alias nssh='c; sudo nano /etc/ssh/sshd_config && cl'
alias nsshd='nssh'
alias nsudo='c; sudo EDITOR=nano visudo && cl'   # visudo refuses to save a broken sudoers
alias ncron='c; sudo crontab -e && cl'      # Edits root's crontab


# ==============================================================================
# GNOME TEXT EDITOR
# ==============================================================================

alias g='gnome-text-editor'
alias gba='g ~/.bash_aliases.d/*.sh && cl'
alias gbf='g ~/.bash_functions.d/*.sh && cl'
alias gbrc='g ~/.bashrc && cl'
alias gpro='g ~/.profile && cl'
# sudoedit runs the editor as you on a temporary copy; --standalone makes it wait for the
# window to close, so sudoedit sees the saved file.
alias gssh='SUDO_EDITOR="gnome-text-editor --standalone" sudoedit /etc/ssh/sshd_config && cl'

# Edits a copy of sudoers as you, then installs it only if `visudo -c` accepts it,
# because a broken sudoers locks you out of sudo. The `function` keyword keeps a leftover
# gsudo alias in an open shell from breaking this definition.
function gsudo() (
    local copy
    copy=$(mktemp) || return
    trap 'command rm -f -- "$copy"' EXIT
    sudo cp -- /etc/sudoers "$copy" || return
    gnome-text-editor --standalone "$copy" || return
    [[ -s $copy && ! -L $copy ]] || return 1
    sudo visudo -cf "$copy" || return
    sudo install -m 440 -o root -g root -- "$copy" /etc/sudoers
)


# ==============================================================================
# CAT
# ==============================================================================

# No trailing `cl`: it would clear the output just printed.
alias cba='c; cat ~/.bash_aliases.d/*.sh'
alias cbf='c; cat ~/.bash_functions.d/*.sh'
alias cbrc='c; cat ~/.bashrc'
alias cpro='c; cat ~/.profile'
alias cbasrc='c; cat /etc/bash.bashrc'
alias csudo='c; sudo cat /etc/sudoers'
