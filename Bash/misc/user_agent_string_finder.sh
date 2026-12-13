#!/usr/bin/env bash
# Print the User-Agent string of the latest stable Google Chrome.
# Default: Windows. Pass -l or --linux for Linux.
#
# Chrome sends a reduced UA: only the major version is real, the rest is
# frozen to 0.0.0. The version is looked up for the chosen platform, since
# Windows and Linux stable can be on different milestones.
#   Windows: Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/160.0.0.0 Safari/537.36
#   Linux:   Mozilla/5.0 (X11; Linux x86_64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/159.0.0.0 Safari/537.36
#
# Speed:
#   * The major version is cached per platform (default 6 hours), so repeat
#     runs make no network request at all.
#   * On a cache miss, both official Google sources are queried in parallel
#     and the first valid answer wins.
#   * If both sources fail, a stale cached value is used (with a warning).
#
# Usage: CHROME_USER_AGENT.sh [-l|--linux] [-f|--force] [-h|--help]
#   -l, --linux   print the Linux UA instead of Windows
#   -f, --force   ignore the cache and fetch now
# Env:
#   CHROME_UA_TTL   cache lifetime in seconds (default 21600)

set -euo pipefail
shopt -s nullglob

platform=win
force=0
for arg in "$@"; do
    case $arg in
        -l|--linux) platform=linux ;;
        -f|--force) force=1 ;;
        -h|--help)  sed -n '2,23p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        *) echo "Unknown option: $arg (try --help)" >&2; exit 2 ;;
    esac
done

if [[ $platform == linux ]]; then
    UA_PLATFORM="X11; Linux x86_64"
    SOURCES=(
        "https://versionhistory.googleapis.com/v1/chrome/platforms/linux/channels/stable/versions?pageSize=1&order_by=version%20desc"
        "https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Linux&num=1"
    )
else
    UA_PLATFORM="Windows NT 10.0; Win64; x64"
    SOURCES=(
        "https://versionhistory.googleapis.com/v1/chrome/platforms/win/channels/stable/versions?pageSize=1&order_by=version%20desc"
        "https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=Windows&num=1"
    )
fi

TTL=${CHROME_UA_TTL:-21600}
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/chrome_ua_major_$platform"

print_ua() {
    printf 'Mozilla/5.0 (%s) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s.0.0.0 Safari/537.36\n' "$UA_PLATFORM" "$1"
}

read_cache() {
    local v
    [[ -r $CACHE ]] || return 1
    v=$(<"$CACHE")
    [[ $v =~ ^[0-9]+$ ]] || return 1
    printf '%s' "$v"
}

# Fresh cache hit: answer without touching the network.
if (( ! force )) && cached=$(read_cache); then
    printf -v now '%(%s)T' -1
    mtime=$(stat -c %Y "$CACHE" 2>/dev/null || echo 0)
    if (( now - mtime < TTL )); then
        print_ua "$cached"
        exit 0
    fi
fi

if command -v curl >/dev/null 2>&1; then
    fetch() { curl -fsS --connect-timeout 3 --max-time 6 "$1"; }
elif command -v wget >/dev/null 2>&1; then
    fetch() { wget -qO- --timeout=6 --tries=1 "$1"; }
else
    echo "Error: curl or wget is required." >&2
    exit 1
fi

# Fetch one source and print its newest major version.
get_major() {
    local json
    json=$(fetch "$1" 2>/dev/null) || return 1
    # Bash regex returns the first (newest) "version":"X.Y.Z.W" match.
    [[ $json =~ \"version\"[[:space:]]*:[[:space:]]*\"([0-9]+)\.[0-9]+\.[0-9]+\.[0-9]+\" ]] || return 1
    printf '%s' "${BASH_REMATCH[1]}"
}

tmp=$(mktemp -d)
trap 'kill $(jobs -p) 2>/dev/null || true; rm -rf "$tmp"' EXIT

# Race all sources; each writes its answer atomically when done.
for i in "${!SOURCES[@]}"; do
    ( v=$(get_major "${SOURCES[$i]}") && printf '%s' "$v" > "$tmp/$i.part" && mv "$tmp/$i.part" "$tmp/$i.ok" ) &
done

major=""
for _ in "${SOURCES[@]}"; do
    wait -n 2>/dev/null || true
    for f in "$tmp"/*.ok; do
        major=$(<"$f")
        break 2
    done
done

if [[ -n $major ]]; then
    mkdir -p "${CACHE%/*}" 2>/dev/null && printf '%s' "$major" > "$CACHE.$$" && mv -f "$CACHE.$$" "$CACHE" 2>/dev/null || true
    print_ua "$major"
elif cached=$(read_cache); then
    echo "Warning: could not reach version sources, using cached value." >&2
    print_ua "$cached"
else
    echo "Error: could not determine the latest Chrome version." >&2
    exit 1
fi
