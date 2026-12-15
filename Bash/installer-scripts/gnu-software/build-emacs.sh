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
        script_text=$(curl -qfsS -m 2 -A "${USER_AGENT:-}" 'https://raw.githubusercontent.com/slyfox1186/script-repo/7c6620f737bc8455d3056d648af8b6ab8bc34a76/Bash/misc/user-agent-lookup.sh') || return 1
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
${heading}GNU EMACS INSTALLER${reset} v${script_ver}
  ${heading}Usage${reset}  ${command}./build-emacs.sh${reset} [OPTIONS]

${heading}OPTIONS${reset}
  ${command}-v${reset} ${value}VERSION${reset}         Choose an Emacs release.
  ${command}-p${reset} ${value}DIR${reset}             Set an absolute installation path.
  ${command}-V${reset}                 Show debug messages.
      ${command}--remove${reset}       Remove installs and links. Use -p for a custom path.
  ${command}-h, --help${reset}         Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}--linux${reset}  Use Linux Chrome. ${value}--refresh-ua${reset} forces a fresh lookup.

${heading}EXAMPLES${reset}
  ${command}./build-emacs.sh${reset}                Install Emacs 29.1.
  ${command}./build-emacs.sh -p /opt/emacs${reset}  Use a custom prefix.

Older and newer releases are listed separately. Enter keeps them.
Run as a normal user. The installer uses sudo when needed.
Default install path   ${value}/usr/local/programs/emacs-VERSION${reset}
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
    local base pkg dir entry answer version custom folder link dest file parent orphan current candidate group order
    local -a files=() roots=() admin=() links=() destinations=()
    group=$1
    shift
    order=-VCu
    if [[ $group == newer ]]; then order=-rVCu; fi
    current=$1
    shift
    [[ -n $current || $# -gt 0 ]] || return 0
    base=/usr/local/programs
    version=""
    custom=""
    while (( $# )); do
        case $1 in
            --remove) shift ;;
            -h|--help) usage; return 0 ;;
            -v)
                [[ ${2:-} =~ ^[0-9]+(\.[0-9]+)+$ ]] || { printf 'Invalid release number.\n' >&2; return 2; }
                version=$2
                shift 2 ;;
            -p)
                [[ ${2:-} == /* && $2 != / ]] || { printf 'Use an absolute prefix other than /.\n' >&2; return 2; }
                [[ -z $custom ]] || { printf 'Specify -p once.\n' >&2; return 2; }
                custom=$(realpath -m -- "$2")
                [[ $custom != / ]] || return 2
                shift 2 ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    pkg="emacs"
    for dir in "${custom:-$base/emacs-}"*; do
        [[ -d $dir && ! -L $dir ]] || continue
        entry="$dir/.gnu-installer"
        if [[ -n $custom ]]; then
            [[ $dir == "$custom" && -f $entry && ! -L $entry ]] || continue
        else
            [[ ${dir#"$base/$pkg-"} =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]] || continue
            [[ -z $version || $dir == "$base/$pkg-$version" ]] || continue
        fi
        if [[ -n $current ]]; then
            candidate=${dir##*-}
            [[ $candidate != latest && $current =~ ^[0-9]+(\.[0-9]+)*$ ]] || continue
            printf '%s\n' "$candidate" "$current" | sort "$order" || continue
        fi
        if [[ -e $entry || -L $entry ]]; then
            [[ -f $entry && ! -L $entry && $(head -n 1 -- "$entry") == build-emacs.sh ]] || continue
        elif [[ -n $current && ! -f "$dir/bin/emacs" ]]; then
            continue
        fi
        roots+=("$dir")
    done
    if [[ -n $current && ${#roots[@]} -eq 0 ]]; then return 0; fi
    if [[ -n $custom && ${#roots[@]} -eq 0 ]]; then
        printf 'No matching Emacs inventory in %s. Nothing removed.\n' "$custom"
        return 0
    fi
    if [[ -n $custom ]]; then
        while IFS= read -r file; do
            [[ $file == build-emacs.sh || $file == share/info/dir ]] && continue
            [[ -n $file && $file != /* && /$file/ != */../* ]] ||
                { printf 'Invalid inventory entry: %s\n' "$file" >&2; return 1; }
            parent=$(dirname -- "$custom/$file")
            [[ $(realpath -m -- "$parent") == "$parent" ]] ||
                { printf 'Refusing a redirected inventory path: %s\n' "$parent" >&2; return 1; }
            files+=("$file")
        done < "$custom/.gnu-installer"
    fi
    folder=/usr/local/bin
    if [[ -d $folder ]]; then
        while IFS= read -r -d '' link && IFS= read -r -d '' dest; do
            [[ ${link##*/} == "${dest##*/}" ]] || continue
            if [[ -z $custom && $dest == "$base/emacs-"*"/bin/${link##*/}" ]]; then
                orphan=${dest%/bin/*}
                if [[ -z $current && ! -e $orphan && ! -L $orphan && ${orphan#"$base/emacs-"} =~ ^[0-9]+(\.[0-9]+)+$ &&
                      ( -z $version || $orphan == "$base/emacs-$version" ) ]]; then
                    links+=("$link")
                    destinations+=("$dest")
                fi
            fi
            for dir in "${roots[@]}"; do
                [[ $dest == "$dir/bin/${link##*/}" ]] || continue
                if [[ -n $custom ]]; then
                    grep -Fxq -- "${dest#"$custom"/}" "$custom/.gnu-installer" || continue
                fi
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
        printf 'Remove these installations and their links?\n'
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
        if [[ -n $custom ]]; then
            for file in "${files[@]}"; do
                "${admin[@]}" rm -f -- "$custom/$file"
            done
            "${admin[@]}" unlink -- "$custom/.gnu-installer"
            printf 'Removed tracked Emacs files under %s\n' "$dir"
        else
            "${admin[@]}" rm -rf -- "$dir"
            printf 'Removed %s\n' "$dir"
        fi
    done
}

