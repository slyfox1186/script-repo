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
${heading}GNU C LIBRARY INSTALLER${reset} v3.4
  ${heading}Usage${reset}  ${command}./build-glibc.sh${reset} [OPTIONS]

${heading}OPTIONS${reset}
  ${command}-c, --cleanup${reset}      Remove build files after installation.
  ${command}-v, --verbose${reset}      Show the build directory, jobs and prefix.
  ${command}-s, --silent${reset}       Reduce progress messages.
      ${command}--remove${reset}       Remove installed releases after confirmation.
  ${command}-h, --help${reset}         Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}--linux${reset}  Use Linux Chrome. ${value}--refresh-ua${reset} forces a fresh lookup.

${heading}EXAMPLES${reset}
  ${command}./build-glibc.sh${reset}            Install glibc-2.39.
  ${command}./build-glibc.sh --verbose${reset}  Show build details.

Older and newer releases are listed separately. Enter keeps them.
Run as a normal user. The installer uses sudo when needed.
Install path   ${value}/usr/local/programs/glibc-2.39${reset}
Installation requires a passing make check. Use the new loader explicitly.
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
            -h|--help) show_usage; return 0 ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    pkg="glibc"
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
            [[ -f $entry && ! -L $entry && $(head -n 1 -- "$entry") == build-glibc.sh ]] || continue
        elif [[ -n $current && ! -f "$dir/include/stdio.h" ]]; then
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

case ${1:-} in
    -h|--help) show_usage; exit 0 ;;
esac

gnu_jobs="${JOBS:-$(nproc)}"
[[ "$gnu_jobs" =~ ^[1-9][0-9]*$ ]] || { printf 'JOBS must be a positive integer.\n' >&2; exit 1; }

# Github script: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/gnu-software/build-glibc.sh
# Purpose: Build GNU glibc
# Updated: 12.15.26
# Script version: 3.4

# ANSI color codes
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

# Variables
archive_dir="glibc-2.39"
archive_url="https://ftp.gnu.org/gnu/glibc/$archive_dir.tar.xz"
archive_ext="${archive_url##*.}"
archive_name="$archive_dir.tar.$archive_ext"
install_dir="/usr/local/programs/$archive_dir"
log_file=/dev/null
cleanup_files=false
verbose=false
silent=false

# Optimization flags
CPU_CORES=$gnu_jobs
CFLAGS="-O2 -march=native -mtune=native -pipe -fstack-protector-strong -fstack-clash-protection"
CXXFLAGS="$CFLAGS"
LDFLAGS="-Wl,-O1 -Wl,--as-needed -Wl,--hash-style=gnu -Wl,-z,relro,-z,now"

# Functions
fail() {
    echo -e "${RED}[$(date +'%m.%d.%Y %T')] ERROR: $1${NC}" | tee -a "$log_file"
    echo -e "${RED}To report a bug create an issue at: https://github.com/slyfox1186/script-repo/issues${NC}" | tee -a "$log_file"
    exit 1
}

warn() {
    mkdir -p "$(dirname "$log_file")"
    echo -e "${YELLOW}[$(date +'%m.%d.%Y %T')] WARNING: $1${NC}" | tee -a "$log_file"
}

log() {
    mkdir -p "$(dirname "$log_file")"
    if [[ "$silent" == true ]]; then
        printf "%s\n" "$1" >> "$log_file"
    else
        echo -e "${GREEN}[$(date +'%m.%d.%Y %T')] $1${NC}" | tee -a "$log_file"
    fi
}

cleanup() {
    rm -rf -- "$working"
}

install_dependencies() {
    log "Checking dependencies..."
    local -a dependencies=() missing_deps=()
    dependencies=("autoconf" "autoconf-archive" "autogen" "automake" "build-essential" "ccache" "cmake" "curl" "git" "libltdl-dev" "perl" "python3" "texinfo")

    for pkg in "${dependencies[@]}"; do
        if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
            missing_deps+=("$pkg")
        fi
    done

    if [[ ${#missing_deps[@]} -gt 0 ]]; then
        log "Installing missing dependencies: ${missing_deps[*]}"
        if ! sudo apt install -y "${missing_deps[@]}"; then
            fail "Failed to install dependencies."
        fi
    fi
}

download_archive() {
    log "Downloading $archive_url..."
    if ! gnu_curl -Lso "$working/$archive_name" "$archive_url"; then
        fail "Failed to download $archive_url."
    fi
}

extract_archive() {
    log "Extracting archive files..."
    if ! tar -xf "$working/$archive_name" -C "$working"; then
        fail "Failed to extract $working/$archive_name."
    fi
}

build_glibc() {
    log "Building glibc..."

    cd "$working/$archive_dir" || fail "Failed to change directory to $working/$archive_dir."

    mkdir -p build && cd build

    ../configure --prefix="$install_dir" \
                 --enable-stack-protector=strong \
                 --enable-stackguard-randomization \
                 --disable-werror \
                 --disable-debug \
                 --disable-nscd \
                 --without-selinux \
                 --enable-bind-now \
                 --enable-multi-arch \
                 --enable-static-pie \
                 --with-pic \
                 CFLAGS="$CFLAGS" \
                 CXXFLAGS="$CXXFLAGS" \
                 LDFLAGS="$LDFLAGS"

    if ! make "-j$CPU_CORES"; then
        fail "Failed to build glibc."
    fi

    if ! make "-j$CPU_CORES" check; then
        fail "glibc checks failed. Installation was stopped."
    fi
}

install_glibc() {
    log "Installing glibc..."
    if ! sudo make "-j$CPU_CORES" install; then
        fail "Failed to install glibc."
    fi

    if ! sudo make "-j$CPU_CORES" localedata/install-locales; then
        fail "Failed to install locale files."
    fi
}


main() {
    # Parse command-line arguments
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
                fail "Invalid argument: $1. Use -h or --help for usage information."
                ;;
        esac
        shift
    done

    (( EUID != 0 )) || fail "You must run this script without root or sudo."

    # Create output directory
    working=$(mktemp -d -- "/tmp/${0##*/}.XXXXXX")
    CCACHE_TEMPDIR="$working/ccache-tmp"
    export CCACHE_TEMPDIR
    log_file="$working/build.log"
    log "Creating output directory..."
    if [[ "$verbose" == true ]]; then
        log "Build directory: $working; jobs: $CPU_CORES; prefix: $install_dir"
    fi

    install_dependencies

    # Download archive file
    if [[ ! -f "$working/$archive_name" ]]; then
        download_archive
    else
        log "Archive file already exists: $working/$archive_name"
    fi

    # Extract archive files
    extract_archive

    # Build glibc
    build_glibc

    # Install glibc
    install_glibc
    printf '%s\n' 'build-glibc.sh' > "$working/installer-record"
    sudo install -m 0644 "$working/installer-record" "$install_dir/.gnu-installer"

    remove_installs "${install_dir##*-}"
    # Clean up if requested
    if [[ "$cleanup_files" == true ]]; then
        cleanup
        log_file=/dev/null
    fi

    log "glibc build completed successfully."
}

main "$@"
