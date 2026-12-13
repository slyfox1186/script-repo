#!/usr/bin/env bash
# Print the latest stable Chrome User-Agent string. Windows by default, -l or --linux for Linux.
# From another script: ua=$(bash user_agent_string_finder.sh) or ua=$(bash user_agent_string_finder.sh -l)

case $1 in
    -l|--linux) os="X11; Linux x86_64" vh=linux cd=Linux ;;
    "")         os="Windows NT 10.0; Win64; x64" vh=win cd=Windows ;;
    *)          echo "Usage: ${0##*/} [-l|--linux]" >&2; exit 2 ;;
esac

major=""
cache="${XDG_CACHE_HOME:-$HOME/.cache}/chrome_ua_major_$vh"
printf -v now '%(%s)T' -1

# Use the cached major version if it is less than 6 hours old.
if [[ -s $cache ]] && (( now - $(stat -c %Y "$cache") < 21600 )); then
    major=$(<"$cache")
else
    for url in \
        "https://versionhistory.googleapis.com/v1/chrome/platforms/$vh/channels/stable/versions?pageSize=1&order_by=version%20desc" \
        "https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=$cd&num=1"; do
        if [[ $(curl -fsS --connect-timeout 3 --max-time 6 "$url" 2>/dev/null) =~ \"version\"[[:space:]]*:[[:space:]]*\"([0-9]+)\.[0-9.]+\" ]]; then
            major=${BASH_REMATCH[1]}
            mkdir -p "${cache%/*}" && printf '%s' "$major" > "$cache.$$" && mv -f "$cache.$$" "$cache"
            break
        fi
    done
    # Both sources failed: fall back to an older cached value if there is one.
    [[ -z $major && -s $cache ]] && major=$(<"$cache")
fi

if [[ ! $major =~ ^[0-9]+$ ]]; then
    echo "Error: could not determine the latest Chrome version." >&2
    exit 1
fi

printf 'Mozilla/5.0 (%s) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s.0.0.0 Safari/537.36\n' "$os" "$major"
