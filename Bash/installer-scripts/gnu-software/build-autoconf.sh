#!/usr/bin/env bash

script_ver="1.6"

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
set -Eeuo pipefail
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
${heading}GNU AUTOCONF INSTALLER${reset} v${script_ver}
  ${heading}Usage${reset}  ${command}./build-autoconf.sh${reset} [OPTIONS]

${heading}OPTIONS${reset}
  ${command}-v, --version${reset} ${value}VERSION${reset}  Build a specific release.
      ${command}--remove${reset}           Remove all releases or the one selected by version.
  ${command}-h, --help${reset}             Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}--linux${reset}  Use Linux Chrome. ${value}--refresh-ua${reset} forces a fresh lookup.

${heading}EXAMPLES${reset}
  ${command}./build-autoconf.sh${reset}                 Install the latest release.
  ${command}./build-autoconf.sh --version 2.72${reset}  Choose a release.

Older and newer releases are listed separately. Enter keeps them.
Run as a normal user. The installer uses sudo when needed.
Install path   ${value}/usr/local/programs/autoconf-VERSION${reset}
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
    local base pkg dir entry answer version folder link dest name orphan config current candidate owner group order
    local -a roots=() admin=() links=() destinations=()
    group=$1
    shift
    order=-VCu
    if [[ $group == newer ]]; then order=-rVCu; fi
    current=$1
    shift
    [[ -n $current || $# -gt 0 ]] || return 0
    base=/usr/local/programs
    version=""
    while (( $# )); do
        case $1 in
            --remove) shift ;;
            -h|--help) usage; return 0 ;;
            --version=*) set -- --version "${1#*=}" "${@:2}" ;;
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
        if [[ -n $current ]]; then
            candidate=${dir##*-}
            [[ $candidate != latest && $current =~ ^[0-9]+(\.[0-9]+)*$ ]] || continue
            printf '%s\n' "$candidate" "$current" | sort "$order" || continue
        fi
        if [[ -e $entry || -L $entry ]]; then
            [[ -f $entry && ! -L $entry ]] || continue
            owner=$(head -n 1 -- "$entry") || continue
            [[ $owner == build-autoconf.sh || ( -n $current && $owner == "build-all-gnu.sh" ) ]] || continue
        elif [[ -n $current && ! -f "$dir/bin/autoconf" ]]; then
            continue
        fi
        roots+=("$dir")
    done
    if [[ -n $current && ${#roots[@]} -eq 0 ]]; then return 0; fi
    folder=/usr/local/bin
    if [[ -d $folder ]]; then
        while IFS= read -r -d '' link && IFS= read -r -d '' dest; do
            [[ ${dest##*/} == "${link##*/}" || ${dest##*/} == "${link##*/}-"[0-9]* ]] || continue
            [[ $dest == "$base/"* && $dest != */../* && $dest != */.. ]] || continue
            name=${dest#"$base/"}
            name=${name%%/*}
            orphan="$base/$name"
            [[ $dest == "$orphan/bin/"* ]] || continue
            if [[ -z $current && ! -e $orphan && ! -L $orphan ]]; then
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
        config=/etc/ld.so.conf.d/custom_libs.conf
        if [[ -f $config && ! -L $config ]] && grep -Fxq -- "$dir/lib" "$config"; then
            "${admin[@]}" sed -i "\|^${dir//./\\.}/lib\$|d" "$config"
            "${admin[@]}" ldconfig
        fi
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
    -h|--help) usage; exit 0 ;;
esac

gnu_jobs="${JOBS:-$(nproc)}"
[[ "$gnu_jobs" =~ ^[1-9][0-9]*$ ]] || { printf 'JOBS must be a positive integer.\n' >&2; exit 1; }

# Build GNU Autoconf from source
# Updated: 12.15.26
# Script version: 1.6

set -Ee -o pipefail

GREEN='\033[0;32m'
YELLOW='\033[0;33m'
RED='\033[0;31m'
NC='\033[0m'

program_version=""
program_name="autoconf"
install_prefix="/usr/local/programs"

# Parse command line arguments
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            --version=*) set -- --version "${1#*=}" "${@:2}" ;;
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
    [[ -z $program_version || $program_version =~ ^[0-9]+(\.[0-9]+)+$ ]] || fail "Invalid version: $program_version"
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
    if command -v apt &>/dev/null; then
        sudo apt update
        sudo apt install autoconf-archive autogen automake autopoint autotools-dev binutils bison build-essential bzip2 ccache curl libtool libtool-bin lzip xz-utils m4 nasm texinfo zlib1g-dev yasm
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
    local file base_name target old prior index
    local -a sources=() targets=()
    log "Creating symlinks..."
    for file in "$install_prefix/${program_name}-${program_version}"/bin/*; do
        [[ -e "$file" || -L "$file" ]] || continue
        base_name=$(basename "$file" | sed 's/-[0-9].*$//') # Trim extra versioning if present
        target="/usr/local/bin/$base_name"
        if [[ -L $target ]]; then
            old=$(readlink -- "$target")
            [[ $old != "$file" ]] || continue
            prior=${old%/bin/*}
            [[ $prior =~ ^/usr/local/programs/autoconf-([0-9]+(\.[0-9]+)*|latest)$ &&
               ( $old == "$prior/bin/$base_name" || $old == "$prior/bin/$base_name-${prior##*-}" ) ]] ||
                fail "Unrelated link at $target points to $old."
        elif [[ -e $target ]]; then
            fail "Refusing to replace $target."
        fi
        sources+=("$file")
        targets+=("$target")
    done
    for index in "${!sources[@]}"; do
        sudo ln -sfnT -- "${sources[index]}" "${targets[index]}"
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
    if [[ -z $program_version ]]; then
        program_version=$(gnu_curl -fsS "https://ftp.gnu.org/gnu/autoconf/" | grep -oP 'href="autoconf-\K[0-9]+(\.[0-9]+)+(?=\.tar\.xz")' | sort -ruV | sed -n '1p') || fail "Could not find a stable Autoconf release."
    fi
    prepare_build
    download_and_extract
    build_and_install
    create_symlinks
    "$install_prefix/$program_name-$program_version/bin/autoconf" --version >/dev/null || fail "Installed autoconf failed its version check. Keeping existing releases."
    remove_installs "$program_version"
    cleanup
}

main "$@"

echo
log "Build completed successfully."
echo
log "Make sure to star this repository to show your support!"
log "https://github.com/slyfox1186/script-repo"
