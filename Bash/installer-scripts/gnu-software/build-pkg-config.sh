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
${heading}PKG-CONFIG INSTALLER${reset} v1.9
  ${heading}Usage${reset}  ${command}./build-pkg-config.sh${reset} [--remove]

${heading}OPTIONS${reset}
      ${command}--remove${reset}       Remove installed releases and links after confirmation.
  ${command}-h, --help${reset}         Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}--linux${reset}  Use Linux Chrome. ${value}--refresh-ua${reset} forces a fresh lookup.

${heading}EXAMPLES${reset}
  ${command}./build-pkg-config.sh${reset}         Install pkg-config-0.29.2.
  ${value}JOBS=4${reset} ${command}./build-pkg-config.sh${reset}  Limit the build to four jobs.

Older and newer releases are listed separately. Enter keeps them.
Run as a normal user. The installer uses sudo when needed.
Install path   ${value}/usr/local/programs/pkg-config-0.29.2${reset}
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
    local base pkg dir entry answer folder link dest name orphan config current candidate owner group order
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
            -h|--help) usage; return 0 ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    pkg="pkg-config"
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
            [[ -f $entry && ! -L $entry ]] || continue
            owner=$(head -n 1 -- "$entry") || continue
            [[ $owner == build-pkg-config.sh || ( -n $current && $owner == "build-all-gnu.sh" ) ]] || continue
        elif [[ -n $current && ! -f "$dir/bin/pkg-config" ]]; then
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

if (( $# )); then
    case $1 in
        -h|--help) usage; exit 0 ;;
        *) printf 'Unknown argument: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
fi

gnu_jobs="${JOBS:-$(nproc)}"
[[ "$gnu_jobs" =~ ^[1-9][0-9]*$ ]] || { printf 'JOBS must be a positive integer.\n' >&2; exit 1; }

# Purpose: Build GNU pkg-config from source
# Updated: 12.15.26
# Script version: 1.9

