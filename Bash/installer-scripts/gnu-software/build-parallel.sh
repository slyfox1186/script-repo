#!/usr/bin/env bash
#
# build-parallel.sh
#
# Downloads and installs the newest GNU parallel release, building it into
# /usr/local/programs/parallel-<version>/ and linking its commands into
# /usr/local/bin, the same way the other locally built programs on this
# machine are installed.
#
# The newest release is found by regex-matching the directory listing at
# https://ftp.gnu.org/gnu/parallel/, where releases appear as
# parallel-<YYYYMMDD>.tar.bz2 (the version is the release date), so this
# script always installs the current release. If the installed version is
# already the newest, it stops unless --force is given.
#
# Usage:  bash build-parallel.sh [--force]
# Run it as your normal user. It calls sudo when it needs root.

set -Eeuo pipefail

# make install inherits the caller's umask; the program tree has to be
# world-traversable like the other installs here, and the linking loop
# globs it as the normal user.
umask 022

BASE_URL="https://ftp.gnu.org/gnu/parallel"
INSTALL_ROOT="/usr/local/programs"
LINK_DIR="/usr/local/bin"

log()  { printf '\033[1;32m==>\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m==> WARNING:\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m==> ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<EOF
Usage: bash build-parallel.sh [--force]

Downloads, builds and installs the newest GNU parallel from $BASE_URL into
$INSTALL_ROOT/parallel-<version>/ and links the commands into $LINK_DIR.

  --force   Reinstall even when the installed version is already the newest.
EOF
}

FORCE=false
while [[ $# -gt 0 ]]; do
    case $1 in
        --force) FORCE=true ;;
        -h|--help) usage; exit 0 ;;
        *) warn "Unknown option: $1"; usage >&2; exit 2 ;;
    esac
    shift
done

if [[ $EUID -eq 0 ]]; then
    SUDO=()
else
    command -v sudo >/dev/null 2>&1 || die "sudo is not installed. Run this script as root instead."
    SUDO=(sudo)
fi

curl_args=(-fsSL --retry 3 --retry-delay 2 --progress-bar)
if [[ -n ${USER_AGENT:-} ]]; then
    curl_args+=(-A "$USER_AGENT")
fi

TMP_DIR=""
cleanup() { [[ -n $TMP_DIR ]] && rm -rf "$TMP_DIR"; return 0; }
trap cleanup EXIT

# The version that actually runs now; when parallel is not on PATH, fall
# back to the newest versioned install directory.
installed_version() {
    local version dir
    version=""
    if command -v parallel >/dev/null 2>&1; then
        version=$(parallel --version 2>/dev/null | head -n1 | grep -oE '[0-9]{8}' | head -n1 || true)
    fi
    if [[ -z $version ]]; then
        dir=$(find "$INSTALL_ROOT" -maxdepth 1 -type d -name 'parallel-*' 2>/dev/null | sort | tail -n1 || true)
        if [[ -n $dir ]]; then
            version=$(basename "$dir" | grep -oE '[0-9]{8}' | head -n1 || true)
        fi
    fi
    printf '%s\n' "$version"
}

# Regex the newest "parallel-<date>.tar.<ext>" link out of the mirror's
# directory listing and print "<date> <ext>" (e.g. "20261122 bz2"). The
# href anchor keeps .sig files and the parallel-latest pointer from matching.
latest_release() {
    local listing newest
    listing=$(curl "${curl_args[@]}" "$BASE_URL/") || return 1
    newest=$(printf '%s\n' "$listing" \
        | grep -oE 'href="parallel-[0-9]{8}\.tar\.(bz2|xz|gz)"' \
        | sed -E 's@href="parallel-([0-9]{8})\.tar\.(bz2|xz|gz)"@\1 \2@' \
        | sort -n \
        | tail -n1) || return 1
    printf '%s\n' "$newest"
}

CURRENT=$(installed_version)
release=$(latest_release) || die "Could not read the release listing at $BASE_URL/"
read -r LATEST_VERSION LATEST_EXT <<< "$release"

if [[ -n $CURRENT && $CURRENT == "$LATEST_VERSION" && $FORCE == false ]]; then
    log "GNU parallel $CURRENT is already installed and it is the newest release."
    log "Nothing to do. Run with --force to reinstall anyway."
    exit 0
fi

if [[ -n $CURRENT && $CURRENT == "$LATEST_VERSION" ]]; then
    log "Reinstalling GNU parallel $LATEST_VERSION (--force)."
elif [[ -n $CURRENT ]]; then
    log "Upgrading GNU parallel from $CURRENT to $LATEST_VERSION."
else
    log "Installing GNU parallel $LATEST_VERSION."
fi

archive="parallel-${LATEST_VERSION}.tar.${LATEST_EXT}"
TMP_DIR=$(mktemp -d /tmp/build-parallel.XXXXXX)

log "Downloading $archive ..."
curl "${curl_args[@]}" -o "$TMP_DIR/$archive" "$BASE_URL/$archive" \
    || die "Download failed: $BASE_URL/$archive"
# The mirror occasionally lists placeholder uploads of 0 bytes, so check the
# download is a real tarball before building it.
[[ -s $TMP_DIR/$archive ]] \
    || die "The downloaded $archive is empty; the newest upload on the mirror may be broken."

case $LATEST_EXT in
    bz2) tar_flag=j ;;
    gz)  tar_flag=z ;;
    xz)  tar_flag=J ;;
    *)   die "Unsupported archive type: $LATEST_EXT" ;;
esac
tar -t"${tar_flag}f" "$TMP_DIR/$archive" >/dev/null \
    || die "$archive is not a readable ${LATEST_EXT} tarball."

log "Extracting ..."
tar -x"${tar_flag}f" "$TMP_DIR/$archive" -C "$TMP_DIR" \
    || die "Could not extract $archive."

src_dir="$TMP_DIR/parallel-${LATEST_VERSION}"
prefix="$INSTALL_ROOT/parallel-${LATEST_VERSION}"
[[ -d $src_dir ]] || die "Expected a parallel-${LATEST_VERSION} directory inside $archive."

build_log="$TMP_DIR/build.log"
log "Building ..."
if ! (cd "$src_dir" && ./configure --prefix="$prefix" && make) 2>&1 | tee "$build_log"; then
    cp "$build_log" /tmp/build-parallel-build.log
    die "Build failed; the full log is at /tmp/build-parallel-build.log"
fi

log "Installing into $prefix ..."
if ! (cd "$src_dir" && "${SUDO[@]}" make install) 2>&1 | tee -a "$build_log"; then
    cp "$build_log" /tmp/build-parallel-install.log
    die "make install failed; the full log is at /tmp/build-parallel-install.log"
fi

log "Linking commands into $LINK_DIR ..."
linked=0
for bin in "$prefix"/bin/*; do
    [[ -f $bin ]] || continue
    name=$(basename "$bin")
    # The env_parallel.* helpers are sourced by shells rather than run, and
    # the existing installs leave them out of $LINK_DIR.
    if [[ $name == env_parallel* ]]; then
        continue
    fi
    "${SUDO[@]}" ln -sfn "$bin" "$LINK_DIR/$name"
    linked=$((linked + 1))
done
[[ $linked -gt 0 ]] || die "No commands found in $prefix/bin to link."

hash -r
newest=$(parallel --version 2>/dev/null | head -n1 | grep -oE '[0-9]{8}' | head -n1 || true)
[[ $newest == "$LATEST_VERSION" ]] \
    || die "parallel still reports '$newest' after the install; check $LINK_DIR/parallel."
log "Installed: $(parallel --version 2>/dev/null | head -n1)"
