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

cwd=$(mktemp -d -- /tmp/all-git-build.XXXXXXXX) || exit 1
TMPDIR=$cwd
export TMPDIR
printf 'Build directory: %s\n' "$cwd" >&2

mkdir "$cwd/completed" || exit 1

exit_function() {
    printf "\n%s\n\n%s\n\n" \
        'Make sure to star this repository to show your support!' \
        "https://github.com/slyfox1186/script-repo"
    exit 0
}

fail() {
    echo
    echo "[ERROR] $1"
    echo "To report a bug create an issue at: https://github.com/slyfox1186/script-repo/issues"
    echo
    exit 1
}

cleanup() {
    local choice

    echo
    echo "============================================"
    echo "  Do you want to clean up the build files?  "
    echo "============================================"
    echo
    echo "[1] Yes"
    echo "[2] No"
    echo
    read -p 'Your choices are (1 or 2): ' choice
    echo

    case "${choice}" in
        1) sudo rm -rf -- "$cwd" ;;
        2) ;;
        *) unset choice
           cleanup
           ;;
    esac
}

pkgs=(asciidoc autogen autoconf autoconf-archive
      automake binutils bison build-essential bzip2
      ccache cmake curl libc6-dev libintl-perl libpth-dev
      libtool libtool-bin lzip lzma-dev m4 meson nasm
      ninja-build texinfo xmlto yasm zlib1g-dev)

for pkg in "${pkgs[@]}"
do
    missing_pkg="$(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -o 'ok installed')"

    if [[ -z "$missing_pkg" ]]; then
        missing_pkgs+="$pkg "
    fi
done

if [[ -n "$missing_pkgs" ]]; then
    sudo apt update
    sudo apt install $missing_pkgs
    echo
fi

install_scripts() {
    local script
    local -a scripts=()

    mapfile -t scripts < <(sudo find ./ -maxdepth 1 -type f | sort -V)

    for script in "${scripts[@]}"; do
        if bash "$script"; then
            mv -- "$script" completed/
            echo
            echo "Successfully completed $script"
            echo
        else
            fail "Failed to install $script"
        fi
        sleep 2
    done
}

install_choice() {
    echo
    echo "Do you want to install all of the scripts now?"
    echo "You MUST manually remove any scripts you do not want to install before continuing."
    echo "[1] Yes"
    echo "[2] No"
    echo
    read -p 'Your choices are (1 or 2): ' choice
    echo

    case "$choice" in
        1) install_scripts ;;
        2) ;;
        *) unset choice
           install_choice
           ;;
    esac
}

# Download all of the git-project scripts and number them ascending starting with one
cd "$cwd" || exit 1

scripts=(aria2 brotli clang garbage-collector git libpng
         libxml2 nasm openssl python3 wsl2-kernel yasm zlib
         zstd)
count=0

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

for script in "${scripts[@]}"; do
    ((count++))
    wget --show-progress -cq "${wget_ua[@]}" "https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/installer-scripts/github-projects/build-${script}.sh"
    mv "build-${script}.sh" "$(printf '%02d' "$count")-build-${script}.sh"
done

# Ask the user if they want to install all of the scripts
install_choice

# Cleanup the files
cleanup

# Show the exit message
exit_function
