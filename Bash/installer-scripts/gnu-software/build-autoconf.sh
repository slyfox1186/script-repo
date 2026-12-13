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
set -Eeuo pipefail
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
${heading}GNU AUTOCONF INSTALLER${reset}
  ${heading}Usage${reset}  ${command}./build-autoconf.sh${reset} [OPTIONS]

${heading}OPTIONS${reset}
  ${command}-v, --version${reset} ${value}VERSION${reset}  Build a specific release.
      ${command}--remove${reset}           Remove all releases or the one selected by version.
  ${command}-h, --help${reset}             Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}CHROME_UA_PLATFORM=linux${reset}  Use Linux Chrome. ${value}CHROME_UA_TTL=0${reset} refreshes now.

${heading}EXAMPLES${reset}
  ${command}./build-autoconf.sh${reset}                 Install Autoconf 2.71.
  ${command}./build-autoconf.sh --version 2.72${reset}  Choose a release.

Run as a normal user. The installer uses sudo when needed.
Install path   ${value}/usr/local/programs/autoconf-VERSION${reset}
EOF
}

# Only dedicated release directories may be removed as a unit.
remove_installs() {
    local base pkg dir entry answer version folder link dest name orphan
    local -a roots=() admin=() links=() destinations=()
    base=/usr/local/programs
    version=""
    while (( $# )); do
        case $1 in
            --remove) shift ;;
            -h|--help) usage; return 0 ;;
            -v|--version)
                [[ ${2:-} =~ ^[0-9]+(\.[0-9]+)+$ ]] || { printf 'Invalid release number.\n' >&2; return 2; }
                version=$2
                shift 2 ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    pkg="autoconf"
    for dir in "$base/$pkg-"*; do
        [[ -d $dir && ! -L $dir ]] || continue
        entry="$dir/.gnu-installer"
        [[ ${dir#"$base/$pkg-"} =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]] || continue
        [[ -z $version || $dir == "$base/$pkg-$version" ]] || continue
        if [[ -e $entry || -L $entry ]]; then
            [[ -f $entry && ! -L $entry && $(head -n 1 -- "$entry") == build-autoconf.sh ]] || continue
        fi
        roots+=("$dir")
    done
    folder=/usr/local/bin
    if [[ -d $folder ]]; then
        while IFS= read -r -d '' link && IFS= read -r -d '' dest; do
            [[ ${dest##*/} == "${link##*/}" || ${dest##*/} == "${link##*/}-"[0-9]* ]] || continue
            [[ $dest == "$base/"* && $dest != */../* && $dest != */.. ]] || continue
            name=${dest#"$base/"}
            name=${name%%/*}
            orphan="$base/$name"
            [[ $dest == "$orphan/bin/"* ]] || continue
            if [[ ! -e $orphan && ! -L $orphan ]]; then
                if [[ $name == "$pkg-"* && ${name#"$pkg-"} =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]]; then
                    [[ -z $version || $name == "$pkg-$version" ]] || continue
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
    printf 'Remove the following release directories and matching links?\n'
    if (( ${#roots[@]} )); then printf '  %s\n' "${roots[@]}"; fi
    if (( ${#links[@]} )); then printf '  %s\n' "${links[@]}"; fi
    printf 'Type yes to remove, or press Enter to cancel. '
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
        --remove) trap - ERR; remove_installs "$@"; exit 0 ;;
    esac
done

case ${1:-} in
    -h|--help) usage; exit 0 ;;
esac

gnu_jobs="${JOBS:-$(nproc)}"
[[ "$gnu_jobs" =~ ^[1-9][0-9]*$ ]] || { printf 'JOBS must be a positive integer.\n' >&2; exit 1; }

# Build GNU Autoconf from source
# You can set the version of autoconf by executing the
# script like this: ./build-autoconf.sh --version 2.71

set -Ee -o pipefail

GREEN='\033[0;32m'
YELLOW='\033[0;33m'
RED='\033[0;31m'
NC='\033[0m'

version="2.71" # Default version
program_name="autoconf"
install_prefix="/usr/local/programs"

# Parse command line arguments
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -v|--version)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { printf 'Option %s requires a value.\n' "$1" >&2; exit 1; }
                program_version="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                echo "Unknown option: $1"
                exit 1
                ;;
        esac
    done
    program_version="${program_version:-$version}"
    [[ "$program_version" =~ ^[0-9]+(\.[0-9]+)+$ ]] || fail "Invalid version: $program_version"
}

# Enhanced logging and error handling
log() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

warn() {
    echo -e "${YELLOW}[WARNING]${NC} $1"
}

fail() {
    echo -e "${RED}[ERROR]${NC} $1"
    echo -e "To report a bug, create an issue at: https://github.com/slyfox1186/script-repo/issues"
    exit 1
}

# Install dependencies
install_deps() {
    log "Installing dependencies..."
    if command -v apt-get &>/dev/null; then
        sudo apt update
        sudo apt install autoconf-archive autogen automake autopoint autotools-dev binutils bison build-essential bzip2 ccache curl libtool libtool-bin lzip lzma-dev m4 nasm texinfo zlib1g-dev yasm
    elif command -v dnf &>/dev/null; then
        sudo dnf install autoconf-archive autogen automake autopoint autotools-dev binutils bison bzip2 ccache curl libtool libtool-ltdl-devel lzip lzma-devel m4 nasm texinfo xz yasm zlib-devel
    elif command -v pacman &>/dev/null; then
        sudo pacman -S --needed --noconfirm autoconf-archive autogen automake autopoint binutils bison bzip2 ccache curl libtool lzip lzma m4 nasm texinfo xz yasm zlib
    else
        echo "Unsupported package manager. Please install the required dependencies manually."
        exit 1
    fi
}

# Preparing build environment
prepare_build() {

    build_dir=$(mktemp -d -- "/tmp/${0##*/}.XXXXXX")
    CCACHE_TEMPDIR="$build_dir/ccache-tmp"
    export CCACHE_TEMPDIR
    log "Preparing build directory at $build_dir"
}

# Download and extract source archive
download_and_extract() {
    local archive_url archive_name
    archive_url="https://ftp.gnu.org/gnu/autoconf/${program_name}-${program_version}.tar.xz"
    archive_name="${program_name}-${program_version}.tar.xz"
    log "Downloading $archive_url"
    gnu_curl -fsSL "$archive_url" -o "$build_dir/$archive_name"
    log "Extracting archive..."
    tar -xf "$build_dir/$archive_name" -C "$build_dir" --strip-components 1
}

# Configure, build, and install
build_and_install() {
    cd "$build_dir"
    log "Configuring build..."
    ./configure --prefix="$install_prefix/${program_name}-${program_version}"
    log "Compiling..."
    make "-j$gnu_jobs"
    log "Installing..."
    sudo make install
    printf '%s\n' 'build-autoconf.sh' > "$build_dir/installer-record"
    sudo install -m 0644 "$build_dir/installer-record" "$install_prefix/$program_name-$program_version/.gnu-installer"
}

# Create symlinks in a common bin directory
create_symlinks() {
    local file base_name target
    log "Creating symlinks..."
    for file in "$install_prefix/${program_name}-${program_version}"/bin/*; do
        [[ -e "$file" || -L "$file" ]] || continue
        base_name=$(basename "$file" | sed 's/-[0-9].*$//') # Trim extra versioning if present
        target="/usr/local/bin/$base_name"
        [[ ! -e $target || -L $target ]] || fail "Refusing to replace $target."
        sudo ln -sfnT -- "$file" "$target"
    done
}

# Cleanup resources
cleanup() {
    local response
    while true; do
        if ! read -r -p "Remove build directory '$build_dir'? [y/N] " response; then
            printf '\nBuild files retained at %s\n' "$build_dir"
            return 0
        fi
        case "$response" in
            1|y|Y|yes|YES) rm -rf -- "$build_dir"; return 0 ;;
            2|n|N|no|NO|"") printf 'Build files retained at %s\n' "$build_dir"; return 0 ;;
            *) printf 'Enter y or n.\n' >&2 ;;
        esac
    done
}

main() {
    parse_args "$@"
    if [[ "$EUID" -eq 0 ]]; then
        echo "This script must not be run as root or with sudo."
        exit 1
    fi
    install_deps
    prepare_build
    download_and_extract
    build_and_install
    create_symlinks
    cleanup
}

main "$@"

echo
log "Build completed successfully."
echo
log "Make sure to star this repository to show your support!"
log "https://github.com/slyfox1186/script-repo"
