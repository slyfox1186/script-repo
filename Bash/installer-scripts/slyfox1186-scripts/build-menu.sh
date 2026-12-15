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

# Menu color functions
green='\e[32m'
blue='\e[34m'
clear='\e[0m'

ColorGreen() { echo -ne "${green}$1${clear}"; }
ColorBlue() { echo -ne "${blue}$1${clear}"; }

# Show script banner
box_out_banner() {
    input_char=$(echo "$@" | wc -c)
    line=$(for i in $(seq 0 ${input_char}); do printf '-'; done)
    tput bold
    line="$(tput setaf 3)$line"
    space=${line//-/ }
    echo " $line"
    printf '|'; echo -n "${space}"; printf "%s\n" '|';
    printf '| ' ;tput setaf 4; echo -n "$@"; tput setaf 3; printf "%s\n" ' |';
    printf '|'; echo -n "${space}"; printf "%s\n" '|';
    echo " $line"
    tput sgr 0
}
box_out_banner 'Installer Script Menu'

# One line of 8 to 512 printable ASCII characters; anything else could break
# or inject an HTTP header.
valid_user_agent() {
    [[ $1 =~ ^[[:print:]]{8,512}$ && $1 != *[![:ascii:]]* ]]
}

if ! command -v curl >/dev/null; then
    echo "curl is not installed, so the menu cannot download anything. Install it (Debian/Ubuntu: sudo apt install curl), then run this again." >&2
    exit 1
fi

# GitHub serves these scripts without a browser User-Agent, so a failed lookup
# is shown and the menu continues with curl's own. Exported so installers the
# menu starts without sudo reuse it; sudo's env_reset drops it for the others.
curl_ua=()
git_ua=()
if [[ -n ${USER_AGENT:-} ]]; then
    if ! valid_user_agent "$USER_AGENT"; then
        echo "USER_AGENT is set but is not one line of 8 to 512 printable ASCII characters. Set it to a browser User-Agent string, or unset it to look one up, then run this again." >&2
        exit 1
    fi
elif ! USER_AGENT=$(chrome_user_agent) || ! valid_user_agent "$USER_AGENT"; then
    USER_AGENT=""
    echo "No browser User-Agent is available (see above), so downloads use curl's and git's own, which GitHub accepts." >&2
fi
if [[ -n $USER_AGENT ]]; then
    curl_ua=(-A "$USER_AGENT")
    git_ua=(-c "http.userAgent=$USER_AGENT")
    export USER_AGENT
fi

# Download a script to a file and run it; with "root", run it with sudo.
# A file rather than bash <(curl ...) so a failed download is caught instead
# of running an empty script, and because sudo closes that pipe.
download() {
    local url mode script status
    url="$1"
    mode="${2:-user}"
    if ! script="$(mktemp)"; then
        echo "Could not create a temporary file to download $url. Check that ${TMPDIR:-/tmp} is writable and has free space, then run this again." >&2
        return 1
    fi
    status=0
    if curl -fsSL "${curl_ua[@]}" -o "$script" "$url"; then
        if [[ $mode == root ]]; then
            sudo bash "$script" || status=$?
        else
            bash "$script" || status=$?
        fi
    else
        status=$?
        echo "Could not download $url (curl's reason is above). Check the internet connection, then run this again." >&2
    fi
    rm -f -- "$script"
    return "$status"
}

# Clone or update one of the Python build projects, then run its launcher
python_builder() {
    local repo launcher
    repo="$1"
    launcher="$2"
    shift 2
    if [[ -d "$repo/.git" ]]; then
        git "${git_ua[@]}" -C "$repo" pull --ff-only || return 1
    else
        git "${git_ua[@]}" clone "https://github.com/slyfox1186/$repo.git" || return 1
    fi
    (cd "$repo" && python3 "$launcher" "$@")
}

# Display the main menu
main_menu() {
    local choice i
    local -a options=()
    options=(
        "7-Zip (latest release)"
        "CMake, Ninja, Meson and Go"
        "ImageMagick 7"
        "FFmpeg (long build)"
        "GParted with file system tools"
        "Bash function picker"
        "Switch APT to US mirrors (Atlanta)"
        "APT package downloader for offline machines"
        "Exit"
    )

    for i in "${!options[@]}"; do
        echo "$((i+1))) ${options[i]}"
    done

    read -p "Choose an option: " choice

    case $choice in
        1) download 'https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/installer-scripts/slyfox1186-scripts/7zip-installer.sh' ;;
        2) download 'https://build-tools.optimizethis.net' root ;;
        3) python_builder imagemagick-build-script build-magick.py --build ;;
        4) python_builder ffmpeg-build-script build-ffmpeg.py --build --enable-gpl-and-non-free --latest ;;
        5) download 'https://gparted.optimizethis.net' ;;
        6) download 'https://user-scripts.optimizethis.net' ;;
        7) extra_mirrors ;;
        8) download 'https://download.optimizethis.net' ;;
        9) exit 0 ;;
        *) echo "Invalid option. Please select a valid option." ;;
    esac
}

# Extra mirrors menu
extra_mirrors() {
    local choice i
    local -a options=()
    options=(
        "Ubuntu 24.04 (Noble)"
        "Debian 12 (Bookworm)"
        "Raspberry Pi OS (Bookworm)"
        "Exit"
    )

    for i in "${!options[@]}"; do
        echo "$((i+1))) ${options[i]}"
    done

    read -p "Choose an option: " choice

    case $choice in
        1) download 'https://noble-mirrors.optimizethis.net' root ;;
        2) download 'https://bookworm-mirrors.optimizethis.net' root ;;
        3) download 'https://raspi-mirrors.optimizethis.net' root ;;
        4) exit 0 ;;
        *) echo "Invalid option. Please select a valid option." ;;
    esac
}

# Start the main menu
main_menu
