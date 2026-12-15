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

# Create an array
scripts=(loop.sh loop-paths.sh wmv-to-mp4.sh)

# A browser User-Agent: the user's own USER_AGENT, else the current Chrome one
# from user-agent-lookup.sh. These servers also accept wget's own, so a failed
# lookup is reported and the downloads continue without one.
wget_ua=()
if [[ -n ${USER_AGENT:-} ]]; then
    if [[ ! $USER_AGENT =~ ^[[:print:]]{8,512}$ || $USER_AGENT == *[![:ascii:]]* ]]; then
        echo "USER_AGENT is set but is not one line of 8 to 512 printable ASCII characters. Set it to a browser User-Agent string, or unset it to look one up, then run this again." >&2
        exit 1
    fi
    wget_ua=(--user-agent="$USER_AGENT")
elif user_agent=$(chrome_user_agent) && [[ $user_agent =~ ^[[:print:]]{8,512}$ ]]; then
    wget_ua=(--user-agent="$user_agent")
else
    echo "No browser User-Agent is available (see above), so downloads use wget's own, which these servers accept." >&2
fi

# Prompt the user with choices
echo "Please select the script(s) to download:"
echo "1. All"
echo "2. loop.sh"
echo "3. loop-paths.sh"
echo "4. wmv-to-mp4.sh"
echo "5. Exit"

read -p "Enter your choice (1-5): " choice

case "$choice" in
    1)  # Download all scripts
        selected_scripts=("${scripts[@]}")
        wget -cq "${wget_ua[@]}" -O "loop.sh" "https://ffdl-loop.optimizethis.net"
        wget -cq "${wget_ua[@]}" -O "loop-paths.sh" "https://ffdl-loop-paths.optimizethis.net"
        wget -cq "${wget_ua[@]}" -O "wmv-to-mp4.sh" "https://ffdl-wmv.optimizethis.net"
        ;;
    2)  # Download only 'loop.sh' script
        selected_scripts=("loop.sh")
        wget -cq "${wget_ua[@]}" -O "loop.sh" "https://ffdl-loop.optimizethis.net"
        ;;
    3)  # Download only 'loop-paths.sh' script
        selected_scripts=("loop-paths.sh")
        wget -cq "${wget_ua[@]}" -O "loop-paths.sh" "https://ffdl-loop-paths.optimizethis.net"
        ;;
    4)  # Download only 'wmv-to-mp4.sh' script
        selected_scripts=("wmv-to-mp4.sh")
        wget -cq "${wget_ua[@]}" -O "wmv-to-mp4.sh" "https://ffdl-wmv.optimizethis.net"
        ;;
    5)  # Exit the script
        echo "Exiting the script."
        exit 0
        ;;
    *)  # Invalid choice
        echo "Invalid choice. Exiting the script."
        exit 1
        ;;
esac

# Execute chmod 644 on each script
for script in "${selected_scripts[@]}"; do
    chmod 644 "$script"
done

# Execute chown and change the file ownership to the user that is currently logged in
for script in "${selected_scripts[@]}"; do
    chown "$USER:$USER" "$script"
done
