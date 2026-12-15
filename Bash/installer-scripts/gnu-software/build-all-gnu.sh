#!/usr/bin/env bash

script_ver="1.10"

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

gnu_wget() {
    local agent
    agent=$(chrome_user_agent "${ua_options[@]}") || return 1
    command wget --timeout=30 --tries=3 --https-only \
        --user-agent="$agent" "$@"
}

# GitHub: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/gnu-software/build-all-gnu.sh
# Purpose: Build various GNU programs from source code
# Updated: 12.15.26
# Version: 1.10

if [[ -t 1 && -z "${NO_COLOR:-}" && ${TERM:-} != dumb ]]; then
    CYAN=$'\033[1;36m'
    GREEN=$'\033[1;32m'
    RED=$'\033[0;31m'
    YELLOW=$'\033[1;33m'
    BOLD=$'\033[1m'
    NC=$'\033[0m'
else
    CYAN=""
    GREEN=""
    RED=""
    YELLOW=""
    BOLD=""
    NC=""
fi

# List of available programs
available_programs=(
    autoconf autoconf-archive bash gawk grep gzip libtool
    make nano parallel pkg-config sed tar texinfo wget which
)

# Consolidated list of required packages for all programs
MASTER_PKGS="ca-certificates wget pkg-config autoconf autoconf-archive automake build-essential bzip2 ccache curl libc6-dev"
MASTER_PKGS+=" libintl-perl libtool lzip lzma m4 texinfo xz-utils zlib1g-dev"

# Specific package lists for each program (excluding those already in MASTER_PKGS)
BASH_PKGS="libacl1-dev libattr1-dev liblzma-dev libzstd-dev lzip lzop"
GAWK_PKGS="libgmp-dev libmpfr-dev libreadline-dev libsigsegv-dev lzip"
GREP_PKGS="libltdl-dev libsigsegv-dev"
GZIP_PKGS="libzstd-dev zstd"
NANO_PKGS="libncurses-dev"
PKG_CONFIG_PKGS="libglib2.0-dev libpopt-dev patch"
SED_PKGS="autopoint autotools-dev libaudit-dev librust-polling-dev valgrind"
TAR_PKGS="libacl1-dev libattr1-dev libbz2-dev liblzma-dev libzstd-dev lzip lzop patch zstd"
PARALLEL_PKGS="autogen binutils bison lzip yasm"
WGET_PKGS="libc-ares-dev libidn2-dev libpcre2-dev libpsl-dev libssl-dev libunistring-dev perl uuid-dev"
WHICH_PKGS="curl gcc make tar"

# Enhanced logging and error handling
log() {
    echo -e "${GREEN}[INFO]${NC} $1"
}

show_dependency_progress() {
    local current total package width filled percent filled_bar empty_bar
    current=$1
    total=$2
    package=$3
    width=20
    [[ -t 1 ]] || return 0
    filled=$((current * width / total))
    percent=$((current * 100 / total))
    printf -v filled_bar '%*s' "$filled" ''
    printf -v empty_bar '%*s' "$((width - filled))" ''
    filled_bar="${filled_bar// /#}"
    empty_bar="${empty_bar// /-}"
    printf '\r%b[INFO]%b Dependencies [%s%s] %d/%d (%d%%) %-20s\033[K' \
        "$GREEN" "$NC" "$filled_bar" "$empty_bar" "$current" "$total" "$percent" "$package"
    ((current < total)) || printf '\n'
}

