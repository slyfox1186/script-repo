# shellcheck shell=bash
# $HOME/.bashrc: executed by bash(1) for non-login shells.
# see /usr/share/doc/bash/examples/startup-files (in the package bash-doc) for examples

# If not running interactively, don't do anything
case "$-" in
    *i*) ;;
      *) return ;;
esac

# Don't put duplicate lines or lines starting with space in the history.
HISTCONTROL=ignoreboth

# Append to the history file, don't overwrite it
shopt -s histappend

# For setting history length see HISTSIZE and HISTFILESIZE in bash(1)
HISTSIZE=10000
HISTFILESIZE=20000

# Check the window size after each command and, if
# necessary, update the values of LINES and COLUMNS.
shopt -s checkwinsize

# If set, the pattern "**" used in a pathname expansion context will
# match all files and zero or more directories and subdirectories.
shopt -s globstar

# Make less more friendly for non-text input files, see lesspipe(1)
[[ -x /usr/bin/lesspipe ]] && eval "$(SHELL=/bin/sh lesspipe)"

# Set variable identifying the chroot you work in (used in the prompt below)
if [[ -z "${debian_chroot:-}" ]] && [[ -r "/etc/debian_chroot" ]]; then
    debian_chroot=$(cat /etc/debian_chroot)
fi

# Set a fancy prompt (non-color, unless we know we "want" color)
case "${TERM-}" in
    xterm-color|*-256color) color_prompt=yes ;;
esac

# Uncomment for a colored prompt, if the terminal has the capability; turned
# off by default to not distract the user: the focus in a terminal window
# should be on the output of commands, not on the prompt
force_color_prompt=yes

if [[ -n "$force_color_prompt" ]]; then
    if [[ -x /usr/bin/tput ]] && tput setaf 1 >&/dev/null; then
        # We have color support; assume it's compliant with Ecma-48 (ISO/IEC-6429)
        # Lack of such support is extremely rare, and such a case would tend to support setf rather than setaf.
        color_prompt=yes
    else
        color_prompt=""
    fi
fi

if [[ "${color_prompt-}" == "yes" ]]; then
    PS1='${debian_chroot:+($debian_chroot)}\[\033[01;32m\]\u@\h\[\033[00m\]:\[\033[01;34m\]\w\[\033[00m\]\$ '
else
    PS1='${debian_chroot:+($debian_chroot)}\u@\h:\w\$ '
fi
unset color_prompt force_color_prompt

# If this is an xterm set the title to user@host:dir
case "${TERM-}" in
    xterm*|rxvt*) PS1="\[\e]0;${debian_chroot:+($debian_chroot)}\u@\h: \w\a\]$PS1" ;;
               *) ;;
esac

# Enable color support of ls and also add handy aliases
if [[ -x "/usr/bin/dircolors" ]]; then
    if [[ -r "$HOME/.dircolors" ]]; then
        eval "$(dircolors -b "$HOME/.dircolors")"
    else
        eval "$(dircolors -b)"
    fi
fi

# Colored GCC warnings and errors
GCC_COLORS='error=01;31:warning=01;35:note=01;36:caret=01;32:locus=01:quote=01'
export GCC_COLORS

# Alias definitions.
# You may want to put all your additions into a separate file like
# $HOME/.bash_aliases, instead of adding them here directly.
# See /usr/share/doc/bash-doc/examples in the bash-doc package.

if [[ -f "$HOME/.bash_aliases" ]]; then
    # shellcheck source=/dev/null
    source "$HOME/.bash_aliases"
fi

# You don't need to enable this, if it's already enabled in
# /etc/bash.bashrc and /etc/profile sources /etc/bash.bashrc
if ! shopt -oq posix; then
    if [[ -f "/usr/share/bash-completion/bash_completion" ]]; then
        source "/usr/share/bash-completion/bash_completion"
    elif [[ -f "/etc/bash_completion" ]]; then
        source "/etc/bash_completion"
  fi
fi

####################
## CUSTOM SECTION ##
####################

