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

# Build OpenSSL
# Updated: 12.13.26
# GitHub: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/github-projects/build-openssl.sh
# Script Version: 2.0

script_version=2.0
# The download layout and Configure options below apply to OpenSSL 3.0.0 and later.
version_re='^([3-9]|[1-9][0-9]+)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)$'
repo=https://github.com/openssl/openssl
prefix=/usr/local/programs/ssl
libdir=lib64
version=""
jobs=""
keep_build=no
list_only=no
list_targets=no
cleanup=no
build_option=no
build_root=""
workspace=""
compiler=""
extra_targets=()

heading="" bold="" green="" yellow="" red="" reset=""
if [[ -t 1 && ! -v NO_COLOR && ${TERM:-} != dumb ]]; then
    heading=$'\e[1;36m' bold=$'\e[1m' green=$'\e[32m'
    yellow=$'\e[1;33m' red=$'\e[1;31m' reset=$'\e[0m'
fi

usage() {
    cat <<EOF

  ${bold}OpenSSL source installer  v$script_version${reset}
  Debian, Ubuntu, Linux Mint, Fedora, RHEL, Arch Linux, CachyOS, openSUSE

  ${heading}Quick start${reset}
    ${green}./build-openssl.sh${reset}                Install the latest OpenSSL release
    ${green}./build-openssl.sh --list${reset}         Browse releases
    ${green}./build-openssl.sh -v 3.5.10${reset}      Install OpenSSL 3.5.10

  ${heading}Release options${reset}
    ${bold}-l, --list${reset}             List releases from 3.0.0 onward
    ${bold}-v, --version=X.Y.Z${reset}    Select a release
    ${bold}-h, --help${reset}             Show this guide

  ${heading}Build options${reset}
    ${bold}-j, --jobs=N${reset}           Parallel jobs (default $(nproc))
    ${bold}-p, --prefix=DIR${reset}       Install directory (default /usr/local/programs/ssl)
    ${bold}    --command=LIST${reset}     Extra make targets, separated by commas
    ${bold}-m, --list-commands${reset}    Describe the targets --command accepts
    ${bold}-k, --keep-build${reset}       Keep the build directory
    ${bold}TMPDIR=DIR${reset}             Build in DIR (default /tmp, which many systems keep in RAM)

  ${heading}Tuned for this PC${reset}
    Compiler               Newest working Clang on the PATH
    Optimization           -O3 for this CPU's instruction set
    Hardening              Every protection flag the compiler accepts
    Features               FIPS provider, kernel TLS, fast NIST curves
    Certificates           The operating system's CA bundle

  ${heading}Uninstall${reset}
    ${bold}-c, --cleanup${reset}          Remove what this script installed
                           Add -p DIR for an install in another directory.
    Lists the install directory, its links, its linker settings and any
    kept build directories, then asks you to type yes.
    Packages installed through the package manager are kept.

  ${heading}Examples${reset}
    Test, then install     ${green}./build-openssl.sh --command=test${reset}
    Add documentation      ${green}./build-openssl.sh --command=install_docs${reset}
    Second install         ${green}./build-openssl.sh -v 3.5.10 -p /opt/openssl-3.5${reset}
    Remove that install    ${green}./build-openssl.sh -c -p /opt/openssl-3.5${reset}

  ${heading}Installation${reset}
    Run as a regular user. The script calls sudo as needed.
    Downloads use USER_AGENT from the environment or ~/.bashrc, else the
    current Chrome User-Agent from Bash/misc/user-agent-lookup.sh.
    OpenSSL files          /usr/local/programs/ssl
                           The directory must be used only by this OpenSSL.
    Command links          /usr/local/bin/openssl, and c_rehash with OpenSSL 3
    pkg-config links       /usr/local/lib/pkgconfig
                           The most recent install owns the links above.
    Linker settings        /etc/ld.so.conf.d
                           Skipped when the OS ships a library file of the same name.

EOF
}

