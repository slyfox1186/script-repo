#!/usr/bin/env bash
# Run as your normal desktop user. No installs, recording, or report uploads.
set -u
LC_ALL=C
NO_COLOR=1
export LC_ALL NO_COLOR
have() { command -v "$1" >/dev/null 2>&1; }
probe() { timeout -k 1s 5s "$@" </dev/null 2>/dev/null; }
present() { if [[ -n ${1:-} ]]; then echo yes; else echo no; fi; }
if ! have timeout; then echo 'Missing GNU timeout (coreutils).'; exit 1; fi

report() {
  echo '=== Codex voice diagnostic ==='
  (( EUID == 0 )) && echo 'Warning: running as root. Repeat as your desktop user.'
  if [[ -r /etc/os-release ]]; then grep '^PRETTY_NAME=' /etc/os-release; fi
  uname -srmo
  echo "Session: ${XDG_SESSION_TYPE:-unknown}  Terminal: ${TERM_PROGRAM:-unknown} (${TERM:-unknown})"
  echo "SSH: $(present "${SSH_CONNECTION:-}${SSH_TTY:-}")  tmux: $(present "${TMUX:-}")  WSL: $(present "${WSL_DISTRO_NAME:-}")"
  echo "Container: $(probe systemd-detect-virt --container || true)"
  echo '--- Codex ---'
  cli=$(type -P codex || true)
  if [[ -n $cli ]]; then
    echo 'Executables in PATH order:'
    type -aP codex | awk '!seen[$0]++'
    real=$(readlink -f "$cli" || echo "$cli")
    echo "Resolved: $real"
    version=$(probe "$cli" --version | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+([-+][a-zA-Z0-9.-]+)?' | head -1)
    echo "Active version: ${version:-unable to determine}"
    if [[ $version =~ ^0\.([0-9]+)\. ]] && (( 10#${BASH_REMATCH[1]} < 156 )); then
      echo 'Older than 0.156.0. Update before testing voice.'
    fi
    if probe "$cli" --help | grep -Eq '^[[:space:]]+update[[:space:]]'; then echo 'Update command listed: yes'; else echo 'Update command listed: no or unknown'; fi
    auth=$(timeout -k 1s 5s "$cli" login status </dev/null 2>&1)
    case ${auth,,} in
      *"not logged in"*) mode='signed out' ;;
      *"logged in using chatgpt"*|*"logged in with chatgpt"*) mode=ChatGPT ;;
      *"logged in using an api key"*|*"logged in using api key"*|*"logged in with api key"*) mode='API key' ;;
      *) mode='unknown' ;;
    esac
    unset auth
    echo "Login: $mode"
    if have pacman; then probe pacman -Qoq "$real" | sed 's/^/Arch package: /'; fi
    if have dpkg-query; then probe dpkg-query -S "$real" | cut -d: -f1 | sed 's/^/Debian package: /'; fi
    if have rpm; then probe rpm -qf --qf '%{NAME}\n' "$real" | grep -E '^[[:alnum:]_.+-]+$' | sed 's/^/RPM: /'; fi
  else
    echo 'codex missing from PATH'
  fi
  if have npm; then
    pkg=$(probe npm ls -g --depth=0 --offline @openai/codex | grep -Eo '@openai/codex@[0-9.a-zA-Z+-]+' | head -1)
    echo "Global npm: ${pkg:-not detected}"
  fi
  echo "Custom CODEX_HOME: $(present "${CODEX_HOME:-}")  OPENAI_API_KEY set: $(present "${OPENAI_API_KEY:-}")"
  echo '--- Audio ---'
  for tool in wpctl pactl pw-cli arecord aplay; do
    if have "$tool"; then printf '%s available  ' "$tool"; else printf '%s missing  ' "$tool"; fi
  done
  echo
  if have systemctl; then
    for unit in pipewire pipewire-pulse wireplumber pulseaudio; do
      state=$(probe systemctl --user is-active "$unit.service")
      echo "$unit: ${state:-unknown}"
    done
  fi
  if have wpctl; then
    for item in SOURCE SINK; do
      device="@DEFAULT_AUDIO_${item}@"
      vol=$(probe wpctl get-volume "$device") || vol='unavailable'
      echo "PipeWire $item: $vol"
      probe wpctl inspect "$device" | awk -F'"' '/node.description =|media.class =/{print "  " $2}'
    done
  fi
  if have pactl; then
    info=$(probe pactl info | grep -E '^(Server Name|Default Source|Default Sink):')
    echo "${info:-PulseAudio interface unavailable}"
    [[ $info == *"Default Source: "*".monitor"* ]] && echo 'Check input. A monitor may capture playback instead of your mic.'
    for kind in sources sinks; do
      echo "$kind:"
      probe pactl list "$kind" | awk '/^(Source|Sink) #/{print} /^[ \t]+(Description|State|Mute|Active Port|Sample Specification):/{print} /^[ \t]+Volume:/{if(match($0,/[0-9]+%/)) print "  Volume: " substr($0,RSTART,RLENGTH)}'
    done
  fi
  for tool in arecord aplay; do
    if have "$tool"; then
      echo "$tool hardware:"
      probe "$tool" -l | grep '^card ' || echo 'No devices listed or query failed'
    fi
  done
  echo '--- End of report ---'
}
# Hide common home paths and Bluetooth addresses. Review device names before sharing.
report | sed -E 's#/(home|var/home)/[^/[:space:]]+#~#g; s/([0-9a-fA-F]{2}[:_-]){5}[0-9a-fA-F]{2}/[device-id]/g; s/[[:cntrl:]]/ /g'