#!/usr/bin/env bash
set -Eeuo pipefail

chrome_user_agent() {
    local source_path lookup_path script_text
    source_path=$(realpath -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null) || source_path=""
    lookup_path="${source_path%/Bash/*}/Bash/misc/user-agent-lookup.sh"
    if [[ $source_path == */Bash/* && -f $lookup_path ]]; then
        bash "$lookup_path"
    else
        script_text=$(curl -qfsS -m 2 'https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user-agent-lookup.sh') || return 1
        [[ $script_text == '#!/usr/bin/env bash'* ]] || { echo 'Invalid User-Agent helper.' >&2; return 1; }
        bash -c "$script_text" user-agent-lookup.sh
    fi
}

# One line of 8 to 512 printable ASCII characters; anything else could break
# or inject an HTTP header.
valid_user_agent() {
    [[ $1 =~ ^[[:print:]]{8,512}$ && $1 != *[![:ascii:]]* ]]
}

## Github Script: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/github-projects/build-python3.sh
## Purpose: Build native CPython releases on Debian, Ubuntu, Mint, Arch, CachyOS, Fedora and RHEL.
## Updated: 12.13.2026
## Script version: 3.17

script_ver=3.17
version_re='^3\.(0|[1-9][0-9]?)\.(0|[1-9][0-9]?)$'
cleanup=no
set_default=no
build_option=no
python_version=""
compiler=gcc
lto=auto
pgo=yes
list_only=no
workspace=""
base=https://www.python.org

heading="" bold="" green="" yellow="" red="" reset=""
if [[ -t 1 && ! -v NO_COLOR && ${TERM:-} != dumb ]]; then
    heading=$'\e[1;36m' bold=$'\e[1m' green=$'\e[32m'
    yellow=$'\e[1;33m' red=$'\e[1;31m' reset=$'\e[0m'
fi

usage() {
    cat <<EOF

  ${bold}Python 3 source installer  v$script_ver${reset}
  Debian, Ubuntu, Linux Mint, Arch Linux, CachyOS,
  Fedora and Red Hat Enterprise Linux (RHEL)

  ${heading}Quick start${reset}
    ${green}./build-python3.sh${reset}                Install latest Python 3
    ${green}./build-python3.sh --list${reset}         Browse releases
    ${green}./build-python3.sh -V 3.15.3${reset}      Install Python 3.15.3

  ${heading}Release options${reset}
    ${bold}-l, --list${reset}            List versions without installing
    ${bold}-V, --version=X.Y.Z${reset}   Select a release (also -v)
    ${bold}-h, --help${reset}            Show this guide

  ${heading}Default Python${reset}
    ${bold}-i, --install${reset}         Set the system-wide defaults for
                          python, python3, pip and pip3.

    Without -i            Install versioned commands only.
    Existing build        Reuse unless build options are set.
    OS packages           Require matching Python X.Y and
                          compiled extension ABI.
    Conda with -i         Turn off automatic base activation
                          for your account.
    After using -i        Open a new terminal.
                          Active environments take priority.

  ${heading}Build options${reset}
    GCC builds for this CPU with profile-guided optimization
    (PGO) and link-time optimization (LTO) when supported.

    ${bold}--no-pgo${reset}              Skip profiling and automatic LTO
    ${bold}JOBS=N${reset}                Parallel jobs (default $(nproc))
    ${bold}-C, --clang${reset}           Use Clang instead of GCC
    ${bold}-t, --lto=MODE${reset}        Override automatic LTO selection
                          yes, no, full or thin (Clang only)

  ${heading}Uninstall${reset}
    ${bold}-c, --cleanup${reset}         Remove all managed Python installs
                          Add -V X.Y.Z to remove one release.
    Review the paths and type yes to confirm deletion.
    Deletes everything in each listed install directory.
    Removing the default restores the OS Python commands.

  ${heading}Examples${reset}
    Make default          ${green}./build-python3.sh -i -V 3.15.3${reset}
    Single pass           ${green}JOBS=8 ./build-python3.sh --no-pgo${reset}
    Clang with ThinLTO    ${green}./build-python3.sh --clang --lto=thin${reset}
    Remove one release    ${green}./build-python3.sh -c -V 3.15.3${reset}

  ${heading}Installation${reset}
    Run as a regular user. The script calls sudo as needed.
    Downloads use USER_AGENT from the environment or ~/.bashrc, else the
    current Chrome User-Agent from Bash/misc/user-agent-lookup.sh.
    Each release has its own directory. /usr/bin stays intact.
    Python files          /usr/local/programs/python3-VERSION
    Command links         /usr/local/bin
    Verified archives     /tmp/python3-sources-$UID

EOF
}

fail() {
    printf '[ERROR] %s\n' "$*" >&2
    exit 1
}

run() {
    printf '[CMD ]' >&2
    printf ' %q' "$@" >&2
    printf '\n' >&2
    "$@"
}

require_commands() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null || fail "Missing required command: $cmd"
    done
}

parse_arguments() {
    while (( $# )); do
        case $1 in
            --version=*|--lto=*)
                set -- "${1%%=*}" "${1#*=}" "${@:2}"
                continue ;;
            -V|-v|--version)
                [[ ${2:-} =~ $version_re ]] ||
                    fail "Use a stable Python version such as 3.13.0."
                python_version=$2
                shift ;;
            -l|--list) list_only=yes ;;
            -i|--install) set_default=yes ;;
            -c|--cleanup) cleanup=yes ;;
            -C|--clang) compiler=clang; build_option=yes ;;
            -t|--lto)
                build_option=yes
                case ${2:-} in
                    yes|no|full|thin) lto=$2 ;;
                    *) fail "Choose an LTO mode of yes, no, full or thin." ;;
                esac
                shift ;;
            --no-pgo) pgo=no; build_option=yes ;;
            -h|--help) usage; exit 0 ;;
            *) fail "Unknown option: $1" ;;
        esac
        shift
    done
    if [[ $set_default == yes && ( $cleanup == yes || $list_only == yes ) ]]; then
        fail "Use --install separately from --cleanup or --list."
    fi
    if [[ $cleanup == yes && ( $build_option == yes || $list_only == yes ) ]]; then
        fail "Cleanup only accepts --version. Use -C or --clang for Clang builds."
    fi
    [[ $lto != thin || $compiler == clang ]] || fail "ThinLTO requires --clang."
    if [[ $lto == auto && $pgo == no ]]; then lto=no; fi
}

prepare_download() {
    local bashrc_output from_bashrc
    local -a missing=()
    if [[ $list_only == no ]]; then
        if ! command -v curl >/dev/null; then missing+=(curl ca-certificates); fi
        if ! command -v tar >/dev/null; then missing+=(tar); fi
        if ! command -v awk >/dev/null; then missing+=(gawk); fi
        if ! command -v xz >/dev/null; then
            if [[ $manager == apt ]]; then missing+=(xz-utils); else missing+=(xz); fi
        fi
        install_missing "${missing[@]}"
        require_commands tar xz awk
    fi
    require_commands curl sed sort
    # A browser User-Agent: the user's own USER_AGENT, else the current Chrome one.
    # The markers separate the value from anything ~/.bashrc itself prints.
    if [[ -n ${USER_AGENT:-} ]]; then
        valid_user_agent "$USER_AGENT" ||
            fail "USER_AGENT is set but is not one line of 8 to 512 printable ASCII characters. Set it to a browser User-Agent string, or unset it to look one up, then run this again."
    else
        bashrc_output=$(timeout 15 bash -ic 'printf "\n__USER_AGENT__=%s\n__USER_AGENT_END__\n" "${USER_AGENT:-}"' </dev/null 2>/dev/null) || bashrc_output=""
        USER_AGENT=""
        if [[ $bashrc_output == *__USER_AGENT__=*$'\n'__USER_AGENT_END__* ]]; then
            from_bashrc=${bashrc_output##*__USER_AGENT__=}
            from_bashrc=${from_bashrc%%$'\n'__USER_AGENT_END__*}
            if valid_user_agent "$from_bashrc"; then
                USER_AGENT=$from_bashrc
            elif [[ -n $from_bashrc ]]; then
                printf '%s\n' >&2 "Ignoring USER_AGENT from ~/.bashrc: it is not one line of 8 to 512 printable ASCII characters. Looking one up instead."
            fi
        fi
    fi
    if [[ -z $USER_AGENT ]]; then
        USER_AGENT=$(chrome_user_agent) ||
            fail "Could not get a browser User-Agent for the downloads; the reason is above. For a network error, check the internet connection. Then run this again, or export USER_AGENT with a browser User-Agent string."
        valid_user_agent "$USER_AGENT" ||
            fail "The User-Agent lookup finished but printed no valid User-Agent, so the download may have been cut short. Run this again, or export USER_AGENT with a browser User-Agent string."
    fi
}

fetch() {
    curl -q -fsSL --proto '=https' --connect-timeout 10 --max-time 180 \
        --retry 2 --user-agent "$USER_AGENT" "$1"
}

list_versions() {
    fetch "$base/downloads/source/" |
        sed -nE 's@.*href="https://www\.python\.org/ftp/python/(3\.[0-9]+\.[0-9]+)/Python-\1\.tar\.xz".*@\1@p' |
        LC_ALL=C sort -Vu
}

download_source() {
    local page checksum digest archive
    archive="Python-$python_version.tar.xz"
    page=$(fetch "$base/downloads/release/python-${python_version//./}/")
    checksum=$(awk -v file="/$archive\"" '
        index($0, file) && /<td/ { source=1 }
        source && /class="checksum"/ {
            gsub(/<[^>]*>|[[:space:]]/, "")
            print
            exit
        }
        /<\/tr>/ { source=0 }
    ' <<<"$page")
    case ${#checksum} in
        64) digest=sha256sum ;;
        32)
            # Older releases publish only an MD5 transfer check. HTTPS provides authenticity.
            digest=md5sum ;;
        *) fail "No published checksum for $archive." ;;
    esac
    [[ $checksum =~ ^[[:xdigit:]]+$ ]] || fail "Invalid checksum for $archive."
    obtain_archive "$archive" "$digest" "$checksum"
    tar -xJf "$archive" --no-same-owner
}

obtain_archive() {
    local archive digest checksum cache dir src
    archive=$1
    digest=$2
    checksum=$3
    cache="/tmp/python3-sources-$UID"
    mkdir -m 700 -- "$cache" 2>/dev/null || [[ -d $cache ]] || fail "Cannot create $cache"
    [[ -d $cache && ! -L $cache && -O $cache && $(stat -c %a "$cache") == 700 ]] ||
        fail "Refusing unsafe archive directory: $cache"

    # Verify a private snapshot so a change to the original cannot affect extraction.
    for dir in "$cache" "$OLDPWD" "$script_dir" "$HOME/Downloads" "$HOME/tmp" /tmp; do
        [[ -n $dir ]] || continue
        src="$dir/$archive"
        [[ -f $src && ! -L $src && -r $src ]] || continue
        [[ $dir != /tmp || -O $src ]] || continue
        if cp --reflink=auto -- "$src" "$archive" &&
           "$digest" --status -c - <<<"$checksum  $archive"; then
            printf 'Reusing verified archive: %s\n' "$src"
            if [[ $dir == "$cache" ]]; then return 0; fi
            break
        fi
        printf 'Skipping invalid archive: %s\n' "$src" >&2
        rm -f -- "$archive"
    done
    if [[ ! -f $archive ]]; then
        printf 'Downloading %s...\n' "$archive"
        fetch "$base/ftp/python/$python_version/$archive" >"$archive"
        "$digest" -c - <<<"$checksum  $archive" || fail "Checksum mismatch for $archive."
    fi
    # Both locations are on /tmp. Publish only a complete, verified archive.
    ln -- "$archive" "$archive.ready"
    mv -fT -- "$archive.ready" "$cache/$archive"
}

detect_distribution() {
    local family key value id like release
    id="" like="" distribution=Linux
    release=/etc/os-release
    if [[ ! -r $release ]]; then release=/usr/lib/os-release; fi
    while IFS='=' read -r key value; do
        value=${value%\"}
        value=${value#\"}
        value=${value%\'}
        value=${value#\'}
        case $key in
            ID) id=$value ;;
            ID_LIKE) like=$value ;;
            PRETTY_NAME) distribution=$value ;;
        esac
    done <"$release"
    local -a families=()
    read -ra families <<<"$id $like"
    for family in "${families[@]}"; do
        case $family in
            debian|ubuntu|linuxmint|lmde) manager="apt"; return ;;
            arch|cachyos|manjaro) manager=pacman; return ;;
            fedora|rhel|centos|rocky|almalinux|ol|amzn)
                manager=dnf
                if ! command -v dnf >/dev/null; then
                    if command -v dnf5 >/dev/null; then manager=dnf5; else manager=yum; fi
                fi
                return ;;
        esac
    done
    fail "Unsupported distribution: $distribution. Expected a Debian, Arch or Fedora/RHEL family system."
}

have_tools() {
    local tool
    for tool in "$@"; do
        command -v "$tool" >/dev/null || return 1
    done
}

install_missing() {
    local -a apt=()
    (( $# )) || return 0
    case $manager in
        apt)
            apt=(sudo env DEBIAN_FRONTEND=noninteractive apt)
            if ! run "${apt[@]}" install -y "$@"; then
                run "${apt[@]}" update
                run "${apt[@]}" install -y "$@"
            fi ;;
        pacman) run sudo pacman -S --needed "$@" ;;
        dnf|dnf5|yum)
            run sudo "$manager" install -y "$@" ||
                fail "Check the enabled $distribution repositories for the missing development packages." ;;
    esac
}

install_required_packages() {
    local pkg status result llvm_tool
    local -a packages=() missing=() optional=()
    local -A installed=()
    if [[ $compiler == clang ]]; then
        # A custom Clang may have matching helpers outside PATH and newer than APT's LLVM.
        if command -v clang >/dev/null; then
            llvm_tool=$(clang -print-prog-name=llvm-ar)
            if [[ $llvm_tool == /* && -x $llvm_tool ]]; then PATH="${llvm_tool%/*}:$PATH"; fi
        else
            packages+=(clang)
        fi
        if [[ $pgo == yes ]] && ! command -v llvm-profdata >/dev/null; then
            packages+=(llvm)
        elif [[ $lto != no ]] && ! have_tools llvm-ar llvm-ranlib; then
            packages+=(llvm)
        fi
        if [[ $lto != no ]] && ! command -v ld.lld >/dev/null; then packages+=(lld); fi
    fi
    if [[ $manager == apt ]]; then
        require_commands dpkg-query
        packages+=(build-essential pkg-config libbz2-dev libexpat1-dev libffi-dev
            libgdbm-compat-dev libgdbm-dev liblzma-dev libncurses-dev libreadline-dev
            libsqlite3-dev libssl-dev libzstd-dev tk-dev uuid-dev zlib1g-dev)
        if (( ${minor#3.} >= 15 )) && apt-cache show libmpdec-dev >/dev/null 2>&1; then
            packages+=(libmpdec-dev)
        fi
        # An exact query returns 1 if any requested package is missing.
        result=$(dpkg-query -W -f='${Package} ${db:Status-Status}\n' "${packages[@]}" 2>/dev/null) ||
            [[ $? == 1 ]] || fail "Cannot read the dpkg database."
        while read -r pkg status; do
            if [[ $status == installed ]]; then installed[$pkg]=1; fi
        done <<<"$result"
        for pkg in "${packages[@]}"; do
            if [[ ! -v installed[$pkg] ]]; then missing+=("$pkg"); fi
        done
    elif [[ $manager == pacman ]]; then
        packages+=(gcc make pkgconf bzip2 expat libffi gdbm xz ncurses readline
            sqlite openssl zstd tk util-linux-libs zlib)
        if (( ${minor#3.} < 15 )) && pacman -T 'openssl>=4' >/dev/null; then
            packages+=(openssl-3)
        fi
        if (( ${minor#3.} >= 15 )); then packages+=(mpdecimal); fi
        result=$(pacman -T "${packages[@]}") || [[ $? == 127 ]] || fail "Cannot check Arch packages."
        if [[ -n $result ]]; then
            mapfile -t missing <<<"$result"
        fi
    elif [[ $manager == dnf || $manager == dnf5 || $manager == yum ]]; then
        require_commands rpm
        packages+=(gcc make pkgconf-pkg-config glibc-devel bzip2-devel expat-devel
            libffi-devel xz-devel ncurses-devel readline-devel
            sqlite-devel libzstd-devel tk-devel libuuid-devel zlib-devel)
        # Fedora 45 ships OpenSSL 4 by default and offers 3.x headers separately.
        if (( ${minor#3.} < 15 )) &&
           { rpm -q openssl3-devel || "$manager" -q list --available openssl3-devel; } >/dev/null 2>&1; then
            packages+=(openssl3-devel)
        else
            packages+=(openssl-devel)
        fi
        if [[ $compiler == clang && $pgo == yes ]]; then packages+=(compiler-rt); fi
        for pkg in "${packages[@]}"; do
            if ! rpm -q --whatprovides "$pkg" >/dev/null 2>&1; then missing+=("$pkg"); fi
        done
        # Enterprise Linux can put these headers in a disabled CodeReady Builder repository.
        optional=(gdbm-devel)
        if (( ${minor#3.} >= 15 )); then optional+=(mpdecimal-devel); fi
        for pkg in "${optional[@]}"; do
            if rpm -q --whatprovides "$pkg" >/dev/null 2>&1; then continue; fi
            if "$manager" -q list --available "$pkg" >/dev/null 2>&1; then
                missing+=("$pkg")
            else
                printf 'Optional package %s unavailable in enabled repositories.\n' "$pkg" >&2
            fi
        done
    fi
    install_missing "${missing[@]}"
}

compiler_supports() {
    "$CC" -O3 -Werror "$@" -x c - -o "$workspace/cc-probe" \
        <<< $'#include <stdio.h>\nint main(void) { return 0; }' >/dev/null 2>&1 &&
        "$workspace/cc-probe"
}

# CPython profiles a static library and then recompiles it with the collected data.
probe_toolchain() {
    local ar ranlib pass dir mode
    local -a compile=() link=() instrument=() profile=() passes=()
    dir="$workspace/probe-$lto"
    mkdir -p "$dir" || return 1
    read -ra compile <<<"$CFLAGS $CPPFLAGS $CFLAGS_NODIST"
    read -ra link <<<"$LDFLAGS"
    compile+=(-std=c11 -Werror)
    ar=ar ranlib=ranlib
    if [[ $lto != no ]]; then
        if [[ $compiler == clang ]]; then
            have_tools llvm-ar llvm-ranlib ld.lld || return 1
            ar=llvm-ar ranlib=llvm-ranlib
            mode=$lto
            if [[ $mode == yes ]]; then
                if (( ${minor#3.} >= 12 )); then mode=thin; else mode=full; fi
            fi
            compile+=("-flto=$mode")
            link+=("-flto=$mode" -fuse-ld=lld)
        else
            if have_tools gcc-ar gcc-ranlib; then ar=gcc-ar ranlib=gcc-ranlib; fi
            compile+=(-flto -fuse-linker-plugin -ffat-lto-objects)
            link+=(-flto -fuse-linker-plugin)
        fi
    fi
    passes=(build)
    if [[ $pgo == yes ]]; then
        passes=(generate use)
        if [[ $compiler == clang ]]; then
            instrument=(-fprofile-instr-generate)
            profile=("-fprofile-instr-use=$dir/code.profdata")
        else
            instrument=(-fprofile-generate)
            profile=(-fprofile-use -fprofile-correction)
        fi
    fi
    # A fused multiply-subtract can change the imaginary part of z / z.
    cat >"$dir/probe.c" <<'C'
#include <stdio.h>
static volatile double a = 3.0, b = 1.0;
int probe(void) {
    double x = a, y = b, q = y / x;
    return (y - x * q) / (x + y * q) != 0.0;
}
C
    for pass in "${passes[@]}"; do
        if [[ $pass == use ]]; then
            compile+=("${profile[@]}")
            instrument=()
        fi
        "$CC" "${compile[@]}" "${instrument[@]}" -c "$dir/probe.c" -o "$dir/probe.o" || return 1
        "$ar" rc "$dir/probe.a" "$dir/probe.o" || return 1
        "$ranlib" "$dir/probe.a" || return 1
        "$CC" "${link[@]}" "${instrument[@]}" -x c - -x none "$dir/probe.a" -o "$dir/run" \
            <<<'int probe(void); int main(void) { return probe(); }' || return 1
        LLVM_PROFILE_FILE="$dir/code.profraw" "$dir/run" || return 1
        if [[ $pass == generate && $compiler == clang ]]; then
            llvm-profdata merge -o "$dir/code.profdata" "$dir/code.profraw" || return 1
        fi
    done
    if [[ $lto != no ]]; then
        AR=$ar RANLIB=$ranlib
        export AR RANLIB
        if [[ $compiler == clang ]]; then LDFLAGS+=" -fuse-ld=lld"; fi
    fi
}

select_optimizations() {
    local arch flag requested
    local -a native=()
    CC=$compiler
    arch=$(uname -m)
    case $arch in
        aarch64|arm*|ppc*|powerpc*) native=(-mcpu=native -march=native -mtune=native) ;;
        *) native=(-march=native -mtune=native) ;;
    esac
    compiler_supports || fail "$CC cannot compile and run a program in $workspace. Check the compiler and /tmp mount options."
    CFLAGS_NODIST=""
    for flag in "${native[@]}"; do
        if compiler_supports "$flag"; then
            CFLAGS_NODIST=$flag
            break
        fi
    done
    CFLAGS_NODIST+=" -ffp-contract=off"
    for flag in -fstack-clash-protection -fno-plt; do
        if compiler_supports "$flag"; then CFLAGS_NODIST+=" $flag"; fi
    done
    CFLAGS="-O3 -pipe -fstack-protector-strong -Wformat -Werror=format-security"
    CPPFLAGS="-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=2"
    if compiler_supports -U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3; then
        CPPFLAGS="-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3"
    fi
    LDFLAGS="-Wl,-O1,--as-needed,-z,relro,-z,now"
    if [[ $compiler == clang && $pgo == yes ]]; then require_commands llvm-profdata; fi
    requested=$lto
    if [[ $lto == auto ]]; then
        lto=yes
        if [[ $compiler == clang ]] && (( ${minor#3.} >= 11 )); then
            lto=thin
        fi
    fi
    if ! probe_toolchain; then
        [[ $requested == auto && $lto != no ]] || fail "$CC failed the build probe (PGO $pgo, LTO $lto)."
        printf 'Retrying the %s build probe without LTO.\n' "$CC" >&2
        lto=no
        probe_toolchain || fail "$CC failed the build probe without LTO."
    fi
    export CC CFLAGS CFLAGS_NODIST CPPFLAGS LDFLAGS
    printf 'CPU %s | %s | PGO %s | LTO %s\n' "$arch" "$CC" "$pgo" "$lto"
    printf 'CPython flags: %s\n' "$CFLAGS_NODIST"
}

build_python() {
    local -a args=()
    if [[ -x /usr/lib/ccache/$compiler ]]; then PATH="/usr/lib/ccache:$PATH"; fi
    select_optimizations
    args=("--prefix=$prefix" --disable-test-modules --with-ensurepip=no
        "--with-lto=$lto" --with-openssl-rpath=auto --with-ssl-default-suites=openssl)
    if [[ $pgo == yes ]]; then args+=(--enable-optimizations); fi
    # Python 3.15 requires an explicit choice to use its bundled decimal library.
    if [[ $minor == 3.15 ]] && ! pkg-config --atleast-version=2.5.0 libmpdec; then
        args+=(--without-system-libmpdec)
    fi
    # Arch's OpenSSL 4 lacks TLSv1_method, still used by CPython 3.14.11.
    if (( ${minor#3.} < 15 )) && [[ -f /usr/lib/openssl-3/pkgconfig/openssl.pc ]]; then
        PKG_CONFIG_PATH="/usr/lib/openssl-3/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
        export PKG_CONFIG_PATH
        printf 'Using OpenSSL %s for Python %s\n' "$(pkg-config --modversion openssl)" "$python_version"
    fi
    mkdir build
    cd build
    run "../Python-$python_version/configure" "${args[@]}"
    unset CFLAGS CPPFLAGS LDFLAGS
    # GCC LTO can append -g during configure. Apply -g0 after those flags.
    CFLAGS_NODIST=-g0
    run make -j"$jobs"
    # CPython can finish make after renaming a module that failed to import.
    run ./python -I -B -c 'import _hashlib, ssl; print(ssl.OPENSSL_VERSION)'
    # CPython's install depends on the phony all target. Reuse the completed build.
    run make -o all install "DESTDIR=$workspace/stage" "COMPILEALL_OPTS=-j$jobs"
}

verify_python() {
    local binary version
    binary="$1/bin/python$minor"
    version=$("$binary" -I --version)
    [[ $version == "Python $python_version" ]] || fail "Unexpected interpreter: $version"
    "$binary" -I -B -c 'import bz2, ctypes, ensurepip, hashlib, lzma, sqlite3, ssl, zlib'
}

install_pip() {
    local pip_root
    pip_root="$workspace/pip"
    # pip checks the final interpreter when it generates each launcher.
    PATH="$pip_root$prefix/bin:$PATH" run "$prefix/bin/python$minor" -I -m ensurepip --upgrade --root "$pip_root"
    if [[ -d $pip_root$prefix ]]; then
        run sudo cp -a --no-preserve=ownership "$pip_root$prefix/." "$prefix/"
    fi
}

verify_pip() {
    local launcher
    for launcher in "$prefix/bin/pip3" "$prefix/bin/pip$minor"; do
        [[ -x $launcher && $(head -n 1 "$launcher") == "#!$prefix/bin/python$minor" ]] ||
            fail "Invalid pip launcher: $launcher"
    done
    run "$prefix/bin/python$minor" -I -B -m pip --version
}

managed_prefix() {
    local dir version mm config
    dir=$1
    version=${dir##*/python3-}
    mm=${version%.*}
    [[ -d $dir && ! -L $dir ]] || return 1
    if [[ -f $dir/.build-python3 && ! -L $dir/.build-python3 ]]; then
        [[ $(<"$dir/.build-python3") == "$dir" ]]
        return
    fi

    # Older releases recorded the install prefix and configure options in CPython's Makefile.
    for config in "$dir/lib/python$mm"/config-*/Makefile; do
        [[ -f $config && ! -L $config ]] || continue
        if grep -F -- "'--prefix=$dir'" "$config" |
            grep -F -- "'--disable-test-modules'" |
            grep -F -- "'--with-openssl-rpath=auto'" |
            grep -F -- "'--with-ssl-default-suites=openssl'" >/dev/null; then
            return 0
        fi
    done
    return 1
}

link_source() {
    case $1 in
        bin/python|bin/pip) printf '%s3\n' "$1" ;;
        *) printf '%s\n' "$1" ;;
    esac
}

