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
# Install the Ubuntu/APT dotfile snapshot stored at this historical repository path.
set -Eeuo pipefail
umask 077

base_url="https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/arch-linux/user-scripts"
home_files=(.bashrc .bash_aliases)
functions_d=(
    01-gui-apps.sh 02-filesystem.sh 03-text-processing.sh 04-compression.sh
    05-package-management.sh 06-system-admin.sh 07-process-management.sh
    08-dev-tools.sh 09-file-analysis.sh 10-security.sh 11-networking.sh
    12-multimedia.sh 13-ai-tools.sh 14-utilities.sh
    fix-internet.sh function-search.sh function_summaries.txt claudecmd_progress.py greps_pager.py
    startup/pip.sh startup/reminders.sh README.md
)

fail() {
    printf 'Error: %s\n' "$*" >&2
    exit 1
}

command -v apt >/dev/null || fail 'This dotfile snapshot requires Ubuntu/Debian APT; it is not an Arch Linux configuration.'
if ! command -v wget >/dev/null; then
    sudo apt -y install wget || fail 'Could not install wget.'
fi

# A browser User-Agent: the user's own USER_AGENT, else the current Chrome one
# from user-agent-lookup.sh. These servers also accept wget's own, so a failed
# lookup is reported and the downloads continue without one.
wget_ua=()
if [[ -n ${USER_AGENT:-} ]]; then
    if [[ ! $USER_AGENT =~ ^[[:print:]]{8,512}$ || $USER_AGENT == *[![:ascii:]]* ]]; then
        fail "USER_AGENT is set but is not one line of 8 to 512 printable ASCII characters. Set it to a browser User-Agent string, or unset it to look one up, then run this again."
    fi
    wget_ua=(--user-agent="$USER_AGENT")
elif user_agent=$(chrome_user_agent) && [[ $user_agent =~ ^[[:print:]]{8,512}$ ]]; then
    wget_ua=(--user-agent="$user_agent")
else
    echo "No browser User-Agent is available (see above), so downloads use wget's own, which these servers accept." >&2
fi

td=$(mktemp -d)
trap 'rm -r -- "$td"' EXIT
mkdir -p "$td/.bash_functions.d/startup"
for file in "${home_files[@]}"; do
    wget -q "${wget_ua[@]}" --output-document="$td/$file" -- "$base_url/$file" || fail "Download failed: $file"
    bash -n "$td/$file" || fail "Invalid Bash syntax: $file"
done
for file in "${functions_d[@]}"; do
    wget -q "${wget_ua[@]}" --output-document="$td/.bash_functions.d/$file" -- "$base_url/.bash_functions.d/$file" || fail "Download failed: $file"
    if [[ "$file" == *.sh ]]; then
        bash -n "$td/.bash_functions.d/$file" || fail "Invalid Bash syntax: $file"
    fi
done

# Keep previous files available and prevent leftover modules overriding this set.
backup_dir="$HOME/.local/state/bash-dotfiles-backups/$(date -u +%Y%m%dT%H%M%SZ)-$$"
mkdir -p "$backup_dir"
for file in "${home_files[@]}" .bash_functions.d .bash_aliases.d; do
    if [[ -e "$HOME/$file" || -L "$HOME/$file" ]]; then
        cp -a -- "$HOME/$file" "$backup_dir/$file" || fail "Backup failed: $file"
    fi
done

restore_on_error() {
    local file
    trap - ERR
    set +e
    for file in "${home_files[@]}"; do
        if [[ -e "$backup_dir/$file" || -L "$backup_dir/$file" ]]; then
            cp -a --remove-destination -- "$backup_dir/$file" "$HOME/$file"
        elif [[ -e "$HOME/$file" || -L "$HOME/$file" ]]; then
            mv -- "$HOME/$file" "$backup_dir/failed-$file"
        fi
    done
    for file in .bash_functions.d .bash_aliases.d; do
        if [[ -e "$HOME/$file" || -L "$HOME/$file" ]]; then
            mv -- "$HOME/$file" "$backup_dir/failed-$file"
        fi
        if [[ -e "$backup_dir/replaced-${file#.bash_}" || -L "$backup_dir/replaced-${file#.bash_}" ]]; then
            mv -- "$backup_dir/replaced-${file#.bash_}" "$HOME/$file"
        elif [[ -e "$backup_dir/$file" || -L "$backup_dir/$file" ]]; then
            cp -a -- "$backup_dir/$file" "$HOME/$file"
        fi
    done
    printf 'Installation failed; restoration attempted. Backup: %s\n' "$backup_dir" >&2
    exit 1
}
trap restore_on_error ERR
if [[ -e "$HOME/.bash_functions.d" || -L "$HOME/.bash_functions.d" ]]; then
    mv -- "$HOME/.bash_functions.d" "$backup_dir/replaced-functions.d"
fi
if [[ -e "$HOME/.bash_aliases.d" || -L "$HOME/.bash_aliases.d" ]]; then
    mv -- "$HOME/.bash_aliases.d" "$backup_dir/replaced-aliases.d"
fi
cp -a -- "$td/.bash_functions.d" "$HOME/.bash_functions.d"
for file in "${home_files[@]}"; do
    cp --remove-destination -- "$td/$file" "$HOME/$file"
    chmod 600 "$HOME/$file"
done
trap - ERR
printf 'Dotfiles installed. Backup: %s\nOpen a new terminal to load them.\n' "$backup_dir"
