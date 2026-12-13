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

clear

echo "Discord Update Script - version 1.2"
echo "======================================================"
echo

# Check for root/sudo and exit if detected
if [[ $EUID -eq 0 ]]; then
    echo "You must run this script without root or sudo."
    echo
    exit 1
fi

install_discord() (
    local user_agent temp package version installed
    if ! command -v curl >/dev/null; then
        sudo apt -y install curl || return 1
    fi
    user_agent=$(chrome_user_agent) || return 1
    temp=$(mktemp -d -- /tmp/discord.XXXXXXXX) || return 1
    trap 'rm -rf -- "$temp"' EXIT
    package=$temp/Discord.deb
    curl -qfSL --proto '=https' --user-agent "$user_agent" -o "$package" \
        'https://discord.com/api/download?platform=linux&format=deb' || return 1
    [[ $(dpkg-deb -f "$package" Package) == discord ]] ||
        { echo 'Unexpected Discord package.' >&2; return 1; }
    version=$(dpkg-deb -f "$package" Version) || return 1
    installed=$(dpkg-query -W -f='${db:Status-Status} ${Version}' discord 2>/dev/null) || installed=''
    if [[ $installed == "installed $version" ]]; then
        echo "Discord version $version is already installed."
        return 0
    fi
    sudo apt install -y "$package"
)

printf '%s\n' '1. Install latest Discord release' '2. Uninstall Discord' '3. Exit'
read -r -p 'Enter your choice (1 to 3): ' choice || exit 1
case $choice in
    1) install_discord ;;
    2) sudo apt -y remove discord ;;
    3) exit 0 ;;
    *) echo "Invalid choice." >&2; exit 2 ;;
esac
