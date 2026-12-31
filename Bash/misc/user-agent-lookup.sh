#!/usr/bin/env bash
# Print one User-Agent string for the current stable release of a browser,
# or fail and print no guess. The default is Chrome on Windows.
# Chrome's version comes from Google. Edge, Firefox, Safari, and the Chrome
# backup come from the list at https://github.com/jnrbsn/user-agents

show_help() {
    local bold cyan green yellow reset
    bold="" cyan="" green="" yellow="" reset=""
    if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
        bold=$'\033[1m' cyan=$'\033[36m' green=$'\033[32m' yellow=$'\033[33m' reset=$'\033[0m'
    fi

    cat <<HELP

${yellow}FILE${reset}
  ${bold}user-agent-lookup.sh${reset}

${yellow}DESCRIPTION${reset}
  Print one User-Agent string for the current stable release of a browser.
  With no options, it prints Chrome on Windows.

${yellow}USAGE${reset}
  ${green}bash user-agent-lookup.sh${reset} ${cyan}[BROWSER] [PLATFORM]${reset}

${yellow}BROWSER${reset}
  ${cyan}-e, --edge${reset}       Microsoft Edge
  ${cyan}-x, --firefox${reset}    Mozilla Firefox
  ${cyan}-s, --safari${reset}     Apple Safari (macOS only, cannot be used with --linux)

${yellow}PLATFORM${reset}
  ${cyan}-l, --linux${reset}      Print the Linux string
  ${cyan}-m, --mac${reset}        Print the macOS string

${yellow}OTHER${reset}
  ${cyan}-h, --help${reset}       Show this help

${yellow}EXAMPLES${reset}
  Chrome on Windows:
    ${green}bash user-agent-lookup.sh${reset}

  Chrome on Linux:
    ${green}bash user-agent-lookup.sh${reset} ${cyan}--linux${reset}

  Firefox on macOS:
    ${green}bash user-agent-lookup.sh${reset} ${cyan}--firefox --mac${reset}

  Save the Edge on Linux string in a variable:
    ${green}USER_AGENT=\$(bash user-agent-lookup.sh${reset} ${cyan}--edge --linux${reset}${green})${reset}

  Send a request as Safari:
    ${green}curl -A "\$(bash user-agent-lookup.sh${reset} ${cyan}--safari${reset}${green})" https://example.com${reset}

${yellow}SOURCES${reset}
  Chrome           Google's release data, then the GitHub list as a backup
  Edge, Firefox,   The daily list at github.com/jnrbsn/user-agents
  and Safari

${yellow}EXIT CODES${reset}
  ${cyan}0${reset}   Printed one User-Agent string
  ${cyan}1${reset}   Could not get the string (nothing is printed to stdout)
  ${cyan}2${reset}   Unknown option, or Safari with --linux

HELP
}

browser=chrome
os='Windows NT 10.0; Win64; x64'
platform=win
label=Windows

for arg in "$@"; do
    case $arg in
        -e|--edge) browser=edge ;;
        -x|--firefox) browser=firefox ;;
        -s|--safari) browser=safari ;;
        -l|--linux) os='X11; Linux x86_64'; platform=linux; label=Linux ;;
        -m|--mac) os='Macintosh; Intel Mac OS X 10_15_7'; platform=mac; label=Mac ;;
        # Every run is a fresh lookup, but the GNU build scripts still pass these.
        -f|--force|--refresh-ua) continue ;;
        -h|--help) show_help; exit 0 ;;
        *) printf 'user-agent-lookup: unknown option "%s" (see --help)\n' "$arg" >&2; exit 2 ;;
    esac
done

if [[ $browser == safari && $platform == linux ]]; then
    echo 'user-agent-lookup: Safari only exists on macOS, so it cannot be used with --linux.' >&2
    exit 2
fi

google_url="https://versionhistory.googleapis.com/v1/chrome/platforms/$platform/channels/stable/versions?pageSize=1&order_by=version%20desc"
chromium_url="https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=$label&num=1"
list_url="https://raw.githubusercontent.com/jnrbsn/user-agents/gh-pages/user-agents.json"

if [[ $browser == chrome ]]; then
    for url in "$google_url" "$chromium_url"; do
        json=$(curl -fsS -m 2 "$url")
        if [[ $json =~ \"version\":\ *\"([0-9]+)\. ]]; then
            printf 'Mozilla/5.0 (%s) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s.0.0.0 Safari/537.36\n' "$os" "${BASH_REMATCH[1]}"
            exit 0
        fi
    done
    echo 'user-agent-lookup: Google did not answer, using the backup list from GitHub.' >&2
fi

case $browser in
    chrome) pattern="\($os\).*Chrome/[0-9.]+ Safari/537\.36$" ;;
    edge) pattern='Edg/' ;;
    firefox) pattern="\(${os%%;*};.*Firefox/" ;;
    safari) pattern='Version/' ;;
esac

# The list holds whole strings, oldest first, so tac puts the newest match on top.
# It also has an Ubuntu Firefox string, which is skipped so --linux gives the generic one.
agent=$(curl -fsS -m 2 "$list_url" | grep -oP 'Mozilla/[^"]+' | grep -v Ubuntu | grep -P "$pattern" | tac | head -n 1)

# The list only has Edge for Windows. Edge's string is the same on every
# platform apart from the OS part, so that part is swapped in.
[[ $browser == edge ]] && agent=${agent/Windows NT 10.0; Win64; x64/$os}

if [[ -z $agent ]]; then
    echo "user-agent-lookup: could not get the current $browser User-Agent." >&2
    exit 1