show_targets() {
    cat <<EOF

  ${bold}Make targets for --command${reset}

  ${heading}Always run${reset}
    ${bold}install_sw${reset}             Programs, libraries, headers and pkg-config files
    ${bold}install_ssldirs${reset}        Configuration files and certificate directories
    ${bold}install_fips${reset}           FIPS provider and its configuration

  ${heading}Optional${reset}
    ${bold}test${reset}                   Run the OpenSSL self-tests
    ${bold}install_docs${reset}           Man pages and HTML documentation
    ${bold}install_man_docs${reset}       Man pages only
    ${bold}install_html_docs${reset}      HTML documentation only
    ${bold}install${reset}                Same as install_docs

  Targets run in the order given, before the three above.
  A failed self-test stops the script before anything is installed.

EOF
}

log() {
    printf '[INFO] %s\n' "$*"
}

warn() {
    printf '[WARN] %s\n' "$*" >&2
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

# Usage: plain_path PATH
# These paths reach make, an rpath and a linker settings file, none of which can quote them.
# A "." or ".." part would also give one directory two names, and cleanup compares names.
plain_path() {
    [[ $1 =~ ^(/[[:alnum:]._+-]+)+$ && $1/ != */./* && $1/ != */../* ]]
}

parse_arguments() {
    local target
    while (( $# )); do
        case $1 in
            --version=*|--prefix=*|--jobs=*|--command=*)
                set -- "${1%%=*}" "${1#*=}" "${@:2}"
                continue ;;
            -v|--version)
                [[ ${2:-} =~ $version_re ]] ||
                    fail "Use a release version of 3.0.0 or later, such as 3.5.10."
                version=$2
                build_option=yes
                shift ;;
            -p|--prefix)
                prefix=${2:-}
                # Tab completion ends a directory name with a slash.
                prefix=${prefix%/}
                plain_path "$prefix" ||
                    fail "Use an absolute prefix without spaces, special characters, or . and .. parts."
                shift ;;
            -j|--jobs)
                [[ ${2:-} =~ ^[1-9][0-9]{0,3}$ ]] || fail "Use a job count between 1 and 9999."
                jobs=$2
                build_option=yes
                shift ;;
            --command)
                build_option=yes
                IFS=, read -ra extra_targets <<<"${2:-}"
                (( ${#extra_targets[@]} )) || fail "Name at least one make target. See --list-commands."
                for target in "${extra_targets[@]}"; do
                    case $target in
                        test|install|install_sw|install_ssldirs|install_fips) ;;
                        install_docs|install_man_docs|install_html_docs) ;;
                        *) fail "Unsupported make target: ${target:-(empty)}. See --list-commands." ;;
                    esac
                done
                shift ;;
            -k|--keep-build) keep_build=yes; build_option=yes ;;
            -c|--cleanup) cleanup=yes ;;
            -l|--list) list_only=yes ;;
            -m|--list-commands) list_targets=yes ;;
            -h|--help) usage; exit 0 ;;
            *) fail "Unknown option: $1" ;;
        esac
        shift
    done
    if [[ $cleanup == yes && "$build_option $list_only $list_targets" != "no no no" ]]; then
        fail "Cleanup only accepts --prefix."
    fi
}

prepare_download() {
    local bashrc_output from_bashrc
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
                warn "Ignoring USER_AGENT from ~/.bashrc: it is not one line of 8 to 512 printable ASCII characters. Looking one up instead."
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
    curl -q -fsSL --proto '=https' --connect-timeout 10 --max-time 900 \
        --retry 2 --user-agent "$USER_AGENT" "$1"
}

list_releases() {
    require_commands git
    GIT_TERMINAL_PROMPT=0 git -c "http.userAgent=$USER_AGENT" ls-remote --tags --refs \
        "$repo" 'refs/tags/openssl-[0-9]*' |
        sed -n 's@.*refs/tags/openssl-@@p' |
        grep -E "$version_re" |
        LC_ALL=C sort -Vu
}

install_required_packages() {
    local pkg status result
    local -a packages=() missing=() install=() refresh=()
    local -A installed=()
    if command -v apt >/dev/null && command -v dpkg-query >/dev/null; then
        # Named one by one: Ubuntu's build-essential depends on its Rust coreutils package and
        # cannot be installed on a system that was switched back to GNU coreutils.
        packages=(ca-certificates clang curl gcc git libc6-dev make perl)
        install=(sudo env DEBIAN_FRONTEND=noninteractive apt install -y --no-install-recommends)
        refresh=(sudo apt update)
        # An exact query returns 1 if any requested package is missing.
        result=$(dpkg-query -W -f='${Package} ${db:Status-Status}\n' "${packages[@]}" 2>/dev/null) ||
            [[ $? == 1 ]] || fail "Cannot read the dpkg database."
        while read -r pkg status; do
            if [[ $status == installed ]]; then installed[$pkg]=1; fi
        done <<<"$result"
        for pkg in "${packages[@]}"; do
            if [[ ! -v installed[$pkg] ]]; then missing+=("$pkg"); fi
        done
    elif command -v pacman >/dev/null; then
        packages=(base-devel ca-certificates clang curl git perl)
        install=(sudo pacman -S --needed --noconfirm)
        result=$(pacman -T "${packages[@]}") || [[ $? == 127 ]] || fail "Cannot check Arch packages."
        if [[ -n $result ]]; then mapfile -t missing <<<"$result"; fi
    elif command -v rpm >/dev/null &&
         { command -v dnf >/dev/null || command -v zypper >/dev/null; }; then
        packages=(ca-certificates clang curl gcc git gzip make perl tar)
        install=(sudo dnf install -y --setopt=install_weak_deps=False)
        # Each tool is also packaged for the other family, so the OS name decides between them.
        if ! command -v dnf >/dev/null || grep -Eqs '^ID(_LIKE)?=.*suse' /etc/os-release; then
            install=(sudo zypper --non-interactive install --no-recommends)
        fi
        for pkg in "${packages[@]}"; do
            # A capability query accepts substitutes such as curl-minimal for curl.
            if ! rpm -q --whatprovides "$pkg" >/dev/null 2>&1; then missing+=("$pkg"); fi
        done
    else
        fail "This installer requires apt, dnf, pacman or zypper."
    fi
    (( ${#missing[@]} )) || return 0
    log "Installing packages: ${missing[*]}"
    if ! run "${install[@]}" "${missing[@]}"; then
        (( ${#refresh[@]} )) ||
            fail "Package installation failed. Update the system's packages and run this again."
        # A stale package index names files the mirrors no longer hold.
        run "${refresh[@]}"
        run "${install[@]}" "${missing[@]}"
    fi
}

# Usage: compiles COMPILER [FLAG...]
# -Werror rejects the flags a compiler would otherwise accept with only a warning.
compiles() {
    "$1" -Werror "${@:2}" -x c -o "$workspace/probe" - >/dev/null 2>&1 \
        <<<$'#include <stdio.h>\nint main(void) { return puts("") == EOF; }'
}

select_compiler() {
    local name release
    local -a found=()
    while read -r name; do
        release=$("$name" -dumpversion 2>/dev/null) || continue
        found+=("$release $name")
    done < <(compgen -c | grep -xE 'clang(-[0-9]+)?' | sort -u)
    while read -r release name; do
        if compiles "$name"; then
            compiler=$name
            return
        fi
    done < <(printf '%s\n' "${found[@]}" | LC_ALL=C sort -rV)
    fail "No working Clang compiler found."
}

set_build_flags() {
    local flag
    local -a cflags=()
    cflags=(-O3 -pipe)
    # Clang spells the native CPU option differently on x86 and ARM.
    for flag in -march=native -mcpu=native; do
        if compiles "$compiler" "$flag"; then
            cflags+=("$flag")
            break
        fi
    done
    # The last two are the x86 and ARM forms of control-flow protection. A compiler accepts its own.
    for flag in -fstack-protector-strong -fstack-clash-protection -fcf-protection \
                -mbranch-protection=standard; do
        if compiles "$compiler" "$flag"; then cflags+=("$flag"); fi
    done
    CC=$compiler
    CFLAGS=${cflags[*]}
    CPPFLAGS="-D_FORTIFY_SOURCE=3"
    LDFLAGS="-Wl,-O1,--sort-common,--as-needed,-z,relro,-z,now"
    # The installed programs find their own libraries through this path, not the loader cache.
    LDFLAGS+=" -Wl,-rpath=$prefix/$libdir -Wl,--enable-new-dtags"
    # OpenSSL documents that these variables cannot be mixed with flags on its Configure command
    # line, so every compiler and linker flag is passed here.
    export CC CFLAGS CPPFLAGS LDFLAGS
}

download_source() {
    local archive url checksum
    archive="openssl-$version.tar.gz"
    url="$repo/releases/download/openssl-$version/$archive"
    log "Downloading $archive"
    fetch "$url" >"$archive" || fail "Cannot download $archive. Use --list to see the releases."
    checksum=$(fetch "$url.sha256") || fail "Cannot download the checksum for $archive."
    # Upstream checksum files hold the digest alone or the digest followed by the file name.
    read -r checksum _ <<<"$checksum"
    [[ $checksum =~ ^[[:xdigit:]]{64}$ ]] || fail "Invalid checksum for $archive."
    sha256sum -c - <<<"$checksum  $archive" || fail "Checksum mismatch for $archive."
    tar -xzf "$archive" --no-same-owner
    [[ -x openssl-$version/Configure ]] || fail "Unexpected layout in $archive."
}

build_openssl() {
    local -a options=()
    options=("--prefix=$prefix" "--openssldir=$prefix" "--libdir=$libdir"
        enable-fips enable-ktls no-async no-comp)
    # These curve implementations need a 64-bit little-endian CPU that allows unaligned access.
    case $(uname -m) in
        x86_64|aarch64|ppc64le) options+=(enable-ec_nistp_64_gcc_128) ;;
    esac
    # OpenSSL 4.0 removed the ENGINE API and keeps this option only as a deprecated no-op.
    if [[ $version == 3.* ]]; then options+=(no-engine); fi
    # Fedora, RHEL and openSUSE compilers do not build position-independent programs by default.
    # Older OpenSSL 3 releases have no option for it.
    if grep -q '"pie"' "openssl-$version/Configure"; then options+=(enable-pie); fi
    mkdir build
    cd build
    run "../openssl-$version/Configure" "${options[@]}"
    run make "-j$jobs"
    run make "HARNESS_JOBS=$jobs" "DESTDIR=$workspace/stage" \
        "${extra_targets[@]}" install_sw install_ssldirs install_fips
}

# Usage: verify_openssl COMMAND [ARG...]
# The program and the library it loads must both report the requested version.
verify_openssl() {
    local reported
    reported=$("$@" version) || fail "The built openssl command does not run."
    [[ $reported == "OpenSSL $version "*"(Library: OpenSSL $version "* ]] ||
        fail "Unexpected OpenSSL build: $reported"
}

link_ca_bundle() {
    local bundle
    # A regular file here is the administrator's own bundle.
    [[ -L $prefix/cert.pem || ! -e $prefix/cert.pem ]] || return 0
    for bundle in /etc/ssl/certs/ca-certificates.crt \
                  /etc/pki/ca-trust/extracted/pem/tls-ca-bundle.pem \
                  /etc/pki/tls/certs/ca-bundle.crt /etc/ssl/ca-bundle.pem /etc/ssl/cert.pem; do
        if [[ -f $bundle && -s $bundle ]]; then
            run sudo ln -sfnT "$bundle" "$prefix/cert.pem"
            return
        fi
    done
    warn "No system CA bundle found. Link one to $prefix/cert.pem to verify certificates."
}

register_libraries() {
    local cache conf file library name path rest system
    local -a stale=()
    local -A ours=()
    library="$prefix/$libdir"
    for conf in /etc/ld.so.conf.d/custom_openssl_*.conf; do
        if [[ -f $conf && $(<"$conf") == "$library" ]]; then stale+=("$conf"); fi
    done
    if (( ${#stale[@]} )); then run sudo rm -f -- "${stale[@]}"; fi
    run sudo ldconfig
    # The loader searches a directory registered here before the system's own library directories,
    # so one that holds a library the system also ships would replace it for every program.
    for file in "$library"/lib{crypto,ssl}.so.[0-9]*; do
        if [[ -e $file ]]; then ours[${file##*/}]=1; fi
    done
    cache=$(sudo ldconfig -p) || fail "Cannot read the loader cache."
    system=""
    # Each cache line reads "NAME (ABI) => PATH".
    while read -r name rest; do
        path=${rest##*=> }
        if [[ -n $name && -v ours[$name] && $path != "$library/"* ]]; then
            system=$path
            break
        fi
    done <<<"$cache"
    if [[ -n $system ]]; then
        warn "Linker settings skipped: the system already provides $name at $system."
        warn "Link other software to this build with -Wl,-rpath=$library"
        return
    fi
    printf '%s\n' "$library" | run sudo tee "/etc/ld.so.conf.d/custom_openssl_$version.conf" >/dev/null
    run sudo ldconfig
}

# A prefix is managed when this script installed it. Cleanup deletes only managed prefixes, and
# the installer writes only into them, so neither can touch a directory shared with other software.
managed_prefix() {
    local dir entry
    dir=$1
    [[ -d $dir && ! -L $dir && -r $dir && -x $dir ]] || return 1
    if [[ -f $dir/.build-openssl && ! -L $dir/.build-openssl ]]; then
        [[ $(<"$dir/.build-openssl") == "$dir" ]]
        return
    fi
    # Releases of this script before 2.0 left no marker. Accept a directory that holds nothing but
    # an OpenSSL whose library was built, as this script builds it, to keep its configuration here.
    [[ -f $dir/bin/openssl && -x $dir/bin/openssl ]] || return 1
    grep -qsF "OPENSSLDIR: \"$dir\"" "$dir"/lib*/libcrypto.so.[0-9]* || return 1
    for entry in "$dir"/* "$dir"/.[!.]*; do
        [[ -e $entry || -L $entry ]] || continue
        case ${entry##*/} in
            bin|include|lib|lib64|share|certs|private|misc|cert.pem|fipsmodule.cnf) ;;
            openssl.cnf|openssl.cnf.dist|ct_log_list.cnf|ct_log_list.cnf.dist) ;;
            *) return 1 ;;
        esac
    done
}

