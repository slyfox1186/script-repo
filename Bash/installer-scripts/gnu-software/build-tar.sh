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

gnu_wget() {
    local agent
    agent=$(chrome_user_agent "${ua_options[@]}") || return 1
    command wget --timeout=30 --tries=3 --https-only \
        --user-agent="$agent" "$@"
}

print_usage() {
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
${heading}GNU TAR INSTALLER${reset} v2.7
  ${heading}Usage${reset}  ${command}./build-tar.sh${reset} [OPTIONS]

${heading}OPTIONS${reset}
  ${command}-v, --version${reset} ${value}VERSION${reset}  Build a specific release.
  ${command}-l, --list${reset}             List releases available as .tar.xz.
  ${command}-c, --compiler${reset} ${value}NAME${reset}    Choose gcc or clang. The default is gcc.
      ${command}--remove${reset}           Remove releases and their links after confirmation.
  ${command}-h, --help${reset}             Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}--linux${reset}  Use Linux Chrome. ${value}--refresh-ua${reset} forces a fresh lookup.

${heading}EXAMPLES${reset}
  ${command}./build-tar.sh${reset}                   Install the newest release.
  ${command}./build-tar.sh --list${reset}            Show available versions.
  ${command}./build-tar.sh --compiler clang${reset}  Build with Clang.

