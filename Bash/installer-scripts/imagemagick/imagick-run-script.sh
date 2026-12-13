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

# Create variables
cwd="${PWD}"
user_agent=$(chrome_user_agent) || exit 1
tmp_dir="$(mktemp -d)"

# Create and cd into a random directory
cd "${tmp_dir}" || exit 1

# Download the scripts from github
curl -A "${user_agent}" -m 10 -Lso 'imow' 'https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/installer-scripts/imagemagick/optimize-jpg.sh'

# Move the scripts to the original directory the script was executed from
sudo mv 'imow' "${cwd}"

# Delete the random directory
sudo rm -fr "${tmp_dir}"

# Cd back into the original directory
cd "${cwd}" || exit 1

# Change the file permissions of each script
sudo chown "${USER}":"${USER}" 'imow'
sudo chmod +rwx 'imow'
