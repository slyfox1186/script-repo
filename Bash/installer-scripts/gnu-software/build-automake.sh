#!/usr/bin/env bash

script_ver="1.5"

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
${heading}GNU AUTOMAKE INSTALLER${reset} v${script_ver}
  ${heading}Usage${reset}  ${command}./build-automake.sh${reset} [OPTIONS]

${heading}OPTIONS${reset}
  ${command}-p, --prefix${reset} ${value}DIR${reset}   Set the parent of the automake directory.
  ${command}-v, --verbose${reset}      Show build progress.
      ${command}--remove${reset}       Remove installed releases and links after confirmation.
  ${command}-h, --help${reset}         Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}--linux${reset}  Use Linux Chrome. ${value}--refresh-ua${reset} forces a fresh lookup.

${heading}EXAMPLES${reset}
  ${command}./build-automake.sh${reset}                Install Automake 1.16.5.
  ${command}./build-automake.sh --prefix /opt${reset}  Install under /opt/automake.

Run as a normal user. The installer uses sudo when needed.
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
    if (( EUID != 0 )) && [[ ! -w $base ]]; then admin=(sudo); fi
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

# Build GNU Automake - v1.5 - 12.15.26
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
    local pkg
    local -a packages=() missing=()
    if command -v apt >/dev/null 2>&1; then
        packages=(autoconf autoconf-archive autogen automake autopoint autotools-dev binutils bison build-essential bzip2 ccache curl libc6-dev libtool libtool-bin lzip xz-utils m4 nasm texinfo zlib1g-dev yasm)
        for pkg in "${packages[@]}"; do
            if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
                missing+=("$pkg")
            fi
        done
        (( ${#missing[@]} )) || return 0
        sudo apt update
        sudo apt install -y --no-install-recommends "${missing[@]}"
    elif command -v dnf >/dev/null 2>&1; then
        sudo dnf install -y autoconf autoconf-archive autogen automake autopoint autotools-dev binutils bison bzip2 ccache curl gcc gcc-c++ kernel-devel libpth-devel libtool libtool-ltdl-devel lzip lzma-devel m4 make nasm perl-Thread-Queue tar texinfo xz yasm zlib-devel
    elif command -v pacman >/dev/null 2>&1; then
        sudo pacman -S --noconfirm --needed autoconf autoconf-archive autogen automake gettext binutils bison bzip2 ccache curl gcc libtool m4 make nasm texinfo xz yasm zlib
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
    "${admin[@]}" make install
    printf '%s\n' 'build-automake.sh' > "$build_dir/installer-record"
    "${admin[@]}" install -m 0644 "$build_dir/installer-record" "$install_prefix/$program_name/.gnu-installer"
}

create_symlinks() {
    local file target
    local -a updates=()
    log_msg "Creating symlinks..."
    "${admin[@]}" mkdir -p "$install_prefix/bin"
    for file in "$install_prefix/$program_name/bin/"*; do
        [[ -e "$file" || -L "$file" ]] || continue
        target="$install_prefix/bin/${file##*/}"
        if [[ -L $target && $(readlink -- "$target") == "$file" ]]; then
            continue
        fi
        [[ ! -e $target && ! -L $target ]] || fail "Refusing to replace $target."
        updates+=("$file")
    done
    for file in "${updates[@]}"; do
        "${admin[@]}" ln -sT -- "$file" "$install_prefix/bin/${file##*/}"
    done
}

copy_m4_files() {
    log_msg "Copying M4 files..."
    "${admin[@]}" mkdir -p "$install_prefix/share/aclocal"
    local file target
    local -a sources=() copies=()
    "${admin[@]}" mkdir -p "$install_prefix/automake/share/aclocal"
    for file in /usr/share/aclocal/*.m4; do
        [[ -f $file ]] || continue
        target="$install_prefix/share/aclocal/${file##*/}"
        [[ ! -e $target && ! -L $target ]] || continue
        sources+=("$file")
        copies+=("$install_prefix/automake/share/aclocal/${file##*/}")
    done
    if (( ${#sources[@]} )); then
        "${admin[@]}" cp -t "$install_prefix/automake/share/aclocal" -- "${sources[@]}"
        "${admin[@]}" ln -s -t "$install_prefix/share/aclocal" -- "${copies[@]}"
    fi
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
    local probe
    local -a admin=()
    parse_args "$@"
    [[ $install_prefix == /* ]] || fail "Prefix must be an absolute path."
    install_prefix=$(realpath -m -- "$install_prefix")
    [[ $install_prefix != / ]] || fail "Do not use / as the prefix."

    (( EUID != 0 )) || fail "You must run this script without root or sudo."
    probe="$install_prefix"
    while [[ ! -e $probe ]]; do
        probe=$(dirname -- "$probe")
    done
    if [[ ! -w $probe ]]; then admin=(sudo); fi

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
