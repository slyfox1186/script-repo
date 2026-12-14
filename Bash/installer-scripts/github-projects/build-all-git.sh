#!/usr/bin/env bash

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

for script in "${scripts[@]}"; do
    ((count++))
    wget --show-progress -cq "https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/installer-scripts/github-projects/build-${script}.sh"
    mv "build-${script}.sh" "$(printf '%02d' "$count")-build-${script}.sh"
done

# Ask the user if they want to install all of the scripts
install_choice

# Cleanup the files
cleanup

# Show the exit message
exit_function