# Remote lookup first, then the local copy. Test the output, not the exit status: when curl
# fails, bash reads an empty script and still exits 0. With no answer USER_AGENT stays unset,
# so scripts look one up themselves instead of sending an outdated fixed string.
USER_AGENT=$(curl -qfsS --max-time 2 "https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user-agent-lookup.sh" 2>/dev/null | timeout 2 bash 2>/dev/null)
if [[ "$USER_AGENT" != Mozilla/* ]]; then
    USER_AGENT=$(timeout 2 bash "$HOME/tmp/docs/shell/user-agent-lookup.sh")
fi
if [[ "$USER_AGENT" == Mozilla/* ]]; then
    export USER_AGENT
else
    unset USER_AGENT
    echo "USER_AGENT is not set: no current Chrome User-Agent was found (the reason is above, if shown). Scripts will look one up themselves; open a new terminal to retry." >&2
fi

# Keep aliases out of function bodies, including when reloading this file.
__bash_functions_restore_alias_expansion=false
if shopt -q expand_aliases; then
    __bash_functions_restore_alias_expansion=true
    shopt -u expand_aliases
fi

# ANSI colors used by the functions
BLUE='\033[0;34m'
CYAN='\033[0;36m'
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
NC='\033[0m' # No Color

if [[ -d "$HOME/.bash_functions.d" ]]; then
    for __bash_function_file in "$HOME/.bash_functions.d"/*.sh; do
        if [[ -f "$__bash_function_file" && -r "$__bash_function_file" ]]; then
            # shellcheck source=/dev/null
            source "$__bash_function_file"
        fi
    done
    unset __bash_function_file
fi

if [[ $__bash_functions_restore_alias_expansion == true ]]; then
    shopt -s expand_aliases
fi
unset __bash_functions_restore_alias_expansion

[[ -f "$HOME/.cargo/env" ]] && source "$HOME/.cargo/env"

# Prompt: "(env) path [exit code]" on line 1, "user@host $ " on line 2.
# __prompt_command draws the env name, so conda's own prefix is kept off.
CONDA_CHANGEPS1=false
export CONDA_CHANGEPS1

__prompt_command() {
    # The exit status arrives as $1 (see PROMPT_COMMAND): a "local" line here would reset $?.
    local exit_code exit_info reset red env_gray path_yellow user_orange at_lilac host_blue
    local dollar_white
    exit_code=$1
    reset='\[\e[0m\]'
    red='\[\e[0;31m\]'
    # 24-bit RGB values, so the terminal theme's palette cannot change these colors.
    env_gray='\[\e[38;2;167;167;167m\]'
    path_yellow='\[\e[38;2;255;255;95m\]'
    user_orange='\[\e[38;2;255;175;95m\]'
    at_lilac='\[\e[38;2;215;175;255m\]'
    host_blue='\[\e[38;2;135;215;255m\]'
    dollar_white='\[\e[38;2;255;255;255m\]'

    # The env name goes through this global rather than being pasted into PS1, so a name
    # containing "$(cmd)" is shown as text instead of being run.
    __prompt_venv=""
    if [[ -n "${CONDA_DEFAULT_ENV-}" ]]; then
        __prompt_venv="(${CONDA_DEFAULT_ENV}) "
    elif [[ -n "${VIRTUAL_ENV-}" ]]; then
        __prompt_venv="(${VIRTUAL_ENV##*/}) "
    fi

    exit_info=""
    if (( exit_code != 0 )); then
        exit_info=" ${red}[${exit_code}]${reset}"
    fi

    PS1="${env_gray}"'${__prompt_venv}'"${path_yellow}\w${reset}${exit_info}\n${user_orange}\u${at_lilac}@${host_blue}\h${reset} ${dollar_white}\$${reset} "
}

PROMPT_COMMAND='__prompt_command "$?"'

# Set the script's path variable
# Prioritize conda environments over ~/.local/bin
PATH="\
$HOME/.npm-global/bin:\
/usr/lib/ccache:\
/usr/local/bin:\
$HOME/miniconda3/condabin:\
$HOME/.local/bin:\
$HOME/.cargo/bin:\
/usr/local/sbin:\
/usr/local/cuda/bin:\
/usr/local/x86_64-linux-gnu/bin:\
/usr/sbin:\
/usr/bin:\
/sbin:\
/bin\
"
export PATH

GOROOT=$(for d in /usr/local/programs/golang-*/bin/go; do [[ -x "$d" ]] && dirname "$(dirname "$d")"; done | sort -rV | head -n1)
[[ -n "$GOROOT" ]] && PATH="$PATH:$GOROOT/bin"
export GOROOT PATH

# pyenv setup - only use shims when NOT in a conda environment
PYENV_ROOT="$HOME/.pyenv"
export PYENV_ROOT
if [[ -d "$PYENV_ROOT/bin" ]]; then
    PATH="$PYENV_ROOT/bin:$PATH"
    export PATH
