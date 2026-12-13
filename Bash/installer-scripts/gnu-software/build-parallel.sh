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

# Install a dated GNU Parallel release and select it in /usr/local/bin.
set -Eeuo pipefail

# Other users need to traverse the installed directories.
umask 022

BASE_URL="https://ftp.gnu.org/gnu/parallel"
LOCAL_DIR="/usr/local"
INSTALL_ROOT="$LOCAL_DIR/programs"

log() { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
die() { printf '\033[1;31m==> ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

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
${heading}GNU PARALLEL INSTALLER${reset}
  ${heading}Usage${reset}  ${command}./build-parallel.sh${reset} [--version ${value}YYYYMMDD${reset}] [--force | --remove]
  A normal run repairs links if the selected release is installed.

${heading}OPTIONS${reset}
  ${command}-v, --version${reset} ${value}YYYYMMDD${reset}  Install or switch to a dated release.
      ${command}--force${reset}             Rebuild even if already installed.
      ${command}--remove${reset}            Remove all releases or select one by date.
  ${command}-h, --help${reset}              Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum make jobs (default: available processors).
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}CHROME_UA_PLATFORM=linux${reset}  Use Linux Chrome. ${value}CHROME_UA_TTL=0${reset} refreshes now.

${heading}EXAMPLES${reset}
  ${command}./build-parallel.sh${reset}                     Use the newest release.
  ${command}./build-parallel.sh --version 20261122${reset}  Switch to a dated release.
  ${value}JOBS=4${reset} ${command}./build-parallel.sh --force${reset}      Rebuild with up to four jobs.

Run as a normal user. The installer uses sudo to install releases in
${value}$INSTALL_ROOT/parallel-YYYYMMDD${reset} and update command and manual links.
If a build or install fails, the installer prints the saved log path.
EOF
}

