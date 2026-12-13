#!/usr/bin/env bash
# Print the latest stable Chrome User-Agent. Windows is the default.
set -euo pipefail

os='Windows NT 10.0; Win64; x64'
platform=win
label=Windows
refresh=false
for arg in "$@"; do
    case $arg in
        -l|--linux) os='X11; Linux x86_64'; platform=linux; label=Linux ;;
        -f|--force|--refresh-ua) refresh=true ;;
        -h|--help) printf 'Usage: %s [--linux] [--force]\n' "${0##*/}"; exit 0 ;;
        *) printf 'Unknown option: %s\n' "$arg" >&2; exit 2 ;;
    esac
done

dir="/tmp/gnu-chrome-ua-$EUID"
if ! mkdir -m 700 "$dir" 2>/dev/null; then
    [[ -d $dir && ! -L $dir && -O $dir ]] ||
        { printf 'Unsafe Chrome cache directory: %s\n' "$dir" >&2; exit 1; }
    mode=$(stat -c %a -- "$dir")
    # A shared writable directory may contain files planted by another account.
    (( (8#$mode & 0022) == 0 )) ||
        { printf 'Check permissions on the writable Chrome cache: %s\n' "$dir" >&2; exit 1; }
    [[ $mode == 700 ]] || chmod 700 -- "$dir"
fi
cache="$dir/$platform"
major=""
if [[ -f $cache && ! -L $cache ]]; then
    major=$(<"$cache")
    [[ $major =~ ^[1-9][0-9]{0,3}$ ]] || major=""
fi

# Cache only the major version, separately for each platform.
printf -v now '%(%s)T' -1
mtime=$(stat -c %Y "$cache" 2>/dev/null || echo 0)
if [[ $refresh == true || -z $major ]] || (( now < mtime || now - mtime >= 21600 )); then
    fresh=false
    for url in \
        "https://versionhistory.googleapis.com/v1/chrome/platforms/$platform/channels/stable/versions?pageSize=1&order_by=version%20desc" \
        "https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=$label&num=1"; do
        json=$(curl -qfsS --connect-timeout 3 --max-time 6 "$url" 2>/dev/null) || continue
        [[ $json =~ \"version\"[[:space:]]*:[[:space:]]*\"([1-9][0-9]{0,3})\.[0-9]+\.[0-9]+\.[0-9]+\" ]] || continue
        major=${BASH_REMATCH[1]}
        tmp=$(mktemp -- "$dir/$platform.XXXXXX")
        trap 'rm -f -- "$tmp"' EXIT
        printf '%s\n' "$major" > "$tmp"
        mv -fT -- "$tmp" "$cache"
        fresh=true
        break
    done
    [[ -n $major ]] || { echo 'Could not determine the stable Chrome version.' >&2; exit 1; }
    [[ $fresh == true ]] || echo 'Warning: using the last cached Chrome version.' >&2
fi
printf 'Mozilla/5.0 (%s) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s.0.0.0 Safari/537.36\n' "$os" "$major"