Older and newer releases are listed separately. Enter keeps them.
Run as a normal user. The installer uses sudo when needed.
Install path   ${value}/usr/local/programs/tar-VERSION${reset}
Use --version with --remove to select just one release.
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
    local base pkg dir entry answer version folder link dest name orphan config line changed refresh current candidate owner group order
    local -a roots=() admin=() links=() destinations=() lines=()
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
            --remove|-u|--uninstall) shift ;;
            -h|--help) print_usage; return 0 ;;
            -v|--version)
                [[ ${2:-} =~ ^[0-9]+(\.[0-9]+)+$ ]] || { printf 'Invalid release number.\n' >&2; return 2; }
                version=$2
                shift 2 ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    pkg="tar"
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
            [[ $owner == build-tar.sh || ( -n $current && $owner == "build-all-gnu.sh" ) ]] || continue
        elif [[ -n $current && ! -f "$dir/bin/tar" ]]; then
            continue
        fi
        roots+=("$dir")
    done
    if [[ -n $current && ${#roots[@]} -eq 0 ]]; then return 0; fi
    for folder in "/usr/local/bin" "/usr/local/include" "/usr/local/lib/pkgconfig"; do
        [[ -d $folder ]] || continue
        while IFS= read -r -d '' link && IFS= read -r -d '' dest; do
            [[ ${link##*/} == "${dest##*/}" ]] || continue
            [[ $dest == "$base/"* && $dest != */../* && $dest != */.. ]] || continue
            name=${dest#"$base/"}
            name=${name%%/*}
            orphan="$base/$name"
            [[ $dest == "$orphan/${link#/usr/local/}" ]] || continue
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
    done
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
    refresh=false
    for dir in "${roots[@]}"; do
        for config in /etc/ld.so.conf.d/custom_libs.conf "/etc/ld.so.conf.d/custom_tar.conf"; do
            if [[ -f $config && ! -L $config ]]; then
                changed=false
                lines=()
                while IFS= read -r line || [[ -n $line ]]; do
                    if [[ $line == "$dir/lib" || $line == "$dir/lib64" || $line == "$dir/lib/"* ]]; then
                        changed=true
                    else
                        lines+=("$line")
                    fi
                done < "$config"
                if [[ $changed == true ]]; then
                    if (( ${#lines[@]} )); then
                        printf '%s\n' "${lines[@]}" | "${admin[@]}" tee "$config" >/dev/null
                    else
                        "${admin[@]}" unlink -- "$config"
                    fi
                    refresh=true
                fi
            fi
        done
        "${admin[@]}" rm -rf -- "$dir"
        printf 'Removed %s\n' "$dir"
    done
    if [[ $refresh == true ]]; then "${admin[@]}" ldconfig; fi
}

for option in "$@"; do
    case $option in
        --remove|-u|--uninstall) trap - ERR; remove_installs "" "$@"; exit 0 ;;
    esac
done

case ${1:-} in
    -h|--help) print_usage; exit 0 ;;
esac

gnu_jobs="${JOBS:-$(nproc)}"
[[ "$gnu_jobs" =~ ^[1-9][0-9]*$ ]] || { printf 'JOBS must be a positive integer.\n' >&2; exit 1; }

# Github: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/gnu-software/build-tar.sh
# Purpose: build gnu tar
# Updated: 12.15.26
# Script version: 2.7

CYAN='\033[0;36m'
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
NC='\033[0m'

# Set the variables
prog_name="tar"
version=""
install_dir="/usr/local/programs"
compiler="gcc"

# Enhanced logging and error handling
log() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

fail() {
    echo -e "${RED}[ERROR]${NC} $1"
    echo -e "To report a bug, create an issue at: https://github.com/slyfox1186/script-repo/issues"
    exit 1
}

exit_function() {
    echo
    log "The script has completed"
    log "${GREEN}Make sure to ${YELLOW}star ${GREEN}this repository to show your support!${NC}"
    log "${CYAN}https://github.com/slyfox1186/script-repo${NC}"
    exit 0
}

cleanup() {
    rm -rf -- "$cwd"
}

required_packages() {
    local -a missing_pkgs=() pkgs=()
    local pkg
    pkgs=(
        autoconf automake build-essential gettext libacl1-dev
        libattr1-dev libbz2-dev libintl-perl liblzma-dev libtool
        lzip lzop patch libzstd-dev xz-utils zlib1g-dev
    )

    for pkg in "${pkgs[@]}"; do
        if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
            missing_pkgs+=("$pkg")
        fi
    done

    if [[ "${#missing_pkgs[@]}" -gt 0 ]]; then
        sudo apt update
        sudo apt install "${missing_pkgs[@]}"
    fi
}

set_compiler_flags() {
    CC="$compiler"
    case "$compiler" in
        gcc) CXX="g++" ;;
        clang) CXX="clang++" ;;
        *) fail "Unsupported compiler: $compiler. Choose gcc or clang." ;;
    esac
    CFLAGS="-O2 -pipe -march=native"
    CXXFLAGS="$CFLAGS"
    LDFLAGS="-Wl,-rpath,$install_dir/$archive_name/lib"
    PATH="/usr/lib/ccache:$PATH"
    PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig:/usr/lib/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig"
    PKG_CONFIG_PATH+=":/usr/local/cuda/lib64/pkgconfig:/usr/local/cuda/lib/pkgconfig:/opt/cuda/lib64/pkgconfig:/opt/cuda/lib/pkgconfig"
    PKG_CONFIG_PATH+=":/usr/lib/x86_64-linux-gnu/pkgconfig:/usr/lib/i386-linux-gnu/pkgconfig:/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/lib/aarch64-linux-gnu/pkgconfig"
    export CC CXX CFLAGS CXXFLAGS LDFLAGS PKG_CONFIG_PATH PATH
}

download_archive() {
    gnu_wget --show-progress -cqO "$cwd/$tar_file" "$archive_url" || fail "Failed to download archive with WGET. Line: $LINENO"
}

extract_archive() {
    tar -Jxf "$cwd/$tar_file" -C "$cwd/$archive_name" --strip-components 1 || fail "Failed to extract: $cwd/$tar_file"
}

apply_tar_libiconv_fix() {
    [[ "$version" == "1.35" ]] || return 0
    local source_dir makefile_am makefile_in
    source_dir="$1"
    makefile_am="$source_dir/src/Makefile.am"
    makefile_in="$source_dir/src/Makefile.in"
    [[ -f "$makefile_am" && -f "$makefile_in" ]] || fail "The tar build makefiles are missing."

    if grep -Fq "\$(LIBINTL) \$(LIBICONV)" "$makefile_am" &&
       grep -Fq "\$(LIBINTL) \$(LIBICONV)" "$makefile_in"; then
        return 0
    fi

    # Backport GNU tar 8632df398b2f548465ebe68b8f494c0d6f8d913d.
    patch -d "$source_dir" -p1 <<'PATCH' || fail "Failed to apply the upstream libiconv link fix. Line: $LINENO"
--- a/src/Makefile.am
+++ b/src/Makefile.am
@@ -55 +55,2 @@
- $(LIB_SELINUX) $(LIB_SETLOCALE_NULL)
+ $(LIB_SELINUX) $(LIB_SETLOCALE_NULL) \
+ $(LIBINTL) $(LIBICONV)
--- a/src/Makefile.in
+++ b/src/Makefile.in
@@ -1796 +1796,2 @@
- $(LIB_SELINUX) $(LIB_SETLOCALE_NULL)
+ $(LIB_SELINUX) $(LIB_SETLOCALE_NULL) \
+ $(LIBINTL) $(LIBICONV)
PATCH

    grep -Fq "\$(LIBINTL) \$(LIBICONV)" "$makefile_am" || fail "The upstream libiconv fix was not applied to Makefile.am."
    grep -Fq "\$(LIBINTL) \$(LIBICONV)" "$makefile_in" || fail "The upstream libiconv fix was not applied to Makefile.in."
}

configure_build() {
    cd "$cwd/$archive_name" || fail "Failed to cd into $cwd/$archive_name. Line: $LINENO"

    cd build || exit 1
    ../configure --prefix="$install_dir/$archive_name" --disable-nls --disable-gcc-warnings --with-bzip2="$(type -P bzip2)" \
                 --with-lzip="$(type -P lzip)" --with-lzma="$(type -P lzma)" --with-xz="$(type -P xz)" \
                 --with-zstd="$(type -P zstd)" --with-lzop="$(type -P lzop)" --with-gzip="$(type -P gzip)" \
                 --with-libiconv-prefix=/usr --with-libintl-prefix=/usr || fail "Failed to execute: configure. Line: $LINENO"
}

compile_build() {
    make "-j$gnu_jobs" || fail "Failed to execute: make build. Line: $LINENO"
}

install_build() {
    sudo make install || fail "Failed to execute: make install. Line: $LINENO"
    printf '%s\n' 'build-tar.sh' > "$cwd/installer-record"
    sudo install -m 0644 "$cwd/installer-record" "$install_dir/$archive_name/.gnu-installer"
}

ld_linker_path() {
    echo "$install_dir/$archive_name/lib" | sudo tee "/etc/ld.so.conf.d/custom_$prog_name.conf" >/dev/null
    sudo ldconfig
}

create_soft_links() {
    local prefix file relative target old prior
    local -a updates=()
    prefix=$1

    # Check the entire release before switching the first link.
    for file in "$prefix"/bin/* "$prefix"/lib/pkgconfig/*.pc "$prefix"/include/*; do
        [[ -e $file || -L $file ]] || continue
        relative=${file#"$prefix"/}
        target="/usr/local/$relative"
        if [[ -L $target ]]; then
            old=$(readlink -- "$target")
            [[ $old != "$file" ]] || continue
            prior=${old%/"$relative"}
            [[ $old == "$prior/$relative" && ${prior%-*} == "${prefix%-*}" &&
               ${prior##*-} =~ ^(v?[0-9]+(\.[0-9]+)*|latest)$ ]] \
                || fail "Unrelated link at $target points to $old."
        elif [[ -e $target ]]; then
            fail "Refusing to replace $target."
        fi
        updates+=("$relative")
    done

    for relative in "${updates[@]}"; do
        target="/usr/local/$relative"
        [[ -d ${target%/*} ]] || sudo mkdir -p -- "${target%/*}"
        sudo ln -sfnT -- "$prefix/$relative" "$target"
    done
}

available_versions() {
    gnu_curl -fsS "https://ftp.gnu.org/gnu/$prog_name/" \
        | grep -oP 'href="tar-\K[0-9]+(\.[0-9]+)+(?=\.tar\.xz")' | sort -ruV
}

list_versions() {
    log "Available versions of $prog_name:"
    echo
    available_versions
}

main_menu() {
    # Parse command-line arguments
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -v|--version)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { printf 'Option %s requires a value.\n' "$1" >&2; exit 1; }
                version="$2"
                shift 2
                ;;
            -l|--list)
                list_versions
                exit 0
                ;;
            -c|--compiler)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || { printf 'Option %s requires a value.\n' "$1" >&2; exit 1; }
                compiler="$2"
                shift 2
                ;;
            -h|--help)
                print_usage
                exit 0
                ;;
            *)
                fail "Invalid option: $1"
                ;;
        esac
    done

    [[ "$compiler" == gcc || "$compiler" == clang ]] || fail "Unsupported compiler: $compiler. Choose gcc or clang."

    if [[ -z "$version" ]]; then
        version=$(available_versions | sed -n '1p')
        log "No version specified, using default version: $version"
    fi

    [[ "$version" =~ ^[0-9]+(\.[0-9]+)+$ ]] || fail "Invalid version: $version"
    archive_name="$prog_name-$version"
    archive_url="https://ftp.gnu.org/gnu/$prog_name/$prog_name-$version.tar.xz"
    archive_ext="${archive_url##*.}"
    tar_file="$archive_name.tar.$archive_ext"

    # Create output directory

    cwd=$(mktemp -d -- "/tmp/${0##*/}.XXXXXX")
    CCACHE_TEMPDIR="$cwd/ccache-tmp"
    export CCACHE_TEMPDIR

    mkdir -p "$cwd/$archive_name/build"

    required_packages
    set_compiler_flags
    download_archive
    extract_archive
    apply_tar_libiconv_fix "$cwd/$archive_name"
    configure_build
    compile_build
    install_build
    create_soft_links "$install_dir/$archive_name"
    # Check if lib directory exists and add to ld config if it does
    lib_dir="$install_dir/$archive_name/lib"
    if [[ ! -d "$lib_dir" ]]; then
        log "No lib directory found - this is normal for static programs like tar"
    else
        # Check if there are any .so files in the lib directory
        so_files=("$lib_dir/"*.so)
        if [[ ! -e "${so_files[0]}" ]]; then
            log "Lib directory exists but contains no shared libraries - adding to ld config anyway"
        fi
        ld_linker_path
    fi
    "$install_dir/$archive_name/bin/tar" --version >/dev/null || fail "Installed tar failed its version check. Keeping existing releases."
    remove_installs "$version"
    cleanup
    exit_function
}

if [[ "$EUID" -eq 0 ]]; then
    echo "You must run this script without root or sudo."
    exit 1
fi

main_menu "$@"