show_cleanup_links() {
    local label dir link name left
    label=$1
    dir=$2
    shift 2
    left=""
    for link in "$@"; do
        [[ ${link%/*} == "$dir" ]] || continue
        if [[ -n $label ]]; then
            printf '\n  %s%-18s%s%s\n' "$heading" "$label" "$reset" "$dir"
            label=""
        fi
        printf -v name '%q' "${link##*/}"
        if [[ -n $left ]]; then
            printf '    %-22s  %s\n' "$left" "$name"
            left=""
        else
            left=$name
        fi
    done
    if [[ -n $left ]]; then printf '    %s\n' "$left"; fi
}

check_install_paths() {
    local dir
    for dir in /usr/local/programs /usr/local/bin /usr/local/include /usr/local/lib/pkgconfig; do
        [[ $(realpath -m -- "$dir") == "$dir" ]] || fail "Refusing redirected directory: $dir"
    done
}

show_python_defaults() {
    local name path
    # Ignore active environments when checking the system command search path.
    printf '\n  %sSystem defaults%s\n' "$heading" "$reset"
    for name in python python3; do
        path=$(PATH=/usr/local/bin:/usr/bin:/bin type -P "$name") || path=""
        if [[ -z $path ]]; then
            printf '    %-10s%sUnavailable on this system%s\n' "$name" "$yellow" "$reset"
        elif [[ $path -ef /usr/bin/$name ]]; then
            printf '    %-10s%s  %s(OS)%s\n' "$name" "$path" "$green" "$reset"
        else
            printf '    %-10s%s  (unchanged)\n' "$name" "$path"
        fi
    done
    printf '  Open a new terminal to clear cached command paths.\n'
    printf '  Active environments still take priority.\n\n'
}

cleanup_installations() {
    local dir version mm link relative target answer site config snapshot summary
    local -a trees=() links=() paths=() defaults=()
    local -A selected=()
    config=/etc/ld.so.conf.d/custom_python3.conf

    check_install_paths
    for dir in /usr/local/programs/python3-*; do
        version=${dir##*/python3-}
        [[ $version =~ $version_re && ( -z $python_version || $version == "$python_version" ) ]] || continue
        if managed_prefix "$dir"; then
            trees+=("$dir")
            selected[$version]=1
        else
            printf 'Skipping unrecognized installation: %s\n' "$dir" >&2
        fi
    done

    # Match the exact absolute links created by publish_python, including broken ones.
    for link in /usr/local/bin/* /usr/local/lib/pkgconfig/*.pc /usr/local/include/python3.*; do
        [[ -L $link ]] || continue
        target=$(readlink -- "$link")
        relative=$(link_source "${link#/usr/local/}")
        dir=${target%/"$relative"}
        version=${dir##*/python3-}
        [[ $version =~ $version_re && ( -z $python_version || $version == "$python_version" ) ]] || continue
        [[ $target == "/usr/local/programs/python3-$version/$relative" ]] || continue
        [[ -v selected[$version] || ( ! -e $dir && ! -L $dir ) ]] || continue
        links+=("$link")
        case $link in
            /usr/local/bin/python|/usr/local/bin/python3) defaults+=("$link") ;;
        esac
        selected[$version]=1
    done

    if [[ -f $config && ! -L $config ]]; then
        target=$(<"$config")
        dir=${target%%/lib/*}
        version=${dir##*/python3-}
        if [[ $version =~ $version_re && ( -z $python_version || $version == "$python_version" ) &&
              $target == "/usr/local/programs/python3-$version/lib/python${version%.*}/lib-dynload" &&
              ( -v selected[$version] || ( ! -e $dir && ! -L $dir ) ) ]]; then
            selected[$version]=1
        else
            config=""
        fi
    else
        config=""
    fi

    printf '\n  %sPython cleanup%s\n' "$bold" "$reset"
    if (( ${#selected[@]} == 0 )); then
        printf '  %sNothing to remove.%s No managed files found%s.\n' \
            "$green" "$reset" "${python_version:+ for Python $python_version}"
        show_python_defaults
        return 0
    fi
    paths=("${trees[@]}" "${links[@]}" ${config:+"$config"})
    snapshot=$(stat -c '%d:%i:%z' -- "${paths[@]}")
    summary=""
    if (( ${#trees[@]} )); then
        summary="${#trees[@]} installation"
        if (( ${#trees[@]} > 1 )); then summary+=s; fi
    fi
    if (( ${#links[@]} )); then
        summary+="${summary:+, }${#links[@]} symbolic link"
        if (( ${#links[@]} > 1 )); then summary+=s; fi
    fi
    if [[ -n $config ]]; then summary+="${summary:+, }1 linker file"; fi
    printf '  %s\n' "$summary"
    if (( ${#trees[@]} )); then
        printf '\n'
        for dir in "${trees[@]}"; do
            printf '  %s%-18s%s%s\n' "$heading" "Python ${dir##*/python3-}" "$reset" "$dir"
        done
    fi
    show_cleanup_links 'Commands' /usr/local/bin "${links[@]}"
    show_cleanup_links 'Package metadata' /usr/local/lib/pkgconfig "${links[@]}"
    show_cleanup_links 'Headers' /usr/local/include "${links[@]}"
    if [[ -n $config ]]; then
        printf '\n  %s%-18s%s%s\n' "$heading" 'Linker settings' "$reset" "$config"
    fi
    if (( ${#defaults[@]} )); then
        printf '\n  %sRestore OS defaults%s\n' "$heading" "$reset"
        for link in "${defaults[@]}"; do
            if [[ -x /usr/bin/${link##*/} ]]; then
                printf '    %-10s/usr/bin/%s\n' "${link##*/}" "${link##*/}"
            else
                printf '    %-10s%sNo OS command installed%s\n' "${link##*/}" "$yellow" "$reset"
            fi
        done
    fi
    printf '\n  %sPermanent deletion%s\n' "$red" "$reset"
    if (( ${#trees[@]} )); then
        printf '    This removes every file in each listed installation.\n'
    fi
    printf '    User package directories are kept unless empty.\n\n'
    printf '  Type %syes%s to remove or press %sEnter%s to cancel: ' "$yellow" "$reset" "$bold" "$reset"
    if ! read -r answer || [[ $answer != yes ]]; then
        printf '\n  %sCancelled.%s No files were removed.\n\n' "$yellow" "$reset"
        return 0
    fi
    printf '\n'
    sudo -v
    # Another installation can repoint a shared link during either prompt.
    [[ $(stat -c '%d:%i:%z' -- "${paths[@]}") == "$snapshot" ]] ||
        fail "An installation or link changed. Run cleanup again to review the new paths."
    if (( ${#links[@]} )); then sudo rm -f -- "${links[@]}"; fi
    # Removing our overrides restores the distribution commands without editing /usr/bin.
    for link in "${defaults[@]}"; do
        [[ ! -e $link && ! -L $link ]] || fail "Default override still exists: $link"
    done
    if [[ -n $config ]]; then
        sudo rm -f -- "$config"
        sudo ldconfig
    fi
    if (( ${#trees[@]} )); then sudo rm -rf --one-file-system -- "${trees[@]}"; fi
    for version in "${!selected[@]}"; do
        mm=${version%.*}
        if compgen -G "/usr/local/programs/python3-$mm.*" >/dev/null; then continue; fi
        site="$HOME/.local/lib/python$mm"
        if [[ -d $site/site-packages && ! -L $site && ! -L $site/site-packages ]]; then
            rmdir --ignore-fail-on-non-empty -- "$site/site-packages" "$site"
        fi
    done
    printf '  %sCleanup complete%s    %s removed\n' "$green" "$reset" "$summary"
    show_python_defaults
}

configure_conda() {
    local exe settings
    exe=${CONDA_EXE:-}
    if [[ ! -x $exe ]]; then
        exe=$(type -P conda) || return 0
    fi
    settings=$("$exe" config --show auto_activate default_activation_env)
    if grep -Fxq 'default_activation_env: base' <<<"$settings" &&
       grep -Fxq 'auto_activate: True' <<<"$settings"; then
        run "$exe" config --file "$HOME/.condarc" --set auto_activate false
        printf '  Conda base will no longer start automatically.\n'
    fi
}

python_abi() {
    # Ignore user paths and existing .pth files while comparing the interpreters.
    "$1" -I -B -S -c 'import sys, sysconfig
print("%d.%d" % sys.version_info[:2], sysconfig.get_config_var("SOABI") or "")'
}

configure_system_packages() {
    local site pth packages lib64 system_abi custom_abi
    site="$prefix/lib/python$minor/site-packages"
    pth="$site/build-python3-system.pth"
    packages="/usr/lib/python$minor/site-packages"
    lib64="/usr/lib64/python$minor/site-packages"
    if [[ -f /etc/debian_version ]]; then
        packages=/usr/lib/python3/dist-packages
    elif [[ -d $lib64 && ! $lib64 -ef $packages ]]; then
        # RPM distributions can split native extensions and pure Python modules.
        packages="$lib64"$'\n'"$packages"
    fi
    [[ $set_default == yes || -e $pth || -L $pth ]] || return 0
    [[ $(realpath -e -- "$site") == "$site" ]] || fail "Unexpected Python package directory: $site"
    if [[ -e $pth || -L $pth ]]; then
        [[ -f $pth && ! -L $pth && $(<"$pth") == "$packages" ]] ||
            fail "Refusing to replace an unrecognized file: $pth"
    fi

    # Debian and Ubuntu share one path across releases, so check the OS interpreter itself.
    if [[ -x /usr/bin/python3 && -d ${packages%%$'\n'*} ]] &&
       system_abi=$(python_abi /usr/bin/python3) &&
       custom_abi=$(python_abi "$prefix/bin/python$minor") &&
       [[ $system_abi == "$minor "?* && $system_abi == "$custom_abi" ]]; then
        if [[ ! -f $pth ]]; then
            run sudo install -m 0644 -T /dev/stdin "$pth" <<<"$packages"
        fi
        printf '  %sOS packages%s       %s\n' "$heading" "$reset" "$packages"
    else
        if [[ -f $pth ]]; then run sudo rm -- "$pth"; fi
        printf '  %sOS packages%s       No compatible system package directory\n' "$yellow" "$reset"
    fi
}

publish_python() {
    local stage relative file link old source
    local -a links=()
    stage=$1
    check_install_paths
    verify_python "$stage"
    if [[ -e $prefix || -L $prefix ]]; then
        managed_prefix "$prefix" || fail "Refusing to take over $prefix."
    fi
    links=("bin/pip$minor")
    for file in "$stage"/bin/{python,idle,pydoc}"$minor" "$stage/bin/python$minor-config" \
                "$stage"/lib/pkgconfig/python-"$minor"*.pc "$stage/include/python$minor"; do
        [[ -e $file || -L $file ]] || continue
        links+=("${file#"$stage"/}")
    done
    if [[ $set_default == yes ]]; then
        for relative in bin/{idle3,pydoc3,python3-config} lib/pkgconfig/python3{,-embed}.pc; do
            if [[ -e $stage/$relative ]]; then links+=("$relative"); fi
        done
        links+=(bin/pip3 bin/pip bin/python3 bin/python)
    fi
    for relative in "${links[@]}"; do
        link="/usr/local/$relative"
        if [[ -L $link ]]; then
            source=$(link_source "$relative")
            old=$(readlink -- "$link")
            [[ $old == /usr/local/programs/python3-*/"$source" ]] || fail "Unmanaged link: $link"
            old=${old%/"$source"}
            if [[ ! ${old#/usr/local/programs/python3-} =~ $version_re ]] || ! managed_prefix "$old"; then
                fail "Unmanaged link already exists: $link"
            fi
        elif [[ -e $link ]]; then
            fail "Refusing to replace $link."
        fi
    done
    run sudo mkdir -p "$prefix" /usr/local/{bin,lib/pkgconfig,include}
    if [[ $stage != "$prefix" ]]; then
        printf '%s\n' "$prefix" >"$stage/.build-python3"
        run sudo cp -a --no-preserve=ownership "$stage/." "$prefix/"
        verify_python "$prefix"
        install_pip
    fi
    verify_pip
    if [[ $set_default == yes ]]; then
        [[ "$prefix/bin/python3" -ef "$prefix/bin/python$minor" ]] ||
            fail "python3 does not resolve to Python $python_version."
    fi
    configure_system_packages
    for relative in "${links[@]}"; do
        source=$(link_source "$relative")
        run sudo ln -sfnT "$prefix/$source" "/usr/local/$relative"
        [[ /usr/local/$relative -ef "$prefix/$source" ]] || fail "Broken link: /usr/local/$relative"
    done
    mkdir -p "$HOME/.local/lib/python$minor/site-packages"
    printf '\nPython %s installed at %s/bin/python%s\n' "$python_version" "$prefix" "$minor"
    if [[ $set_default == yes ]]; then
        configure_conda
        printf '  %sDefault Python%s    %s (python and python3)\n' "$green" "$reset" "$python_version"
        printf '  Open a new terminal. Active environments take priority.\n'
    fi
}

main() {
    local versions script_dir
    parse_arguments "$@"
    if [[ $list_only == no ]]; then
        (( EUID != 0 )) || fail "Run as a regular user without sudo."
        if [[ $cleanup == yes ]]; then
            cleanup_installations
            return
        fi
        require_commands sudo
        detect_distribution
        require_commands "$manager"
    fi
    if [[ $list_only == yes || -z $python_version ]]; then
        prepare_download
        versions=$(list_versions)
        [[ -n $versions ]] || fail "No stable Python 3 XZ releases found."
        if [[ $list_only == yes ]]; then
            printf '%s\n' "$versions"
            return
        fi
        python_version=${versions##*$'\n'}
    fi
    minor=${python_version%.*}
    prefix="/usr/local/programs/python3-$python_version"
    if [[ $set_default == yes && $build_option == no ]] && managed_prefix "$prefix"; then
        printf 'Using installed Python %s. Skipping compilation.\n' "$python_version"
        publish_python "$prefix"
        return
    fi
    jobs=${JOBS-$(nproc)}
    [[ $jobs =~ ^[1-9][0-9]{0,3}$ ]] || fail "JOBS must be between 1 and 9999."
    if [[ -z ${versions:-} ]]; then prepare_download; fi
    printf 'Python installer %s | Python %s | %s | %s jobs\n' \
        "$script_ver" "$python_version" "$distribution" "$jobs"
    umask 022
    unset PYTHONHOME PYTHONPATH PYTHONUSERBASE VIRTUAL_ENV
    workspace=$(mktemp -d -- /tmp/python3-build.XXXXXXXX) || exit 1
    TMPDIR=$workspace
    export TMPDIR
    printf 'Build directory: %s\n' "$workspace" >&2
    trap 'rm -rf -- "$workspace"' EXIT
    script_dir=$(dirname -- "$(realpath -- "$0")")
    if [[ $script_dir == "$PWD" ]]; then script_dir=""; fi
    cd "$workspace"
    download_source
    run sudo -v
    install_required_packages
    require_commands "$compiler" make pkg-config
    build_python
    publish_python "$workspace/stage$prefix"
}

# Parse the exit with the call so Bash never reads a changed file after a long build.
{
    main "$@"
    exit "$?"
}