# Only dedicated release directories may be removed as a unit.
remove_installs() {
    local base pkg dir entry answer version folder link dest name orphan
    local -a roots=() admin=() links=() destinations=()
    base=/usr/local/programs
    version=""
    while (( $# )); do
        case $1 in
            --remove) shift ;;
            -h|--help) usage; return 0 ;;
            -v|--version)
                [[ ${2:-} =~ ^[0-9]{8}$ ]] || { printf 'Invalid release number.\n' >&2; return 2; }
                version=$2
                shift 2 ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    pkg="parallel"
    for dir in "$base/$pkg-"*; do
        [[ -d $dir && ! -L $dir ]] || continue
        entry="$dir/.gnu-installer"
        [[ ${dir#"$base/$pkg-"} =~ ^([0-9]{8}|latest)$ ]] || continue
        [[ -z $version || $dir == "$base/$pkg-$version" ]] || continue
        if [[ -e $entry || -L $entry ]]; then
            [[ -f $entry && ! -L $entry && $(head -n 1 -- "$entry") == build-parallel.sh ]] || continue
        fi
        roots+=("$dir")
    done
    for folder in "/usr/local/bin" "/usr/local/share/man/man1"; do
        [[ -d $folder ]] || continue
        while IFS= read -r -d '' link && IFS= read -r -d '' dest; do
            [[ ${link##*/} == "${dest##*/}" ]] || continue
            [[ $dest == "$base/"* && $dest != */../* && $dest != */.. ]] || continue
            name=${dest#"$base/"}
            name=${name%%/*}
            orphan="$base/$name"
            [[ $dest == "$orphan/${link#/usr/local/}" ]] || continue
            if [[ ! -e $orphan && ! -L $orphan ]]; then
                if [[ $name == "$pkg-"* && ${name#"$pkg-"} =~ ^([0-9]{8}|latest)$ ]]; then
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
    printf 'Remove the following release directories and matching links?\n'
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
        --remove) remove_installs "$@"; exit 0 ;;
    esac
done

require_tools() {
    local tool
    local -a missing=()
    for tool in "$@"; do
        command -v "$tool" >/dev/null 2>&1 || missing+=("$tool")
    done
    [[ ${#missing[@]} -eq 0 ]] || die "Missing required commands: ${missing[*]}"
}

FORCE=false
requested=""
while (( $# )); do
    case $1 in
        -v|--version)
            [[ -z $requested ]] || die "Specify --version only once."
            [[ ${2:-} =~ ^[0-9]{8}$ ]] || die "--version requires an eight-digit release date."
            requested=$2
            shift
            ;;
        --force) FORCE=true ;;
        -h|--help) usage; exit 0 ;;
        *) printf 'Unknown option: %s\n' "$1" >&2; usage >&2; exit 2 ;;
    esac
    shift
done

jobs=${JOBS:-$(nproc)}
[[ $jobs =~ ^[1-9][0-9]*$ ]] || die "JOBS must be a positive integer."
SUDO=()
if (( EUID != 0 )); then
    SUDO=(sudo)
fi
require_tools perl readlink ln "${SUDO[@]}"

gnu_curl() {
    local agent
    agent=$(chrome_user_agent) || return 1
    command curl -q "${curl_args[@]}" --user-agent "$agent" "$@"
}

# Only dated archive links qualify. Ignore signatures and the moving latest link.
latest_release() {
    gnu_curl "$BASE_URL/" \
        | grep -oE 'href="parallel-[0-9]{8}\.tar\.(bz2|xz|gz)"' \
        | sed -E 's@href="parallel-([0-9]{8})\.tar\.(bz2|xz|gz)"@\1 \2@' \
        | sort -n | tail -n1
}

reports_version() {
    local output
    output=$("$1" --version 2>/dev/null) || return 1
    [[ ${output%%$'\n'*} == "GNU parallel $version" ]]
}

build_release() {
    local archive compressor src_dir build_log
    archive="parallel-$version.tar.$ext"
    case $ext in
        bz2) compressor=bzip2 ;;
        gz)  compressor=gzip ;;
        xz)  compressor=xz ;;
        *)   die "Unsupported archive type: $ext" ;;
    esac
    require_tools curl tar "$compressor" make awk install mktemp tee
    TMP_DIR=$(mktemp -d -- /tmp/build-parallel.XXXXXX)
    trap 'rm -rf -- "$TMP_DIR"' EXIT

    log "Downloading $archive ..."
    gnu_curl -o "$TMP_DIR/$archive" "$BASE_URL/$archive" \
        || die "Download failed: $BASE_URL/$archive"
    [[ -s $TMP_DIR/$archive ]] || die "The downloaded $archive is empty."
    tar -tf "$TMP_DIR/$archive" >/dev/null || die "Cannot read $archive."
    tar -xf "$TMP_DIR/$archive" -C "$TMP_DIR" || die "Could not extract $archive."

    src_dir="$TMP_DIR/parallel-$version"
    [[ -x $src_dir/configure ]] || die "Missing configure script in $archive."
    build_log="$TMP_DIR/build.log"
    log "Building GNU Parallel $version ..."
    if ! (cd "$src_dir" && ./configure --prefix="$prefix" && make "-j$jobs") 2>&1 | tee "$build_log"; then
        trap - EXIT
        die "Build failed. See $build_log"
    fi

    log "Installing into $prefix ..."
    if ! (cd "$src_dir" && "${SUDO[@]}" make install) 2>&1 | tee -a "$build_log"; then
        trap - EXIT
        die "Installation failed. See $build_log"
    fi
}

link_release() {
    local src dest target relative
    local -a updates=()
    # Check all destinations before switching any of the commands.
    for src in "$prefix"/bin/* "$prefix"/share/man/man1/*.1; do
        [[ -f $src ]] || continue
        relative=${src#"$prefix"/}
        dest="$LOCAL_DIR/$relative"
        if [[ -L $dest ]]; then
            target=$(readlink -- "$dest")
            [[ $target != "$src" ]] || continue
            [[ $target == "$INSTALL_ROOT"/parallel-*/"$relative" ]] || die "Unrelated link at $dest points to $target."
        elif [[ -e $dest ]]; then
            die "Refusing to replace $dest."
        fi
        updates+=("$relative")
    done
    for relative in "${updates[@]}"; do
        dest="$LOCAL_DIR/$relative"
        [[ -d ${dest%/*} ]] || "${SUDO[@]}" mkdir -p -- "${dest%/*}"
        "${SUDO[@]}" ln -sfnT -- "$prefix/$relative" "$dest"
    done
}

curl_args=(-fsSL --connect-timeout 15 --max-time 120 --retry 3 --retry-delay 2)
if [[ -z $requested ]]; then
    require_tools curl grep sed sort tail
    release=$(latest_release) || die "Could not find a dated release at $BASE_URL/"
    read -r version ext <<< "$release"
else
    version=$requested
    ext=bz2
fi

prefix="$INSTALL_ROOT/parallel-$version"
if [[ $FORCE == false && -f $prefix/share/man/man1/parallel.1 ]] && reports_version "$prefix/bin/parallel"; then
    log "GNU Parallel $version is installed. Checking links."
else
    build_release
    printf '%s\n' 'build-parallel.sh' > "$TMP_DIR/installer-record"
    "${SUDO[@]}" install -m 0644 "$TMP_DIR/installer-record" "$prefix/.gnu-installer"
    reports_version "$prefix/bin/parallel" || die "Expected GNU Parallel $version in $prefix/bin."
    [[ -f $prefix/share/man/man1/parallel.1 ]] || die "Missing parallel.1 in $prefix."
fi

link_release
hash -r
reports_version parallel || die "Expected GNU Parallel $version on PATH. Check $LOCAL_DIR/bin/parallel."
log "Active: GNU parallel $version"
