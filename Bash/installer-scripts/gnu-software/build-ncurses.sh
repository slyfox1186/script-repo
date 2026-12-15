#!/usr/bin/env bash

script_ver="2.6"

TMPDIR=/tmp
TMP=/tmp
TEMP=/tmp
export TMPDIR TMP TEMP

chrome_user_agent() {
    local source_path lookup_path script_text digest
    if [[ $# == 0 && -n ${USER_AGENT:-} ]]; then
        printf '%s\n' "$USER_AGENT"
        return 0
    fi
    source_path=$(realpath -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null) || source_path=""
    lookup_path="${source_path%/Bash/*}/Bash/misc/user-agent-lookup.sh"
    if [[ $source_path == */Bash/* && -f $lookup_path ]]; then
        bash "$lookup_path" "$@"
    else
        script_text=$(curl -qfsS -m 2 -A "${USER_AGENT:-}" 'https://raw.githubusercontent.com/slyfox1186/script-repo/42a3a31f09da33b555ccbc35f238be18e65761c0/Bash/misc/user_agent_lookup.sh') || return 1
        digest=$(sha256sum <<< "$script_text") || return 1
        [[ ${digest%% *} == df9fd62a9ca321171fffc97a10f868cbdc6e93ec0473a89d056da5022b126e81 ]] ||
            { echo 'Invalid User-Agent helper.' >&2; return 1; }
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

show_usage() {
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
${heading}NCURSES INSTALLER${reset} v${script_ver}
  ${heading}Usage${reset}  ${command}./build-ncurses.sh${reset} [OPTIONS]

${heading}OPTIONS${reset}
  ${command}-c, --cleanup${reset}      Remove build files after installation.
  ${command}-v, --verbose${reset}      Show detailed build output.
  ${command}-s, --silent${reset}       Reduce progress messages.
      ${command}--remove${reset}       Remove installed releases and links after confirmation.
  ${command}-h, --help${reset}         Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}--linux${reset}  Use Linux Chrome. ${value}--refresh-ua${reset} forces a fresh lookup.

${heading}EXAMPLES${reset}
  ${command}./build-ncurses.sh${reset}            Install ncurses-6.4.
  ${command}./build-ncurses.sh --verbose${reset}  Show build details.

Older and newer releases are listed separately. Enter keeps them.
Run as a normal user. The installer uses sudo when needed.
Install path   ${value}/usr/local/programs/ncurses-6.4${reset}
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
    local base pkg dir entry answer folder link dest name orphan current candidate group order
    local -a roots=() admin=() links=() destinations=()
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
            -h|--help) show_usage; return 0 ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    pkg="ncurses"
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
            [[ -f $entry && ! -L $entry && $(head -n 1 -- "$entry") == build-ncurses.sh ]] || continue
        elif [[ -n $current && ! -f "$dir/bin/infocmp" ]]; then
            continue
        fi
        roots+=("$dir")
    done
    if [[ -n $current && ${#roots[@]} -eq 0 ]]; then return 0; fi
    folder=/usr/local/bin
    if [[ -d $folder ]]; then
        while IFS= read -r -d '' link && IFS= read -r -d '' dest; do
            [[ ${link##*/} == "${dest##*/}" ]] || continue
            [[ $dest == "$base/"* && $dest != */../* && $dest != */.. ]] || continue
            name=${dest#"$base/"}
            name=${name%%/*}
            orphan="$base/$name"
            [[ $dest == "$orphan/${link#/usr/local/}" ]] || continue
            if [[ -z $current && ! -e $orphan && ! -L $orphan ]]; then
                if [[ $name == "$pkg-"* && ${name#"$pkg-"} =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]]; then
                    links+=("$link")
                    destinations+=("$dest")
                fi
                continue
            fi
            for dir in "${roots[@]}"; do
                [[ $dest == "$dir/"* ]] || continue
                links+=("$link")
                destinations+=("$dest")
                break
            done
        done < <(find -H "$folder" -maxdepth 1 -type l -printf '%p\0%l\0')
    fi
    if (( ${#roots[@]} == 0 && ${#links[@]} == 0 )); then
        printf 'No matching installation found.\n'
        return 0
    fi
    if [[ -n $current ]]; then
        printf 'Remove these %s release directories and any listed links?\n' "$group"
    else
        printf 'Remove the following release directories and matching links?\n'
    fi
    if (( ${#roots[@]} )); then printf '  %s\n' "${roots[@]}"; fi
    if (( ${#links[@]} )); then printf '  %s\n' "${links[@]}"; fi
    printf 'Type yes to remove, or press Enter to keep. '
    if ! read -r answer || [[ $answer != yes && $answer != y ]]; then
        printf 'Cancelled.\n'
        return 0
    fi
    if (( EUID != 0 )); then admin=(sudo); fi
    for entry in "${!links[@]}"; do
        link=${links[entry]}
        if [[ -L $link && $(readlink -- "$link") == "${destinations[entry]}" ]]; then
            "${admin[@]}" unlink -- "$link"
        fi
    done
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

case ${1:-} in
    -h|--help) show_usage; exit 0 ;;
esac

gnu_jobs="${JOBS:-$(nproc)}"
[[ "$gnu_jobs" =~ ^[1-9][0-9]*$ ]] || { printf 'JOBS must be a positive integer.\n' >&2; exit 1; }

##  Github Script: https://github.com/slyfox1186/script-repo/edit/main/Bash/installer-scripts/gnu-software/build-ncurses
##  Purpose: build gnu ncurses
##  Updated: 12.15.26
##  Script version: 2.6

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

# Variables
verbose=false
silent=false
cleanup_files=false
archive_dir="ncurses-6.4"
archive_url="https://ftp.gnu.org/gnu/ncurses/${archive_dir}.tar.gz"
archive_ext="${archive_url##*.}"
archive_name="$archive_dir.tar.$archive_ext"
install_dir="/usr/local/programs/$archive_dir"

# Functions
log() {
    echo -e "${GREEN}[INFO] Bash: $1${NC}"
}

warn() {
    echo -e "${YELLOW}[WARNING] Bash: $1${NC}"
}

fail() {
    echo -e "${RED}[ERROR] Bash: $1${NC}"
    echo -e "${RED}To report a bug, create an issue at: https://github.com/slyfox1186/script-repo/issues${NC}"
    exit 1
}

cleanup() {
    rm -rf -- "$cwd"
}

install_dependencies() {
    local pkg
    local -a pkgs=() missing_pkgs=()
    log "Installing dependencies..."
    pkgs=(autoconf autoconf-archive autogen automake binutils bison build-essential bzip2 ccache curl
                libc6-dev libintl-perl libpcre2-dev libtool libtool-bin
                lzip liblzma-dev m4 nasm pkg-config texinfo zlib1g-dev yasm)

    for pkg in "${pkgs[@]}"; do
        if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
            missing_pkgs+=("$pkg")
        fi
    done

    if [ ${#missing_pkgs[@]} -gt 0 ]; then
        sudo apt-get update
        sudo apt-get install -y "${missing_pkgs[@]}"
    fi
}

# Check if running as root
if [ "$EUID" -eq 0 ]; then
    fail "You must run this script without root or sudo."
fi

# Parse command-line options
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            show_usage
            exit 0
            ;;
        -c|--cleanup)
            cleanup_files=true
            ;;
        -v|--verbose)
            verbose=true
            ;;
        -s|--silent)
            silent=true
            ;;
        *)
            warn "Unknown option: $1"
            show_usage
            exit 1
            ;;
    esac
    shift
done

# Print banner
if [ "$silent" != true ]; then
    log "ncurses build script - v${script_ver}"
    log "======================================="
fi

# Set compiler and flags
CC="gcc"
CXX="g++"
CFLAGS="-O3 -pipe -march=native"
CXXFLAGS="$CFLAGS"
export CC CFLAGS CXX CXXFLAGS

# Set PATH and PKG_CONFIG_PATH
PATH="/usr/lib/ccache:$PATH"
PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig:/usr/lib/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig"
PKG_CONFIG_PATH+=":/usr/local/cuda/lib64/pkgconfig:/usr/local/cuda/lib/pkgconfig:/opt/cuda/lib64/pkgconfig:/opt/cuda/lib/pkgconfig"
PKG_CONFIG_PATH+=":/usr/lib/x86_64-linux-gnu/pkgconfig:/usr/lib/i386-linux-gnu/pkgconfig:/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/lib/aarch64-linux-gnu/pkgconfig"
export PKG_CONFIG_PATH PATH

# Install dependencies
install_dependencies

# Create working directory
if [ "$verbose" = true ]; then
    log "Creating working directory..."
fi
cwd=$(mktemp -d -- "/tmp/${0##*/}.XXXXXX")
CCACHE_TEMPDIR="$cwd/ccache-tmp"
export CCACHE_TEMPDIR

# Download archive
if [ ! -f "$cwd/$archive_name" ]; then
    if [ "$verbose" = true ]; then
        log "Downloading $archive_url..."
    fi
    gnu_curl -Lso "$cwd/$archive_name" "$archive_url"
else
    if [ "$verbose" = true ]; then
        log "Archive already exists: $cwd/$archive_name"
    fi
fi

# Extract archive
if [ "$verbose" = true ]; then
    log "Extracting archive..."
fi
mkdir -p "$cwd/$archive_dir/build"
tar -xf "$cwd/$archive_name" -C "$cwd/$archive_dir" --strip-components 1 || fail "Failed to extract archive"

# Build and install
cd "$cwd/$archive_dir" || fail "Failed to change directory to $cwd/$archive_dir"

cd build || fail "Failed to change directory to build"

../configure --prefix="$install_dir" \
             --disable-ext-colors \
             --with-xterm-kbs=DEL \
             --enable-pc-files \
             --with-cxx-shared \
             --with-pcre2 \
             --with-pkg-config="$(command -v pkg-config)" \
             --with-pthread \
             --with-shared \
             CPPFLAGS='-I/usr/local/include -I/usr/include'

if [ "$verbose" = true ]; then
    log "Building and installing ncurses..."
    make "-j$gnu_jobs" || fail "Failed to build ncurses"
else
    make "-j$gnu_jobs" >/dev/null || fail "Failed to build ncurses"
fi

sudo make install >/dev/null || fail "Failed to install ncurses"
printf '%s\n' 'build-ncurses.sh' > "$cwd/installer-record"
sudo install -m 0644 "$cwd/installer-record" "$install_dir/.gnu-installer"

# Create symlinks
if [ "$verbose" = true ]; then
    log "Creating symlinks..."
fi
updates=()
for file in "$install_dir"/bin/*; do
    [[ -e "$file" || -L "$file" ]] || continue
    target="/usr/local/bin/${file##*/}"
    if [[ -L $target ]]; then
        old=$(readlink -- "$target")
        [[ $old != "$file" ]] || continue
        prior=${old%/bin/*}
        [[ $old == "$prior/bin/${file##*/}" && $prior =~ ^/usr/local/programs/ncurses-([0-9]+(\.[0-9]+)*|latest)$ ]] ||
            fail "Unrelated link at $target points to $old."
    elif [[ -e $target ]]; then
        fail "Refusing to replace $target."
    fi
    updates+=("$file")
done
for file in "${updates[@]}"; do
    target="/usr/local/bin/${file##*/}"
    sudo ln -sfnT -- "$file" "$target" || fail "Could not link $target."
done

remove_installs "${install_dir##*-}"
# Cleanup if requested
if [ "$cleanup_files" = true ]; then
    cleanup
fi

if [ "$silent" != true ]; then
    log "ncurses build script completed successfully!"
    log "Make sure to star this repository to show your support: https://github.com/slyfox1186/script-repo"
fi
