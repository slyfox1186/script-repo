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

##  Github Script: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/github-projects/build-libboost.sh
##  Purpose: build libboost
##  Updated: 09.13.23
##  Script version: 1.2

if [ "$EUID" -eq 0 ]; then
    echo "You must run this script without root or sudo."
    exit 1
fi

# Set the variables

script_ver=1.2
archive_dir=b2-git
archive_url=https://github.com/bfgroup/b2.git
cwd=$(mktemp -d -- /tmp/boost-build.XXXXXXXX) || exit 1
TMPDIR=$cwd
export TMPDIR
printf 'Build directory: %s\n' "$cwd"
install_dir=/usr/local
web_repo=https://github.com/slyfox1186/script-repo

printf "%s\n%s\n\n" \
    "libboost build script - v${script_ver}" \
    '==============================================='

# Set the c + cpp compilers
CC="gcc"
CXX="g++"
CFLAGS="-O2 -pipe -march=native"
CXXFLAGS="$CFLAGS"
PATH="/usr/lib/ccache:$PATH"
PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig:/usr/lib/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig"
PKG_CONFIG_PATH+=":/usr/local/cuda/lib64/pkgconfig:/usr/local/cuda/lib/pkgconfig:/opt/cuda/lib64/pkgconfig:/opt/cuda/lib/pkgconfig"
PKG_CONFIG_PATH+=":/usr/lib/x86_64-linux-gnu/pkgconfig:/usr/lib/i386-linux-gnu/pkgconfig:/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/lib/aarch64-linux-gnu/pkgconfig"
export CC CXX CFLAGS CXXFLAGS PATH PKG_CONFIG_PATH

# Create functions

exit_function()
{
    printf "\n%s\n\n%s\n\n" \
        'Make sure to star this repository to show your support!' \
        "$web_repo"
    exit 0
}

fail_fn()
{
    printf "\n%s\n\n%s\n\n" \
        "$1" \
        "To report a bug create an issue at: $web_repo/issues"
    exit 1
}

cleanup_fn()
{
    local choice

    printf "%s\n%s\n%s\n\n%s\n%s\n\n" \
        '============================================' \
        '  Do you want to clean up the build files?  ' \
        '============================================' \
        '[1] Yes' \
        '[2] No'
    read -r -p 'Your choice (1 or 2): ' choice || choice=2
    if [[ $choice == 1 ]]; then
        cd /tmp || exit 1
        rm -rf -- "$cwd" || exit 1
    else
        printf 'Build files kept in %s\n' "$cwd"
    fi
}

# Install required apt packages

pkgs=(autoconf autoconf-archive autogen automake binutils build-essential ccache clang cmake
      curl git libclang-dev libtool libtool-bin llvm-dev lzip m4 nasm pkg-config zlib1g-dev yasm)

missing_pkgs=()
for pkg in "${pkgs[@]}"; do
    if [[ $(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null) != 'install ok installed' ]]; then
        missing_pkgs+=("$pkg")
    fi
done

if (( ${#missing_pkgs[@]} )); then
    sudo apt install "${missing_pkgs[@]}" || exit 1
fi

# Download the archive file

user_agent=$(chrome_user_agent) || exit 1
env -u GIT_HTTP_USER_AGENT git -c "http.userAgent=$user_agent" clone "${archive_url}" "$cwd/$archive_dir" || exit 1
mkdir -p "$cwd/$archive_dir/build"

# Build program from source

clear

cd "$cwd/$archive_dir" || exit 1
./bootstrap.sh
if ! sudo ./b2 install --prefix="$install_dir"; then
    fail_fn "Failed to execute: ./b2 install --prefix=$install_dir:Line ${LINENO}"
fi

# Prompt user to clean up files
cleanup_fn

# Show exit message
exit_function
