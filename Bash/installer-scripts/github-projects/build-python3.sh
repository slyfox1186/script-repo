#!/usr/bin/env bash
set -Eeuo pipefail

## Github Script: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/github-projects/build-python3.sh
## Purpose: Build an official CPython release on Debian, Ubuntu or Arch Linux.
## Updated: 12.13.2026
## Script version: 3.7

script_ver=3.7
version_re='^3\.(0|[1-9][0-9]?)\.(0|[1-9][0-9]?)$'
cleanup=no
python_version=""
compiler=gcc
lto=no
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

  ${bold}Python 3 source installer  v$script_ver${reset}   Debian, Ubuntu, Arch Linux

  ${heading}Quick start${reset}
    ${green}./build-python3.sh${reset}                Install latest Python 3
    ${green}./build-python3.sh --list${reset}         Browse releases
    ${green}./build-python3.sh -V 3.15.3${reset}      Install Python 3.15.3

  ${heading}Release options${reset}
    ${bold}-l, --list${reset}            List versions without installing
    ${bold}-V, --version=X.Y.Z${reset}   Select a release (also -v)
    ${bold}-h, --help${reset}            Show this guide

  ${heading}Build options${reset}
    GCC and profile-guided optimization (PGO) are the defaults.

    ${bold}--no-pgo${reset}              Build once and skip profiling
    ${bold}JOBS=N${reset}                Parallel jobs (default $(nproc))
    ${bold}-C, --clang${reset}           Use Clang instead of GCC
    ${bold}-t, --lto=MODE${reset}        Link-time optimization (default no)
                          yes or full with GCC or Clang
                          thin with Clang only

  ${heading}Uninstall${reset}
    ${bold}-c, --cleanup${reset}         Remove all managed Python installs
                          Add -V X.Y.Z to remove one release.
    Review the paths and type yes to confirm deletion.
    Deletes everything in each listed install directory.

  ${heading}Examples${reset}
    Single pass           ${green}JOBS=8 ./build-python3.sh --no-pgo${reset}
    Clang with ThinLTO    ${green}./build-python3.sh --clang --lto=thin${reset}
    Remove one release    ${green}./build-python3.sh -c -V 3.15.3${reset}

  ${heading}Installation${reset}
    Run as a regular user. The script calls sudo as needed.
    Python files          /usr/local/programs/python3-VERSION
    Command links         /usr/local/bin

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
    local build_option
    build_option=no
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
    if [[ $cleanup == yes && ( $build_option == yes || $list_only == yes ) ]]; then
        fail "Cleanup only accepts --version. Use -C or --clang for Clang builds."
    fi
    [[ $lto != thin || $compiler == clang ]] || fail "ThinLTO requires --clang."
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
    printf 'Downloading %s...\n' "$archive"
    fetch "$base/ftp/python/$python_version/$archive" >"$archive"
    "$digest" -c - <<<"$checksum  $archive" || fail "Checksum mismatch for $archive."
    tar -xJf "$archive" --no-same-owner
}

