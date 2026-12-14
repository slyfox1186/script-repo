#!/usr/bin/env bash
set -Eeuo pipefail

# GitHub: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/github-projects/build-curl.sh
# Purpose: Build a cURL release from source with HTTP/3, tuned for the host CPU, on the Debian,
#          Arch, Red Hat and SUSE families
# Updated: 12.13.2026
# Version: 2.0

script_version="2.0"
script_name="${0##*/}"
programs_dir="/usr/local/programs"
bin_link="/usr/local/bin/curl"
pc_dir="/usr/local/lib/pkgconfig"
marker_name=".build-curl"

mode="install"
compiler="gcc"
curl_version=""
prefix_override=""
install_dir=""
workspace=""
pkg_mgr=""
pkg_hint=""
pkg_install=()
pkg_refresh=()
jobs=""
libssh2_version=""
nghttp3_version=""
ngtcp2_version=""
openssl_version=""
http3="no"
http3_reason=""
features_on=()
features_off=()
curl_feature_flags=()

heading="" bold="" green="" yellow="" red="" reset=""
if [[ -t 1 && ! -v NO_COLOR && ${TERM:-} != dumb ]]; then
    heading=$'\e[1;36m' bold=$'\e[1m' green=$'\e[32m'
    yellow=$'\e[1;33m' red=$'\e[1;31m' reset=$'\e[0m'
fi

usage() {
    cat <<EOF

  ${bold}cURL source installer  v$script_version${reset}   Debian, Arch, Red Hat and SUSE families

  ${heading}Quick start${reset}
    ${green}./$script_name${reset}                   Install the latest cURL release
    ${green}./$script_name --list${reset}            Browse releases
    ${green}./$script_name -v 8.24.0${reset}         Install cURL 8.24.0

  ${heading}Options${reset}
    ${bold}-v, --version=X.Y.Z${reset}     Select a release
    ${bold}-p, --prefix=DIR${reset}        Install directory (also --preset)
                            Default $programs_dir/curl-VERSION
    ${bold}-C, --clang${reset}             Build with Clang instead of GCC
    ${bold}-l, --list${reset}              List releases without installing
    ${bold}-h, --help${reset}              Show this guide

  ${heading}Cleanup${reset}
    ${bold}-c, --cleanup${reset}           Remove everything this script installed
                            (also --uninstall)
    Deletes every cURL install it made, the command link, pkg-config
    links from older versions and build files left in /tmp.
    Add -v X.Y.Z or --prefix=DIR to remove a single install.
    An install in a custom directory is found through the command link.
    Review the list and type yes to confirm.

  ${heading}Environment${reset}
    ${bold}CPU_THREADS=N${reset}           Parallel build jobs (default: every core)
    ${bold}NO_COLOR=1${reset}              Plain output

  ${heading}What gets built${reset}
    cURL with static libssh2, linked to the OpenSSL that pkg-config finds.
    HTTP/3 through nghttp3 and ngtcp2 with OpenSSL 3.5+ and cURL 8.14+.
    Brotli, Zstandard, IDN, PSL, HTTP/2, LDAP and GSS-API support.
    Compiled for this CPU with every hardening flag the compiler accepts.

  ${heading}Supported systems${reset}
    Debian family           Debian, Ubuntu, Linux Mint (apt)
    Arch family             Arch Linux, CachyOS (pacman)
    Red Hat family          RHEL and its rebuilds, Fedora (dnf, yum)
    SUSE family             openSUSE (zypper)
    Missing build packages are installed with the system package manager.

  ${heading}Examples${reset}
    Clang build             ${green}./$script_name --clang${reset}
    Custom location         ${green}./$script_name --prefix /opt/curl${reset}
    Limit build jobs        ${green}CPU_THREADS=8 ./$script_name${reset}
    Remove everything       ${green}./$script_name --cleanup${reset}
    Remove one release      ${green}./$script_name --cleanup -v 8.24.0${reset}

  ${heading}Installation${reset}
    Run as a regular user. The script calls sudo as needed.
    cURL files              $programs_dir/curl-VERSION
    Command link            $bin_link
    pkg-config files        $programs_dir/curl-VERSION/lib/pkgconfig

EOF
}

