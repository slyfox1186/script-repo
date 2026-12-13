#!/usr/bin/env bash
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
  ${heading}Usage${reset}  ${command}./build-parallel.sh${reset} [--latest | --version ${value}YYYYMMDD${reset}] [--force]
  If the release is installed, the script checks and repairs its links.

${heading}OPTIONS${reset}
  ${command}-l, --latest${reset}            Select the newest release (default).
  ${command}-v, --version${reset} ${value}YYYYMMDD${reset}  Install or switch to a dated release.
      ${command}--force${reset}             Rebuild even if already installed.
  ${command}-h, --help${reset}              Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Maximum make jobs (default: available processors).
  ${value}TMPDIR${reset}   Existing absolute directory for builds (default: /tmp).

${heading}EXAMPLES${reset}
  ${command}./build-parallel.sh${reset}                     Use the newest release.
  ${command}./build-parallel.sh --version 20261122${reset}  Switch to a dated release.
  ${value}JOBS=4${reset} ${command}./build-parallel.sh --force${reset}      Rebuild with up to four jobs.

Run as a normal user. The installer uses sudo to install releases in
${value}$INSTALL_ROOT/parallel-YYYYMMDD${reset} and update command and manual links.
If a build or install fails, the installer prints the saved log path.
EOF
}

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
        -l|--latest|-v|--version)
            [[ -z $requested ]] || die "Choose one release with --latest or --version."
            if [[ $1 == -v || $1 == --version ]]; then
                [[ ${2:-} =~ ^[0-9]{8}$ || ${2:-} == latest ]] \
                    || die "--version requires an eight-digit release date or latest."
                requested=$2
                shift
            else
                requested=latest
            fi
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

# Only dated archive links qualify. Ignore signatures and the moving latest link.
latest_release() {
    curl "${curl_args[@]}" "$BASE_URL/" \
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
    local archive compressor tmp_parent src_dir build_log
    archive="parallel-$version.tar.$ext"
    case $ext in
        bz2) compressor=bzip2 ;;
        gz)  compressor=gzip ;;
        xz)  compressor=xz ;;
        *)   die "Unsupported archive type: $ext" ;;
    esac
    require_tools curl tar "$compressor" make awk install mktemp tee
    tmp_parent=${TMPDIR:-/tmp}
    [[ $tmp_parent == /* && -d $tmp_parent ]] || die "TMPDIR must be an existing absolute directory."
    TMP_DIR=$(mktemp -d -- "$tmp_parent/build-parallel.XXXXXX")
    trap 'rm -rf -- "$TMP_DIR"' EXIT

    log "Downloading $archive ..."
    curl "${curl_args[@]}" -o "$TMP_DIR/$archive" "$BASE_URL/$archive" \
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
if [[ -z ${USER_AGENT:-} ]]; then
    USER_AGENT=$(bash -ic 'printf "%s" "${USER_AGENT:-}"' 2>/dev/null) || die "Cannot read USER_AGENT."
fi
if [[ -n $USER_AGENT ]]; then
    curl_args+=(-A "$USER_AGENT")
fi

if [[ ${requested:-latest} == latest ]]; then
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
    reports_version "$prefix/bin/parallel" || die "Expected GNU Parallel $version in $prefix/bin."
    [[ -f $prefix/share/man/man1/parallel.1 ]] || die "Missing parallel.1 in $prefix."
fi

link_release
hash -r
reports_version parallel || die "Expected GNU Parallel $version on PATH. Check $LOCAL_DIR/bin/parallel."
log "Active: GNU parallel $version"
