#!/usr/bin/env bash

chrome_user_agent() {
    local source_path lookup_path script_text
    source_path=$(realpath -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null) || source_path=""
    lookup_path="${source_path%/Bash/*}/Bash/misc/user_agent_lookup.sh"
    if [[ $source_path == */Bash/* && -f $lookup_path ]]; then
        bash "$lookup_path"
    else
        script_text=$(curl -qfsS -m 2 'https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user_agent_lookup.sh') || return 1
        [[ $script_text == '#!/usr/bin/env bash'* ]] || { echo 'Invalid User-Agent helper.' >&2; return 1; }
        bash -c "$script_text" user_agent_lookup.sh
    fi
}

clear

user_agent=$(chrome_user_agent) || exit 1
random_dir="$(mktemp -d)"
gravity="$(find /etc/ -type f -name 'gravity.db')"
yt_adlist="$random_dir/yt-adlist.txt"
c1='youTube_ads_4_pi-hole -- github.com/kboghdady/youTube_ads_4_pi-hole'


if [ -d 'youTube_ads_4_pi-hole' ]; then
    rm -fr 'youTube_ads_4_pi-hole'
fi


env -u GIT_HTTP_USER_AGENT git -c "http.userAgent=$user_agent" clone 'https://github.com/kboghdady/youTube_ads_4_pi-hole.git' || exit 1
cd 'youTube_ads_4_pi-hole' || exit 1


sed -i 's/repoDir=\$(pwd)/repoDir="\$PWD"/g' 'youtube.sh'


chmod a+x 'youtube.sh'


is_in_cron="$PWD/youtube.sh"
cron_entry=$(crontab -l 2>&1) || exit
new_cron_entry="0 */1 * * * $PWD/youtube.sh 2>&1"

if [[ "$cron_entry" != *"$is_in_cron"* ]]; then
  printf '%s\n' "$cron_entry" "$new_cron_entry" | crontab -
fi


echo 'https://raw.githubusercontent.com/kboghdady/youTube_ads_4_pi-hole/master/youtubelist.txt' > "$yt_adlist"
cat < "$yt_adlist" | xargs -I{} sqlite3 "$gravity" 2>/dev/null \
    "INSERT OR IGNORE INTO adlist (address, comment) VALUES ('{}',\"$c1\")"


pihole -g
pihole restartdns


rm -fr "$random_dir"