log() {
    printf '%s[INFO]%s %s\n' "$green" "$reset" "$*"
}

warn() {
    printf '%s[WARNING]%s %s\n' "$yellow" "$reset" "$*" >&2
}

fail() {
    printf '%s[ERROR]%s %s\n' "$red" "$reset" "$*" >&2
    exit 1
}

run() {
    local rendered
    printf -v rendered '%q ' "$@"
    printf '%s[CMD]%s %s\n' "$green" "$reset" "${rendered% }"
    "$@"
}

# A failed build keeps its workspace so config.log and the compiler output can be read.
trap '[[ $? -eq 0 || ! -d $workspace ]] || warn "The build stopped. Its files are kept in $workspace"' EXIT

require_commands() {
    local cmd
    for cmd in "$@"; do
        command -v "$cmd" >/dev/null 2>&1 || fail "Missing required command: $cmd"
    done
}

version_at_least() {
    printf '%s\n%s\n' "$2" "$1" | sort -V -C
}

parse_args() {
    while (( $# )); do
        case $1 in
            --version=*|--prefix=*|--preset=*)
                set -- "${1%%=*}" "${1#*=}" "${@:2}"
                continue ;;
            -v|--version)
                (( $# >= 2 )) || fail "$1 needs a release number such as 8.24.0."
                curl_version=${2//_/.}
                [[ $curl_version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] ||
                    fail "Use a cURL release number such as 8.24.0."
                shift ;;
            -p|--prefix|--preset)
                (( $# >= 2 )) || fail "$1 needs a directory."
                [[ $2 == /* && $2 != *[[:space:]]* ]] ||
                    fail "The install directory must be an absolute path without spaces."
                # Resolved here so every later check and deletion acts on the real location.
                prefix_override=$(realpath -m -- "$2")
                shift ;;
            -C|--clang) compiler="clang" ;;
            -l|--list) mode="list" ;;
            -c|--cleanup|-u|--uninstall) mode="cleanup" ;;
            -h|--help) usage; exit 0 ;;
            *) fail "Unknown option: $1. Run ./$script_name --help for the options." ;;
        esac
        shift
    done
}

# Sends the browser User-Agent that ~/.bashrc exports when there is one, else curl's own.
set_user_agent() {
    if [[ -z ${USER_AGENT:-} ]]; then
        USER_AGENT=$(bash -ic 'printf "%s" "${USER_AGENT:-}"' 2>/dev/null) || USER_AGENT=""
    fi
    if [[ $USER_AGENT == *$'\n'* ]]; then
        USER_AGENT=""
    fi
}

fetch() {
    local -a opts=()
    opts=(-q -fsSL --proto '=https' --proto-redir '=https' --connect-timeout 15 --retry 3)
    if [[ -n ${USER_AGENT:-} ]]; then
        opts+=(--user-agent "$USER_AGENT")
    fi
    curl "${opts[@]}" "$@"
}

latest_release_version() {
    local repo prefix json tag
    repo=$1
    prefix=$2
    json=$(fetch "https://api.github.com/repos/$repo/releases/latest") ||
        fail "Could not read the latest $repo release. GitHub may be unreachable or rate limited."
    [[ $json =~ \"tag_name\":[[:space:]]*\"([^\"]+)\" ]] ||
        fail "GitHub returned no release tag for $repo."
    tag=${BASH_REMATCH[1]#"$prefix"}
    tag=${tag//_/.}
    [[ $tag =~ ^[0-9]+(\.[0-9]+)+$ ]] || fail "Unexpected $repo release tag: ${BASH_REMATCH[1]}"
    printf '%s\n' "$tag"
}

list_versions() {
    local tags releases
    require_commands curl expand pr sed sort tr
    set_user_agent
    tags=$(fetch "https://api.github.com/repos/curl/curl/tags?per_page=100") ||
        fail "Could not read the cURL release list from GitHub."
    releases=$(sed -n 's/.*"name": *"curl-\([0-9_]*\)".*/\1/p' <<<"$tags" | tr '_' '.' | sort -rVu)
    [[ -n $releases ]] || fail "GitHub's answer held no cURL release tags."
    printf '\n  %sRecent cURL releases%s (newest first)\n\n' "$heading" "$reset"
    pr -6 -t -w 78 -o 4 <<<"$releases" | expand
    printf '\n'
}

# One row per build dependency: how to detect it, its package on each package manager and,
# for an optional cURL feature, the label and the configure flags that turn it on or off.
dependency_table() {
    cat <<'EOF'
cmd:gcc                  build-essential gcc                base-devel gcc                -         - -
cmd:g++                  build-essential gcc-c++            base-devel gcc-c++            -         - -
cmd:make                 build-essential make               base-devel make               -         - -
cmd:pkg-config           pkg-config      pkgconf-pkg-config base-devel pkgconf-pkg-config -         - -
cmd:perl                 perl            perl-interpreter   perl       perl               -         - -
cmd:awk                  gawk            gawk               gawk       gawk               -         - -
cmd:diff                 diffutils       diffutils          diffutils  diffutils          -         - -
cmd:curl                 curl            curl               curl       curl               -         - -
cmd:tar                  tar             tar                tar        tar                -         - -
cmd:xz                   xz-utils        xz                 xz         xz                 -         - -
pc:openssl               libssl-dev      openssl-devel      openssl    libopenssl-devel   -         - -
pc:zlib                  zlib1g-dev      zlib-devel         zlib       zlib-devel         -         - -
pc:libbrotlidec          libbrotli-dev   brotli-devel       brotli     libbrotli-devel    Brotli    --with-brotli --without-brotli
pc:libzstd               libzstd-dev     libzstd-devel      zstd       libzstd-devel      Zstandard --with-zstd --without-zstd
pc:libidn2               libidn2-dev     libidn2-devel      libidn2    libidn2-devel      IDN       --with-libidn2 --without-libidn2
pc:libpsl                libpsl-dev      libpsl-devel       libpsl     libpsl-devel       PSL       --with-libpsl --without-libpsl
pc:libnghttp2            libnghttp2-dev  libnghttp2-devel   libnghttp2 libnghttp2-devel   HTTP/2    --with-nghttp2 --without-nghttp2
file:/usr/include/ldap.h libldap-dev     openldap-devel     libldap    openldap2-devel    LDAP      --enable-ldap,--enable-ldaps --disable-ldap,--disable-ldaps
pc:mit-krb5-gssapi       libkrb5-dev     krb5-devel         krb5       krb5-devel         GSS-API   --with-gssapi --without-gssapi
EOF
}

probe_ok() {
    case $1 in
        cmd:*) command -v "${1#cmd:}" >/dev/null 2>&1 ;;
        pc:*) pkg-config --exists "${1#pc:}" >/dev/null 2>&1 ;;
        file:*) [[ -e ${1#file:} ]] ;;
        *) fail "Unknown dependency probe: $1" ;;
    esac
}

detect_package_manager() {
    local candidate repo
    for candidate in apt dnf yum pacman zypper; do
        if command -v "$candidate" >/dev/null 2>&1; then
            pkg_mgr=$candidate
            break
        fi
    done
    case $pkg_mgr in
        apt)
            pkg_install=(sudo env DEBIAN_FRONTEND=noninteractive apt install -y)
            pkg_refresh=(sudo apt update)
            ;;
        dnf|yum)
            pkg_install=(sudo "$pkg_mgr" install -y)
            # RHEL and its rebuilds keep several -devel packages in a builder repository
            # (CodeReady Builder, named crb on the rebuilds) that is off by default.
            while read -r repo _; do
                if [[ $repo =~ ^(crb|.*codeready-builder.*)$ && ! $repo =~ debug|source ]]; then
                    pkg_install+=(--enablerepo="$repo")
                fi
            done < <("$pkg_mgr" -q repolist --all 2>/dev/null)
            pkg_hint="On RHEL the CodeReady Builder repository must be available to this system."
            ;;
        pacman)
            pkg_install=(sudo pacman -S --needed --noconfirm)
            # A partial sync on Arch breaks the system, so the full upgrade is left to the user.
            pkg_hint="Run 'sudo pacman -Syu' and try again."
            ;;
        zypper)
            pkg_install=(sudo zypper --non-interactive install --no-recommends)
            ;;
    esac
}

# One transaction. apt alone needs its package lists fetched first on a fresh system, so a
# failure there is retried once after a refresh.
install_packages() {
    if run "${pkg_install[@]}" "$@"; then
        return
    fi
    if (( ${#pkg_refresh[@]} == 0 )); then
        return 1
    fi
    warn "Package installation failed. Refreshing the package lists and retrying."
    run "${pkg_refresh[@]}"
    pkg_refresh=()
    run "${pkg_install[@]}" "$@"
}

install_dependencies() {
    local probe apt dnf pacman zypper feature pkg
    local -a required=() optional=()

    if [[ -z $pkg_mgr ]]; then
        warn "No supported package manager found. Install any missing build packages yourself."
        return
    fi

    while read -r probe apt dnf pacman zypper feature _; do
        if probe_ok "$probe"; then
            continue
        fi
        case $pkg_mgr in
            apt) pkg=$apt ;;
            dnf|yum) pkg=$dnf ;;
            pacman) pkg=$pacman ;;
            zypper) pkg=$zypper ;;
        esac
        if [[ " ${required[*]} ${optional[*]} " == *" $pkg "* ]]; then
            continue
        fi
        if [[ $feature == - ]]; then
            required+=("$pkg")
        else
            optional+=("$pkg")
        fi
    done < <(dependency_table)
    if [[ $compiler == clang ]] && ! probe_ok cmd:clang; then
        required+=(clang)
    fi
    if (( ${#required[@]} + ${#optional[@]} == 0 )); then
        log "Every build dependency is already installed."
        return
    fi

    if (( ${#required[@]} )); then
        log "Installing build packages: ${required[*]}"
        install_packages "${required[@]}" ||
            fail "$pkg_mgr could not install the build packages.${pkg_hint:+ $pkg_hint}"
    fi
    if (( ${#optional[@]} )); then
        log "Installing feature packages: ${optional[*]}"
        if ! install_packages "${optional[@]}"; then
            # One unavailable package fails the whole transaction, so each gets its own and
            # cURL is built without the features whose package cannot be had.
            warn "Not every feature package could be installed.${pkg_hint:+ $pkg_hint}"
            for pkg in "${optional[@]}"; do
                run "${pkg_install[@]}" "$pkg" || warn "Not available: $pkg"
            done
        fi
    fi
}

select_features() {
    local probe feature enabled disabled
    local -a flags=()
    probe_ok pc:openssl || fail "The OpenSSL development files were not found by pkg-config."
    probe_ok pc:zlib || fail "The zlib development files were not found by pkg-config."
    while read -r probe _ _ _ _ feature enabled disabled; do
        if [[ $feature == - ]]; then
            continue
        fi
        if probe_ok "$probe"; then
            features_on+=("$feature")
            IFS=, read -ra flags <<<"$enabled"
        else
            features_off+=("$feature")
            IFS=, read -ra flags <<<"$disabled"
        fi
        curl_feature_flags+=("${flags[@]}")
    done < <(dependency_table)
}

select_compiler() {
    local dir
    case $compiler in
        gcc) CC=gcc; CXX=g++ ;;
        clang) CC=clang; CXX=clang++ ;;
    esac
    require_commands "$CC" "$CXX" make pkg-config perl awk curl tar xz sort
    for dir in /usr/lib/ccache/bin /usr/lib/ccache /usr/lib64/ccache; do
        if [[ -x $dir/$CC ]]; then
            PATH="$dir:$PATH"
            break
        fi
    done
    export CC CXX PATH
}

# The test program is run as well: a flag can link and still yield a binary that cannot start.
compiler_accepts() {
    "$CC" -Werror "$@" "$workspace/flag-probe.c" -o "$workspace/flag-probe" >/dev/null 2>&1 &&
        "$workspace/flag-probe"
}

# Every flag is test-compiled first, so the set adapts to the compiler, CPU and C library.
set_build_flags() {
    local flag level openssl_cflags openssl_libdirs openssl_libdir
    local -a cflags=() cppflags=() ldflags=() openssl_flags=()

    printf '#include <stdio.h>\nint main(void) { return 0; }\n' >"$workspace/flag-probe.c"
    compiler_accepts ||
        fail "$CC cannot build and run a test program in $workspace. Check the compiler and /tmp."

    cflags=(-O2 -pipe)
    for flag in -march=native -mcpu=native; do
        if compiler_accepts "${cflags[@]}" "$flag"; then
            cflags+=("$flag")
            break
        fi
    done
    for flag in -fstack-protector-strong -fstack-clash-protection -fcf-protection \
        -mbranch-protection=standard -fPIE; do
        if compiler_accepts "${cflags[@]}" "$flag"; then
            cflags+=("$flag")
        fi
    done
    # Some compilers predefine _FORTIFY_SOURCE, so it is cleared before being set.
    for level in 3 2; do
        if compiler_accepts "${cflags[@]}" -U_FORTIFY_SOURCE "-D_FORTIFY_SOURCE=$level"; then
            cppflags=(-U_FORTIFY_SOURCE "-D_FORTIFY_SOURCE=$level")
            break
        fi
    done
    for flag in -Wl,-O1 -Wl,--sort-common -Wl,--as-needed -Wl,-z,relro -Wl,-z,now \
        -Wl,-z,pack-relative-relocs -pie; do
        # An older linker only warns about an option it ignores, so warnings count as refusal.
        if compiler_accepts "${cflags[@]}" "${ldflags[@]}" -Wl,--fatal-warnings "$flag"; then
            ldflags+=("$flag")
        fi
    done

    # pkg-config prints these only for an OpenSSL outside the system directories, which then
    # also needs a run-time search path.
    openssl_cflags=$(pkg-config --cflags-only-I openssl)
    openssl_libdirs=$(pkg-config --libs-only-L openssl)
    read -ra openssl_flags <<<"$openssl_cflags"
    cppflags+=("${openssl_flags[@]}")
    read -ra openssl_flags <<<"$openssl_libdirs"
    if (( ${#openssl_flags[@]} )); then
        openssl_libdir=$(pkg-config --variable=libdir openssl)
        ldflags+=("${openssl_flags[@]}" "-Wl,-rpath,$openssl_libdir")
    fi

    CFLAGS="${cflags[*]}"
    CXXFLAGS="$CFLAGS"
    CPPFLAGS="${cppflags[*]}"
    LDFLAGS="${ldflags[*]}"
    export CFLAGS CXXFLAGS CPPFLAGS LDFLAGS
}

resolve_versions() {
    if [[ -z $curl_version ]]; then
        curl_version=$(latest_release_version curl/curl curl-)
    fi
    libssh2_version=$(latest_release_version libssh2/libssh2 libssh2-)
    openssl_version=$(pkg-config --modversion openssl)

    if ! version_at_least "$curl_version" 8.14.0; then
        http3_reason="cURL $curl_version predates HTTP/3 over OpenSSL (8.14.0)"
    elif ! version_at_least "$openssl_version" 3.5.0; then
        http3_reason="OpenSSL $openssl_version predates the QUIC API of 3.5.0."
        http3_reason+=" A newer OpenSSL that pkg-config can find turns it on"
    else
        http3="yes"
        nghttp3_version=$(latest_release_version ngtcp2/nghttp3 v)
        ngtcp2_version=$(latest_release_version ngtcp2/ngtcp2 v)
    fi
}

# Version 1.x of this script wrote no marker, so its default directory name counts as well.
is_managed_dir() {
    [[ -f $1/$marker_name || $1 =~ ^$programs_dir/curl-[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# The install directory is deleted whole by --cleanup, so it is never shared with other files.
check_install_dir() {
    local contents
    if [[ -e $1 && ! -d $1 ]]; then
        fail "$1 exists and is not a directory."
    fi
    if [[ -d $1 ]] && ! is_managed_dir "$1"; then
        contents=$(ls -A -- "$1") || fail "Cannot read $1 to confirm that it is empty."
        [[ -z $contents ]] || fail "$1 already holds other files. Choose a new or empty directory."
    fi
}

row() {
    printf '  %-13s %s\n' "$1" "$2"
}

show_configuration() {
    local os_name compiler_version
    os_name=$(sed -n 's/^PRETTY_NAME="\{0,1\}\([^"]*\)"\{0,1\}$/\1/p' /etc/os-release 2>/dev/null) ||
        os_name=""
    compiler_version=$("$CC" --version)
    compiler_version=${compiler_version%%$'\n'*}

    printf '\n%sBuild configuration%s\n' "$heading" "$reset"
    row "System" "${os_name:-unknown} (${pkg_mgr:-no package manager})"
    row "Compiler" "$compiler_version"
    row "CFLAGS" "$CFLAGS"
    row "CPPFLAGS" "$CPPFLAGS"
    row "LDFLAGS" "$LDFLAGS"
    row "Build jobs" "$jobs"
    row "cURL" "$curl_version"
    row "OpenSSL" "$openssl_version"
    row "libssh2" "$libssh2_version"
    if [[ $http3 == yes ]]; then
        row "HTTP/3" "nghttp3 $nghttp3_version, ngtcp2 $ngtcp2_version"
    else
        row "HTTP/3" "${yellow}off${reset}: $http3_reason"
    fi
    row "Features" "${features_on[*]:-none}"
    if (( ${#features_off[@]} )); then
        row "Not found" "${yellow}${features_off[*]}${reset}"
    fi
    row "Install to" "$install_dir"
    printf '\n'
}

build_package() {
    local name url source_dir
    name=$1
    url=$2
    shift 2
    source_dir="$workspace/$name"

    log "Building $name"
    fetch -o "$source_dir.tar.xz" "$url" || fail "Download failed: $url"
    mkdir -p "$source_dir"
    run tar -xf "$source_dir.tar.xz" -C "$source_dir" --strip-components=1
    (
        cd "$source_dir"
        # A fixed libdir keeps every library and .pc file in lib on lib64 distributions too.
        run ./configure --prefix="$install_dir" --libdir="$install_dir/lib" \
            --disable-shared --enable-static --with-pic "$@"
        run make -j"$jobs"
        run sudo make install
    )
}

build_everything() {
    local github
    local -a http3_flags=()
    github="https://github.com"

    run sudo mkdir -p "$install_dir"
    printf '%s\n' "$curl_version" | sudo tee "$install_dir/$marker_name" >/dev/null

    build_package "libssh2-$libssh2_version" \
        "$github/libssh2/libssh2/releases/download/libssh2-$libssh2_version/libssh2-$libssh2_version.tar.xz" \
        --with-crypto=openssl --with-libz --disable-examples-build \
        --disable-docker-tests --disable-sshd-tests

    http3_flags=(--without-ngtcp2 --without-nghttp3)
    if [[ $http3 == yes ]]; then
        build_package "nghttp3-$nghttp3_version" \
            "$github/ngtcp2/nghttp3/releases/download/v$nghttp3_version/nghttp3-$nghttp3_version.tar.xz" \
            --enable-lib-only
        build_package "ngtcp2-$ngtcp2_version" \
            "$github/ngtcp2/ngtcp2/releases/download/v$ngtcp2_version/ngtcp2-$ngtcp2_version.tar.xz" \
            --enable-lib-only --with-openssl
        http3_flags=(--with-ngtcp2="$install_dir" --with-nghttp3="$install_dir")
    fi

    build_package "curl-$curl_version" \
        "$github/curl/curl/releases/download/curl-${curl_version//./_}/curl-$curl_version.tar.xz" \
        --with-openssl --with-ca-fallback --with-zlib --with-libssh2 \
        "${curl_feature_flags[@]}" "${http3_flags[@]}"
}

# A regular file at the link path belongs to some other install and is never replaced.
link_command() {
    if [[ -e $bin_link && ! -L $bin_link ]]; then
        warn "$bin_link is a regular file from another install and was left in place."
        warn "Run the new cURL as $install_dir/bin/curl"
        return
    fi
    run sudo mkdir -p "${bin_link%/*}"
    run sudo ln -sfn "$install_dir/bin/curl" "$bin_link"
    log "Open a new terminal or run 'hash -r' so the shell finds $bin_link"
}

verify_install() {
    local report
    report=$("$install_dir/bin/curl" --version) ||
        fail "The new cURL does not run: $install_dir/bin/curl"
    printf '\n%s\n\n' "$report"
    [[ $report == "curl $curl_version "* ]] ||
        fail "The installed cURL does not report version $curl_version."
    if [[ $http3 == yes && ! $report =~ Features:.*[[:space:]]HTTP3([[:space:]]|$) ]]; then
        fail "cURL was built without HTTP/3 even though nghttp3 and ngtcp2 were supplied."
    fi
    if ! "$install_dir/bin/curl" -fsS --max-time 30 -o /dev/null https://curl.se/; then
        warn "The HTTPS test request to curl.se failed. Check the network and the CA store."
    fi
}

install_curl() {
    local dir local_pc
    local -a other_installs=()

    if [[ -n $prefix_override ]]; then
        check_install_dir "$prefix_override"
    fi
    jobs=${CPU_THREADS:-$(nproc)}
    [[ $jobs =~ ^[1-9][0-9]*$ ]] || fail "CPU_THREADS must be a positive whole number."

    log "Validating sudo access"
    run sudo -v
    local_pc="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig"
    PKG_CONFIG_PATH="$local_pc${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
    export PKG_CONFIG_PATH
    detect_package_manager
    install_dependencies
    select_compiler
    select_features

    workspace=$(mktemp -d -- /tmp/curl-build.XXXXXXXX)
    TMPDIR=$workspace
    export TMPDIR
    log "Build directory: $workspace"
    set_build_flags
    set_user_agent
    resolve_versions

    install_dir=${prefix_override:-$programs_dir/curl-$curl_version}
    # The libraries built here must win over any other copy pkg-config can see.
    PKG_CONFIG_PATH="$install_dir/lib/pkgconfig:$PKG_CONFIG_PATH"
    show_configuration
    build_everything
    verify_install
    link_command

    run sudo rm -rf -- "$workspace"
    for dir in "$programs_dir"/curl-[0-9]*; do
        if [[ -d $dir && $dir != "$install_dir" ]]; then
            other_installs+=("$dir")
        fi
    done
    log "cURL $curl_version is installed in $install_dir"
    log "To build against its libcurl: PKG_CONFIG_PATH=$install_dir/lib/pkgconfig"
    if (( ${#other_installs[@]} )); then
        log "Other installs remain: ${other_installs[*]}"
        log "Remove one with ./$script_name --cleanup -v VERSION"
    fi
}

cleanup_curl() {
    local dir target path answer everything
    local -a dirs=() links=() leftovers=()
    everything="no"

    if [[ -n $prefix_override ]]; then
        dirs=("$prefix_override")
    elif [[ -n $curl_version ]]; then
        dirs=("$programs_dir/curl-$curl_version")
    else
        everything="yes"
        for dir in "$programs_dir"/curl-*; do
            if [[ -d $dir && ! -L $dir ]] && is_managed_dir "$dir"; then
                dirs+=("$dir")
            fi
        done
        # An install in a custom directory is recorded nowhere, so only the one the command
        # link points to can be found.
        target=$(readlink -m -- "$bin_link")
        dir=${target%/bin/curl}
        if [[ -L $bin_link && $target == */bin/curl && -d $dir && " ${dirs[*]} " != *" $dir "* ]] &&
            is_managed_dir "$dir"; then
            dirs+=("$dir")
        fi
        for path in /tmp/curl-build.????????; do
            if [[ -d $path && ! -L $path ]]; then
                leftovers+=("$path")
            fi
        done
    fi
    if [[ $everything == no ]]; then
        [[ -d ${dirs[0]} ]] || fail "Install directory not found: ${dirs[0]}"
        is_managed_dir "${dirs[0]}" ||
            fail "${dirs[0]} was not created by this script, so it is left alone."
    fi

    # Version 1.x also linked libcurl.pc into the shared pkg-config directory. A link whose
    # install directory is already gone still counts when everything is being removed.
    for path in "$bin_link" "$pc_dir"/*.pc; do
        if [[ ! -L $path ]]; then
            continue
        fi
        target=$(readlink -m -- "$path")
        if [[ $everything == yes && $target =~ ^$programs_dir/curl-[0-9]+\.[0-9]+\.[0-9]+/ ]]; then
            links+=("$path")
            continue
        fi
        for dir in "${dirs[@]}"; do
            if [[ $target == "$(readlink -m -- "$dir")"/* ]]; then
                links+=("$path")
                break
            fi
        done
    done

    if (( ${#dirs[@]} + ${#links[@]} + ${#leftovers[@]} == 0 )); then
        log "Nothing to remove. No cURL install from this script was found."
        return
    fi
    printf '\n%scURL cleanup%s\n' "$heading" "$reset"
    for path in "${dirs[@]}"; do
        printf '  %-12s %s\n' "Install" "$path"
    done
    for path in "${links[@]}"; do
        printf '  %-12s %s\n' "Link" "$path"
    done
    for path in "${leftovers[@]}"; do
        printf '  %-12s %s\n' "Build files" "$path"
    done
    printf '\nEvery listed directory is deleted with all of its contents.\n'
    printf 'Type %syes%s to delete or press Enter to cancel: ' "$yellow" "$reset"
    read -r answer || answer=""
    if [[ $answer != yes ]]; then
        warn "Cancelled. Nothing was removed."
        return
    fi

    log "Validating sudo access"
    run sudo -v
    if (( ${#links[@]} )); then
        run sudo rm -f -- "${links[@]}"
    fi
    if (( ${#dirs[@]} + ${#leftovers[@]} )); then
        run sudo rm -rf -- "${dirs[@]}" "${leftovers[@]}"
    fi
    log "Cleanup finished."
    hash -r
    if path=$(command -v curl); then
        log "The curl command now runs $path"
    else
        warn "No curl command is left on this system."
    fi
}

main() {
    parse_args "$@"
    if [[ $mode == list ]]; then
        list_versions
        return
    fi
    if [[ $EUID -eq 0 ]]; then
        fail "Run this script as a regular user. It calls sudo as needed."
    fi
    require_commands sudo
    if [[ $mode == cleanup ]]; then
        cleanup_curl
    else
        install_curl
    fi
}

# Parse the exit with the call so Bash never reads a changed file after a long build.
{
    main "$@"
    exit "$?"
}
