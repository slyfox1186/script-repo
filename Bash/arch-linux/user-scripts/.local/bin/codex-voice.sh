#!/usr/bin/env bash
set -euo pipefail

fail() { printf 'codex-voice: %s\n' "$*" >&2; exit 1; }

remote_home=/home/jman
folder=$remote_home/tmp
control=app-server-control/app-server-control.sock
socket=$remote_home/.codex/$control
check=no
while (($#)); do
    case $1 in
        --check) check=yes ;;
        -d|--dir|-C|--cd)
            (($# >= 2)) || fail "Missing folder after $1."
            shift
            folder=$1 ;;
        --dir=*|--cd=*) folder=${1#*=} ;;
        -d=*|-C=*|--check=*|--help=*|-h=*) fail "Invalid option: $1" ;;
        -h|--help)
            bold='' reset=''
            if [[ -t 1 && ! -v NO_COLOR ]]; then bold=$'\e[1;36m'; reset=$'\e[0m'; fi
            cat <<EOF
${bold}Usage${reset}
  codex-voice [options] [Codex arguments]
  Open Codex on JSERVERPC with desktop audio in $remote_home/tmp by default.
  codex-voice starts voice unless you pass other Codex arguments.
  F8 starts or stops voice. F9 toggles microphone mute.

${bold}Options${reset}
  -d, --dir DIR  Start in an absolute path on JSERVERPC. ~ means $remote_home
  -C, --cd DIR   Same as --dir
      --check    Test audio settings and the SSH connection without starting voice or the server
  -h, --help     Show this help

${bold}Examples${reset}
  codex-voice
  codex-voice resume
  codex-voice --check
  codex-voice -d ~
  codex-voice --dir="~/tmp/github_projects/script-repo"
  command codex    # Work locally on JDESKTOP
EOF
            exit 0 ;;
        --) shift; break ;;
        *) break ;;
    esac
    shift
done
case $folder in
    \~|\~/*) folder=$remote_home${folder#\~} ;;
    /*) ;;
    *) fail 'Use -d with an absolute path, ~ or ~/folder on JSERVERPC.' ;;
esac
[[ $(hostname) == arch7950x ]] || fail 'Start this on JDESKTOP.'
mic=$(pactl get-default-source) || fail 'Cannot reach desktop audio.'
speaker=$(pactl get-default-sink) || fail 'Cannot reach desktop audio.'
[[ -n $mic && $mic != *.monitor ]] || fail 'Select a microphone in Sound settings.'
[[ -n $speaker && $speaker != auto_null && $speaker != headless_test_sink ]] ||
    fail 'Select speakers or headphones in Sound settings.'

if [[ $check == yes ]]; then
    (($# == 0)) || fail 'Use --check alone or with -d DIR.'
    codex --version
    codex features list | grep -E '^in_app_voice +[^ ]+ +true$' || fail 'Voice is disabled.'
    codex login status 2>&1 | grep -i ChatGPT >/dev/null || fail 'Voice needs ChatGPT login on JDESKTOP.'
    printf 'Input   %s\nOutput  %s\n' "$mic" "$speaker"
    LC_ALL=C pactl get-source-mute "$mic" | grep -x 'Mute: no' >/dev/null || fail 'Check microphone mute.'
    LC_ALL=C pactl get-sink-mute "$speaker" | grep -x 'Mute: no' >/dev/null || fail 'Check speaker mute.'
    remote_command='hostname && pwd'
elif [[ ! -t 0 || ! -t 1 ]]; then
    fail 'Open an interactive terminal on JDESKTOP.'
else
    # An ordinary start can install a missing package. Only use the existing installation.
    remote_command='if ! command codex app-server daemon version >/dev/null 2>&1; then
        [[ -x ~/.codex/packages/app-server-daemon/current/bin/codex ]] || {
            printf "Missing managed Codex installation on JSERVERPC.\n" >&2
            exit 1
        }
        command codex app-server daemon start >/dev/null
    fi'
fi
"$HOME/miniconda3/bin/python" "$HOME/tmp/docs/python/transfer_to_jserverpc.py" run -C "$folder" -- "$remote_command" ||
    fail 'Check the SSH connection, remote folder and Codex daemon on JSERVERPC.'

# A dedicated master keeps normal SSH sessions independent.
client=
dir=$(mktemp -d "${XDG_RUNTIME_DIR:?Run in a desktop terminal}/codex-voice.XXXXXXXX")
cleanup() {
    trap '' HUP INT TERM
    if [[ -n ${client:-} && $(jobs -pr) == "$client" ]]; then kill "$client" 2>/dev/null || true; fi
    if [[ -S $dir/tmux ]]; then
        tmux -S "$dir/tmux" kill-server 2>/dev/null || true
        rm -f -- "$dir/tmux"
    fi
    if [[ -S $dir/master ]]; then
        if ! ssh -S "$dir/master" -O exit jserverpc >/dev/null 2>&1; then
            printf 'Check SSH master %s\n' "$dir/master" >&2
        fi
    fi
    if [[ -S $dir/$control ]]; then rm -- "$dir/$control"; fi
    # The version probe may also create empty helper directories.
    find "$dir" -depth -type d -empty -delete
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
mkdir -m 700 "$dir/app-server-control"
ssh -fNT -M -S "$dir/master" -o ControlPersist=no -o BatchMode=yes \
    -o ExitOnForwardFailure=yes -L "$dir/$control:$socket" jserverpc
if [[ $check == yes ]]; then
    # Only the probe uses this temporary home. Its default socket is the actual forward.
    CODEX_HOME="$dir" codex app-server daemon version |
        jq -er 'select(.status=="running" and (.appServerVersion | type=="string")) | "JSERVERPC Codex \(.appServerVersion) answered through SSH."' ||
        fail 'No Codex response through SSH. A normal launch can start a stopped server.'
elif (($# == 0)) || [[ $# == 1 && $1 == /voice ]]; then
    # F8 bypasses paste detection, which can turn Enter after /voice into a newline.
    unset TMUX
    tmux -S "$dir/tmux" -f /dev/null new-session -d -x "$(tput cols)" -y "$(tput lines)" \
        codex --remote "unix://$dir/$control" -C "$folder" \
        \; set-option status off \; set-option prefix None \; set-option mouse on \
        \; set-option -s copy-command wl-copy
    (
        for ((attempt=0; attempt<150; attempt++)); do
            screen=$(tmux -S "$dir/tmux" capture-pane -p) || exit
            if [[ $screen == *$'\n'?' Ask Codex to do anything'$'\n'* ]]; then
                tmux -S "$dir/tmux" send-keys F8
                exit
            fi
            sleep 0.2
        done
        tmux -S "$dir/tmux" display-message 'Voice did not start. Press F8 when ready.'
    ) &
    client=$!
    tmux -S "$dir/tmux" attach-session
else
    codex --remote "unix://$dir/$control" -C "$folder" "$@" <&0 &
    client=$!
    wait "$client"
    client=
fi
