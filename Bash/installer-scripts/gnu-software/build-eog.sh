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
${heading}EYE OF GNOME INSTALLER${reset}
  ${heading}Usage${reset}  ${command}./build-eog.sh${reset} [OPTIONS]

${heading}OPTIONS${reset}
  ${command}-v, --version${reset}      Print the installer version and exit.
  ${command}-c, --clean${reset}        Remove build files without prompting.
  ${command}-d, --debug${reset}        Trace shell commands.
      ${command}--remove${reset}       Remove installed releases and links after confirmation.
  ${command}-h, --help${reset}         Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}CHROME_UA_PLATFORM=linux${reset}  Use Linux Chrome. ${value}CHROME_UA_TTL=0${reset} refreshes now.

${heading}EXAMPLES${reset}
  ${command}./build-eog.sh${reset}          Install eog-44.3.
  ${command}./build-eog.sh --clean${reset}  Clean up after installation.

Run as a normal user. The installer uses sudo when needed.
Install path   ${value}/usr/local/programs/eog-44.3${reset}
EOF
}

# Only dedicated release directories may be removed as a unit.
remove_installs() {
    local base pkg dir entry answer folder link dest name orphan
    local -a roots=() admin=() links=() destinations=()
    base=/usr/local/programs
    while (( $# )); do
        case $1 in
            --remove) shift ;;
            -h|--help) usage; return 0 ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    pkg="eog"
    for dir in "$base/$pkg-"*; do
        [[ -d $dir && ! -L $dir ]] || continue
        entry="$dir/.gnu-installer"
        [[ ${dir#"$base/$pkg-"} =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]] || continue
        if [[ -e $entry || -L $entry ]]; then
            [[ -f $entry && ! -L $entry && $(head -n 1 -- "$entry") == build-eog.sh ]] || continue
        fi
        roots+=("$dir")
    done
    folder=/usr/local/bin
    if [[ -d $folder ]]; then
        while IFS= read -r -d '' link && IFS= read -r -d '' dest; do
            [[ ${link##*/} == "${dest##*/}" ]] || continue
            [[ $dest == "$base/"* && $dest != */../* && $dest != */.. ]] || continue
            name=${dest#"$base/"}
            name=${name%%/*}
            orphan="$base/$name"
            [[ $dest == "$orphan/${link#/usr/local/}" ]] || continue
            if [[ ! -e $orphan && ! -L $orphan ]]; then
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

##  GitHub Script: https://github.com/slyfox1186/script-repo/edit/main/Bash/installer-scripts/gnu-software/build-eog
##  Purpose: build gnu eye of gnome (aka eog)
##  Updated: 08.31.23
##  Script version: 2.0

# Define color variables
RED='\033[0;31m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
NC='\033[0m'

# Define global variables
script_ver=2.0
archive_dir=eog
archive_url="https://download.gnome.org/sources/eog/44/eog-44.3.tar.xz"
install_dir="/usr/local/programs/$archive_dir-44.3"
log_file=/dev/null

# Function to log messages
log() {
    local message timestamp
    message="$1"
    timestamp=$(date +'%m.%d.%Y %I:%M:%S %p')
    echo -e "${BLUE}[$timestamp]${NC} $message" | tee -a "$log_file"
}

# Function to log warning messages
warn() {
    local message timestamp
    message="$1"
    timestamp=$(date +'%m.%d.%Y %I:%M:%S %p')
    echo -e "${YELLOW}[$timestamp] WARNING:${NC} $message" | tee -a "$log_file"
}

# Function to log error messages and exit
fail() {
    local message timestamp
    message="$1"
    timestamp=$(date +'%m.%d.%Y %I:%M:%S %p')
    echo -e "${RED}[$timestamp] ERROR:${NC} $message" | tee -a "$log_file"
    echo -e "${RED}To report a bug, create an issue at:${NC} https://github.com/slyfox1186/script-repo/issues"
    exit 1
}

# Function to perform cleanup
cleanup() {
    rm -rf -- "$cwd"
}

# Function to check and install dependencies
check_dependencies() {
    local pkg
    local -a pkgs=() missing_pkgs=()
    log "Checking dependencies..."

    pkgs=(autoconf autoconf-archive autogen automake binutils build-essential ccache clang
                cmake curl git libgnome-desktop-3-dev libexempi-dev libportal-dev libportal-gtk3-dev
                libportal-gtk4-dev libgnome-desktop-4-dev libhandy-1-dev libpeas-dev libtool libtool-bin m4 meson nasm ninja-build python3 yasm itstool)

    for pkg in "${pkgs[@]}"; do
        if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
            missing_pkgs+=("$pkg")
        fi
    done

    if [ "${#missing_pkgs[@]}" -gt 0 ]; then
        warn "The following dependencies are missing: ${missing_pkgs[*]}"
        log "Installing missing dependencies..."
        sudo apt-get update
        sudo apt-get install -y "${missing_pkgs[@]}"
        log "Dependencies installed successfully."
    else
        log "All dependencies are already installed."
    fi
}

# Parse command-line arguments
while [[ $# -gt 0 ]]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        -v|--version)
            echo "Script version: $script_ver"
            exit 0
            ;;
        -c|--clean)
            cleanup_files=true
            ;;
        -d|--debug)
            set -x
            ;;
        *)
            warn "Unknown option: $1"
            usage
            exit 1
            ;;
    esac
    shift
done

# Check if script is run with root/sudo
if [ "$EUID" -eq 0 ]; then
    fail "You must run this script WITHOUT root/sudo."
fi

# Create output directory
cwd=$(mktemp -d -- "/tmp/${0##*/}.XXXXXX")
CCACHE_TEMPDIR="$cwd/ccache-tmp"
export CCACHE_TEMPDIR
log_file="$cwd/build.log"
log "Creating output directory..."

# Set compiler optimization flags
CC="gcc"
CXX="g++"
CFLAGS="-O2 -pipe -march=native"
CXXFLAGS="$CFLAGS"
export CC CXX CFLAGS CXXFLAGS

# Set the PATH variable
PATH="/usr/lib/ccache:$PATH"
PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig:/usr/lib/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig"
PKG_CONFIG_PATH+=":/usr/local/cuda/lib64/pkgconfig:/usr/local/cuda/lib/pkgconfig:/opt/cuda/lib64/pkgconfig:/opt/cuda/lib/pkgconfig"
PKG_CONFIG_PATH+=":/usr/lib/x86_64-linux-gnu/pkgconfig:/usr/lib/i386-linux-gnu/pkgconfig:/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/lib/aarch64-linux-gnu/pkgconfig"
export PKG_CONFIG_PATH PATH

# Set the LIBRARY_PATH_PKG variable
LIBRARY_PATH="/usr/lib/x86_64-linux-gnu:$LIBRARY_PATH"
export LIBRARY_PATH

# Check and install dependencies
check_dependencies

# Download the archive file
log "Downloading archive file..."
archive_name=$(basename "$archive_url")
gnu_curl -Lso "$cwd/$archive_name" "$archive_url"

# Extract archive files
log "Extracting archive files..."
mkdir -p "$cwd/$archive_dir/build"
tar -xf "$cwd/$archive_name" -C "$cwd/$archive_dir" --strip-components 1 || fail "Failed to extract: $cwd/$archive_name"

# Build program from source
log "Building program from source..."
cd "$cwd/$archive_dir" || fail "Failed to change directory to $cwd/$archive_dir"
meson setup build --prefix="$install_dir" --buildtype=release --default-library=static --strip
ninja "-j$gnu_jobs" -C build || fail "Failed to execute: ninja -j$gnu_jobs -C build"
DESTDIR="$cwd/stage" ninja "-j$gnu_jobs" -C build install || fail "Failed to stage Eye of GNOME."
[[ -d $cwd/stage$install_dir/bin ]] || fail "The staged Eye of GNOME binaries are missing."
sudo mkdir -p -- "$install_dir"
sudo cp -a --no-preserve=ownership -- "$cwd/stage$install_dir/." "$install_dir/"
printf '%s\n' 'build-eog.sh' > "$cwd/installer-record"
sudo install -m 0644 "$cwd/installer-record" "$install_dir/.gnu-installer"

# Create soft links
log "Creating soft links..."
for file in "$install_dir"/bin/*; do
    [[ -e "$file" || -L "$file" ]] || continue
    target="/usr/local/bin/${file##*/}"
    [[ ! -e $target || -L $target ]] || fail "Refusing to replace $target."
    sudo ln -sfnT -- "$file" "$target" || fail "Could not link $target."
done

log "Build and installation completed successfully!"

# Prompt user to clean up files
if [[ ${cleanup_files:-false} == true ]]; then
    choice=y
else
    read -rp "Do you want to clean up the build files? [y/N]: " choice || choice=n
fi
case "$choice" in
    y|Y)
        cleanup
        log_file=/dev/null
        ;;
    *)
        log "Skipping cleanup."
        ;;
esac

log "Script execution completed."
