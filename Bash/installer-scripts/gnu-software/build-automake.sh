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
${heading}GNU AUTOMAKE INSTALLER${reset}
  ${heading}Usage${reset}  ${command}./build-automake.sh${reset} [OPTIONS]

${heading}OPTIONS${reset}
  ${command}-p, --prefix${reset} ${value}DIR${reset}   Set the parent of the automake directory.
  ${command}-v, --verbose${reset}      Show build progress.
      ${command}--remove${reset}       Remove installed releases and links after confirmation.
  ${command}-h, --help${reset}         Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}CHROME_UA_PLATFORM=linux${reset}  Use Linux Chrome. ${value}CHROME_UA_TTL=0${reset} refreshes now.

${heading}EXAMPLES${reset}
  ${command}./build-automake.sh${reset}                Install Automake 1.16.5.
  ${command}./build-automake.sh --prefix /opt${reset}  Install under /opt/automake.

Run as root or with sudo.
Default install path   ${value}/usr/local/programs/automake${reset}
EOF
}

# Only dedicated release directories may be removed as a unit.
remove_installs() {
    local base dir entry answer folder link dest
    local -a roots=() admin=() links=() destinations=()
    base=/usr/local/programs
    while (( $# )); do
        case $1 in
            --remove) shift ;;
            -h|--help) usage; return 0 ;;
            -p|--prefix)
                [[ ${2:-} == /* && $2 != / ]] || { printf 'Use an absolute prefix other than /.\n' >&2; return 2; }
                base=$(realpath -m -- "$2")
                [[ $base != / ]] || return 2
                shift 2 ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    dir="$base/automake"
    if [[ -d $dir && ! -L $dir && ! -L $dir/.gnu-installer ]] &&
       { [[ -f $dir/.gnu-installer && $(<"$dir/.gnu-installer") == build-automake.sh ]] ||
         [[ ! -e $dir/.gnu-installer && -x $dir/bin/automake ]]; }; then
        roots+=("$dir")
    fi
    for folder in "$base/bin" "$base/share/aclocal"; do
        [[ -d $folder ]] || continue
        while IFS= read -r -d '' link && IFS= read -r -d '' dest; do
            [[ ${link##*/} == "${dest##*/}" ]] || continue
            [[ $dest == "$dir/${link#"$base"/}" ]] || continue
            [[ ! -L $dir && ( ! -e $dir || ${#roots[@]} -gt 0 ) ]] || continue
            links+=("$link")
            destinations+=("$dest")
        done < <(find -H "$folder" -maxdepth 1 -type l -printf '%p\0%l\0')
    done
    if (( ${#roots[@]} == 0 && ${#links[@]} == 0 )); then
        printf 'No matching installation found.\n'
        return 0
    fi
    printf 'Remove these installations and their links?\n'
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

# Build GNU Automake - v1.1 - 03.08.24
# GitHub: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/gnu-software/build-automake.sh

set -Ee -o pipefail

program_name=automake
program_version="1.16.5"
archive_url="https://ftp.gnu.org/gnu/automake/$program_name-$program_version.tar.xz"
install_prefix="/usr/local/programs"
verbose=0

parse_args() {
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            -p|--prefix)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { printf 'Option %s requires a value.\n' "$1" >&2; exit 1; }
                install_prefix="$2"
                shift 2
                ;;
            -v|--verbose)
                verbose=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                fail "Unknown option: $1. Use -h or --help for usage information."
                ;;
        esac
    done
}

log_msg() {
    if [[ "$verbose" -eq 1 ]]; then
        echo "$1"
    fi
}

fail() {
    echo "$1"
    echo "To report a bug create an issue at: https://github.com/slyfox1186/script-repo/issues"
    exit 1
}

install_deps() {
    log_msg "Installing dependencies..."
    if command -v apt-get >/dev/null 2>&1; then
        sudo apt-get update
        sudo apt-get install -y --no-install-recommends autoconf autoconf-archive autogen automake autopoint autotools-dev binutils bison build-essential bzip2 ccache curl libc6-dev libpth-dev libtool libtool-bin lzip lzma-dev m4 nasm texinfo zlib1g-dev yasm
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y autoconf autoconf-archive autogen automake autopoint autotools-dev binutils bison bzip2 ccache curl gcc gcc-c++ kernel-devel libpth-devel libtool libtool-ltdl-devel lzip lzma-devel m4 make nasm perl-Thread-Queue tar texinfo xz yasm zlib-devel
    elif command -v pacman >/dev/null 2>&1; then
        pacman -S --noconfirm --needed autoconf autoconf-archive autogen automake gettext binutils bison bzip2 ccache curl gcc libtool m4 make nasm texinfo xz yasm zlib
    else
        fail "Unsupported package manager. Please install the required dependencies manually."
    fi
}

set_env_vars() {
    log_msg "Setting environment variables..."
    CC="gcc"
    CXX="g++"
    CFLAGS="-O2 -pipe -march=native"
    CXXFLAGS="$CFLAGS"
    CPPFLAGS="-I$install_prefix/include -I$install_prefix/include/$(gcc -dumpmachine) -D_FORTIFY_SOURCE=2"
    LDFLAGS="-L$install_prefix/lib64 -L$install_prefix/lib -L$install_prefix/lib/$(gcc -dumpmachine) -Wl,-O1,--sort-common,--as-needed,-z,relro,-z,now,-rpath,$install_prefix/$program_name/lib"
    PATH="/usr/lib/ccache:$PATH"
    PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig:/usr/lib/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig"
    PKG_CONFIG_PATH+=":/usr/local/cuda/lib64/pkgconfig:/usr/local/cuda/lib/pkgconfig:/opt/cuda/lib64/pkgconfig:/opt/cuda/lib/pkgconfig"
    PKG_CONFIG_PATH+=":/usr/lib/x86_64-linux-gnu/pkgconfig:/usr/lib/i386-linux-gnu/pkgconfig:/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/lib/aarch64-linux-gnu/pkgconfig"
    export CC CFLAGS CPPFLAGS CXX CXXFLAGS LDFLAGS PATH PKG_CONFIG_PATH
}

download_archive() {
    log_msg "Downloading archive..."
    archive_name="$program_name-$program_version.tar.xz"
    if [[ ! -f "$build_dir/$archive_name" ]]; then
        gnu_curl -fsSL "$archive_url" -o "$build_dir/$archive_name"
    fi
}

extract_archive() {
    log_msg "Extracting archive..."
    tar -xf "$build_dir/$archive_name" -C "$build_dir" --strip-components 1
}

configure_build() {
    log_msg "Configuring build..."
    cd "$build_dir"

    mkdir -p build
    cd build || exit 1
    ../configure --prefix="$install_prefix/$program_name" \
                 --build="$(gcc -dumpmachine)" \
                 --host="$(gcc -dumpmachine)" \
                 --enable-silent-rules
}

compile_build() {
    log_msg "Compiling..."
    make "-j$gnu_jobs"
}

install_build() {
    log_msg "Installing..."
    make install
    printf '%s\n' 'build-automake.sh' > "$build_dir/installer-record"
    install -m 0644 "$build_dir/installer-record" "$install_prefix/$program_name/.gnu-installer"
}

create_symlinks() {
    local file target
    log_msg "Creating symlinks..."
    mkdir -p "$install_prefix/bin"
    for file in "$install_prefix/$program_name/bin/"*; do
        [[ -e "$file" || -L "$file" ]] || continue
        target="$install_prefix/bin/${file##*/}"
        [[ ! -e $target || -L $target ]] || fail "Refusing to replace $target."
        ln -sfnT -- "$file" "$target"
    done
}

copy_m4_files() {
    log_msg "Copying M4 files..."
    mkdir -p "$install_prefix/share/aclocal"
    local file target
    mkdir -p "$install_prefix/automake/share/aclocal"
    for file in /usr/share/aclocal/*.m4; do
        [[ -f $file ]] || continue
        target="$install_prefix/share/aclocal/${file##*/}"
        [[ ! -e $target && ! -L $target ]] || continue
        cp -- "$file" "$install_prefix/automake/share/aclocal/"
        ln -sT -- "$install_prefix/automake/share/aclocal/${file##*/}" "$target"
    done
}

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
    [[ $install_prefix == /* ]] || fail "Prefix must be an absolute path."
    install_prefix=$(realpath -m -- "$install_prefix")
    [[ $install_prefix != / ]] || fail "Do not use / as the prefix."

    if [[ "$EUID" -ne 0 ]]; then
        fail "You must run this script with root or sudo."
    fi

    build_dir=$(mktemp -d -- "/tmp/${0##*/}.XXXXXX")
    CCACHE_TEMPDIR="$build_dir/ccache-tmp"
    export CCACHE_TEMPDIR

    install_deps
    set_env_vars
    download_archive
    extract_archive
    configure_build
    compile_build
    install_build
    create_symlinks
    copy_m4_files
    cleanup

    log_msg "Build completed successfully!"
    log_msg "Make sure to star this repository to show your support!"
    log_msg "https://github.com/slyfox1186/script-repo"
}

main "$@"