# ANSI color codes for logging
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[0;33m'
NC='\033[0m' # No Color

# Log functions
log() {
    echo -e "${GREEN}[INFO] $1${NC}"
}
warn() {
    echo -e "${YELLOW}[WARNING] $1${NC}"
}
fail() {
    echo -e "${RED}[ERROR] $1${NC}"
    exit 1
}

configure_pkg_config() {
    local macros
    local -a compiler=()
    read -r -a compiler <<< "$CC $CFLAGS ${CPPFLAGS:-}"
    macros=$("${compiler[@]}" -dM -E -include iconv.h -x c /dev/null) || return 1

    # Bundled GLib checks libc first even when the compiler uses GNU's iconv.h.
    if grep -Eq '^#define _LIBICONV_H([[:space:]]|$)' <<< "$macros"; then
        set -- "$@" --with-libiconv=gnu
    fi
    "$@"
}

apply_pkg_config_c23_fix() {
    local source_dir source_file
    source_dir=$1
    source_file="$source_dir/glib/glib/goption.c"
    [[ -f "$source_file" ]] || fail "Bundled GLib source is missing: $source_file"

    # Backport GNOME GLib 9e320e1c43a4770ed1532248fe5416eb0c618120 for C23.
    if grep -Fq 'gboolean bool;' "$source_file"; then
        patch -d "$source_dir" -p1 <<'PATCH' || fail "Failed to apply the GLib C23 compatibility fix. Line: $LINENO"
--- a/glib/glib/goption.c
+++ b/glib/glib/goption.c
@@ -166,7 +166,7 @@ typedef struct
   gpointer arg_data;
   union
   {
-    gboolean bool;
+    gboolean boolean;
     gint integer;
     gchar *str;
     gchar **array;
@@ -1600,7 +1600,7 @@ free_changes_list (GOptionContext *context,
           switch (change->arg_type)
             {
             case G_OPTION_ARG_NONE:
-              *(gboolean *)change->arg_data = change->prev.bool;
+              *(gboolean *)change->arg_data = change->prev.boolean;
               break;
             case G_OPTION_ARG_INT:
               *(gint *)change->arg_data = change->prev.integer;
PATCH
    fi

    grep -Fq 'gboolean boolean;' "$source_file" || fail "The GLib C23 declaration fix was not applied."
    grep -Fq 'change->prev.boolean;' "$source_file" || fail "The GLib C23 field-access fix was not applied."
    ! grep -Fq 'gboolean bool;' "$source_file" || fail "The obsolete GLib bool declaration remains."
    ! grep -Fq 'change->prev.bool;' "$source_file" || fail "The obsolete GLib bool field access remains."
}

# Check if the script is run as root
if [[ "$EUID" -eq 0 ]]; then
    fail "This script should not be run as root or with sudo."
fi

program_name="pkg-config"
version="0.29.2"
install_dir="/usr/local/programs/$program_name-$version"

CC="ccache gcc"
CXX="ccache g++"
CFLAGS="-O2 -pipe -fno-plt -march=native -mtune=native"
CXXFLAGS="$CFLAGS"
export CC CFLAGS CXX CXXFLAGS

PATH="/usr/lib/ccache:$PATH"
PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig:/usr/lib/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig"
PKG_CONFIG_PATH+=":/usr/local/cuda/lib64/pkgconfig:/usr/local/cuda/lib/pkgconfig:/opt/cuda/lib64/pkgconfig:/opt/cuda/lib/pkgconfig"
PKG_CONFIG_PATH+=":/usr/lib/x86_64-linux-gnu/pkgconfig:/usr/lib/i386-linux-gnu/pkgconfig:/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/lib/aarch64-linux-gnu/pkgconfig"
export PKG_CONFIG_PATH PATH

# dependencies required to build pkg-config
dependencies=(
        autoconf autoconf-archive autogen automake build-essential
        ca-certificates ccache clang curl libssl-dev patch zlib1g-dev
    )

# Function to check and install missing dependencies
install_dependencies() {
    local -a to_install=()
    for dep in "${dependencies[@]}"; do
        if ! dpkg-query -W -f='${Status}' "$dep" 2>/dev/null | grep -q "ok installed"; then
            to_install+=("$dep")
        fi
    done
    if [ "${#to_install[@]}" -gt 0 ]; then
        log "Installing missing dependencies: ${to_install[*]}"
        sudo apt-get update && sudo apt-get install -y "${to_install[@]}"
    else
        log "All dependencies are satisfied."
    fi
}

cleanup() {
    local response
    while true; do
        if ! read -r -p "Remove build directory '$cwd'? [y/N] " response; then
            printf '\nBuild files retained at %s\n' "$cwd"
            return 0
        fi
        case "$response" in
            1|y|Y|yes|YES) rm -rf -- "$cwd"; return 0 ;;
            2|n|N|no|NO|"") printf 'Build files retained at %s\n' "$cwd"; return 0 ;;
            *) printf 'Enter y or n.\n' >&2 ;;
        esac
    done
}

# Main function to build pkg-config
create_soft_links() {
    local prefix file relative target old prior
    local -a updates=()
    prefix=$1

    # Check the entire release before switching the first link.
    for file in "$prefix"/bin/*; do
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

build_pkg_config() {
    local archive_url
    archive_url="https://pkgconfig.freedesktop.org/releases/pkg-config-$version.tar.gz"

    # Download and extract source
    cwd=$(mktemp -d -- "/tmp/${0##*/}.XXXXXX")
    CCACHE_TEMPDIR="$cwd/ccache-tmp"
    export CCACHE_TEMPDIR
    working="$cwd/working"
    mkdir -p "$working/pkg-config-$version/build"
    gnu_curl -Lso "$working/pkg-config-$version.tar.gz" "$archive_url"
    tar -zxf "$working/pkg-config-$version.tar.gz" -C "$working/pkg-config-$version" --strip-components 1
    cd "$working/pkg-config-$version" || exit 1
    apply_pkg_config_c23_fix "$working/pkg-config-$version"

    # Build and install

    cd build || exit 1
    configure_pkg_config ../configure \
                 --prefix="$install_dir" \
                 --enable-indirect-deps \
                 --with-internal-glib \
                 --with-pc-path="$PKG_CONFIG_PATH" \
                 --with-pic
    make "-j$gnu_jobs"
    sudo make install
    printf '%s\n' 'build-pkg-config.sh' > "$cwd/installer-record"
    sudo install -m 0644 "$cwd/installer-record" "$install_dir/.gnu-installer"

    # Create symbolic links in /usr/local/bin
    create_soft_links "$install_dir"
}

log "Starting build of GNU pkg-config $version"

install_dependencies
build_pkg_config
"$install_dir/bin/pkg-config" --version >/dev/null || fail "Installed pkg-config failed its version check. Keeping existing releases."
remove_installs "${install_dir##*-}"
cleanup

log "GNU pkg-config $version has been successfully built and installed."