check_prefix() {
    local dir entries
    dir=$prefix
    while [[ ! -e $dir && ! -L $dir ]]; do
        dir=${dir%/*}
        dir=${dir:-/}
    done
    if [[ $dir != "$prefix" ]]; then
        # A path below a directory this user cannot enter looks missing even when it exists.
        [[ -d $dir && -x $dir ]] || fail "Cannot check $prefix: this user cannot look inside $dir."
        return 0
    fi
    if managed_prefix "$prefix"; then return 0; fi
    if [[ -d $prefix && ! -L $prefix ]]; then
        entries=$(ls -A -- "$prefix") || fail "Cannot read $prefix."
        [[ -n $entries ]] || return 0
    fi
    fail "Refusing to install into $prefix, which holds other files." \
        "Choose a directory used only by this OpenSSL."
}

# The command and pkg-config links replace earlier links, never a real file.
check_link_paths() {
    local path
    local -a paths=()
    paths=(/usr/local/bin/openssl /usr/local/lib/pkgconfig/{libcrypto,libssl,openssl}.pc)
    # OpenSSL 4 has no c_rehash to link.
    if [[ $version == 3.* ]]; then paths+=(/usr/local/bin/c_rehash); fi
    for path in "${paths[@]}"; do
        if [[ -e $path && ! -L $path ]]; then
            fail "$path is a file, not a link. Move it out of the way, then run this again."
        fi
    done
}

show_cleanup_group() {
    local label path
    label=$1
    shift
    (( $# )) || return 0
    printf '\n  %s%s%s\n' "$heading" "$label" "$reset"
    for path in "$@"; do
        printf '    %s\n' "$path"
    done
}

cleanup_installation() {
    local answer conf content dir link name tree
    local -a links=() confs=() builds=()
    tree=""
    if [[ -e $prefix || -L $prefix ]]; then
        managed_prefix "$prefix" ||
            fail "$prefix does not look like an install made by this script. Nothing was removed."
        tree=$prefix
    fi
    # Only the links this script makes: each has the name of the file it points to. They are
    # matched by target, so ones left dangling by a removed install count too.
    for link in /usr/local/bin/{openssl,c_rehash} /usr/local/lib/pkgconfig/*.pc; do
        [[ -L $link ]] || continue
        name=${link##*/}
        case $(readlink -- "$link") in
            "$prefix/bin/$name"|"$prefix/$libdir/pkgconfig/$name"|"$prefix/lib/pkgconfig/$name")
                links+=("$link") ;;
        esac
    done
    for conf in /etc/ld.so.conf.d/custom_openssl_*.conf; do
        [[ -f $conf && ! -L $conf ]] || continue
        content=$(<"$conf")
        if [[ $content == "$prefix/$libdir" || $content == "$prefix/lib" ]]; then confs+=("$conf"); fi
    done
    for dir in "$build_root"/openssl-build.*; do
        if [[ -d $dir && ! -L $dir && -O $dir && -f $dir/.build-openssl &&
              $(<"$dir/.build-openssl") == "$dir" ]]; then
            builds+=("$dir")
        fi
    done

    printf '\n  %sOpenSSL cleanup%s\n' "$bold" "$reset"
    if [[ -z $tree ]] && (( ${#links[@]} + ${#confs[@]} + ${#builds[@]} == 0 )); then
        printf '  %sNothing to remove.%s No install found at %s.\n\n' "$green" "$reset" "$prefix"
        return 0
    fi
    show_cleanup_group 'Install directory' ${tree:+"$tree"}
    show_cleanup_group 'Links' "${links[@]}"
    show_cleanup_group 'Linker settings' "${confs[@]}"
    show_cleanup_group 'Build directories' "${builds[@]}"
    printf '\n  %sPermanent deletion%s\n' "$red" "$reset"
    if [[ -n $tree ]]; then printf '    This removes every file in %s.\n' "$tree"; fi
    printf '    Packages installed through the package manager are kept.\n\n'
    printf '  Type %syes%s to remove or press %sEnter%s to cancel: ' "$yellow" "$reset" "$bold" "$reset"
    if ! read -r answer || [[ $answer != yes ]]; then
        printf '\n  %sCancelled.%s No files were removed.\n\n' "$yellow" "$reset"
        return 0
    fi
    printf '\n'
    require_commands sudo
    # The directory goes first: if it cannot be removed, its links and linker settings still work.
    if [[ -n $tree ]]; then run sudo rm -rf --one-file-system -- "$tree"; fi
    if (( ${#links[@]} + ${#confs[@]} )); then run sudo rm -f -- "${links[@]}" "${confs[@]}"; fi
    if (( ${#builds[@]} )); then run rm -rf --one-file-system -- "${builds[@]}"; fi
    # Drop the removed libraries from the loader cache.
    run sudo ldconfig
    printf '\n  %sCleanup complete.%s\n\n' "$green" "$reset"
}

publish_openssl() {
    local stage file
    stage=$1
    # install_ssldirs keeps an existing configuration, and a staged install must do the same.
    for file in openssl.cnf ct_log_list.cnf; do
        if [[ -e $prefix/$file || -L $prefix/$file ]]; then rm -f -- "$stage/$file"; fi
    done
    # Copying a staged directory over an existing one resets its permissions, which an
    # administrator may have tightened. Both of these are empty in the stage.
    for file in certs private; do
        if [[ -d $prefix/$file ]]; then rmdir --ignore-fail-on-non-empty -- "$stage/$file"; fi
    done
    run sudo mkdir -p "$prefix" /usr/local/bin /usr/local/lib/pkgconfig
    # Written before the copy, so cleanup still recognizes the directory if the copy fails partway.
    printf '%s\n' "$prefix" | run sudo tee "$prefix/.build-openssl" >/dev/null
    # -Z gives each file the SELinux label of its destination, not the one it had under /tmp.
    run sudo cp -a --no-preserve=ownership -Z "$stage/." "$prefix/"
    # An install of another OpenSSL series leaves libraries that this one does not replace. One
    # that the system also ships would keep register_libraries from registering this directory.
    for file in "$prefix/$libdir"/lib{crypto,ssl}.so.[0-9]*; do
        if [[ -e $file && ! -e $stage/$libdir/${file##*/} ]]; then run sudo rm -f -- "$file"; fi
    done
    # A library directory in the caller's LD_LIBRARY_PATH would be loaded ahead of this build's.
    verify_openssl env -u LD_LIBRARY_PATH "$prefix/bin/openssl"
    link_ca_bundle
    # OpenSSL 3 still installs c_rehash. OpenSSL 4 replaced it with "openssl rehash".
    for file in openssl c_rehash; do
        if [[ -x $stage/bin/$file ]]; then
            run sudo ln -sfnT "$prefix/bin/$file" "/usr/local/bin/$file"
        fi
    done
    for file in "$stage/$libdir"/pkgconfig/*.pc; do
        [[ -e $file ]] || fail "The build installed no pkg-config files."
        run sudo ln -sfnT "$prefix/$libdir/pkgconfig/${file##*/}" "/usr/local/lib/pkgconfig/${file##*/}"
    done
    # Only Debian-family systems search this directory without being told to.
    if command -v pkg-config >/dev/null &&
       [[ ":$(pkg-config --variable pc_path pkg-config):" != *:/usr/local/lib/pkgconfig:* ]]; then
        log "To build software against this OpenSSL, add /usr/local/lib/pkgconfig to PKG_CONFIG_PATH."
    fi
    register_libraries
}

main() {
    local releases stage
    parse_arguments "$@"
    if [[ $list_targets == yes ]]; then
        show_targets
        return
    fi
    if [[ $list_only == yes ]]; then
        prepare_download
        list_releases || fail "Cannot list the OpenSSL releases."
        return
    fi
    (( EUID != 0 )) || fail "Run as a regular user without sudo."
    build_root=${TMPDIR:-/tmp}
    build_root=${build_root%/}
    plain_path "$build_root" ||
        fail "TMPDIR must be an absolute path without spaces, special characters, or . and .. parts."
    if [[ $cleanup == yes ]]; then
        cleanup_installation
        return
    fi
    check_prefix
    require_commands sudo
    # Ask for the password before the long build. "sudo -v" is avoided because it demands one
    # whenever any sudoers rule for the user needs it, even for accounts with passwordless sudo.
    run sudo true
    install_required_packages
    require_commands curl git make nproc perl sha256sum tar
    prepare_download
    if [[ -z $version ]]; then
        releases=$(list_releases) || fail "Cannot detect the latest OpenSSL release."
        version=${releases##*$'\n'}
    fi
    check_link_paths
    jobs=${jobs:-$(nproc)}
    umask 022
    workspace=$(mktemp -d -- "$build_root/openssl-build.XXXXXXXX") || exit 1
    # Cleanup removes a kept build directory only when it holds this file.
    printf '%s\n' "$workspace" >"$workspace/.build-openssl"
    TMPDIR=$workspace
    export TMPDIR
    printf 'Build directory: %s\n' "$workspace" >&2
    if [[ $keep_build == no ]]; then trap 'rm -rf -- "$workspace"' EXIT; fi
    cd "$workspace"
    select_compiler
    set_build_flags
    log "OpenSSL installer $script_version | OpenSSL $version | $compiler | $jobs jobs"
    log "Compiler flags: $CFLAGS $CPPFLAGS"
    download_source
    build_openssl
    stage="$workspace/stage$prefix"
    verify_openssl env "LD_LIBRARY_PATH=$stage/$libdir" OPENSSL_CONF=/dev/null "$stage/bin/openssl"
    publish_openssl "$stage"
    printf '\n%sOpenSSL %s installed%s at %s/bin/openssl\n' "$green" "$version" "$reset" "$prefix"
}

# Parse the exit with the call so Bash never reads a changed file after a long build.
{
    main "$@"
    exit "$?"
}