for option in "$@"; do
    case $option in
        --remove) trap - ERR; remove_installs "" "$@"; exit 0 ;;
    esac
done

##  GitHub Script: https://github.com/slyfox1186/script-repo/edit/main/Bash/installer-scripts/gnu-software/build-emacs
##  Purpose: Build GNU Emacs from source
##  Updated: 12.15.26
##  Script version: 2.6

# Color Codes
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Variables
PROGRAM="emacs"
VERSION="29.1"
INSTALL_DIR=""
LOG_FILE=/dev/null
VERBOSE=0

fail() {
    echo -e "${RED}[FAIL] $1${NC}" | tee -a "$LOG_FILE"
    exit 1
}

warn() {
    echo -e "${YELLOW}[WARN] $1${NC}" | tee -a "$LOG_FILE"
}

log() {
    echo -e "${GREEN}[INFO] $1${NC}" | tee -a "$LOG_FILE"
}

debug() {
    if [[ $VERBOSE -eq 1 ]]; then
        echo -e "${BLUE}[DEBUG] $1${NC}" | tee -a "$LOG_FILE"
    fi
}

parse_arguments() {
    while getopts ":v:p:Vh-:" opt; do
        case $opt in
            v) VERSION="$OPTARG" ;;
            p) INSTALL_DIR="$OPTARG" ;;
            V) VERBOSE=1 ;;
            -) [[ $OPTARG == help ]] || { printf 'Unknown option: --%s\n' "$OPTARG" >&2; exit 2; }
               usage; exit 0 ;;
            h) usage; exit 0 ;;
            \?) fail "Invalid option: $OPTARG" ;;
            :) fail "Option -$OPTARG requires an argument." ;;
        esac
    done
    (( OPTIND > $# )) || { printf 'Unexpected argument: %s\n' "${!OPTIND}" >&2; exit 2; }
}

set_env_vars() {
    log "Setting environment variables..."
    CC="ccache gcc"
    CXX="ccache g++"
    CFLAGS="-O2 -pipe -march=native"
    CXXFLAGS="$CFLAGS"
    CPPFLAGS="-D_FORTIFY_SOURCE=2"
    LDFLAGS="-Wl,-O1,--sort-common,--as-needed,-z,relro,-z,now,-rpath,${INSTALL_DIR}/lib"
    PATH="/usr/lib/ccache:$PATH"
    PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig:/usr/lib/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig"
    PKG_CONFIG_PATH+=":/usr/local/cuda/lib64/pkgconfig:/usr/local/cuda/lib/pkgconfig:/opt/cuda/lib64/pkgconfig:/opt/cuda/lib/pkgconfig"
    PKG_CONFIG_PATH+=":/usr/lib/x86_64-linux-gnu/pkgconfig:/usr/lib/i386-linux-gnu/pkgconfig:/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/lib/aarch64-linux-gnu/pkgconfig"
    export CC CXX CFLAGS CPPFLAGS CXXFLAGS LDFLAGS PKG_CONFIG_PATH PATH
}

check_dependencies() {
    log "Checking dependencies..."
    local pkg_mgr

    if command -v apt-get &>/dev/null; then
        pkg_mgr="apt-get"
    else
        fail "Unsupported package manager. Please install the required dependencies manually."
    fi

    local -a pkgs=() missing_pkgs=()
    pkgs=(
        autoconf autoconf-archive autogen automake binutils build-essential ccache
        curl git guile-3.0-dev libmpfr-dev libreadline-dev
        libtool libtool-bin libgif-dev lzip m4 nasm ninja-build texinfo xz-utils zlib1g-dev yasm
    )
    for pkg in "${pkgs[@]}"; do
        if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
            missing_pkgs+=("$pkg")
        fi
    done

    if [[ ${#missing_pkgs[@]} -ne 0 ]]; then
        warn "The following dependencies are missing: ${missing_pkgs[*]}"
        log "Installing missing dependencies..."
        sudo "$pkg_mgr" update
        sudo "$pkg_mgr" install -y "${missing_pkgs[@]}"
    fi
}

cleanup() {
    local response
    while true; do
        if ! read -r -p "Remove build directory '$CWD'? [y/N] " response; then
            printf '\nBuild files retained at %s\n' "$CWD"
            return 0
        fi
        case "$response" in
            1|y|Y|yes|YES) rm -rf -- "$CWD"; return 0 ;;
            2|n|N|no|NO|"") printf 'Build files retained at %s\n' "$CWD"; return 0 ;;
            *) printf 'Enter y or n.\n' >&2 ;;
        esac
    done
}

build_emacs() {
    if [[ "$EUID" -eq 0 ]]; then
        fail "You must run this script without root or sudo."
    fi

    CWD=$(mktemp -d -- "/tmp/${0##*/}.XXXXXX")
    CCACHE_TEMPDIR="$CWD/ccache-tmp"
    export CCACHE_TEMPDIR

    debug "Build directory: $CWD"
    debug "Install prefix: $INSTALL_DIR"
    debug "Build jobs: $gnu_jobs"
    set_env_vars
    check_dependencies

    if [[ ! -f "$CWD/$ARCHIVE_NAME" ]]; then
        log "Downloading $ARCHIVE_NAME..."
        gnu_curl -Lso "$CWD/$ARCHIVE_NAME" "$ARCHIVE_URL"
    fi

    mkdir -p "$CWD/$ARCHIVE_DIR/build"

    if ! tar -xf "$CWD/$ARCHIVE_NAME" -C "$CWD/$ARCHIVE_DIR" --strip-components 1; then
        fail "Failed to extract: $CWD/$ARCHIVE_NAME"
    fi

    cd "$CWD/$ARCHIVE_DIR/build" || exit 1
    ../configure --prefix="$INSTALL_DIR"

    if ! make "-j$gnu_jobs"; then
        fail "Failed to execute: make -j$gnu_jobs. Line: $LINENO"
    fi

    # A custom prefix can be shared. Track the exact files from a staged install.
    local stage path
    stage="$CWD/stage$INSTALL_DIR"
    make install DESTDIR="$CWD/stage"
    [[ -d $stage/bin ]] || fail "Missing staged Emacs binaries."
    # The Info index belongs to all applications sharing this prefix.
    rm -f -- "$stage/share/info/dir"
    if [[ -e $INSTALL_DIR/.gnu-installer || -L $INSTALL_DIR/.gnu-installer ]]; then
        [[ -f $INSTALL_DIR/.gnu-installer && ! -L $INSTALL_DIR/.gnu-installer &&
           $(head -n 1 "$INSTALL_DIR/.gnu-installer") == build-emacs.sh ]] ||
            fail "Unrelated installation record in $INSTALL_DIR."
        tail -n +2 "$INSTALL_DIR/.gnu-installer" > "$CWD/old-files"
    else
        : > "$CWD/old-files"
    fi
    find "$stage" \( -type f -o -type l \) -printf '%P\n' > "$CWD/new-files"
    if [[ $INSTALL_DIR != "/usr/local/programs/$PROGRAM-$VERSION" && -d $INSTALL_DIR ]]; then
        # Shared prefixes can contain files and directory links owned by other programs.
        find "$stage" -mindepth 1 -type d -printf '%P\n' > "$CWD/directories"
        while IFS= read -r path; do
            [[ ! -L $INSTALL_DIR/$path && ( ! -e $INSTALL_DIR/$path || -d $INSTALL_DIR/$path ) ]] ||
                fail "Refusing to merge into $INSTALL_DIR/$path."
        done < "$CWD/directories"
        grep -Fxv -f "$CWD/old-files" "$CWD/new-files" > "$CWD/untracked" || [[ $? == 1 ]]
        while IFS= read -r path; do
            [[ ! -e $INSTALL_DIR/$path && ! -L $INSTALL_DIR/$path ]] ||
                fail "Refusing to replace untracked file $INSTALL_DIR/$path."
        done < "$CWD/untracked"
    fi
    sudo mkdir -p -- "$INSTALL_DIR"
    sudo cp -dR --remove-destination -- "$stage/." "$INSTALL_DIR/"
    {
        printf '%s\n' build-emacs.sh
        sort -u "$CWD/old-files" "$CWD/new-files"
    } > "$CWD/installer-record"
    sudo install -m 0644 "$CWD/installer-record" "$INSTALL_DIR/.gnu-installer"

    log "$PROGRAM $VERSION has been installed to $INSTALL_DIR"
}

link_binaries() {
    local file target old prior record
    local -a updates=()
    log "Linking $PROGRAM binaries to /usr/local/bin..."
    for file in "$CWD/stage$INSTALL_DIR/bin/"*; do
        file="$INSTALL_DIR/bin/${file##*/}"
        [[ -e "$file" || -L "$file" ]] || continue
        target="/usr/local/bin/${file##*/}"
        [[ $file != "$target" ]] || continue
        if [[ -L $target ]]; then
            old=$(readlink -- "$target")
            [[ $old != "$file" ]] || continue
            prior=${old%/bin/*}
            [[ $old == /* && $old == "$prior/bin/${file##*/}" ]] ||
                fail "Unrelated link at $target points to $old."
            if [[ ! $prior =~ ^/usr/local/programs/emacs-([0-9]+(\.[0-9]+)*|latest)$ ]]; then
                record="$prior/.gnu-installer"
                if [[ ! -f $record || -L $record || $(head -n 1 -- "$record") != build-emacs.sh ]] ||
                    ! grep -Fxq -- "bin/${file##*/}" "$record"; then
                    fail "Unrelated link at $target points to $old."
                fi
            fi
        elif [[ -e $target ]]; then
            fail "Refusing to replace $target."
        fi
        updates+=("$file")
    done
    for file in "${updates[@]}"; do
        sudo ln -sfnT -- "$file" "/usr/local/bin/${file##*/}"
    done
}

parse_arguments "$@"
[[ "$VERSION" =~ ^[0-9]+(\.[0-9]+)+$ ]] || fail "Invalid Emacs version: $VERSION"
INSTALL_DIR="${INSTALL_DIR:-/usr/local/programs/$PROGRAM-$VERSION}"
[[ $INSTALL_DIR == /* ]] || fail "Prefix must be an absolute path."
INSTALL_DIR=$(realpath -m -- "$INSTALL_DIR")
[[ "$INSTALL_DIR" != / ]] || fail "Prefix must be an absolute directory other than /."
ARCHIVE_DIR="$PROGRAM-$VERSION"
ARCHIVE_URL="https://ftp.gnu.org/gnu/$PROGRAM/$ARCHIVE_DIR.tar.xz"
ARCHIVE_NAME="$ARCHIVE_DIR.tar.xz"
gnu_jobs="${JOBS:-$(nproc)}"
[[ "$gnu_jobs" =~ ^[1-9][0-9]*$ ]] || { printf 'JOBS must be a positive integer.\n' >&2; exit 1; }

build_emacs
link_binaries

if [[ $INSTALL_DIR == "/usr/local/programs/emacs-$VERSION" ]]; then
    "$INSTALL_DIR/bin/emacs" --version >/dev/null || fail "Installed emacs failed its version check. Keeping existing releases."
    remove_installs "$VERSION"
fi
log "Installation completed successfully."

cleanup

log "Make sure to star this repository to show your support!"
log "https://github.com/slyfox1186/script-repo"
