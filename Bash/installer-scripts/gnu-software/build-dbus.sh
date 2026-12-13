#!/usr/bin/env bash

TMPDIR=/tmp
TMP=/tmp
TEMP=/tmp
export TMPDIR TMP TEMP

chrome_user_agent() (
    local -a fetch=()
    case ${CHROME_UA_PLATFORM:-win} in
        win)   platform=win; label=Windows; os='Windows NT 10.0; Win64; x64' ;;
        linux) platform=linux; label=Linux; os='X11; Linux x86_64' ;;
        *) echo 'CHROME_UA_PLATFORM must be win or linux.' >&2; exit 1 ;;
    esac
    ttl=${CHROME_UA_TTL:-21600}
    [[ $ttl =~ ^[0-9]{1,9}$ ]] || { echo 'Invalid CHROME_UA_TTL.' >&2; exit 1; }
    dir="/tmp/gnu-chrome-ua-$EUID"
    mkdir -m 700 "$dir" 2>/dev/null ||
        [[ -d $dir && -O $dir && ! -L $dir && $(stat -c %a "$dir") == 700 ]] || exit 1
    cache="$dir/$platform"
    major=""
    [[ -f $cache && ! -L $cache ]] && major=$(<"$cache")
    [[ $major =~ ^[1-9][0-9]{0,3}$ ]] || major=""
    mtime=$(stat -c %Y "$cache" 2>/dev/null || echo 0)
    if [[ -z $major ]] || (( EPOCHSECONDS < mtime || EPOCHSECONDS - mtime >= 10#$ttl )); then
        fresh=false
        seed=${USER_AGENT:-}
        [[ -n $seed ]] || seed=$(setsid -w bash -ic "printf '%s' \"\${USER_AGENT:-}\" >&3" 3>&1 </dev/null >/dev/null 2>&1) || seed=""
        fetch=(wget -qO- --timeout=6 --tries=1)
        command -v curl >/dev/null && fetch=(curl -q -fsS --connect-timeout 3 --max-time 6)
        for url in "https://versionhistory.googleapis.com/v1/chrome/platforms/$platform/channels/stable/versions?pageSize=1&order_by=version%20desc" \
                   "https://chromiumdash.appspot.com/fetch_releases?channel=Stable&platform=$label&num=1"; do
            json=$("${fetch[@]}" ${seed:+--user-agent "$seed"} "$url" 2>/dev/null) || continue
            [[ $json =~ \"version\"[[:space:]]*:[[:space:]]*\"([1-9][0-9]{0,3})\.[0-9]+\.[0-9]+\.[0-9]+\" ]] || continue
            major=${BASH_REMATCH[1]}
            tmp="$cache.$BASHPID"
            if ! printf '%s\n' "$major" > "$tmp" || ! mv -fT "$tmp" "$cache"; then
                rm -f -- "$tmp"
            fi
            fresh=true
            break
        done
        [[ -n $major ]] || { echo 'Could not determine the stable Chrome version.' >&2; exit 1; }
        [[ $fresh == true ]] || echo 'Warning: using the last cached Chrome version.' >&2
    fi
    printf 'Mozilla/5.0 (%s) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/%s.0.0.0 Safari/537.36\n' "$os" "$major"
)

# Keep these helpers local so a downloaded installer remains standalone.
set -Ee -o pipefail
trap 'printf "Build failed at line %s. Build files were retained for inspection.\n" "$LINENO" >&2; exit 1' ERR

gnu_curl() {
    local agent
    agent=$(chrome_user_agent) || return 1
    command curl -q --fail --location --show-error --retry 3 --retry-delay 2 \
        --connect-timeout 15 --max-time 600 --proto '=https' --proto-redir '=https' \
        --user-agent "$agent" "$@"
}

usage() {
    local heading command value reset
    heading=''
    command=''
    value=''
    reset=''
    if [[ -t 1 && -z ${NO_COLOR:-} && ${TERM:-} != dumb ]]; then
        heading=$'\033[1;36m'
        command=$'\033[1;32m'
        value=$'\033[1;33m'
        reset=$'\033[0m'
    fi

    cat <<EOF
${heading}D-BUS INSTALLER${reset}
  ${heading}Usage${reset}  ${command}./build-dbus.sh${reset} [--remove]

${heading}OPTIONS${reset}
      ${command}--remove${reset}       Remove installed releases after confirmation.
  ${command}-h, --help${reset}         Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}CHROME_UA_PLATFORM=linux${reset}  Use Linux Chrome. ${value}CHROME_UA_TTL=0${reset} refreshes now.

${heading}EXAMPLES${reset}
  ${command}./build-dbus.sh${reset}         Install dbus-1.15.8.
  ${value}JOBS=4${reset} ${command}./build-dbus.sh${reset}  Limit the build to four jobs.

Run as a normal user. The installer uses sudo when needed.
Install path   ${value}/usr/local/programs/dbus-1.15.8${reset}
EOF
}

# Only dedicated release directories may be removed as a unit.
remove_installs() {
    local base pkg dir entry answer
    local -a roots=() admin=()
    base=/usr/local/programs
    while (( $# )); do
        case $1 in
            --remove) shift ;;
            -h|--help) usage; return 0 ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    pkg="dbus"
    for dir in "$base/$pkg-"*; do
        [[ -d $dir && ! -L $dir ]] || continue
        entry="$dir/.gnu-installer"
        [[ ${dir#"$base/$pkg-"} =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]] || continue
        if [[ -e $entry || -L $entry ]]; then
            [[ -f $entry && ! -L $entry && $(head -n 1 -- "$entry") == build-dbus.sh ]] || continue
        fi
        roots+=("$dir")
    done
    if (( ! ${#roots[@]} )); then
        printf 'No matching installation found.\n'
        return 0
    fi
    printf 'Remove these installations and their links?\n'
    printf '  %s\n' "${roots[@]}"
    printf 'Type yes to remove, or press Enter to cancel. '
    if ! read -r answer || [[ $answer != yes && $answer != y ]]; then
        printf 'Cancelled.\n'
        return 0
    fi
    if (( EUID != 0 )); then admin=(sudo); fi
    for dir in "${roots[@]}"; do
        "${admin[@]}" rm -rf -- "$dir"
        printf 'Removed %s\n' "$dir"
    done
}

for option in "$@"; do
    case $option in
        --remove) trap - ERR; remove_installs "$@"; exit 0 ;;
    esac
done

if (( $# )); then
    case $1 in
        -h|--help) usage; exit 0 ;;
        *) printf 'Unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
fi

gnu_jobs="${JOBS:-$(nproc)}"
[[ "$gnu_jobs" =~ ^[1-9][0-9]*$ ]] || { printf 'JOBS must be a positive integer.\n' >&2; exit 1; }

##  Github script: https://github.com/slyfox1186/script-repo/edit/main/Bash/installer-scripts/gnu-software/build-dbus
##  Purpose: build gnu dbus
##  Updated: 11.06.23
##  Script version: 1.2

if [[ "$EUID" -eq 0 ]]; then
    echo "You must run this script without root or sudo."
    exit 1
fi

# Set the variables
script_ver=1.2
archive_dir=dbus-1.15.8
archive_url="https://dbus.freedesktop.org/releases/dbus/$archive_dir.tar.xz"
archive_ext="${archive_url##*.}"
archive_name="$archive_dir.tar.$archive_ext"
install_dir="/usr/local/programs/$archive_dir"

echo "dbus build script version $script_ver"
echo "==============================================="
echo

# Create output directory

cwd=$(mktemp -d -- "/tmp/${0##*/}.XXXXXX")
CCACHE_TEMPDIR="$cwd/ccache-tmp"
export CCACHE_TEMPDIR

# Set the c + cpp compilers
CC="gcc"
CXX="g++"
CFLAGS="-O2 -pipe -march=native"
CXXFLAGS="$CFLAGS"
PATH="/usr/lib/ccache:$PATH"
PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig:/usr/lib/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig"
PKG_CONFIG_PATH+=":/usr/local/cuda/lib64/pkgconfig:/usr/local/cuda/lib/pkgconfig:/opt/cuda/lib64/pkgconfig:/opt/cuda/lib/pkgconfig"
PKG_CONFIG_PATH+=":/usr/lib/x86_64-linux-gnu/pkgconfig:/usr/lib/i386-linux-gnu/pkgconfig:/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/lib/aarch64-linux-gnu/pkgconfig"
export CC CFLAGS CXX CXXFLAGS PKG_CONFIG_PATH PATH

# Create functions
exit_fn() {
    echo
    echo "Make sure to star this repository to show your support!"
    echo "https://github.com/slyfox1186/script-repo"
    exit 0
}

fail() {
    echo
    echo "$1"
    echo "To report a bug create an issue at: https://github.com/slyfox1186/script-repo/issues"
    exit 1
}

cleanup() {
    local response
    while true; do
        if ! read -r -p "Remove build directory '$cwd'? [y/N] " response; then
            printf '\nBuild files retained at %s\n' "$cwd"
            return 0
        fi
        case "$response" in
            1|y|Y|yes|YES) rm -rf -- "$cwd"; return 0 ;;
            2|n|N|no|NO|"") printf 'Build files retained at %s\n' "$cwd"; return 0 ;;
            *) printf 'Enter y or n.\n' >&2 ;;
        esac
    done
}

# Install required apt packages
pkgs=(apparmor apparmor-utils autoconf autoconf-archive autogen automake autopoint autotools-dev
      build-essential bzip2 ccache curl git libapparmor-dev libaudit-dev libglib2.0-dev libintl-perl
      librust-polling-dev libsystemd-dev libtool libtool-bin libx11-dev lzip pkg-config valgrind
      zlib1g-dev)

missing_pkgs=()

for pkg in "${pkgs[@]}"; do
    if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
        missing_pkgs+=("$pkg")
    fi
done

if [[ ${#missing_pkgs[@]} -gt 0 ]]; then
    sudo apt install "${missing_pkgs[@]}"
fi

# Download the archive file
if [[ ! -f "$cwd/$archive_name" ]]; then
    gnu_curl -Lso "$cwd/$archive_name" "$archive_url"
fi

# Create output directory
mkdir -p "$cwd/$archive_dir/build"

# Extract archive files
if ! tar -xf "$cwd/$archive_name" -C "$cwd/$archive_dir" --strip-components 1; then
    fail "Failed to extract: $cwd/$archive_name"
fi

# Build program from source
cd "$cwd/$archive_dir" || exit 1
cd build || exit 1
../configure --prefix="$install_dir" \
             --enable-apparmor \
             --enable-code-coverage \
             --enable-epoll \
             --enable-inotify \
             --enable-qt-help=auto \
             --enable-selinux \
             --enable-systemd \
             --enable-tests \
             --enable-user-session \
             --enable-x11-autolaunch \
             --with-pic \
             --with-valgrind \
             PKG_CONFIG_PATH="$PKG_CONFIG_PATH"
if ! make "-j$gnu_jobs"; then
    fail "Failed to execute: make -j$gnu_jobs. Line: $LINENO"
fi

if ! sudo make install; then
    fail "Failed to execute: sudo make install. Line: $LINENO"
fi
printf '%s\n' 'build-dbus.sh' > "$cwd/installer-record"
sudo install -m 0644 "$cwd/installer-record" "$install_dir/.gnu-installer"

# Prompt user to clean up files
cleanup

# Show exit message
exit_fn
