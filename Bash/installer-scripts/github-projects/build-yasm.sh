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

##  Github Script: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/github-projects/build-yasm.sh
##  Purpose: Build yasm
##  Updated: 08.31.23
##  Script version: 1.1

if [[ "$EUID" -eq 0 ]]; then
    echo "You must run this script without root or sudo."
    exit 1
fi

# Set variables

script_ver=1.1
prog_name="yasm"
cwd="$PWD/yasm-build-script"
packages="$cwd/packages"
debug=OFF # Change THE DEBUG VARIABLE TO "ON" FOR HELP TROUBLESHOOTING ISSUES

echo
echo "yasm build script - v$script_ver"
echo "==============================================="
echo

# Create output directory
mkdir -p -- "$packages" || exit 1

# Set the c+cpp compilers
CC="gcc"
CXX="g++"
CFLAGS="-O2 -pipe -march=native"
CXXFLAGS="$CFLAGS"
export CC CXX CFLAGS CXXFLAGS

PATH="/usr/lib/ccache:$PATH"
PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig:/usr/lib/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig"
PKG_CONFIG_PATH+=":/usr/local/cuda/lib64/pkgconfig:/usr/local/cuda/lib/pkgconfig:/opt/cuda/lib64/pkgconfig:/opt/cuda/lib/pkgconfig"
PKG_CONFIG_PATH+=":/usr/lib/x86_64-linux-gnu/pkgconfig:/usr/lib/i386-linux-gnu/pkgconfig:/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/lib/aarch64-linux-gnu/pkgconfig"
export PKG_CONFIG_PATH PATH

# Create functions
exit_function() {
    echo
    echo "Make sure to star this repository to show your support!"
    echo "https://github.com/slyfox1186/script-repo"
    exit 0
}

fail() {
    echo "[ERROR] $1"
    echo
    echo "To report a bug please create an issue at:"
    echo "https://github.com/slyfox1186/script-repo/issues"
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
    read -r -p 'Your choice (1 or 2): ' choice || choice=2
    if [[ $choice == 1 ]]; then
        cd /tmp || exit 1
        rm -rf -- "$target_dir" || exit 1
        rm -f -- "$packages/yasm.done" || exit 1
    else
        printf 'Build files kept in %s\n' "$target_dir"
    fi
}

build() {
    echo
    echo "building $1 - version $2"
    echo "===================================="
    echo

    if [[ -f "$packages/$1.done" ]]; then
        if grep -Fx "$2" "$packages/$1.done" >/dev/null; then
            echo "$1 version $2 already built. Remove $packages/$1.done lockfile to rebuild it."
            return 1
        else
            echo "$1 is outdated, but will not be rebuilt. Remove $packages/$1.done lockfile."
            return 1
        fi
    fi
    return 0
}

execute() {
    echo "$ $*"

    if [[ $debug == ON ]]; then
        "$@" || fail "Failed to execute: $*"
    else
        "$@" >/dev/null || fail "Failed to execute: $*"
    fi
}

download() {
    target_dir=$(mktemp -d -- /tmp/yasm-build.XXXXXXXX) || exit 1
    printf 'Build directory: %s\n' "$target_dir"
    cd "$target_dir" || exit 1
    curl -A "$user_agent" -fLsS --retry 1 --retry-delay 10 -o "$2" "$1" || fail "Download failed: $1"
    tar -xf "$2" --strip-components 1 || fail "Extraction failed: $2"
}

# Install required apt packages
pkgs=(build-essential ca-certificates curl tar gzip)

missing_pkgs=()
for pkg in "${pkgs[@]}"; do
    if [[ $(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null) != 'install ok installed' ]]; then
        missing_pkgs+=("$pkg")
    fi
done

if (( ${#missing_pkgs[@]} )); then
    sudo apt update || exit 1
    sudo apt install "${missing_pkgs[@]}" || exit 1
fi

build_done() { echo "$2" > "$packages/$1.done"; }

user_agent=$(chrome_user_agent) || exit 1
base_url=https://www.tortall.net/projects/yasm/releases
version=$(curl -fsS -A "$user_agent" "$base_url/" |
    grep -oP 'href="yasm-\K[0-9]+(\.[0-9]+)+(?=\.tar\.gz")' | sort -ruV | sed -n '1p')
[[ -n $version ]] || fail "Could not determine the Yasm release."
install_dir="/usr/local/programs/$prog_name-$version"

if build "yasm" "$version"; then
    download "$base_url/yasm-$version.tar.gz" "yasm-$version.tar.gz"
    execute ./configure --prefix="$install_dir"
    execute make "-j$(nproc --all)"
    execute sudo make install
    build_done "yasm" "$version" || exit 1
    cleanup
fi

# Show exit message
exit_function
