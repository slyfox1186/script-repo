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
${heading}GNU LIBICONV AND GETTEXT INSTALLER${reset} v2.5
  ${heading}Usage${reset}  ${command}./build-libiconv-gettext.sh${reset} [--remove]

${heading}OPTIONS${reset}
      ${command}--remove${reset}       Remove installed releases and links after confirmation.
  ${command}-h, --help${reset}         Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}--linux${reset}  Use Linux Chrome. ${value}--refresh-ua${reset} forces a fresh lookup.

${heading}EXAMPLES${reset}
  ${command}./build-libiconv-gettext.sh${reset}         Install both releases.
  ${value}JOBS=4${reset} ${command}./build-libiconv-gettext.sh${reset}  Limit the build to four jobs.

Older and newer releases are listed separately. Enter keeps them.
Run as a normal user. The installer uses sudo when needed.
Install both releases under ${value}/usr/local/programs/${reset}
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
    local base pkg dir entry answer artifact folder link dest name orphan config line changed refresh current candidate owner gettext_release group order
    local -a roots=() admin=() links=() destinations=() lines=()
    group=$1
    shift
    order=-VCu
    if [[ $group == newer ]]; then order=-rVCu; fi
    current=$1
    gettext_release=$2
    shift 2
    [[ -n $current || $# -gt 0 ]] || return 0
    base=/usr/local/programs
    while (( $# )); do
        case $1 in
            --remove) shift ;;
            -h|--help) usage; return 0 ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    for pkg in libiconv gettext; do
        if [[ $pkg == gettext ]]; then current=$gettext_release; fi
        for dir in "$base/$pkg-"*; do
            [[ -d $dir && ! -L $dir ]] || continue
            entry="$dir/.gnu-installer"
            [[ ${dir#"$base/$pkg-"} =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]] || continue
            if [[ -n $current ]]; then
                if [[ $pkg == libiconv ]]; then artifact=bin/iconv; else artifact=bin/gettext; fi
                candidate=${dir##*-}
                [[ $candidate != latest && $current =~ ^[0-9]+(\.[0-9]+)*$ ]] || continue
                printf '%s\n' "$candidate" "$current" | sort "$order" || continue
            fi
            if [[ -e $entry || -L $entry ]]; then
                [[ -f $entry && ! -L $entry ]] || continue
                owner=$(head -n 1 -- "$entry") || continue
                [[ $owner == build-libiconv-gettext.sh || ( -n $current && $owner == "build-$pkg.sh" ) ]] || continue
            elif [[ -n $current && ! -f "$dir/$artifact" ]]; then
                continue
            fi
            roots+=("$dir")
        done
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
                for pkg in libiconv gettext; do
                    if [[ $name == "$pkg-"* && ${name#"$pkg-"} =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]]; then
                        links+=("$link")
                        destinations+=("$dest")
                        break
                    fi
                done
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
        pkg=${dir##*/}
        config="/etc/ld.so.conf.d/custom_${pkg%-*}.conf"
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
        "${admin[@]}" rm -rf -- "$dir"
        printf 'Removed %s\n' "$dir"
    done
    if [[ $refresh == true ]]; then "${admin[@]}" ldconfig; fi
}

for option in "$@"; do
    case $option in
        --remove) trap - ERR; remove_installs "" "" "$@"; exit 0 ;;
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

#  Github Script: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/gnu-software/build-libiconv-gettext.sh
#  Purpose: Build gettext and libiconv
#  Changed: Static build to both
#  Updated: 12.15.26
#  Script version: 2.5

if [[ "$EUID" -eq 0 ]]; then
    echo "You must run this script without root or sudo."
    exit 1
fi

CYAN='\033[0;36m'
GREEN='\033[0;32m'
RED='\033[0;31m'
YELLOW='\033[0;33m'
NC='\033[0m'

script_ver="2.5"
prog_name1="libiconv"
prog_name2="gettext"
version1=$(gnu_curl -fsS "https://ftp.gnu.org/gnu/libiconv/" | grep -oP 'href="libiconv-\K[0-9]+(\.[0-9]+)+(?=\.tar\.gz")' | sort -ruV | sed -n '1p')
version2=$(gnu_curl -fsS "https://ftp.gnu.org/gnu/gettext/" | grep -oP 'href="gettext-\K[0-9]+(\.[0-9]+)+(?=\.tar\.lz")' | sort -ruV | sed -n '1p')
archive_name1="$prog_name1-$version1"
archive_name2="$prog_name2-$version2"
archive_url1="https://ftp.gnu.org/gnu/libiconv/$archive_name1.tar.gz"
archive_url2="https://ftp.gnu.org/gnu/gettext/$archive_name2.tar.lz"
archive_ext1="${archive_url1##*.}"
archive_ext2="${archive_url2##*.}"
tar_file1="$archive_name1.tar.$archive_ext1"
tar_file2="$archive_name2.tar.$archive_ext2"
install_dir1="/usr/local/programs"
install_dir2="/usr/local/programs"

# Enhanced logging and error handling
log() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

fail() {
    echo -e "${RED}[ERROR]${NC} $1"
    echo -e "To report a bug, create an issue at: https://github.com/slyfox1186/script-repo/issues"
    exit 1
}

echo "gettext + libiconv build script - version $script_ver"
echo "=========================================================="
echo

# Create functions
exit_fn() {
    echo
    log "The script has completed"
    log "${GREEN}Make sure to ${YELLOW}star ${GREEN}this repository to show your support!${NC}"
    log "${CYAN}https://github.com/slyfox1186/script-repo${NC}"
    exit 0
}

cleanup() {
    rm -rf -- "$cwd"
}

# Define environment variables
set_env_vars() {
    CC="gcc"
    CXX="g++"
    CFLAGS="-O2 -pipe -march=native -fstack-protector-strong"
    CXXFLAGS="$CFLAGS"
    CPPFLAGS="-D_FORTIFY_SOURCE=2"
    LDFLAGS1="-Wl,-O1,--sort-common,--as-needed,-z,relro,-z,now,-rpath,$install_dir1/$archive_name1/lib"
    LDFLAGS2="-Wl,-O1,--sort-common,--as-needed,-z,relro,-z,now,-rpath,$install_dir2/$archive_name2/lib"
    PATH="/usr/lib/ccache:$PATH"
    PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig:/usr/lib/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig"
    PKG_CONFIG_PATH+=":/usr/local/cuda/lib64/pkgconfig:/usr/local/cuda/lib/pkgconfig:/opt/cuda/lib64/pkgconfig:/opt/cuda/lib/pkgconfig"
    PKG_CONFIG_PATH+=":/usr/lib/x86_64-linux-gnu/pkgconfig:/usr/lib/i386-linux-gnu/pkgconfig:/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/lib/aarch64-linux-gnu/pkgconfig"
    export CC CXX CFLAGS CPPFLAGS CXXFLAGS PATH PKG_CONFIG_PATH
}

required_packages() {
    local -a missing_pkgs=() pkgs=()
    local pkg
    pkgs=(
        autoconf autoconf-archive automake build-essential gettext
        libc6-dev libgettextpo-dev libncurses5-dev libtool m4 pkg-config
    )

    for pkg in "${pkgs[@]}"; do
        if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
            missing_pkgs+=("$pkg")
        fi
    done

    if [ ${#missing_pkgs[@]} -gt 0 ]; then
        sudo apt update
        sudo apt install "${missing_pkgs[@]}"
    fi
}


# Helper function to download and extract archives
download_archive() {
    local archive_name archive_url tar_file
    archive_name="$1"
    archive_url="$2"
    tar_file="$3"

    log "Downloading \"$archive_url\" saving as \"$tar_file\""

    gnu_wget --show-progress -cqO "$cwd/$tar_file" "$archive_url" || fail "WGET failed to download \"$tar_file\". Line: $LINENO"
}

extract_archive() {
    local archive_name tar_file
    archive_name="$1"
    tar_file="$2"

    log "Extracting $cwd/$tar_file..."
    tar -xf "$cwd/$tar_file" -C "$cwd/$archive_name" --strip-components 1 || fail "Failed to extract: $cwd/$tar_file"
}

build_and_install() {
    local archive_name install_dir LDFLAGS
    archive_name="$1"
    install_dir="$2"
    LDFLAGS="$3"

    cd "$cwd/$archive_name/build" || exit 1

    log "Configuring $archive_name..."
    ../configure --prefix="$install_dir/$archive_name" --enable-static --with-pic LDFLAGS="$LDFLAGS" || fail "Failed to execute: configure $archive_name. Line: $LINENO"

    log "Building $archive_name..."
    make "-j$gnu_jobs" || fail "Failed to execute: make -j$gnu_jobs. Line: $LINENO"

    log "Installing $archive_name..."
    sudo make install || fail "Failed to execute: sudo make install. Line: $LINENO"
    printf '%s\n' 'build-libiconv-gettext.sh' > "$cwd/installer-record"
    sudo install -m 0644 "$cwd/installer-record" "$install_dir/$archive_name/.gnu-installer"

    log "Finishing the install with libtool.."
    sudo libtool --finish "$install_dir/$archive_name/lib" || fail "Failed to execute: sudo libtool --finish $install_dir/$archive_name/lib. Line: $LINENO"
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

ld_linker_path() {
    local archive_name install_dir prog_name
    archive_name="$1"
    install_dir="$2"
    prog_name="$3"

    echo "$install_dir/$archive_name/lib" | sudo tee "/etc/ld.so.conf.d/custom_$prog_name.conf" >/dev/null
    sudo ldconfig
}

main_menu() {
    # Create output directory
    cwd=$(mktemp -d -- "/tmp/${0##*/}.XXXXXX")
    CCACHE_TEMPDIR="$cwd/ccache-tmp"
    export CCACHE_TEMPDIR
    mkdir -p "$cwd/$archive_name1/build" "$cwd/$archive_name2/build"

    # Install the required apt packages
    required_packages

    # Set the compilers and their flags
    set_env_vars

    # Download the source code archives
    download_archive "$archive_name1" "$archive_url1" "$tar_file1"
    download_archive "$archive_name2" "$archive_url2" "$tar_file2"

    # Extract the source code from the archives
    extract_archive "$archive_name1" "$tar_file1"
    extract_archive "$archive_name2" "$tar_file2"

    # Install the programs
    build_and_install "$archive_name1" "$install_dir1" "$LDFLAGS1"
    build_and_install "$archive_name2" "$install_dir2" "$LDFLAGS2"

    # Create the softlinks in /usr/local/bin so they will be found in most users default PATH
    create_soft_links "$install_dir1/$archive_name1"
    create_soft_links "$install_dir2/$archive_name2"

    # Create the softlinks
    ld_linker_path "$archive_name1" "$install_dir1" "$prog_name1"
    ld_linker_path "$archive_name2" "$install_dir2" "$prog_name2"

    remove_installs "${version1:?}" "${version2:?}"
    cleanup
    exit_fn
}

main_menu "$@"