fi

printf '%s\n' "$agent"#!/usr/bin/env bash
# Print one User-Agent string for the current stable release of a browser,
# or fail and print no guess. The default is Chrome on Windows.
# Chrome's version comes from Google. Edge, Firefox, Safari, and the Chrome
# backup come from the list at https://github.com/jnrbsn/user-agents

show_help() {
    local bold cyan green yellow reset
    bold="" cyan="" green="" yellow="" reset=""
    if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
        bold=$'\033[1m' cyan=$'\033[36m' green=$'\033[32m' yellow=$'\033[33m' reset=$'\033[0m'
    fi

    cat <<HELP

${bold}user-agent-lookup.sh${reset}

${yellow}DESCRIPTION${reset}
Print one User-Agent string for the current stable release of a browser.
With no options, it prints Chrome on Windows.

${yellow}USAGE${reset}
  ${green}bash user-agent-lookup.sh${reset} ${cyan}[BROWSER] [PLATFORM]${reset}

${yellow}BROWSER${reset}
  ${cyan}-e, --edge${reset}       Microsoft Edge
  ${cyan}-x, --firefox${reset}    Mozilla Firefox
  ${cyan}-s, --safari${reset}     Apple Safari (macOS only, cannot be used with --linux)

${yellow}PLATFORM${reset}
  ${cyan}-l, --linux${reset}      Print the Linux string
  ${cyan}-m, --mac${reset}        Print the macOS string

${yellow}OTHER${reset}
  ${cyan}-h, --help${reset}       Show this help

${yellow}EXAMPLES${reset}
  Chrome on Windows:
    ${green}bash user-agent-lookup.sh${reset}

  Chrome on Linux:
    ${green}bash user-agent-lookup.sh${reset} ${cyan}--linux${reset}

  Firefox on macOS:
    ${green}bash user-agent-lookup.sh${reset} ${cyan}--firefox --mac${reset}

  Save the Edge on Linux string in a variable:
    ${green}USER_AGENT=\$(bash user-agent-lookup.sh${reset} ${cyan}--edge --linux${reset}${green})${reset}

  Send a request as Safari:
    ${green}curl -A "\$(bash user-agent-lookup.sh${reset} ${cyan}--safari${reset}${green})" https://example.com${reset}

${yellow}SOURCES${reset}
  Chrome           Google's release data, then the GitHub list as a backup
  Edge, Firefox,   The daily list at github.com/jnrbsn/user-agents
  and Safari

${yellow}EXIT CODES${reset}
  ${cyan}0${reset}   Printed one User-Agent string
  ${cyan}1${reset}   Could not get the string (nothing is printed to stdout)
  ${cyan}2${reset}   Unknown option, or Safari with --linux

HELP
}

browser=chrome
os='Windows NT 10.0; Win64; x64'
platform=win
label=Windows

for arg in "$@"; do
    case $arg in
        -e|--edge) browser=edge ;;
        -x|--firefox) browser=firefox ;;
        -s|--safari) browser=safari ;;
        -l|--linux) os='X11; Linux x86_64'; platform=linux; label=Linux ;;
        -m|--mac) os='Macintosh; Intel Mac OS X 10_15_7'; platform=mac; label=Mac ;;
        # Every run is a fresh lookup, but the GNU build scripts still pass these.
        -f|--force|--refresh-ua) continue ;;
        -h|--help) show_help; exit 0 ;;
        *) printf 'user-agent-lookup: unknown option "%s" (see --help)\n' "$arg" >&2; exit 2 ;;
    esac
done

if [[ $browser == safari && $platform == linux ]]; then
    echo 'user-agent-lookup: Safari only exists on macOS, so it cannot be used with --linux.' >&2
    exit 2
fi

google_url="https://versionhistory.googleapis.com/v1/chrome/platforms/$platform/channels/stable/versions?pageSize=1&order_by=version%20desc"
chromium_url="https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=$label&num=1"
list_url="https://raw.githubusercontent.com/jnrbsn/user-agents/gh-pages/user-agents.json"

if [[ $browser == chrome ]]; then
    for url in "$google_url" "$chromium_url"; do
        json=$(curl -fsS -m 2 "$url")
        if [[ $json =~ \"version\":\ *\"([0-9]+)\. ]]; then
            printf 'Mozilla/5.0 (%s) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s.0.0.0 Safari/537.36\n' "$os" "${BASH_REMATCH[1]}"
            exit 0
        fi
    done
    echo 'user-agent-lookup: Google did not answer, using the backup list from GitHub.' >&2
fi

case $browser in
    chrome) pattern="\($os\).*Chrome/[0-9.]+ Safari/537\.36$" ;;
    edge) pattern='Edg/' ;;
    firefox) pattern="\(${os%%;*};.*Firefox/" ;;
    safari) pattern='Version/' ;;
esac

# The list holds whole strings, oldest first, so tac puts the newest match on top.
# It also has an Ubuntu Firefox string, which is skipped so --linux gives the generic one.
agent=$(curl -fsS -m 2 "$list_url" | grep -oP 'Mozilla/[^"]+' | grep -v Ubuntu | grep -P "$pattern" | tac | head -n 1)

# The list only has Edge for Windows. Edge's string is the same on every
# platform apart from the OS part, so that part is swapped in.
[[ $browser == edge ]] && agent=${agent/Windows NT 10.0; Win64; x64/$os}

if [[ -z $agent ]]; then
    echo "user-agent-lookup: could not get the current $browser User-Agent." >&2
    exit 1
fi

printf '%s\n' "$agent"
