#!/usr/bin/env bash

chrome_user_agent() {
    local source_path lookup_path script_text
    source_path=$(realpath -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null) || source_path=""
    lookup_path="${source_path%/Bash/*}/Bash/misc/user-agent-lookup.sh"
    if [[ $source_path == */Bash/* && -f $lookup_path ]]; then
        bash "$lookup_path"
    else
        script_text=$(curl -qfsS -m 2 'https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user-agent-lookup.sh') || return 1
        [[ $script_text == '#!/usr/bin/env bash'* ]] || { echo 'Invalid User-Agent helper.' >&2; return 1; }
        bash -c "$script_text" user-agent-lookup.sh
    fi
}

set -euo pipefail
admin=()
if (( EUID != 0 )); then admin=(sudo); fi
gravity=/etc/pihole/gravity.db
"${admin[@]}" test -f "$gravity" || { echo "Missing Pi-hole database: $gravity" >&2; exit 1; }

# A cron.d file works without a user crontab and leaves existing jobs alone.
work=$(mktemp -d -- /tmp/pihole-youtube.XXXXXXXX)
trap 'rm -rf -- "$work"' EXIT
user_agent=$(chrome_user_agent)
base=https://raw.githubusercontent.com/kboghdady/youTube_ads_4_pi-hole/master
curl -qfsS -A "$user_agent" -o "$work/youtube.sh" "$base/youtube.sh"
sh -n "$work/youtube.sh"
grep -q -- '--no-share' "$work/youtube.sh" || { echo 'Unsupported updater.' >&2; exit 1; }

updater=/usr/local/lib/pihole-youtube/youtube.sh
"${admin[@]}" install -D -m 0755 -- "$work/youtube.sh" "$updater"
printf '0 * * * * root %s --no-share\n' "$updater" > "$work/pihole-youtube"

sql=(sqlite3)
if ! command -v sqlite3 >/dev/null; then sql=(pihole-FTL sqlite3); fi
"${admin[@]}" "${sql[@]}" "$gravity" \
    "INSERT OR IGNORE INTO adlist (address, comment) VALUES ('$base/youtubelist.txt', 'youTube_ads_4_pi-hole -- github.com/kboghdady/youTube_ads_4_pi-hole')"
"${admin[@]}" pihole -g
"${admin[@]}" install -m 0644 -- "$work/pihole-youtube" /etc/cron.d/pihole-youtube
echo 'The Pi-hole YouTube list will update hourly with log sharing disabled.'
