#!/usr/bin/env bash
# Print the User-Agent of the current stable Chrome, or fail and print no guess.
# The version comes from Google. The backup is https://github.com/jnrbsn/user-agents

os='Windows NT 10.0; Win64; x64'
platform=win
label=Windows

for arg in "$@"; do
    case $arg in
        -l|--linux) os='X11; Linux x86_64'; platform=linux; label=Linux ;;
        # Every run is a fresh lookup, but the GNU build scripts still pass these.
        -f|--force|--refresh-ua) continue ;;
        -h|--help)
            cat <<'HELP'
Print the User-Agent of the current stable Chrome release.

USAGE
  bash user-agent-lookup.sh [OPTION]

OPTIONS
  -l, --linux   Print the Linux form instead of the Windows form.
  -h, --help    Show this help.

EXAMPLE
  curl -A "$(bash user-agent-lookup.sh)" https://example.com
HELP
            exit 0
            ;;
        *) printf 'user-agent-lookup: unknown option "%s" (see --help)\n' "$arg" >&2; exit 2 ;;
    esac
done

google_url="https://versionhistory.googleapis.com/v1/chrome/platforms/$platform/channels/stable/versions?pageSize=1&order_by=version%20desc"
chromium_url="https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=$label&num=1"
backup_url="https://raw.githubusercontent.com/jnrbsn/user-agents/gh-pages/user-agents.json"

major=""
for url in "$google_url" "$chromium_url"; do
    json=$(curl -qfsS -m 5 "$url")
    if [[ $json =~ \"version\":\ *\"([0-9]+)\. ]]; then
        major=${BASH_REMATCH[1]}
        break
    fi
done

if [[ -z $major ]]; then
    json=$(curl -qfsS -m 5 "$backup_url")
    # The list goes from oldest to newest, so the greedy .* lands on the newest Chrome.
    if [[ $json =~ .*"($os)"[^\"]*Chrome/([0-9]+)[^\"]*Safari/537\.36\" ]]; then
        major=${BASH_REMATCH[1]}
        echo 'user-agent-lookup: Google did not answer, using the backup list from GitHub.' >&2
    fi
fi

if [[ -z $major ]]; then
    echo 'user-agent-lookup: could not get the current Chrome version from Google or the backup.' >&2
    exit 1
fi

printf 'Mozilla/5.0 (%s) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s.0.0.0 Safari/537.36\n' "$os" "$major"#!/usr/bin/env bash
# Print the User-Agent of the current stable Chrome, or fail and print no guess.

os='Windows NT 10.0; Win64; x64'
platform=win
label=Windows

for arg in "$@"; do
    case $arg in
        -l|--linux) os='X11; Linux x86_64'; platform=linux; label=Linux ;;
        # Every run is a fresh lookup, but the GNU build scripts still pass these.
        -f|--force|--refresh-ua) continue ;;
        -h|--help)
            cat <<'HELP'
Print the User-Agent of the current stable Chrome release.

USAGE
  bash user-agent-lookup.sh [OPTION]

OPTIONS
  -l, --linux   Print the Linux form instead of the Windows form.
  -h, --help    Show this help.

EXAMPLE
  curl -A "$(bash user-agent-lookup.sh)" https://example.com
HELP
            exit 0
            ;;
        *) printf 'user-agent-lookup: unknown option "%s" (see --help)\n' "$arg" >&2; exit 2 ;;
    esac
done

google_url="https://versionhistory.googleapis.com/v1/chrome/platforms/$platform/channels/stable/versions?pageSize=1&order_by=version%20desc"
chromium_url="https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=$label&num=1"

major=""
for url in "$google_url" "$chromium_url"; do
    json=$(curl -qfsS -m 5 "$url")
    if [[ $json =~ \"version\":\ *\"([0-9]+)\. ]]; then
        major=${BASH_REMATCH[1]}
        break
    fi
done

if [[ -z $major ]]; then
    echo 'user-agent-lookup: could not get the current Chrome version from Google.' >&2
    exit 1
fi

printf 'Mozilla/5.0 (%s) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s.0.0.0 Safari/537.36\n' "$os" "$major"
