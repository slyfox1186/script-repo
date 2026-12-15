#!/usr/bin/env bash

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

# Download scripts
download() {
    local url
    url="$1"
    bash <(curl -fsSL "$url")
}

# For installers that need root for the whole run. sudo closes the pipe that
# bash <(...) reads from, so the script is saved to a file first.
download_as_root() {
    local url script status
    url="$1"
    script="$(mktemp)" || return 1
    status=0
    curl -fsSL -o "$script" "$url" && sudo bash "$script" || status=$?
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
        git -C "$repo" pull --ff-only || return 1
    else
        git clone "https://github.com/slyfox1186/$repo.git" || return 1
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
        2) download_as_root 'https://build-tools.optimizethis.net' ;;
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
        1) download_as_root 'https://noble-mirrors.optimizethis.net' ;;
        2) download_as_root 'https://bookworm-mirrors.optimizethis.net' ;;
        3) download_as_root 'https://raspi-mirrors.optimizethis.net' ;;
        4) exit 0 ;;
        *) echo "Invalid option. Please select a valid option." ;;
    esac
}

# Start the main menu
main_menu