fi
# Use --path only to avoid shim conflicts with conda
# Shims are added dynamically only when no conda env is active
if command -v pyenv &>/dev/null; then
    eval "$(command pyenv init --path)"
fi

# Set nano as default editor
EDITOR=nano
VISUAL=nano
export EDITOR VISUAL

# >>> conda initialize >>>
if __conda_setup="$("$HOME/miniconda3/bin/conda" shell.bash hook 2>/dev/null)"; then
    eval "$__conda_setup"
else
    if [[ -f "$HOME/miniconda3/etc/profile.d/conda.sh" ]]; then
        source "$HOME/miniconda3/etc/profile.d/conda.sh"
    else
        PATH="$PATH:$HOME/miniconda3/bin"
        export PATH
    fi
fi
unset __conda_setup
if command -v conda &>/dev/null; then
    conda activate base
fi
# <<< conda initialize <<<

# nvm (load after conda so Node version stays consistent in interactive shells)
NVM_DIR="$HOME/.nvm"
export NVM_DIR
if [[ -s "$NVM_DIR/nvm.sh" ]]; then
    # Prevent nvm incompatibility warning in shells that export npm prefix variables.
    unset npm_config_prefix NPM_CONFIG_PREFIX PREFIX
    source "$NVM_DIR/nvm.sh"
    nvm use --silent default >/dev/null 2>&1 || true
fi
[[ -s "$NVM_DIR/bash_completion" ]] && source "$NVM_DIR/bash_completion"

# VTE configuration for Tilix terminal (directory tracking, notifications)
# Required on Debian since profile.d scripts only run for login shells
if [[ -n "${TILIX_ID-}" || -n "${VTE_VERSION-}" ]]; then
    for vte_script in /etc/profile.d/vte-*.sh; do
        [[ -r "$vte_script" ]] || continue
        # shellcheck source=/dev/null
        source "$vte_script"
        break
    done
    unset vte_script
fi

# NCCL configuration for distributed vLLM (Ethernet, not InfiniBand)
NCCL_DEBUG=WARN
NCCL_IB_DISABLE=1
NCCL_NET_GDR_LEVEL=0
NCCL_P2P_DISABLE=1
export NCCL_DEBUG NCCL_IB_DISABLE NCCL_NET_GDR_LEVEL NCCL_P2P_DISABLE

# codex-orchestrator
PATH="$HOME/.codex-orchestrator/bin:$PATH"
export PATH

# CUDA / nvcc
CUDA_HOME=/usr/local/cuda
CUDACXX="$CUDA_HOME/bin/nvcc"
export CUDA_HOME CUDACXX

# Claude Code MCP secrets (chmod 600)
if [[ -f "$HOME/.claude/secrets.env" ]]; then
    # shellcheck source=/dev/null
    source "$HOME/.claude/secrets.env"
fi

COLORTERM=truecolor
# opencode
PATH="$HOME/.opencode/bin:$PATH"
export COLORTERM PATH

# --- pip-aria2 wrapper (managed) ---
# shellcheck source=/dev/null
source "$HOME/.bash_functions.d/startup/pip.sh"
# --- end pip-aria2 wrapper ---
if [[ -r "$HOME/.bash_functions.d/startup/reminders.sh" ]]; then
    source "$HOME/.bash_functions.d/startup/reminders.sh"
fi
source "$HOME/.cargo/env"

CUDA_HOME=/usr/local/cuda
export CUDA_HOME
case ":${PATH:-}:" in
    *":$CUDA_HOME/bin:"*) ;;
    *) PATH="$CUDA_HOME/bin${PATH:+:$PATH}"
       export PATH
       ;;
esac

# /usr/local/bin/{gcc,g++,cc,c++,cpp,gfortran,...} are the local-gcc alternatives
# that install_gcc.py's switcher manages, so the switcher alone picks the default
# compiler; nothing is prepended to PATH here. /usr/lib/ccache (earlier in PATH)
# wraps it. Runtime libs are found via the RUNPATH in the compiler's specs file.
# The trailing ':' keeps man's default search path after the compiler's pages.
if _gcc_real=$(readlink -f /usr/local/bin/gcc 2>/dev/null) && [[ -d "${_gcc_real%/bin/gcc}/share/man" ]]; then
    MANPATH="${_gcc_real%/bin/gcc}/share/man:${MANPATH:-}"
    export MANPATH
fi
unset _gcc_real