fail() {
    echo
    echo -e "${RED}[ERROR]${NC} $1"
    echo -e "To report a bug, create an issue at: https://github.com/slyfox1186/script-repo/issues"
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

apply_tar_libiconv_fix() {
    [[ "$version" == "1.35" ]] || return 0
    local source_dir makefile_am makefile_in
    source_dir=$1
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

print_program_grid() {
    local i
    for ((i = 0; i < ${#available_programs[@]}; i += 4)); do
        printf '    %b%-18s %-18s %-18s %s%b\n' \
            "$GREEN" \
            "${available_programs[i]:-}" \
            "${available_programs[i + 1]:-}" \
            "${available_programs[i + 2]:-}" \
            "${available_programs[i + 3]:-}" \
            "$NC"
    done
}

show_usage() {
    cat <<EOF
${CYAN}${BOLD}GNU SOFTWARE BUILD MANAGER${NC} v${script_ver}
  ${CYAN}${BOLD}Usage${NC}  ${GREEN}./build-all-gnu.sh${NC} [--programs ${YELLOW}LIST${NC}] [--remove]
  Run without arguments to choose programs interactively.
  With --remove, use -p to limit removal to specific programs.

${CYAN}${BOLD}OPTIONS${NC}
  ${GREEN}-p, --programs${NC} ${YELLOW}LIST${NC}  Use comma-separated names or ${YELLOW}all${NC}.
      ${GREEN}--remove${NC}         Remove selected installs and links after confirmation.
  ${GREEN}-h, --help${NC}           Show this menu and exit.

${CYAN}${BOLD}PROGRAMS (${#available_programs[@]})${NC}
EOF
    print_program_grid
    cat <<EOF

${CYAN}${BOLD}BUILD SETTINGS${NC}
  ${YELLOW}JOBS${NC}     Maximum build jobs (default: available processors).
  Build files go in a private directory under ${YELLOW}/tmp${NC}.
  ${YELLOW}--linux${NC}  Use Linux Chrome. ${YELLOW}--refresh-ua${NC} forces a fresh lookup.

${CYAN}${BOLD}EXAMPLES${NC}
  ${GREEN}./build-all-gnu.sh${NC}                    Choose programs at the prompt.
  ${GREEN}./build-all-gnu.sh -p bash,make,grep${NC}  Install three programs.
  ${GREEN}./build-all-gnu.sh -p all${NC}             Install every listed program.

Older and newer releases are listed separately. Enter keeps them.
Run as a normal user. The installer uses sudo when needed.
Install path   ${YELLOW}/usr/local/programs/NAME-VERSION${NC}
EOF
}

# Legacy installs without a digest can be compared to a verified new sample.
wgetrc_unchanged() {
    local sample digest reference
    sample="$1/etc/wgetrc"
    digest="$1/share/wget/wgetrc.sha256"
    [[ -e $sample || -L $sample ]] || return 0
    [[ -f $sample && ! -L $sample ]] || return 1
    if [[ ! -e $digest && ! -L $digest && -n $2 ]]; then
        reference="/usr/local/programs/wget-$2"
        cmp -s -- "$sample" "$reference/etc/wgetrc" || return 1
        sample="$reference/etc/wgetrc"
        digest="$reference/share/wget/wgetrc.sha256"
    fi
    [[ -f $digest && ! -L $digest && -s $digest && $(sha256sum -- "$sample") == "$(<"$digest")" ]]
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
    local base pkg dir entry answer artifact folder link dest name orphan config line changed refresh current candidate owner group order
    local -a roots=() admin=() selected=() links=() destinations=() lines=()
    group=$1
    shift
    order=-VCu
    if [[ $group == newer ]]; then order=-rVCu; fi
    current=$1
    shift
    [[ -n $current || $# -gt 0 ]] || return 0
    base=/usr/local/programs
    selected=("${available_programs[@]}")
    while (( $# )); do
        case $1 in
            --remove) shift ;;
            -h|--help) show_usage; return 0 ;;
            -p|--programs)
                [[ ${2:-} =~ ^[a-z-]+(,[a-z-]+)*$ ]] || { printf 'Invalid program list.\n' >&2; return 2; }
                if [[ $2 != all ]]; then
                    IFS=, read -ra selected <<< "$2"
                    for pkg in "${selected[@]}"; do
                        [[ " ${available_programs[*]} " == *" $pkg "* ]] || { printf 'Unknown program: %s\n' "$pkg" >&2; return 2; }
                    done
                fi
                shift 2 ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    for pkg in "${selected[@]}"; do
        for dir in "$base/$pkg-"*; do
            [[ -d $dir && ! -L $dir ]] || continue
            entry="$dir/.gnu-installer"
            [[ ${dir#"$base/$pkg-"} =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]] || continue
            if [[ -n $current ]]; then
                case $pkg in
                    autoconf-archive) artifact=share/info/autoconf-archive.info ;;
                    texinfo) artifact=bin/texi2any ;;
                    *) artifact=bin/$pkg ;;
                esac
                candidate=${dir##*-}
                [[ $candidate != latest && $current =~ ^[0-9]+(\.[0-9]+)*$ ]] || continue
                printf '%s\n' "$candidate" "$current" | sort "$order" || continue
            fi
            if [[ -e $entry || -L $entry ]]; then
                [[ -f $entry && ! -L $entry ]] || continue
                owner=$(head -n 1 -- "$entry") || continue
                [[ $owner == build-all-gnu.sh || ( -n $current && $owner == "build-$pkg.sh" ) ]] || continue
            elif [[ -n $current && ! -f "$dir/$artifact" ]]; then
                continue
            fi
            if [[ $pkg == wget ]] && ! wgetrc_unchanged "$dir" "$current"; then
                printf 'Keeping %s because its wgetrc is modified or unverified.\n' "$dir" >&2
                continue
            fi
            roots+=("$dir")
        done
    done
    if [[ -n $current && ${#roots[@]} -eq 0 ]]; then return 0; fi
    for folder in "/usr/local/bin" "/usr/local/include" "/usr/local/lib/pkgconfig" "/usr/local/share/man/man1"; do
        [[ -d $folder ]] || continue
        while IFS= read -r -d '' link && IFS= read -r -d '' dest; do
            [[ ${link##*/} == "${dest##*/}" ]] || continue
            [[ $dest == "$base/"* && $dest != */../* && $dest != */.. ]] || continue
            name=${dest#"$base/"}
            name=${name%%/*}
            orphan="$base/$name"
            [[ $dest == "$orphan/${link#/usr/local/}" ]] || continue
            if [[ -z $current && ! -e $orphan && ! -L $orphan ]]; then
                for pkg in "${selected[@]}"; do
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
        for config in /etc/ld.so.conf.d/custom_libs.conf "/etc/ld.so.conf.d/custom_${pkg%-*}.conf"; do
            [[ -f $config && ! -L $config ]] || continue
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
        done
        "${admin[@]}" rm -rf -- "$dir"
        printf 'Removed %s\n' "$dir"
    done
    if [[ $refresh == true ]]; then "${admin[@]}" ldconfig; fi
}

for option in "$@"; do
    case $option in
        --remove) trap - ERR; remove_installs "" "$@"; exit 0 ;;
    esac
done

# Parse command-line options
programs=""
version=""

while [[ "$#" -gt 0 ]]; do
    case "$1" in
        -h|--help)
            show_usage
            exit 0
            ;;
        -p|--programs)
            [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || fail "Option $1 requires a program list."
            shift
            programs="$1"
            ;;
        *)
            fail "Unknown option: $1"
            ;;
    esac
    shift
done

gnu_jobs="${JOBS:-$(nproc)}"
[[ "$gnu_jobs" =~ ^[1-9][0-9]*$ ]] || { printf 'JOBS must be a positive integer.\n' >&2; exit 1; }

if [[ "$EUID" -eq 0 ]]; then
    echo "You must run this script without root or sudo."
    exit 1
fi

# Display available programs and prompt for programs if not specified via arguments
if [[ -z "$programs" ]]; then
    printf '\n%bAvailable programs (%d):%b\n' "${BOLD}${CYAN}" "${#available_programs[@]}" "$NC"
    print_program_grid
    printf "\nEnter the programs to build (comma-separated), or %b'all'%b: " "$YELLOW" "$NC"
    read -r programs || exit 1
    [[ ! -t 1 ]] || clear
fi

# Function to check and install required packages
required_packages() {
    local pkg prog extra total current
    local -a pkgs=() additions=() available_pkgs=()
    local -A seen=()

    read -r -a pkgs <<< "$MASTER_PKGS"

    for prog in "$@"; do
        case "$prog" in
            bash)
                pkgs+=("$BASH_PKGS")
                ;;
            gawk)
                pkgs+=("$GAWK_PKGS")
                ;;
            grep)
                pkgs+=("$GREP_PKGS")
                ;;
            gzip)
                pkgs+=("$GZIP_PKGS")
                ;;
            nano)
                pkgs+=("$NANO_PKGS")
                ;;
            pkg-config)
                pkgs+=("$PKG_CONFIG_PKGS")
                ;;
            sed)
                pkgs+=("$SED_PKGS")
                ;;
            tar)
                pkgs+=("$TAR_PKGS")
                ;;
            parallel)
                pkgs+=("$PARALLEL_PKGS")
                ;;
            wget)
                pkgs+=("$WGET_PKGS")
                ;;
            which)
                pkgs+=("$WHICH_PKGS")
                ;;
        esac
    done

    extra="${pkgs[*]}"
    read -r -a additions <<< "$extra"
    current=0
    pkgs=()
    for pkg in "${additions[@]}"; do
        [[ -z ${seen[$pkg]:-} ]] || continue
        seen[$pkg]=1
        pkgs+=("$pkg")
    done

    sudo apt update
    total="${#pkgs[@]}"
    for pkg in "${pkgs[@]}"; do
        current=$((current + 1))
        show_dependency_progress "$current" "$total" "$pkg"
        if apt-cache show "$pkg" &> /dev/null; then
            available_pkgs+=("$pkg")
        else
            [[ ! -t 1 ]] || printf '\r\033[K'
            log "Package $pkg is not available in the apt database and will be skipped."
        fi
    done

    log "Dependency scan complete: $total packages checked; ${#available_pkgs[@]} available for installation."

    if [[ "${#available_pkgs[@]}" -gt 0 ]]; then
        log "Installing available build dependencies."
        sudo apt install -y "${available_pkgs[@]}"
    fi
}

set_compiler_flags() {
    CC="gcc"
    CXX="g++"
    CFLAGS="-O2 -pipe -march=native"
    CXXFLAGS="$CFLAGS"
    if [[ $prog_name == make ]]; then
        LDFLAGS=""
    else
        LDFLAGS="-Wl,-rpath=$install_dir/lib"
    fi
    PATH="/usr/lib/ccache:$PATH"
    PKG_CONFIG_PATH="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/lib/pkgconfig:/usr/lib64/pkgconfig:/usr/lib/x86_64-linux-gnu/pkgconfig"
    export CC CXX CFLAGS CXXFLAGS LDFLAGS PATH PKG_CONFIG_PATH
}

get_latest_version_url() {
    local prog_name version
    prog_name=$1
    if [[ "$prog_name" == "pkg-config" ]]; then
        version=$(gnu_curl -fsS "https://pkgconfig.freedesktop.org/releases/" | grep -oP 'href="pkg-config-\K[0-9]+(\.[0-9]+)+(?=\.tar\.gz")' | sort -ruV | sed -n '1p')
    else
        version=$(gnu_curl -fsS "https://ftp.gnu.org/gnu/$prog_name/" | grep -oP "href=\"$prog_name-\K[0-9]+(\.[0-9]+)*(?=\.tar\.(xz|bz2|gz|lz)\")" | sort -ruV | sed -n '1p')
    fi
    if [[ -z "$version" ]]; then
        fail "Failed to find the latest version for $prog_name. Please check the program name or the respective server."
    fi
    echo "$version"
}

download_and_extract() {
    local archive_url found
    found=false

    if [[ "$prog_name" == "pkg-config" ]]; then
        archive_url="https://pkgconfig.freedesktop.org/releases/pkg-config-$version.tar.gz"
    else
        archive_url="https://ftp.gnu.org/gnu/$prog_name/$prog_name-$version.tar"
        for ext in xz bz2 gz lz; do
            if gnu_wget --spider "$archive_url.$ext" &>/dev/null; then
                archive_url+=".$ext"
                found=true
                break
            fi
        done
        [[ "$found" == true ]] || fail "No supported archive was found for $prog_name $version."
    fi

    gnu_wget --show-progress -cqO "$cwd/$archive_name.${archive_url##*.}" "$archive_url" || fail "Failed to download archive with WGET. Line: $LINENO"
    tar -xf "$cwd/$archive_name.${archive_url##*.}" -C "$cwd/$archive_name" --strip-components 1 || fail "Failed to extract: $cwd/$archive_name.${archive_url##*.}"
}

configure_build() {
    cd "$cwd/$archive_name" || fail "Failed to cd into $cwd/$archive_name. Line: $LINENO"

    case "$prog_name" in
        autoconf)
            ./configure --prefix="$install_dir" || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        bash)
            ./configure --prefix="$install_dir" --enable-static-link --enable-multibyte || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        findutils)
            ./configure --prefix="$install_dir" --enable-threads=posix --disable-nls || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        gawk)
            ./configure --prefix="$install_dir" --disable-nls --with-readline=/usr --with-mpfr=/usr || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        grep)
            ./configure --prefix="$install_dir" --disable-nls --enable-threads=posix --with-libsigsegv --with-libsigsegv-prefix=/usr || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        gzip)
            ./configure --prefix="$install_dir" --disable-gcc-warnings --enable-silent-rules || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        libtool)
            ./configure --prefix="$install_dir" --enable-ltdl-install || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        make)
            ./configure --prefix="$install_dir" --enable-option-checking=fatal --disable-nls \
                        --enable-year2038 || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        nano)
            ./configure --prefix="$install_dir" --enable-utf8 || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        pkg-config)
            apply_pkg_config_c23_fix "$cwd/$archive_name"
            configure_pkg_config ./configure \
                        --prefix="$install_dir" --with-internal-glib --disable-nls || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        sed)
            ./configure --prefix="$install_dir" --enable-threads=posix --disable-nls || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        tar)
            apply_tar_libiconv_fix "$cwd/$archive_name"
            ./configure --prefix="$install_dir" --disable-nls --disable-gcc-warnings --with-bzip2="$(command -v bzip2)" \
                        --with-lzip="$(command -v lzip)" --with-lzma="$(command -v lzma)" --with-xz="$(command -v xz)" \
                        --with-lzop="$(command -v lzop)" --with-gzip="$(command -v gzip)" || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        wget)
            ./configure --prefix="$install_dir" --enable-option-checking=fatal --with-ssl=openssl \
                        --without-metalink --with-cares --with-libunistring-prefix=/usr \
                        --disable-nls || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        which)
            autoconf || fail "Failed to execute: autoconf. Line: $LINENO"
            ./configure --prefix="$install_dir" || fail "Failed to execute: configure. Line: $LINENO"
            ;;
        *)

            ./configure --prefix="$install_dir" --disable-nls || fail "Failed to execute: configure. Line: $LINENO"
            ;;
    esac
}

compile_and_install() {
    local record_sample
    record_sample=false
    if [[ $prog_name == wget && ! -e $install_dir/etc/wgetrc && ! -L $install_dir/etc/wgetrc ]]; then
        record_sample=true
    fi
    make "-j$gnu_jobs" || fail "Failed to execute: make build. Line: $LINENO"
    sudo make install || fail "Failed to execute: make install. Line: $LINENO"
    if [[ $record_sample == true && -f $install_dir/etc/wgetrc && ! -L $install_dir/etc/wgetrc ]]; then
        sha256sum -- "$install_dir/etc/wgetrc" > "$cwd/wgetrc.sha256"
        sudo install -D -m 0644 "$cwd/wgetrc.sha256" "$install_dir/share/wget/wgetrc.sha256"
    fi
    printf '%s\n' 'build-all-gnu.sh' > "$cwd/installer-record"
    sudo install -m 0644 "$cwd/installer-record" "$install_dir/.gnu-installer"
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
    local ld_file
    ld_file="/etc/ld.so.conf.d/custom_libs.conf"
    if [[ ! -f "$ld_file" ]]; then
        echo -e "$install_dir/lib" | sudo tee "$ld_file" >/dev/null
    else
        grep -qxF "$install_dir/lib" "$ld_file" || echo "$install_dir/lib" | sudo tee -a "$ld_file" >/dev/null
    fi
    sudo ldconfig
}

cleanup() {
    rm -rf -- "$cwd"
}

build_program() {
    local prog_name version previous_dir
    prog_name="$1"
    version="$2"
    previous_dir="$PWD"

    echo
    log "Building $prog_name"
    if [[ -z "$version" ]]; then
        version=$(get_latest_version_url "$prog_name")
    fi
    archive_name="$prog_name-$version"
    install_dir="/usr/local/programs/$archive_name"
    cwd=$(mktemp -d -- "/tmp/${0##*/}.XXXXXX")
    CCACHE_TEMPDIR="$cwd/ccache-tmp"
    export CCACHE_TEMPDIR
    mkdir -p "$cwd/$archive_name/build"
    set_compiler_flags
    download_and_extract
    configure_build
    compile_and_install "$version"
    create_soft_links "$install_dir"
    if [[ $prog_name != make ]]; then ld_linker_path; fi
    cd "$previous_dir" || fail "Failed to return to $previous_dir. Line: $LINENO"
    case $prog_name in
        autoconf-archive) [[ -f "$install_dir/share/info/autoconf-archive.info" ]] || fail "Missing Autoconf Archive installation." ;;
        texinfo) "$install_dir/bin/texi2any" --version >/dev/null || fail "Installed texi2any failed its version check." ;;
        *) "$install_dir/bin/$prog_name" --version >/dev/null || fail "Installed $prog_name failed its version check." ;;
    esac
    remove_installs "${version:?}" -p "$prog_name"
    cleanup
}

# Build each specified program
IFS=',' read -ra progs <<< "$programs"
if [[ "$programs" == "all" ]]; then
    progs=("${available_programs[@]}")
fi

[[ -n "$programs" && "$programs" != ,* && "$programs" != *, && "$programs" != *,,* ]] || fail "Enter a nonempty program list."
for prog in "${progs[@]}"; do
    valid=false
    for available in "${available_programs[@]}"; do
        if [[ "$prog" == "$available" ]]; then valid=true; break; fi
    done
    [[ "$valid" == true ]] || fail "Unknown program: $prog. Use --help to list supported programs."
done

if [[ "$programs" == "all" ]]; then
    log "Selected all ${#progs[@]} programs."
else
    log "Selected programs: ${progs[*]}"
fi
log "Checking build dependencies."
required_packages "${progs[@]}"

for prog in "${progs[@]}"; do
    build_program "$prog" "$version"
done

echo
log "All specified programs have been built and installed successfully."