install_required_packages() {
    local pkg status result
    local -a packages=() missing=() apt=()
    local -A installed=()
    if [[ $compiler == clang ]]; then
        packages+=(clang)
        if [[ $pgo == yes || $lto != no ]]; then packages+=(llvm); fi
        if [[ $lto != no ]]; then packages+=(lld); fi
    fi
    if command -v apt-get >/dev/null && command -v dpkg-query >/dev/null; then
        packages+=(build-essential pkg-config libbz2-dev libexpat1-dev libffi-dev
            libgdbm-compat-dev libgdbm-dev liblzma-dev libncurses-dev libreadline-dev
            libsqlite3-dev libssl-dev libzstd-dev tk-dev uuid-dev zlib1g-dev)
        # An exact query returns 1 if any requested package is missing.
        result=$(dpkg-query -W -f='${Package} ${db:Status-Status}\n' "${packages[@]}" 2>/dev/null) ||
            [[ $? == 1 ]] || fail "Cannot read the dpkg database."
        while read -r pkg status; do
            if [[ $status == installed ]]; then installed[$pkg]=1; fi
        done <<<"$result"
        for pkg in "${packages[@]}"; do
            if [[ ! -v installed[$pkg] ]]; then missing+=("$pkg"); fi
        done
        if (( ${#missing[@]} )); then
            apt=(sudo env DEBIAN_FRONTEND=noninteractive apt-get)
            if ! run "${apt[@]}" install -y "${missing[@]}"; then
                run "${apt[@]}" update
                run "${apt[@]}" install -y "${missing[@]}"
            fi
        fi
    elif command -v pacman >/dev/null; then
        packages+=(gcc make pkgconf bzip2 expat libffi gdbm xz ncurses readline
            sqlite openssl zstd tk util-linux-libs zlib)
        result=$(pacman -T "${packages[@]}") || [[ $? == 127 ]] || fail "Cannot check Arch packages."
        if [[ -n $result ]]; then
            mapfile -t missing <<<"$result"
            run sudo pacman -S --needed "${missing[@]}"
        fi
    else
        fail "This installer requires apt-get and dpkg-query, or pacman."
    fi
}

build_python() {
    local -a args=()
    args=("--prefix=$prefix" --disable-test-modules --with-ensurepip=no
        "--with-lto=$lto" --with-openssl-rpath=auto --with-ssl-default-suites=openssl)
    if [[ $pgo == yes ]]; then args+=(--enable-optimizations); fi
    CC=$compiler
    CFLAGS="-O3 -pipe -fstack-protector-strong -Wformat -Werror=format-security"
    CFLAGS_NODIST="-march=native"
    CPPFLAGS="-D_FORTIFY_SOURCE=2"
    LDFLAGS="-Wl,-O1,--as-needed,-z,relro,-z,now"
    export CC CFLAGS CFLAGS_NODIST CPPFLAGS LDFLAGS
    if [[ $compiler == clang ]]; then
        if [[ $pgo == yes ]]; then require_commands llvm-profdata; fi
        if [[ $lto != no ]]; then
            require_commands llvm-ar llvm-ranlib ld.lld
            AR=llvm-ar RANLIB=llvm-ranlib
            export AR RANLIB
            LDFLAGS+=" -fuse-ld=lld"
        fi
    fi
    if [[ -x /usr/lib/ccache/$compiler ]]; then PATH="/usr/lib/ccache:$PATH"; fi
    mkdir build
    cd build
    run "../Python-$python_version/configure" "${args[@]}"
    unset CFLAGS CPPFLAGS LDFLAGS
    # GCC LTO can append -g during configure. Apply -g0 after those flags.
    CFLAGS_NODIST=-g0
    run make -j"$jobs"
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
    local pip_root launcher
    pip_root="$workspace/pip"
    # pip checks the final interpreter when it generates each launcher.
    PATH="$pip_root$prefix/bin:$PATH" run "$prefix/bin/python$minor" -I -m ensurepip --upgrade --root "$pip_root"
    if [[ -d $pip_root$prefix ]]; then
        run sudo cp -a --no-preserve=ownership "$pip_root$prefix/." "$prefix/"
    fi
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

cleanup_installations() {
    local dir version mm link relative target answer site config snapshot summary
    local -a trees=() links=() paths=()
    local -A selected=()
    config=/etc/ld.so.conf.d/custom_python3.conf

    for dir in /usr/local/programs /usr/local/bin /usr/local/include /usr/local/lib/pkgconfig; do
        [[ $(realpath -m -- "$dir") == "$dir" ]] || fail "Refusing redirected directory: $dir"
    done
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
        relative=${link#/usr/local/}
        dir=${target%/"$relative"}
        version=${dir##*/python3-}
        [[ $version =~ $version_re && ( -z $python_version || $version == "$python_version" ) ]] || continue
        [[ $target == "/usr/local/programs/python3-$version/$relative" ]] || continue
        [[ -v selected[$version] || ( ! -e $dir && ! -L $dir ) ]] || continue
        links+=("$link")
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
        printf '  %sNothing to remove.%s No managed files found%s.\n\n' \
            "$green" "$reset" "${python_version:+ for Python $python_version}"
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
    printf '  %sCleanup complete%s    %s removed\n\n' "$green" "$reset" "$summary"
}

publish_python() {
    local stage relative file link
    local -a links=()
    links=(bin/pip3 "bin/pip$minor")
    stage="$workspace/stage$prefix"
    verify_python "$stage"
    if [[ -e $prefix || -L $prefix ]]; then
        managed_prefix "$prefix" || fail "Refusing to take over $prefix."
    fi
    printf '%s\n' "$prefix" >"$stage/.build-python3"
    for file in "$stage"/bin/* "$stage"/lib/pkgconfig/*.pc "$stage/include/python$minor"; do
        [[ -e $file || -L $file ]] || continue
        links+=("${file#"$stage"/}")
    done
    for relative in "${links[@]}"; do
        link="/usr/local/$relative"
        if [[ -L $link ]]; then
            [[ $(readlink "$link") == /usr/local/programs/python3-*/* ]] ||
                fail "Unmanaged link already exists: $link"
        elif [[ -e $link ]]; then
            fail "Refusing to replace $link."
        fi
    done
    run sudo mkdir -p "$prefix" /usr/local/{bin,lib/pkgconfig,include}
    run sudo cp -a --no-preserve=ownership "$stage/." "$prefix/"
    verify_python "$prefix"
    install_pip
    for relative in "${links[@]}"; do
        run sudo ln -sfnT "$prefix/$relative" "/usr/local/$relative"
    done
    mkdir -p "$HOME/.local/lib/python$minor/site-packages"
    printf '\nInstalled Python %s at %s/bin/python%s\n' "$python_version" "$prefix" "$minor"
}

main() {
    local versions
    parse_arguments "$@"
    if [[ $list_only == no ]]; then
        (( EUID != 0 )) || fail "Run as a regular user without sudo."
        if [[ $cleanup == yes ]]; then
            cleanup_installations
            return
        fi
        jobs=${JOBS-$(nproc)}
        [[ $jobs =~ ^[1-9][0-9]{0,3}$ ]] || fail "JOBS must be between 1 and 9999."
        require_commands sudo tar xz awk
    fi
    require_commands curl sed sort
    if [[ -z ${USER_AGENT:-} ]]; then
        USER_AGENT=$(bash -ic 'printf "%s" "${USER_AGENT:-}"')
    fi
    [[ -n $USER_AGENT ]] || fail "Set USER_AGENT in ~/.bashrc."
    if [[ $list_only == yes || -z $python_version ]]; then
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
    printf 'Python installer %s | Python %s | %s | %s jobs | PGO %s | LTO %s\n' \
        "$script_ver" "$python_version" "$compiler" "$jobs" "$pgo" "$lto"
    umask 022
    unset PYTHONHOME PYTHONPATH PYTHONUSERBASE VIRTUAL_ENV
    workspace=$(mktemp -d -- /tmp/python3-build.XXXXXXXX) || exit 1
    TMPDIR=$workspace
    export TMPDIR
    printf 'Build directory: %s\n' "$workspace" >&2
    trap 'rm -rf -- "$workspace"' EXIT
    cd "$workspace"
    download_source
    run sudo -v
    install_required_packages
    require_commands "$compiler" make pkg-config
    build_python
    publish_python
}

# Parse the exit with the call so Bash never reads a changed file after a long build.
{
    main "$@"
    exit "$?"
}
