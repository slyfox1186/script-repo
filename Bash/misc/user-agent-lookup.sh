#!/usr/bin/env bash
# Print a User-Agent for the current stable Chrome, or fail and say why.
# It never prints a guess: a caller that gets output can trust it.
set -uo pipefail

issues_url='https://github.com/slyfox1186/script-repo/issues'
max_age=21600

os='Windows NT 10.0; Win64; x64'
platform=win
label=Windows
refresh=false

if [[ -t 1 && -z "${NO_COLOR:-}" ]]; then
    BOLD=$'\033[1m' DIM=$'\033[2m' CYAN=$'\033[1;36m' NC=$'\033[0m'
else
    BOLD="" DIM="" CYAN="" NC=""
fi

show_help() {
    cat <<EOF
${BOLD}user-agent-lookup.sh${NC}
Prints the User-Agent string of the current stable Chrome release, read from
Google's own release data, for scripts that download with a browser identity.

${BOLD}USAGE${NC}
  bash ${0##*/} [OPTION]...

${BOLD}OPTIONS${NC}
  ${CYAN}-l${NC}, ${CYAN}--linux${NC}   Print the Linux form. ${DIM}Without it: the Windows form.${NC}
  ${CYAN}-f${NC}, ${CYAN}--force${NC}   Ask Google now, even if a recent answer is cached.
  ${CYAN}-h${NC}, ${CYAN}--help${NC}    Show this help and exit.

${BOLD}HOW IT ANSWERS${NC}
  A version found within the last 6 hours is reused from a private cache in
  /tmp. Otherwise it asks Google. If Google cannot be reached or its answer
  cannot be read, it prints nothing, explains the problem on stderr and exits
  with status 1. It never falls back to an older cached version.

${BOLD}EXIT STATUS${NC}
  0  The User-Agent was printed.
  1  No current Chrome version could be confirmed; nothing was printed.
  2  Wrong usage, such as an unknown option.

${BOLD}EXAMPLES${NC}
  bash ${0##*/}
  curl -A "\$(bash ${0##*/})" https://example.com
EOF
}

fail() {
    printf 'user-agent-lookup: %s\n' "$1" >&2
    shift
    while (( $# > 0 )); do
        printf '  %s\n' "$1" >&2
        shift
    done
    exit 1
}

for arg in "$@"; do
    case $arg in
        -l|--linux) os='X11; Linux x86_64'; platform=linux; label=Linux ;;
        -f|--force|--refresh-ua) refresh=true ;;
        -h|--help) show_help; exit 0 ;;
        *)
            printf 'user-agent-lookup: unknown option "%s". Run it with --help to see the options.\n' "$arg" >&2
            exit 2
            ;;
    esac
done

command -v curl >/dev/null ||
    fail "curl is not installed, so Google's release data cannot be read." \
        "Install curl (Debian/Ubuntu: `sudo apt -y install curl`, Arch: `sudo pacman -Sy --noconfirm --needed curl`), then run this again."

dir="/tmp/gnu-chrome-ua-$EUID"
if ! mkdir -m 700 "$dir" 2>/dev/null; then
    if [[ ! -d $dir || -L $dir || ! -O $dir ]]; then
        fail "the cache path $dir exists but is not a folder owned by you, so it cannot be trusted." \
            "Another account or program may have created it. Remove it (an administrator may need to:" \
            " `sudo rm -rf $dir`), then run this again."
    fi
    mode=$(stat -c %a -- "$dir")
    # A folder others can write to may hold a planted answer.
    if (( (8#$mode & 0022) != 0 )); then
        fail "the cache folder $dir can be written by other accounts (mode $mode), so its contents" \
            " cannot be trusted. Remove it with `rm -rf $dir`, then run this again."
    fi
fi
cache="$dir/$platform"

cached_major=""
if [[ -f $cache && ! -L $cache ]]; then
    cached_major=$(<"$cache")
    [[ $cached_major =~ ^[1-9][0-9]{0,3}$ ]] || cached_major=""
fi
printf -v now '%(%s)T' -1
mtime=$(stat -c %Y -- "$cache" 2>/dev/null) || mtime=0

major=""
if [[ $refresh == false && -n $cached_major ]] && (( now >= mtime && now - mtime < max_age )); then
    major=$cached_major
else
    errfile=$(mktemp -- "$dir/curl-error.XXXXXX") ||
        fail "could not create a scratch file in $dir." \
            "Check that /tmp is writable and not full (df -h /tmp), then run this again."
    trap 'rm -f -- "$errfile"' EXIT

    network_errors=0
    format_errors=0
    reasons=()
    for url in \
        "https://versionhistory.googleapis.com/v1/chrome/platforms/$platform/channels/stable/versions?pageSize=1&order_by=version%20desc" \
        "https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=$label&num=1"; do
        host=${url#*://}
        host=${host%%/*}
        response=$(curl -qfsS --connect-timeout 2 --max-time 3 -w '\n%{http_code}' -- "$url" 2>"$errfile")
        status=$?
        if (( status != 0 )); then
            network_errors=$(( network_errors + 1 ))
            reasons+=("$host: $(tail -n 1 -- "$errfile" | sed -E 's/^curl: (\([0-9]+\) )?//')")
            continue
        fi
        code=${response##*$'\n'}
        body=${response%$'\n'*}
        if [[ $code != 200 ]]; then
            reasons+=("$host: the service answered with HTTP status $code")
            continue
        fi
        if [[ ! $body =~ \"version\"[[:space:]]*:[[:space:]]*\"([1-9][0-9]{0,3})\.[0-9]+\.[0-9]+\.[0-9]+\" ]]; then
            format_errors=$(( format_errors + 1 ))
            reasons+=("$host: the reply contained no Chrome version in the expected form")
            continue
        fi
        major=${BASH_REMATCH[1]}
        break
    done

    if [[ -z $major ]]; then
        if (( network_errors == ${#reasons[@]} )); then
            advice="This PC could not reach Google. Check the internet connection, DNS and any proxy or firewall, then run this again."
        elif (( format_errors > 0 )); then
            advice="Google's release data may have changed format. Please report it at $issues_url"
        else
            advice="Google's release service may be having trouble. Wait a few minutes, then run this again."
        fi
        if [[ -n $cached_major ]]; then
            stale="An older answer (Chrome $cached_major, found $(date -d "@$mtime" '+%Y-%m-%d %H:%M')) is cached but was not used because it may be out of date, so no User-Agent was printed."
        else
            stale="No User-Agent was printed."
        fi
        fail "could not find the current stable Chrome version." "${reasons[@]}" "$stale" "$advice"
    fi

    # The answer is already confirmed, so a failed cache write only costs a
    # lookup next time and must not hide it.
    tmp=""
    if ! { tmp=$(mktemp -- "$dir/$platform.XXXXXX" 2>/dev/null) &&
        printf '%s\n' "$major" > "$tmp" && mv -fT -- "$tmp" "$cache"; }; then
        rm -f -- "$tmp"
        printf 'user-agent-lookup: warning: could not save the answer in %s; the next run will ask Google again.\n' "$dir" >&2
    fi
fi

printf 'Mozilla/5.0 (%s) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s.0.0.0 Safari/537.36\n' "$os" "$major"
