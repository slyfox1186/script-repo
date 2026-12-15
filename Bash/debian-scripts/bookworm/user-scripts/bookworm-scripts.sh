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

script_array=(".bashrc" ".bash_aliases" ".bash_functions")
tf=$(mktemp)
td=$(mktemp -d)

fail() {
    echo -e "\\n[ERROR] $1\\n"
    read -p "Press enter to exit."
    exit 1
}

if ! dpkg-query -W -f='${Status}' wget 2>/dev/null | grep -q 'ok installed'; then
    sudo apt-get -y install wget
    clear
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

cd "$td" || exit 1

cat > "$tf" <<'EOF'
https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/debian-scripts/bookworm/user-scripts/.bashrc
https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/debian-scripts/bookworm/user-scripts/.bash_aliases
https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/debian-scripts/bookworm/user-scripts/.bash_functions
EOF

wget -qN "${wget_ua[@]}" - -i "$tf"

find . ! \( -name ".*" -o -name "*.sh" \) -type f -delete 2>/dev/null

for script in "${script_array[@]}"; do
    cp -f "$script" "$HOME" || fail "Failed to move $script to $HOME. Line $LINENO"
    chown "$USER":"$USER" "$HOME/$script" || fail "Failed to update permissions for $script. Line $LINENO"
done

cd "$HOME" || exit 1
for script in "${script_array[@]}"; do
    command -v nano &>/dev/null || fail "The script failed to open the newly installed scripts using the EDITOR \"nano\"."
    nano "$script"
done

sudo rm -fr "$td"
