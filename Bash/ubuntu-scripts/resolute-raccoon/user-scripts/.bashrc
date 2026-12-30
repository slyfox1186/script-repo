# $HOME/.bashrc: read by interactive non-login shells, and by login shells through
# ~/.bash_profile.

# If not running interactively, don't do anything
case "$-" in
    *i*) ;;
      *) return ;;
esac

# Look up the current Chrome User-Agent. Each step is killed after 3 seconds, so a slow or
# dead connection only delays a new shell and never hangs it. The script is downloaded
# only when the local copy is missing.
__ua_lookup="$HOME/tmp/github_projects/script-repo/Bash/misc/user-agent-lookup.sh"
if [[ -r "$__ua_lookup" ]]; then
    USER_AGENT=$(timeout 3 bash "$__ua_lookup" </dev/null 2>/dev/null)
else
    __ua_lookup=$(timeout 3 curl -qfsS 'https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user-agent-lookup.sh' 2>/dev/null)
    USER_AGENT=$(timeout 3 bash -c "$__ua_lookup" </dev/null 2>/dev/null)
fi
if [[ "$USER_AGENT" == Mozilla/* ]]; then
    export USER_AGENT
else
    unset USER_AGENT
    printf '%s\n' 'Warning: USER_AGENT is not set because the Chrome User-Agent lookup failed or timed out. Open a new terminal to retry.' >&2
fi
unset __ua_lookup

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

for alias_module in "$HOME"/.bash_aliases.d/*.sh; do
    if [[ -f "$alias_module" && -r "$alias_module" ]]; then
        # shellcheck source=/dev/null
        source "$alias_module"
    fi
done
unset alias_module

# Login shells already loaded bash-completion through /etc/profile.d/bash_completion.sh,
# which sets BASH_COMPLETION_VERSINFO.
if ! shopt -oq posix && [[ -z "${BASH_COMPLETION_VERSINFO-}" && -r /usr/share/bash-completion/bash_completion ]]; then
    source /usr/share/bash-completion/bash_completion
fi

####################
## CUSTOM SECTION ##
####################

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

# Prompt: "(env) path [exit code]" on line 1, "user@host $ " on line 2.
# __prompt_command draws the env name, so conda's own prefix is kept off.
CONDA_CHANGEPS1=false
export CONDA_CHANGEPS1

__prompt_command() {
    # The exit status arrives as $1 (see PROMPT_COMMAND): a "local" line here would reset $?.
    local exit_code exit_info title reset red env_gray path_yellow user_orange at_lilac host_blue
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

    # Terminal window title "user@host: dir".
    title=""
    case "${TERM-}" in
        xterm*|rxvt*) title='\[\e]0;\u@\h: \w\a\]' ;;
    esac

    PS1="${title}${env_gray}"'${__prompt_venv}'"${path_yellow}\w${reset}${exit_info}\n${user_orange}\u${at_lilac}@${host_blue}\h${reset} ${dollar_white}\$${reset} "
}

PROMPT_COMMAND='__prompt_command "$?"'

# Replaces the inherited PATH so login and non-login shells start from the same list.
# conda activation below puts the active environment's bin ahead of all of these.
PATH="\
$HOME/.npm-global/bin:\
/usr/lib/ccache:\
/usr/local/bin:\
/usr/local/sbin:\
/usr/local/cuda/bin:\
$HOME/.local/bin:\
$HOME/.cargo/bin:\
/usr/sbin:\
/usr/bin:\
/sbin:\
/bin:\
/snap/bin\
"
export PATH

# Set nano as default editor
EDITOR=nano
VISUAL=nano
export EDITOR VISUAL

# >>> conda initialize >>>
if __conda_setup="$($HOME/miniconda3/bin/conda shell.bash hook 2>/dev/null)"; then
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
# <<< conda initialize <<<

# nvm loads after conda so its node comes ahead of any node in the conda env. Sourcing
# nvm.sh already switches to the "default" alias.
NVM_DIR="$HOME/.nvm"
export NVM_DIR
if [[ -s "$NVM_DIR/nvm.sh" ]]; then
    # Prevent nvm incompatibility warning in shells that export npm prefix variables.
    unset npm_config_prefix NPM_CONFIG_PREFIX PREFIX
    source "$NVM_DIR/nvm.sh"
fi
if [[ -s "$NVM_DIR/bash_completion" ]]; then
    source "$NVM_DIR/bash_completion"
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
CUDACXX=$CUDA_HOME/bin/nvcc
export CUDA_HOME CUDACXX

# Claude Code MCP secrets (chmod 600)
if [[ -f "$HOME/.claude/secrets.env" ]]; then
    # shellcheck source=/dev/null
    source "$HOME/.claude/secrets.env"
fi

# SSH does not forward COLORTERM, so programs here would otherwise fall back to 256 colors.
COLORTERM=truecolor
export COLORTERM

# opencode
PATH="$PATH:$HOME/.opencode/bin"
export PATH

# --- pip-aria2 wrapper (managed) ---
if [[ -r "$HOME/.bash_functions.d/startup/pip.sh" ]]; then
    # shellcheck source=/home/jman/.bash_functions.d/startup/pip.sh
    source "$HOME/.bash_functions.d/startup/pip.sh"
fi
# --- end pip-aria2 wrapper ---

if [[ -r "$HOME/.bash_functions.d/startup/reminders.sh" ]]; then
    # shellcheck source=/home/jman/.bash_functions.d/startup/reminders.sh
    source "$HOME/.bash_functions.d/startup/reminders.sh"
fi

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

# >>> ffmpeg-build-script PATH >>>
# Added by build-ffmpeg.py --set-path: runs this build's ffmpeg, ffprobe and
# ffplay ahead of other copies on PATH. Delete this block to undo.
if [[ -f "$HOME/.local/share/ffmpeg-build-script/env.sh" ]]; then
    source "$HOME/.local/share/ffmpeg-build-script/env.sh"
fi
# <<< ffmpeg-build-script PATH <<<
