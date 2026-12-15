#!/usr/bin/env bash

TMPDIR=/tmp
TMP=/tmp
TEMP=/tmp
export TMPDIR TMP TEMP

chrome_user_agent() {
    local source_path lookup_path script_text
    source_path=$(realpath -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null) || source_path=""
    lookup_path="${source_path%/Bash/*}/Bash/misc/user-agent-lookup.sh"
    if [[ $source_path == */Bash/* && -f $lookup_path ]]; then
        bash "$lookup_path" "$@"
    else
        script_text=$(curl -qfsS -m 2 'https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user-agent-lookup.sh') || return 1
        [[ $script_text == '#!/usr/bin/env bash'* ]] || { echo 'Invalid User-Agent helper.' >&2; return 1; }
        bash -c "$script_text" user-agent-lookup.sh "$@"
    fi
}

ua_options=()
for ua_option in "$@"; do
    shift
    case $ua_option in
        --linux|--refresh-ua) ua_options+=("$ua_option") ;;
        *) set -- "$@" "$ua_option" ;;
    esac
done

# Keep these helpers local so a downloaded installer remains standalone.
set -Ee -o pipefail
trap 'printf "\nCancelled.\n" >&2; exit 130' INT
trap 'printf "Build failed at line %s. Build files were retained for inspection.\n" "$LINENO" >&2; exit 1' ERR

gnu_curl() {
    local agent
    agent=$(chrome_user_agent "${ua_options[@]}") || return 1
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
${heading}D-BUS INSTALLER${reset} v1.6
  ${heading}Usage${reset}  ${command}./build-dbus.sh${reset} [--remove]

${heading}OPTIONS${reset}
      ${command}--remove${reset}       Remove installed releases after confirmation.
  ${command}-h, --help${reset}         Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}--linux${reset}  Use Linux Chrome. ${value}--refresh-ua${reset} forces a fresh lookup.

${heading}EXAMPLES${reset}
  ${command}./build-dbus.sh${reset}         Install dbus-1.15.8.
  ${value}JOBS=4${reset} ${command}./build-dbus.sh${reset}  Limit the build to four jobs.

Older and newer releases are listed separately. Enter keeps them.
Run as a normal user. The installer uses sudo when needed.
Install path   ${value}/usr/local/programs/dbus-1.15.8${reset}
EOF
}

# Only dedicated release directories may be removed as a unit.
remove_installs() {
    if [[ -z ${1:-} ]]; then
        remove_group all "$@"
        return
    fi
    remove_group older "$@"
    remove_group newer "$@"
}

remove_group() {
    local base pkg dir entry answer current candidate group order
    local -a roots=() admin=()
    group=$1
    shift
    order=-VCu
    if [[ $group == newer ]]; then order=-rVCu; fi
    current=$1
    shift
    [[ -n $current || $# -gt 0 ]] || return 0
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
        if [[ -n $current ]]; then
            candidate=${dir##*-}
            [[ $candidate != latest && $current =~ ^[0-9]+(\.[0-9]+)*$ ]] || continue
            printf '%s\n' "$candidate" "$current" | sort "$order" || continue
        fi
        if [[ -e $entry || -L $entry ]]; then
            [[ -f $entry && ! -L $entry && $(head -n 1 -- "$entry") == build-dbus.sh ]] || continue
        elif [[ -n $current && ! -f "$dir/bin/dbus-daemon" ]]; then
            continue
        fi
        roots+=("$dir")
    done
    if (( ! ${#roots[@]} )); then
        [[ -z $current ]] || return 0
        printf 'No matching installation found.\n'
        return 0
    fi
    if [[ -n $current ]]; then
        printf 'Remove these %s release directories and any listed links?\n' "$group"
    else
        printf 'Remove these installations and their links?\n'
    fi
    printf '  %s\n' "${roots[@]}"
    printf 'Type yes to remove, or press Enter to keep. '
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
        --remove) trap - ERR; remove_installs "" "$@"; exit 0 ;;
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
##  Updated: 12.15.26
##  Script version: 1.6

if [[ "$EUID" -eq 0 ]]; then
    echo "You must run this script without root or sudo."
    exit 1
fi

# Set the variables
script_ver=1.6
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

remove_installs "${install_dir##*-}"
cleanup

# Show exit message
exit_fn
