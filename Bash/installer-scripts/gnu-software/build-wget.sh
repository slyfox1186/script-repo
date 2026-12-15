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

gnu_curl() {
    local agent
    agent=$(chrome_user_agent "${ua_options[@]}") || return 1
    command curl -q --fail --location --show-error --retry 3 --retry-delay 2 \
        --connect-timeout 15 --max-time 600 --proto '=https' --proto-redir '=https' \
        --user-agent "$agent" "$@"
}

# Purpose: build the latest stable release of GNU Wget from source
# Target:  Ubuntu 24.04 (works on other Debian/Ubuntu releases as well)
# Source:  https://ftp.gnu.org/gnu/wget/
# Script version: 2.4
#
# What this script does, in order:
#   1. Finds the newest release on the GNU servers (or uses --version).
#   2. Finds every installed version of the chosen compiler family (gcc or
#      clang) and orders them newest first.
#   3. Downloads the tarball and checks its GPG signature against the GNU
#      keyring, which is the procedure documented at https://ftp.gnu.org/.
#   4. Builds libmetalink as a private static library, so nothing but wget
#      itself is installed and no ld.so.conf or rpath changes are needed.
#   5. Builds wget with an optimized, hardened set of compiler and linker
#      flags. Every flag is test compiled first and dropped if the compiler
#      or linker does not support it. If the compile step fails, the build
#      is tried again with the next newest compiler.
#   6. Checks the new binary (version, features, hardening) before installing.
#   7. Installs through a staging directory and records every installed path
#      in a manifest for removal from an explicit prefix.

set -Eeuo pipefail

script_ver="2.4"
prog_name="wget"
version_regex='^[0-9]+(\.[0-9]+)+$'

# GNU asks that downloads go through the mirror redirector. ftp.gnu.org is the
# master site and is used as the fallback, and first for the release list
# because a mirror can lag behind it.
gnu_mirror="https://ftpmirror.gnu.org"
gnu_master="https://ftp.gnu.org/gnu"
keyring_url="https://ftp.gnu.org/gnu/gnu-keyring.gpg"

# libmetalink has had no release since 0.1.3 and Ubuntu 24.04 has no package
# for it, so it is built here. The checksum pins the exact file.
metalink_ver="0.1.3"
metalink_url="https://github.com/metalink-dev/libmetalink/releases/download/release-$metalink_ver/libmetalink-$metalink_ver.tar.xz"
metalink_sha256="86312620c5b64c694b91f9cc355eabbd358fa92195b3e99517504076bf9fe33a"

# Defaults (all can be changed with command line options)
default_dir="/usr/local/programs/wget-VERSION"
install_dir="$default_dir" compiler="gcc" ssl_backend="openssl" opt_level="2" action="install"
jobs="$(nproc 2>/dev/null || echo 2)"
version="" build_base=/tmp mirror="" keyring_file=""
portable=false use_nls=false run_tests=false keep_build=false force=false dry_run=false assume_yes=false
use_lto=true use_hardening=true use_metalink=true verify_sig=true install_deps=true verbose=false

# Compilers are looked for here only. /usr/local/bin is included so that a
# compiler built from source counts, but nothing else is taken from it.
compiler_dirs=(/usr/bin /usr/local/bin)

# Working state
manifest_file="" work_dir="" src_dir="" deps_dir="" stage_dir="" probe_dir="" tmp_manifest=""
built_binary="" last_url="" user_path="$PATH" log_dir=""
deps_checked=false
packages_installed=false packages_missing=false
pkg_config="" pkg_config_path=""
cppflags="" cflags="" ldflags="" opt_cflags="" hard_cflags="" sys_cppflags="" fortify_flags=""
admin=() manifest=() skipped_flags=() make_verbose=()

# The compiler candidates, newest first, and the one in use. cc_canon is the
# real file behind the name that was found, and the archive tools and linker
# are taken from its directory so they always belong to that installation.
cc_paths=() cc_names=() cc_canons=() cc_versions=()
CC="" cc_name="" cc_version="" cc_canon="" cc_ar="" cc_ranlib="" cc_nm="" cc_lld=""

# Set when a compile step fails, so the next compiler can be tried
failed_step="" failed_status=0 failed_log=""

# Real escape characters, so messages can be printed with printf '%s' and
# backslashes inside paths are never interpreted. Color is used only on a
# terminal and is switched off by the NO_COLOR convention (https://no-color.org).
if [[ -t 1 && -z "${NO_COLOR:-}" && ${TERM:-} != dumb ]]; then
    CYAN=$'\033[1;36m' GREEN=$'\033[1;32m' RED=$'\033[0;31m' YELLOW=$'\033[1;33m'
    BOLD=$'\033[1m' DIM=$'\033[2m' NC=$'\033[0m'
else
    CYAN='' GREEN='' RED='' YELLOW='' BOLD='' DIM='' NC=''
fi

# ---------------------------------------------------------------------------
# Output. A run is grouped into steps, with the lines under each one indented.
#   step     a new stage of the run
#   item     one "label   value" line, labels in a fixed-width column
#   heading  the title of a sub-list, and block: its text wrapped to 80 columns
#   mark     one file line with a colored +/- in front
#   log      a plain line, warn: something to look at, fail: stop with an error
#   vlog     a --verbose detail. It goes to stderr, because several functions
#            return their result on stdout and it must not end up in there.
# ---------------------------------------------------------------------------
step()    { printf '\n%s==>%s %s%s%s\n' "$CYAN$BOLD" "$NC" "$BOLD" "$*" "$NC"; }
log()     { printf '    %s\n' "$*"; }
vlog()    { if [[ "$verbose" == true ]]; then printf '    %s%s%s\n' "$DIM" "$*" "$NC" >&2; fi; }
item()    { printf '    %s%-13s%s %s\n' "$CYAN" "$1" "$NC" "$2"; }
heading() { printf '    %s%s%s\n' "$CYAN" "$1" "$NC"; }
block()   { fold -s -w 68 <<<"$1" | sed 's/[[:space:]]*$//; s/^/        /'; }
mark()    { printf '    %s%s%s %s\n' "$1" "$2" "$NC" "$3"; }
warn()    { printf '    %s[WARN]%s %s\n' "$YELLOW" "$NC" "$*" >&2; }
fail()    { printf '%s[ERROR]%s %s\n' "$RED" "$NC" "$*" >&2; exit 1; }

trap 'fail "Command failed on line $LINENO: $BASH_COMMAND"' ERR

# Ctrl-C or a TERM stops the whole run. Bash runs this once the command in
# the foreground has ended, so an interrupted build is never mistaken for a
# compile failure and retried with another compiler.
on_signal() {
    trap - "$1"
    printf '\n%s[ERROR]%s Stopped by SIG%s.\n' "$RED" "$NC" "$1" >&2
    exit $(( 128 + $(kill -l "$1") ))
}
trap 'on_signal INT' INT
trap 'on_signal TERM' TERM

# item_wrapped LABEL TEXT prints a long value across several lines, with the
# continuation lines lined up under the first
item_wrapped() {
    local label line
    label="$1"
    while IFS= read -r line; do
        if [[ -n "$label" ]]; then item "$label" "$line"; else printf '%18s%s\n' "" "$line"; fi
        label=""
    done < <(fold -s -w 58 <<<"$2" | sed 's/[[:space:]]*$//')
}

# try_task LABEL LOGFILE COMMAND... runs a long command with its output sent
# to LOGFILE (and, with --verbose, to the screen as well), reports the result
# and how long it took, and returns the command's exit status. It is called
# as a condition, which switches off set -e inside it, so every step in here
# that can fail is checked by hand.
try_task() {
    local label logfile start status
    label="$1"
    logfile="$2"
    start="$SECONDS"
    local -a statuses=()
    shift 2
    # Checked first, so that a log that cannot be written is never taken
    # for a failure of the command
    : >>"$logfile" || fail "Cannot write the log file $logfile"

    if [[ "$verbose" == true ]]; then
        heading "$label"
        # PIPESTATUS has to be read straight away, in both branches
        if "$@" 2>&1 | tee -a "$logfile"; then
            statuses=("${PIPESTATUS[@]}")
        else
            statuses=("${PIPESTATUS[@]}")
        fi
        (( statuses[1] == 0 )) || fail "Could not write the build output to $logfile"
        status="${statuses[0]}"
        printf '    %-44s ' "$label"
    else
        printf '    %-44s ' "$label"
        status=0
        "$@" >>"$logfile" 2>&1 || status=$?
    fi

    if (( status == 0 )); then
        printf '%sdone%s  %s%ss%s\n' "$GREEN" "$NC" "$DIM" "$(( SECONDS - start ))" "$NC"
        return 0
    fi
    printf '%sFAILED%s (exit %s)\n\n' "$RED" "$NC" "$status"
    # The output is already on the screen in verbose mode
    if [[ "$verbose" == false ]]; then
        printf '%sLast lines of %s%s\n' "$DIM" "$logfile" "$NC" >&2
        tail -n 40 "$logfile" >&2 || true
        echo >&2
    fi
    return "$status"
}

# run_task is try_task for a step whose failure ends the run
run_task() {
    try_task "$@" || fail "$1 failed. Run again with --keep-build to keep the full log ($2)."
}

# ---------------------------------------------------------------------------
# Options. This one table drives both the command line parser and the help
# screen, so an option is described in exactly one place.
#   short | long | VALUE (only if it takes one) | what to set | help lines...
# A line starting with "#" is a section title. A help line starting with "@"
# is shown as the default. The table is read once, before any option is
# applied, so the defaults in the help are the real defaults.
# ---------------------------------------------------------------------------
opt_table="$(cat <<EOF
#INSTALL LOCATION
-i|--install-directory|DIR|install_dir|Install prefix, relative or absolute.|The binary goes in DIR/bin, the man and info|pages in DIR/share, and the sample config|in DIR/etc/wgetrc.|@$install_dir
#VERSION
-v|--version|VERSION|version|Build a specific release, such as 1.24.5.|@latest stable
-l|--list||action=list|List the available releases.
|--check||action=check|Compare the version installed in DIR with|the latest release. Exit status is 0 when|up to date and 10 when an update exists.
#BUILD
-c|--compiler|NAME|compiler|gcc or clang. The newest installed version|is used. If compiling fails, the next|newest one is tried.|@$compiler
-S|--ssl|BACKEND|ssl_backend|TLS library: openssl or gnutls.|@$ssl_backend
-O|--optimize|LEVEL|opt_level|Optimization level: 2, 3, or s (size).|@$opt_level
-p|--portable||portable=true|Build a binary that runs on any CPU of the|same architecture. Without this the build|uses -march=native, which is tuned for this|PC and may not run on others.
|--no-lto||use_lto=false|Turn off link time optimization.
|--no-hardening||use_hardening=false|Turn off the security hardening flags.
|--no-metalink||use_metalink=false|Build without Metalink support. Skips the|libmetalink build.
|--nls||use_nls=true|Include translations. The default build is|English only.
-j|--jobs|N|jobs|Parallel build jobs.|@$jobs
-t|--run-tests||run_tests=true|Run the upstream test suite and install only|if it passes. Adds several minutes.
-b|--build-directory|DIR|build_base|Parent for a private build under /tmp.|@/tmp
-k|--keep-build||keep_build=true|Keep the build directory when finished.
#DOWNLOAD
-m|--mirror|URL|mirror|GNU mirror to try first, for example|https://mirrors.kernel.org/gnu|@$gnu_mirror
|--keyring|FILE|keyring_file|Verify the signature with this binary GPG|keyring instead of downloading the GNU one.
|--skip-verify||verify_sig=false|Do not check the GPG signature of the wget|tarball. Not recommended.
#BEHAVIOR
-f|--force||force=true|Rebuild even if that version is already|installed in DIR.
-y|--yes||assume_yes=true|Approve APT packages only (passes -y to apt).
|--no-deps||install_deps=false|Do not check for or install APT packages.
|--dry-run||dry_run=true|Show what would be done and change nothing.
|--verbose||verbose=true|Show the full configure and make output|and how the compiler and flags were chosen.
-u|--remove||action=uninstall|Confirm removal of versioned directories.|With -i DIR, remove files in its manifest.
-h|--help||action=help|Show this help.
EOF
)"

# Keep option descriptions aligned within 80 columns.
print_usage() {
    local -a f=()
    local flags pad line desc args
    printf '%s%s%s %sv%s%s\n%s\n' "$CYAN$BOLD" "GNU WGET INSTALLER" "$NC" "$DIM" "$script_ver" "$NC" \
        "Build and install GNU Wget from source."
    printf '\n%sUSAGE%s\n  %s%s%s [%sOPTIONS%s]\n' "$CYAN$BOLD" "$NC" "$GREEN" "./${0##*/}" "$NC" "$YELLOW" "$NC"

    while IFS='|' read -ra f; do
        if [[ "${f[0]}" == "#"* ]]; then
            printf '\n%s%s%s\n' "$CYAN$BOLD" "${f[0]#"#"}" "$NC"
            continue
        fi
        if [[ -n "${f[0]}" ]]; then flags="${f[0]}, ${f[1]}"; else flags="    ${f[1]}"; fi
        pad=$(( 30 - ${#flags} - ${#f[2]} ))
        [[ -n "${f[2]}" ]] && pad=$(( pad - 1 ))
        (( pad < 2 )) && pad=2
        printf '  %s%s%s%s%*s%s\n' "$GREEN" "$flags" "$NC" "${f[2]:+ $YELLOW${f[2]}$NC}" "$pad" "" "${f[4]}"
        for line in "${f[@]:5}"; do
            [[ "$line" == "@"* ]] && line="${DIM}[default: ${line#@}]${NC}"
            printf '%32s%s\n' "" "$line"
        done
    done <<<"$opt_table"

    printf '\n%sEXAMPLES%s\n' "$CYAN$BOLD" "$NC"
    while IFS='|' read -r desc args; do
        printf '  %s%s%s\n  %s%s%s%s\n\n' "$CYAN" "$desc" "$NC" "$GREEN" "./${0##*/}" "${args:+ $args}" "$NC"
    done <<'EOF'
Latest release into /usr/local/programs/wget-VERSION|
Per-user install with dependencies already installed|-i "$HOME/.local"
Build with clang and GnuTLS, then run the tests|-c clang -S gnutls -t
A binary you can copy to other PCs|-p -i ./wget-portable
See whether an update is available|--check
Remove the installed files|--remove
EOF
    printf '%s\n' 'The default install links the command in /usr/local/bin.' \
        'Use --remove -i /usr/local for a previous shared-prefix install.' \
        'Use --remove -v VERSION to select one release.' \
        'Older and newer releases are listed separately. Enter keeps them.'
    printf '%s\n' 'Run as a normal user. Only missing packages and protected paths need sudo.'
    printf '%s--linux%s uses Linux Chrome. %s--refresh-ua%s forces a fresh lookup.\n' \
        "$YELLOW" "$NC" "$YELLOW" "$NC"
    printf '%sUse NO_COLOR to turn off terminal colors.%s\n' "$DIM" "$NC"
}

parse_args() {
    local arg short long value target rest key
    local -A takes=() sets=()

    while IFS='|' read -r short long value target rest; do
        [[ -n "$long" ]] || continue
        for key in ${short:+"$short"} "$long"; do
            takes[$key]="$value"
            sets[$key]="$target"
        done
    done <<<"$opt_table"

    while (( $# )); do
        # Accept both "--option value" and "--option=value"
        if [[ "$1" == --*=* ]]; then
            arg="$1"
            shift
            set -- "${arg%%=*}" "${arg#*=}" "$@"
        fi
        case "$1" in
            -h|--help) print_usage; exit 0 ;;
            --uninstall) action=uninstall; shift; continue ;;
            -O[23s])   opt_level="${1#-O}"; shift; continue ;;
            -j[0-9]*)  jobs="${1#-j}"; shift; continue ;;
            *)         ;;
        esac
        [[ -n "$1" && -n "${sets[$1]+known}" ]] || fail "Invalid option: $1 (use --help to see the options)"
        if [[ -n "${takes[$1]}" ]]; then
            [[ $# -ge 2 && -n "$2" ]] || fail "Option $1 requires a value."
            [[ "$2" != -* ]] || fail "Option $1 requires a value, but got another option: $2"
            printf -v "${sets[$1]}" '%s' "$2"
            shift 2
        else
            target=${sets[$1]}
            printf -v "${target%%=*}" '%s' "${target#*=}"
            shift
        fi
    done
    version="${version#v}" mirror="${mirror%/}"

    [[ "$compiler" =~ ^(gcc|clang)$ ]] || fail "--compiler must be gcc or clang, got: $compiler"
    [[ "$jobs" =~ ^[1-9][0-9]*$ ]] || fail "--jobs must be a positive integer, got: $jobs"
    [[ -z "$version" || "$version" =~ $version_regex ]] || fail "--version must look like 1.25.0, got: $version"
    [[ "$ssl_backend" =~ ^(openssl|gnutls)$ ]] || fail "--ssl must be openssl or gnutls, got: $ssl_backend"
    [[ "$opt_level" =~ ^[23s]$ ]] || fail "--optimize must be 2, 3, or s, got: $opt_level"
    [[ -z "$mirror" || "$mirror" =~ ^https?:// ]] || fail "--mirror must be an http or https URL, got: $mirror"
    if [[ -n "$keyring_file" ]]; then
        keyring_file="$(realpath -m -- "$keyring_file")"
        [[ -r "$keyring_file" ]] || fail "Keyring file not readable: $keyring_file"
    fi

    # Resolve the prefix to an absolute path. A quoted or =style "~" is not
    # expanded by the shell, so handle it here.
    # shellcheck disable=SC2088
    [[ "$install_dir" == "~" || "$install_dir" == "~/"* ]] && install_dir="$HOME${install_dir:1}"
    install_dir="$(realpath -m -- "$install_dir")"
    [[ "$install_dir" != "/" ]] || fail "Refusing to use / as the install prefix. Use /usr or /usr/local."
    [[ "$install_dir" != *[[:space:]]* ]] || fail "The install prefix cannot contain whitespace (a limit of the GNU build system)."
    build_base=$(realpath -m -- "$build_base")
    [[ $build_base == /tmp || $build_base == /tmp/* ]] || fail "--build-directory must be /tmp or a directory under /tmp."
    manifest_file="$install_dir/share/$prog_name/install_manifest.txt"
    # Automake's switch for printing every compiler command line
    [[ "$verbose" == true ]] && make_verbose=(V=1)
    return 0
}

# ---------------------------------------------------------------------------
# Environment, privileges, and packages
# ---------------------------------------------------------------------------

# Build with the system toolchain only. An active conda or similar environment
# puts its own compilers, pkg-config, and libraries ahead of the system ones
# and exports search paths that would silently link wget against them.
# /usr/local is left out of PATH on purpose: tools built from source and
# installed there (a pkg-config that does not know Ubuntu's library
# directories, for example) would replace the system ones. Compilers are the
# one exception. discover_compilers also looks in /usr/local/bin and always
# runs the compiler by its full path.
setup_toolchain() {
    PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    export PATH
    unset CFLAGS CPPFLAGS CXXFLAGS LDFLAGS LIBS CPATH C_INCLUDE_PATH LIBRARY_PATH \
          LD_LIBRARY_PATH PKG_CONFIG_PATH PKG_CONFIG_LIBDIR AR RANLIB NM
}

# compiler_version PATH prints "FAMILY MAJOR.MINOR.PATCH", read from the
# compiler's own predefined macros (documented at
# https://gcc.gnu.org/onlinedocs/cpp/Common-Predefined-Macros.html and
# https://clang.llvm.org/docs/LanguageExtensions.html#builtin-macros).
# Clang also defines __GNUC__, so it is tested first. Clang prints a blank
# line ahead of the result, so blank lines are skipped, and anything other
# than exactly one well formed line is refused.
compiler_version() {
    local out line family ver records
    family=""
    ver=""
    records=0
    out="$("$1" -E -P -x c - 2>/dev/null <<'EOF'
#if defined(__clang__)
clang __clang_major__ __clang_minor__ __clang_patchlevel__
#elif defined(__GNUC__)
gcc __GNUC__ __GNUC_MINOR__ __GNUC_PATCHLEVEL__
#endif
EOF
)" || return 1
    while IFS= read -r line; do
        [[ "$line" =~ ^[[:space:]]*$ ]] && continue
        records=$(( records + 1 ))
        [[ "$line" =~ ^[[:space:]]*(gcc|clang)[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)[[:space:]]+([0-9]+)[[:space:]]*$ ]] || return 1
        family="${BASH_REMATCH[1]}" ver="${BASH_REMATCH[2]}.${BASH_REMATCH[3]}.${BASH_REMATCH[4]}"
    done <<<"$out"
    (( records == 1 )) || return 1
    printf '%s %s\n' "$family" "$ver"
}

# Find every installed version of the chosen compiler family and fill the
# cc_* lists, newest first. Nothing is compiled here, so this works before
# the development packages are installed. Whether a compiler can really
# build wget is only known once configure and make have run with it.
discover_compilers() {
    local dir path name canon info family ver rec i kept
    local -a f_path=() f_name=() f_canon=() records=() sorted=()
    local -A seen=()
    cc_paths=() cc_names=() cc_canons=() cc_versions=()

    for dir in "${compiler_dirs[@]}"; do
        for path in "$dir/$compiler" "$dir/$compiler"-[0-9]*; do
            name="${path##*/}"
            # gcc, gcc-15 or clang-23, but not gcc-ar-15 or clang-format-23
            [[ "$name" =~ ^$compiler(-[0-9]+(\.[0-9]+)*)?$ && -f "$path" && -x "$path" ]] || continue
            if ! canon="$(realpath -e -- "$path")"; then
                vlog "Skipped $path: it could not be resolved"
                continue
            fi
            # The paths are later split on spaces and tabs
            if [[ "$path$canon" == *[[:space:]]* ]]; then
                vlog "Skipped $path: its path contains whitespace"
                continue
            fi
            # gcc and gcc-15 are often the same file. Keep one, and show the
            # name with the version in it.
            if [[ -n "${seen[$canon]+set}" ]]; then
                kept="${seen[$canon]}"
                if [[ "${f_name[kept]}" != *-[0-9]* && "$name" == *-[0-9]* ]]; then
                    vlog "${f_path[kept]} is the same compiler as $path"
                    f_path[kept]="$path" f_name[kept]="$name"
                else
                    vlog "$path is the same compiler as ${f_path[kept]}"
                fi
                continue
            fi
            seen[$canon]="${#f_path[@]}"
            f_path+=("$path") f_name+=("$name") f_canon+=("$canon")
        done
    done

    for i in "${!f_path[@]}"; do
        if ! info="$(compiler_version "${f_path[i]}")"; then
            vlog "Rejected ${f_path[i]}: it did not report a version"
            continue
        fi
        family="${info%% *}" ver="${info#* }"
        if [[ "$family" != "$compiler" ]]; then
            vlog "Rejected ${f_path[i]}: it is really $family $ver"
            continue
        fi
        records+=("${ver//./$'\t'}"$'\t'"$i")
    done
    [[ "${#records[@]}" -gt 0 ]] || return 0

    # Newest version first. Equal versions keep the order they were found in.
    mapfile -t sorted < <(printf '%s\n' "${records[@]}" | LC_ALL=C sort -s -t $'\t' -k1,1nr -k2,2nr -k3,3nr -k4,4n)
    for rec in "${sorted[@]}"; do
        i="${rec##*$'\t'}" ver="${rec%$'\t'*}"
        cc_paths+=("${f_path[i]}") cc_names+=("${f_name[i]}") cc_canons+=("${f_canon[i]}")
        cc_versions+=("${ver//$'\t'/.}")
    done
    for i in "${!cc_paths[@]}"; do
        vlog "Candidate $(( i + 1 )): ${cc_names[i]} ${cc_versions[i]}, ${cc_paths[i]} -> ${cc_canons[i]}"
    done
}

# use_compiler INDEX makes that candidate the current compiler. The archive
# tools that link time optimization needs, and lld for clang, are taken from
# the directory of the real compiler file, never from PATH, so they always
# belong to the same installation. select_flags checks that they exist.
use_compiler() {
    local dir base prev
    prev="$CC"
    CC="${cc_paths[$1]}" cc_name="${cc_names[$1]}" cc_version="${cc_versions[$1]}" cc_canon="${cc_canons[$1]}"
    dir="${cc_canon%/*}" base="${cc_canon##*/}"
    if [[ "$compiler" == clang ]]; then
        cc_ar="$dir/llvm-ar" cc_ranlib="$dir/llvm-ranlib" cc_nm="$dir/llvm-nm" cc_lld="$dir/ld.lld"
    else
        # x86_64-linux-gnu-gcc-15 has x86_64-linux-gnu-gcc-ar-15, and a gcc
        # built from source has a plain gcc-ar next to it
        cc_ar="$dir/${base%gcc*}gcc-ar${base##*gcc}"
        cc_ranlib="$dir/${base%gcc*}gcc-ranlib${base##*gcc}"
        cc_nm="$dir/${base%gcc*}gcc-nm${base##*gcc}"
        cc_lld=""
    fi
    [[ "$prev" == "$CC" ]] || vlog "Using $cc_name $cc_version ($CC), tools from $dir"
}

# The test program needs the C library headers, so this is only meaningful
# once the packages are installed. It shows whether the compiler is usable
# at all, not whether wget will build with it.
compiler_works() {
    probe
}

multiarch() {
    "$CC" -print-multiarch 2>/dev/null || dpkg-architecture -qDEB_HOST_MULTIARCH 2>/dev/null || true
}

# Select sudo only for writes to a protected prefix.
check_prefix_access() {
    local probe
    probe="$install_dir"
    while [[ ! -e "$probe" ]]; do
        probe="$(dirname "$probe")"
    done
    [[ -w "$probe" ]] && return 0
    [[ "$EUID" -ne 0 ]] || fail "$probe is not writable, even as root."
    [[ $dry_run == true ]] || command -v sudo >/dev/null || fail "$install_dir is not writable and sudo is not available."
    admin=(sudo)
}

# The URL is always the last argument
fetch() {
    vlog "Download ${*: -1}"
    gnu_curl -fsSL --connect-timeout 15 --retry 3 --retry-delay 2 "$@"
}

# try_fetch is fetch for a download that has another server to fall back on.
# Its errors are expected, so curl's message is only shown with --verbose.
try_fetch() {
    if [[ "$verbose" == true ]]; then
        fetch "$@"
    else
        fetch "$@" 2>/dev/null
    fi
}

sha256() { sha256sum "$1" | cut -d' ' -f1; }

# Everything under gnu/ on the GNU servers is a stable release. Test releases
# are published on alpha.gnu.org instead. "wget2" is a different program and
# does not match the pattern.
list_versions() {
    local base page versions
    for base in ${mirror:+"$mirror"} "$gnu_master" "$gnu_mirror"; do
        page="$(try_fetch "$base/$prog_name/")" || continue
        versions="$(grep -oP 'href="wget-\K[0-9]+(\.[0-9]+)+(?=\.tar\.gz")' <<<"$page" | sort -ruV)" || continue
        if [[ -n "$versions" ]]; then
            echo "$versions"
            return 0
        fi
    done
    return 1
}

latest_version() {
    local versions
    versions="$(list_versions)" || return 1
    head -n1 <<<"$versions"
}

installed_version() {
    local out
    [[ -x "$install_dir/bin/$prog_name" ]] || return 1
    out="$("$install_dir/bin/$prog_name" --version 2>/dev/null | head -n1)" || return 1
    [[ "$out" =~ ([0-9]+(\.[0-9]+)+) ]] || return 1
    echo "${BASH_REMATCH[1]}"
}

required_packages() {
    local -a pkgs=() missing=() apt_opts=()
    local pkg owner

    [[ "$install_deps" == true && "$deps_checked" == false ]] || return 0
    deps_checked=true

    # Release tarballs ship a ready configure script, so the autotools are not
    # needed. perl provides pod2man, which generates the man page.
    pkgs=(
        build-essential pkg-config perl ca-certificates curl gpgv
        zlib1g-dev libpsl-dev libidn2-dev libunistring-dev libpcre2-dev
        uuid-dev libc-ares-dev
    )
    if [[ "$ssl_backend" == openssl ]]; then pkgs+=(libssl-dev); else pkgs+=(libgnutls28-dev nettle-dev); fi
    [[ "$use_metalink" == true ]] && pkgs+=(libexpat1-dev libgpgme-dev xz-utils)
    [[ "$run_tests" == true ]] && pkgs+=(python3 libhttp-daemon-perl libio-socket-ssl-perl)

    command -v dpkg-query >/dev/null || { warn "dpkg not found, skipping the package check."; return 0; }

    # build-essential brings gcc. When no clang is installed at all, install
    # the distribution's default one. A clang from APT gets the lld and LLVM
    # archive tools of its own version for link time optimization. Only the
    # newest compiler is covered: an older one tried after a failed build
    # does without LTO if its tools are missing.
    if [[ "${#cc_paths[@]}" -eq 0 ]]; then
        [[ "$compiler" == clang ]] && pkgs+=(clang lld llvm)
    elif [[ "$compiler" == clang && "$use_lto" == true ]]; then
        owner="$(dpkg-query -S "${cc_canons[0]}" 2>/dev/null | head -n1 | cut -d: -f1)" || owner=""
        [[ "$owner" =~ ^clang-([0-9]+)$ ]] && pkgs+=("lld-${BASH_REMATCH[1]}" "llvm-${BASH_REMATCH[1]}")
    fi

    for pkg in "${pkgs[@]}"; do
        dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed" || missing+=("$pkg")
    done
    [[ "${#missing[@]}" -eq 0 ]] && return 0

    item_wrapped "APT packages" "missing: ${missing[*]}"
    if [[ "$dry_run" == true ]]; then
        log "Dry run, so they were not installed."
        packages_missing=true
        return 0
    fi
    [[ "$assume_yes" == true ]] && apt_opts+=(-y)
    sudo apt update
    sudo apt install "${apt_opts[@]}" "${missing[@]}"
    packages_installed=true
}

# Fail early with a clear message instead of halfway through the build
require_commands() {
    local cmd arch
    local -a cmds=()
    cmds=("$CC" make curl tar strip pod2man)
    [[ "$verify_sig" == true ]] && cmds+=(gpgv)
    [[ "$use_metalink" == true ]] && cmds+=(xz sha256sum)
    for cmd in "${cmds[@]}"; do
        command -v "$cmd" >/dev/null || fail "Required command not found: $cmd"
    done

    # Ubuntu keeps its .pc files in a per-architecture directory that a
    # pkg-config built from source does not search. Use the system pkg-config
    # by its full path, and name the system directories as well so that any
    # pkg-config finds the APT development packages.
    pkg_config="/usr/bin/pkg-config"
    [[ -x "$pkg_config" ]] || pkg_config="$(command -v pkg-config || true)"
    [[ -n "$pkg_config" ]] || fail "Required command not found: pkg-config"
    arch="$(multiarch)"
    pkg_config_path="${arch:+/usr/lib/$arch/pkgconfig:}/usr/lib/pkgconfig:/usr/share/pkgconfig"
}

# ---------------------------------------------------------------------------
# Compiler and linker flags
# ---------------------------------------------------------------------------

# The test program every flag is checked with. Created once per run and
# removed by cleanup.
make_probe_dir() {
    probe_dir=$(mktemp -d -- /tmp/wget-flag-probe.XXXXXX)
    CCACHE_TEMPDIR="$probe_dir/ccache-tmp"
    export CCACHE_TEMPDIR
    printf '#include <stdlib.h>\n#include <limits.h>\n#include <stdio.h>\nint main(void) { return 0; }\n' >"$probe_dir/probe.c"
}

# probe FLAGS... returns 0 if a test program compiles and links with them.
# -Werror and --fatal-warnings turn "unknown option, ignored" into a failure,
# which is how clang and the linkers report options they do not support.
# With --verbose every command is shown, with the reason when it fails.
probe() {
    local out status
    status=0
    local -a cmd=()
    cmd=("$CC" -O2 -Werror "-Wl,--fatal-warnings" "$@" -o "$probe_dir/probe" "$probe_dir/probe.c")
    out="$("${cmd[@]}" 2>&1)" || status=$?
    if [[ "$verbose" == true ]]; then
        if (( status == 0 )); then
            vlog "Test compile ok: ${cmd[*]}"
        else
            vlog "Test compile failed (exit $status): ${cmd[*]}"
            if [[ -n "$out" ]]; then
                head -n 6 <<<"$out" | sed 's/^/          /' >&2
            fi
        fi
    fi
    return "$status"
}

# add_flags VARIABLE EXTRA_PROBE_FLAGS GROUP...
# Each GROUP is one flag, or several that only make sense together. A group
# that passes the probe is appended to VARIABLE, the rest are remembered.
add_flags() {
    local extra group
    local -n target
    local -a words=() extra_words=()
    target="$1"
    extra="$2"
    shift 2
    [[ -n "$extra" ]] && read -ra extra_words <<<"$extra"
    for group in "$@"; do
        read -ra words <<<"$group"
        if probe "${extra_words[@]}" "${words[@]}"; then
            target+="${target:+ }$group"
        else
            skipped_flags+=("$group")
        fi
    done
}

select_flags() {
    local lto linker arch dir tool
    lto=""
    linker=""
    local -a link_words=() lto_tools=() missing=()

    cppflags="" cflags="" ldflags="" opt_cflags="" hard_cflags="" sys_cppflags="" fortify_flags=""
    skipped_flags=()

    # --- System headers first. The compiler normally reads /usr/local/include
    # before /usr/include, so a library built from source and installed there
    # (GNU libiconv is a common one) replaces the system header and drags its
    # own library into the link. Naming the system directories by their full
    # path puts them first. If a directory does not exist, or the compiler
    # cannot build with it named this way, the normal search order is kept.
    arch="$(multiarch)"
    for dir in ${arch:+"/usr/include/$arch"} /usr/include; do
        [[ -d "$dir" ]] || continue
        # shellcheck disable=SC2086  # the flags are meant to split into words
        if probe $sys_cppflags -isystem "$dir"; then
            sys_cppflags+="${sys_cppflags:+ }-isystem $dir"
        fi
    done

    # --- Link time optimization: lets the compiler optimize across all source
    # files at once. GCC uses its own linker plugin. Clang needs the lld linker,
    # and --ld-path makes sure it is the lld of this clang installation.
    # Missing tools turn LTO off for this compiler only, so a compiler tried
    # after it still gets LTO if its own tools are there.
    if [[ "$use_lto" == true ]]; then
        lto_tools=("$cc_ar" "$cc_ranlib" "$cc_nm")
        if [[ "$compiler" == clang ]]; then
            lto="-flto"
            link_words=(-fuse-ld=lld "--ld-path=$cc_lld")
            lto_tools+=("$cc_lld")
        else
            lto="-flto=auto"
        fi
        for tool in "${lto_tools[@]}"; do
            [[ -x "$tool" ]] || missing+=("${tool##*/}")
        done
        if [[ "${#missing[@]}" -gt 0 ]]; then
            warn "LTO turned off for $cc_name: ${missing[*]} not found in ${cc_canon%/*}."
            lto="" link_words=()
        elif ! probe "$lto" "${link_words[@]}"; then
            warn "LTO turned off for $cc_name: it could not link a test program with $lto ${link_words[*]}."
            lto="" link_words=()
        fi
    fi
    linker="${link_words[*]}"

    # --- Optimization. Each function and data item goes in its own section so
    # the linker can drop the ones wget never uses, and library calls skip the PLT.
    opt_cflags="-O$opt_level -pipe"
    if [[ "$portable" == true ]]; then
        add_flags opt_cflags "" "-mtune=generic"
    else
        add_flags opt_cflags "" "-march=native"
    fi
    opt_cflags+="${lto:+ $lto}"
    add_flags opt_cflags "" "-ffunction-sections -fdata-sections" "-fno-plt"
    ldflags="$lto${linker:+ $linker}"
    add_flags ldflags "$linker" "-Wl,-O1" "-Wl,--gc-sections" "-Wl,--as-needed" "-Wl,--no-copy-dt-needed-entries"

    # --- Hardening, following the OpenSSF Compiler Options Hardening Guide
    # for C and C++ (https://best.openssf.org/Compiler-Hardening-Guides/).
    # The guide's warning options are left out because they do not change the
    # binary, and -fstrict-flex-arrays=3 is left out because it can turn
    # legacy trailing arrays in third party code into runtime aborts.
    if [[ "$use_hardening" == true ]]; then
        # Bounds checks in libc calls. Undefine first so a distribution
        # default does not cause a redefinition warning.
        fortify_flags="-U_FORTIFY_SOURCE -D_FORTIFY_SOURCE=3"
        add_flags hard_cflags "$linker" \
            "-fstack-protector-strong" "-fstack-clash-protection" "-fPIE -pie" \
            "-ftrivial-auto-var-init=zero" "-fzero-call-used-regs=used-gpr" \
            "-fno-delete-null-pointer-checks" "-fno-strict-overflow" "-fno-strict-aliasing"
        # -fPIE belongs to the compiler and -pie to the linker
        if [[ " $hard_cflags " == *" -fPIE -pie "* ]]; then
            hard_cflags="${hard_cflags/-fPIE -pie/-fPIE}"
            ldflags+="${ldflags:+ }-pie"
        fi
        # Control flow protection is specific to the CPU architecture
        case "$(uname -m)" in
            x86_64)  add_flags hard_cflags "" "-fcf-protection=full" ;;
            aarch64) add_flags hard_cflags "" "-mbranch-protection=standard" ;;
            *)       ;;
        esac
        add_flags ldflags "$linker" "-Wl,-z,relro" "-Wl,-z,now" "-Wl,-z,noexecstack" "-Wl,-z,nodlopen"
    fi

    cflags="$opt_cflags${hard_cflags:+ $hard_cflags}"
    cppflags="$sys_cppflags${fortify_flags:+${sys_cppflags:+ }$fortify_flags}"
}

show_flags() {
    local i
    local -a groups=()
    groups=(
        "Optimization"         "$opt_cflags"
        "Hardening"            "$fortify_flags${hard_cflags:+ $hard_cflags}"
        "System headers first" "$sys_cppflags"
        "Linker"               "${ldflags:-(none)}"
    )
    step "Compiler flags ($cc_name $cc_version)"
    for (( i = 0; i < ${#groups[@]}; i += 2 )); do
        [[ -n "${groups[i+1]}" ]] || continue
        heading "${groups[i]}"
        block "${groups[i+1]}"
    done
    if [[ "${#skipped_flags[@]}" -gt 0 ]]; then
        printf '    %sLeft out, they failed the test compile%s\n' "$YELLOW" "$NC"
        block "${skipped_flags[*]}"
    fi
}

# ---------------------------------------------------------------------------
# Download and verification
# ---------------------------------------------------------------------------

# download_gnu FILE DESTINATION tries the chosen mirror, then the GNU mirror
# redirector, then the master site.
download_gnu() {
    local file dest base
    file="$1"
    dest="$2"
    for base in ${mirror:+"$mirror"} "$gnu_mirror" "$gnu_master"; do
        if try_fetch -o "$dest" "$base/$prog_name/$file"; then
            last_url="$base/$prog_name/$file"
            return 0
        fi
    done
    rm -f -- "$dest"
    return 1
}

download_wget() {
    local name tarball keyring
    name="$prog_name-$version.tar.gz"
    tarball="$work_dir/$name"
    keyring="${keyring_file:-$work_dir/gnu-keyring.gpg}"

    step "Download and verify"
    download_gnu "$name" "$tarball" \
        || fail "Could not download wget $version. Run ${0##*/} --list to see the valid versions."
    item "Tarball" "$last_url"
    item "SHA-256" "$(sha256 "$tarball")"

    if [[ "$verify_sig" == true ]]; then
        download_gnu "$name.sig" "$tarball.sig" \
            || fail "Could not download the signature for wget $version. Use --skip-verify to build without checking it."
        # The keyring always comes from the GNU master site over HTTPS, never
        # from a mirror, because it is what the mirrors are checked against
        [[ -n "$keyring_file" ]] || fetch -o "$keyring" "$keyring_url" \
            || fail "Could not download $keyring_url. Use --keyring FILE or --skip-verify."
        # This is the command documented at https://ftp.gnu.org/
        # --homedir keeps gpgv from creating ~/.gnupg
        gpgv --homedir "$work_dir" --keyring "$keyring" "$tarball.sig" "$tarball" 2>"$work_dir/gpgv.log" || {
            cat "$work_dir/gpgv.log" >&2
            fail "GPG signature check FAILED for $name. The file was not used."
        }
        item "Signature" "${GREEN}good${NC}, signed by $(grep -m1 -oP 'Good signature from "\K[^"]+' "$work_dir/gpgv.log" || echo "a key in the GNU keyring")"
    else
        item "Signature" "${YELLOW}not checked (--skip-verify)${NC}"
    fi

    mkdir -p "$src_dir"
    tar -xzf "$tarball" -C "$src_dir" --strip-components 1 || fail "Failed to extract $tarball"
}

# ---------------------------------------------------------------------------
# Build
# ---------------------------------------------------------------------------

# Arguments shared by both configure runs. Passing the variables as arguments
# (not through the environment) is what the Autoconf manual recommends,
# because config.status then remembers them.
configure_vars() {
    printf '%s\n' "CC=$CC" "CPPFLAGS=$cppflags" "CFLAGS=$cflags" "LDFLAGS=$ldflags" \
        "PKG_CONFIG=$pkg_config" "PKG_CONFIG_PATH=$pkg_config_path"
    # LTO objects in a static library need the compiler's own archive tools
    if [[ "$cflags" == *"-flto"* ]]; then
        printf '%s\n' "AR=$cc_ar" "RANLIB=$cc_ranlib" "NM=$cc_nm"
    fi
}

# Downloaded and checked once. Each build attempt unpacks a fresh copy.
download_libmetalink() {
    local tarball sum
    tarball="$work_dir/libmetalink-$metalink_ver.tar.xz"
    fetch -o "$tarball" "$metalink_url" || fail "Could not download $metalink_url"
    sum="$(sha256 "$tarball")"
    [[ "$sum" == "$metalink_sha256" ]] || fail "Checksum mismatch for libmetalink. Expected $metalink_sha256, got $sum."
}

# compile_step LABEL LOGFILE COMMAND... runs a compile. A failure is recorded
# in failed_* and returns 1, so the caller can stop this attempt and the next
# compiler can be tried. Everything else in the build functions stops the run.
compile_step() {
    failed_status=0
    try_task "$@" || failed_status=$?
    (( failed_status != 0 )) || return 0
    failed_step="$1" failed_log="$2"
    return 1
}

build_libmetalink() {
    local tarball dir
    tarball="$work_dir/libmetalink-$metalink_ver.tar.xz"
    dir="$work_dir/libmetalink"
    local -a vars=()

    mkdir -p "$dir"
    tar -xJf "$tarball" -C "$dir" --strip-components 1 || fail "Failed to extract $tarball"
    mapfile -t vars < <(configure_vars)

    cd "$dir"
    # Static and position independent, so it links straight into the wget
    # binary. Installed into the build directory only, never into the prefix.
    run_task "Configure libmetalink $metalink_ver" "$log_dir/libmetalink-configure.log" \
        ./configure --prefix="$deps_dir" --disable-shared --enable-static --with-pic \
        --with-libexpat --without-libxml2 --disable-dependency-tracking "${vars[@]}"
    compile_step "Compile libmetalink (static, private)" "$log_dir/libmetalink-build.log" \
        make -j"$jobs" "${make_verbose[@]}" || return 0
    run_task "Stage libmetalink (private)" "$log_dir/libmetalink-install.log" \
        make install "${make_verbose[@]}"
}

build_wget() {
    local pc_path metalink_cflags metalink_libs
    pc_path="$deps_dir/lib/pkgconfig:$pkg_config_path"
    local -a vars=() args=()

    mapfile -t vars < <(configure_vars)
    args=(
        --prefix="$install_dir"
        # Unknown options are an error, not a warning that scrolls past
        --enable-option-checking=fatal
        --disable-dependency-tracking
        --with-ssl="$ssl_backend"
        --with-cares
        # glibc already provides iconv and gettext. Do not go looking in the
        # install prefix for separate copies, and never bake a library search
        # path into the binary.
        --without-libiconv-prefix
        --without-libintl-prefix
        --disable-rpath
    )
    if [[ "$use_nls" == true ]]; then args+=(--enable-nls); else args+=(--disable-nls); fi
    if [[ "$use_metalink" == true ]]; then
        # A static libmetalink does not pull in expat by itself, so ask
        # pkg-config for the complete static link line
        metalink_cflags="$(PKG_CONFIG_PATH="$pc_path" "$pkg_config" --cflags libmetalink)" \
            || fail "pkg-config could not find the private libmetalink in $deps_dir."
        metalink_libs="$(PKG_CONFIG_PATH="$pc_path" "$pkg_config" --static --libs libmetalink)" \
            || fail "pkg-config could not find the private libmetalink in $deps_dir."
        args+=(--with-metalink "METALINK_CFLAGS=$metalink_cflags" "METALINK_LIBS=$metalink_libs")
    else
        args+=(--without-metalink)
    fi

    mkdir -p "$src_dir/build"
    cd "$src_dir/build"
    run_task "Configure wget $version" "$log_dir/wget-configure.log" ../configure "${args[@]}" "${vars[@]}"
    compile_step "Compile wget ($jobs jobs)" "$log_dir/wget-build.log" \
        make -j"$jobs" "${make_verbose[@]}" || return 0
    built_binary="$src_dir/build/src/$prog_name"
    [[ -x "$built_binary" ]] || fail "The build finished but $built_binary was not found."
}

# Check the version and that every feature that was asked for is really in
# the binary. configure can quietly leave a feature out when a library is
# missing, and this is where that gets caught. Then report any shared library
# that would be loaded from outside the system directories, and any search
# path baked into the binary. Either one means the build picked up something
# from /usr/local or similar.
verify_binary() {
    local out flat feature outside runpath lib
    local -a expected=()
    expected=("+https" "+ssl/$ssl_backend" "+ipv6" "+iri" "+psl" "+cares" "+large-file" "+digest")
    [[ "$use_metalink" == true ]] && expected+=("+metalink")
    [[ "$use_nls" == true ]] && expected+=("+nls")

    step "Check the new binary"
    out="$("$built_binary" --version)" || fail "The new binary does not run."
    [[ "$(head -n1 <<<"$out")" == "GNU Wget $version "* ]] \
        || fail "Built binary reports \"$(head -n1 <<<"$out")\", expected version $version."
    flat=" $(tr '\n' ' ' <<<"$out") "
    for feature in "${expected[@]}"; do
        [[ "$flat" == *" $feature "* ]] || fail "The new binary is missing the feature $feature. Nothing was installed. Run again with --keep-build and see $log_dir/wget-configure.log."
    done
    item "Version" "$version"
    item_wrapped "Features" "${expected[*]}"

    outside="$(ldd "$built_binary" 2>/dev/null | awk '$3 ~ /^\// && $3 !~ /^\/(usr\/)?lib(64)?\// { print $3 }' || true)"
    runpath="$(readelf -dW "$built_binary" 2>/dev/null | grep -oP '(RPATH|RUNPATH).*\[\K[^]]+' || true)"
    if [[ -z "$outside$runpath" ]]; then
        item "Libraries" "${GREEN}all from the system${NC}, no search path baked in"
    fi
    for lib in $outside; do
        warn "Links against a library outside the system directories: $lib"
    done
    if [[ -n "$runpath" ]]; then
        warn "Has a library search path baked in: $runpath"
    fi
}

# Read the hardening properties back out of the finished binary. Each row is
# "label ; readelf option ; pattern that proves the protection is present".
hardening_report() {
    local label opt regex out rows
    command -v readelf >/dev/null || return 0
    rows='Position independent (PIE);-h;Type:[[:space:]]+DYN
Read-only relocations (RELRO);-l;GNU_RELRO
Immediate binding (BIND_NOW);-d;BIND_NOW|[[:space:]]NOW
Non-executable stack;-l;GNU_STACK.*RW[[:space:]]
Stack protector;--dyn-syms;__stack_chk_fail
Fortified libc calls;--dyn-syms;_chk(@|$)'
    case "$(uname -m)" in
        x86_64)  rows+=$'\nControl flow protection (CET);-n;IBT.*SHSTK|SHSTK.*IBT' ;;
        aarch64) rows+=$'\nBranch protection (BTI, PAC);-n;BTI.*PAC|PAC.*BTI' ;;
        *)       ;;
    esac

    heading "Hardening found in the binary"
    while IFS=';' read -r label opt regex; do
        out="$(readelf "$opt" -W "$built_binary" 2>/dev/null || true)"
        if grep -qE -- "$regex" <<<"$out"; then
            printf '        %-34s %syes%s\n' "$label" "$GREEN" "$NC"
        else
            printf '        %-34s %sNO%s\n' "$label" "$RED" "$NC"
        fi
    done <<<"$rows"
}

run_test_suite() {
    local summary
    step "Test suite"
    cd "$src_dir/build"
    run_task "Run the upstream tests (several minutes)" "$log_dir/wget-check.log" make -j"$jobs" "${make_verbose[@]}" check
    # Automake prints one summary per test directory, so add them up
    summary="$(awk '/^# (TOTAL|PASS|SKIP|XFAIL|FAIL|XPASS|ERROR):/ { gsub(":", "", $2); n[$2] += $3 }
        END { printf "%d run, %d passed, %d skipped, %d expected failures, %d failed", n["TOTAL"], n["PASS"], n["SKIP"], n["XFAIL"], n["FAIL"] + n["XPASS"] + n["ERROR"] }' "$log_dir/wget-check.log")"
    item "Result" "${GREEN}passed${NC}: $summary"
}

# ---------------------------------------------------------------------------
# Install and uninstall
# ---------------------------------------------------------------------------

# Reject shared paths redirected by symlinks, including parent directories.
safe_entry() {
    local parent
    [[ $1 == "$install_dir/"* && $1 != */../* && $1 != */.. && ! -L $1 ]] || return 1
    parent=${1%/*}
    [[ $(realpath -m -- "$parent") == "$parent" ]]
}

# info_index [--delete] adds wget to, or removes it from, the shared index of info pages
info_index() {
    local info
    info="$install_dir/share/info/$prog_name.info"
    if [[ -f "$info" ]] && command -v install-info >/dev/null; then
        "${admin[@]}" install-info "$@" --info-dir="${info%/*}" "$info" || warn "Could not update the Info index."
    fi
}

install_wget() {
    local root src rel dest mode file stale config_note
    root="$stage_dir$install_dir"
    stale=0
    config_note=""
    local -a old_files=()
    local -A new_set=()

    # "make install" into a staging directory first. This gives an exact list
    # of what wget installs, so only finished files are copied into the prefix.
    step "Install into $install_dir"
    cd "$src_dir/build"
    run_task "Stage the files" "$log_dir/wget-install.log" make "${make_verbose[@]}" install-strip DESTDIR="$stage_dir"
    [[ -x "$root/bin/$prog_name" ]] || fail "Staging install did not produce $root/bin/$prog_name"

    # Remember what an earlier run of this script installed here
    [[ -f "$manifest_file" ]] && mapfile -t old_files <"$manifest_file"

    while IFS= read -r -d '' src; do
        rel="${src#"$root"/}"
        dest="$install_dir/$rel"
        case "$rel" in
            share/info/dir)
                # The shared index of all info pages. Updated with install-info below.
                continue
                ;;
            etc/wgetrc)
                # Only an unchanged sample installed by this script is removable.
                if [[ -e "$dest" || -L "$dest" ]]; then
                    config_note="kept your existing $dest"
                else
                    "${admin[@]}" install -D -m 0644 "$src" "$dest"
                    sha256sum -- "$dest" > "$work_dir/wgetrc.sha256"
                    "${admin[@]}" install -D -m 0644 "$work_dir/wgetrc.sha256" "$install_dir/share/wget/wgetrc.sha256"
                    config_note="installed the sample $dest"
                fi
                continue
                ;;
            *)  ;;
        esac
        if [[ -x "$src" ]]; then mode=0755; else mode=0644; fi
        "${admin[@]}" install -D -m "$mode" "$src" "$dest"
        manifest+=("$dest")
        new_set["$dest"]=1
    done < <(find "$root" \( -type f -o -type l \) -print0 | sort -z)
    if [[ $install_dir == "/usr/local/programs/$prog_name-$version" ]]; then
        printf '%s\n' 'build-wget.sh' > "$work_dir/installer-record"
        "${admin[@]}" install -m 0644 "$work_dir/installer-record" "$install_dir/.gnu-installer"
        manifest+=("$install_dir/.gnu-installer")
        new_set["$install_dir/.gnu-installer"]=1
    fi
    manifest+=("$manifest_file")
    new_set["$manifest_file"]=1
    info_index

    # Remove files from the earlier install that this one no longer provides,
    # so an upgrade or a change of options leaves nothing orphaned
    for file in "${old_files[@]}"; do
        if safe_entry "$file" && [[ -z "${new_set["$file"]:-}" && ( -f "$file" || -L "$file" ) ]]; then
            "${admin[@]}" rm -f -- "$file"
            stale=$(( stale + 1 ))
        fi
    done

    # List what was installed. Translations run to dozens of files, so past
    # the first few only the count is shown.
    for file in "${manifest[@]:0:8}"; do
        mark "$GREEN" "+" "$file"
    done
    (( ${#manifest[@]} > 8 )) && log "  and $(( ${#manifest[@]} - 8 )) more, all listed in $manifest_file"
    [[ -n "$config_note" ]] && item "Config" "$config_note"
    (( stale > 0 )) && item "Cleaned up" "$stale files from the previous install that this one does not provide"

    tmp_manifest=$(mktemp -- "$work_dir/manifest.XXXXXX")
    printf '%s\n' "${manifest[@]}" >"$tmp_manifest"
    "${admin[@]}" install -D -m 0644 "$tmp_manifest" "$manifest_file"
}

uninstall_wget() {
    local file dir sample digest
    dir="$install_dir/share/$prog_name"
    local -a files=()

    safe_entry "$manifest_file" || fail "Refusing redirected manifest: $manifest_file"
    if [[ ! -f $manifest_file ]]; then
        log "No Wget manifest at $manifest_file."
        return 0
    fi
    check_prefix_access
    if [[ $dry_run != true && $install_dir =~ ^/usr/local/programs/$prog_name-[0-9]+(\.[0-9]+)*$ &&
          -L /usr/local/bin/$prog_name && $(readlink -- "/usr/local/bin/$prog_name") == "$install_dir/bin/$prog_name" ]]; then
        sudo unlink -- "/usr/local/bin/$prog_name"
    fi
    mapfile -t files <"$manifest_file"
    step "Uninstall from $install_dir"

    if [[ $dry_run != true ]]; then
        info_index --delete
        sample="$install_dir/etc/wgetrc"
        digest="$install_dir/share/wget/wgetrc.sha256"
        if [[ -f $digest ]] && safe_entry "$digest"; then
            if [[ -f $sample ]] && safe_entry "$sample" && [[ $(sha256sum -- "$sample") == "$(<"$digest")" ]]; then
                "${admin[@]}" rm -f -- "$sample"
            fi
            "${admin[@]}" rm -f -- "$digest"
        fi
    fi
    for file in "${files[@]}"; do
        safe_entry "$file" || { warn "Ignoring unexpected manifest entry: $file"; continue; }
        if [[ "$dry_run" == true ]]; then
            mark "$YELLOW" "-" "$file $DIM(dry run, not removed)$NC"
        elif [[ -e "$file" || -L "$file" ]]; then
            "${admin[@]}" rm -f -- "$file"
            mark "$RED" "-" "$file"
        fi
    done
    [[ "$dry_run" == true ]] && return 0

    # Remove the directory this script owns, but only if it is now empty
    if [[ -d "$dir" ]]; then
        "${admin[@]}" rmdir --ignore-fail-on-non-empty -- "$dir"
    fi
    if [[ -f "$install_dir/etc/wgetrc" ]]; then
        item "Config" "kept $install_dir/etc/wgetrc, delete it yourself if you no longer want it"
    fi
    item "Result" "${GREEN}wget has been uninstalled${NC}"
}

check_version() {
    local latest current
    if [[ $install_dir == "$default_dir" ]]; then install_dir=/usr/local; fi
    latest="$(latest_version)" || fail "Could not get the release list from the GNU servers."
    current="$(installed_version)" || current=""
    step "Version check"
    item "Installed" "${current:-none} in $install_dir"
    item "Latest" "$latest"
    if [[ "$current" == "$latest" ]]; then
        item "Result" "${GREEN}up to date${NC}"
        return 0
    fi
    item "Result" "${YELLOW}update available${NC} for $install_dir"
    return 10
}

# Other copies of wget earlier in PATH (conda, apt) will hide the new one.
# This looks at the PATH the script was started with, not the cleaned one.
path_report() {
    local first path ver target
    target="$install_dir/bin/$prog_name"
    if [[ /usr/local/bin/$prog_name -ef $target ]]; then target="/usr/local/bin/$prog_name"; fi

    first="$(PATH="$user_path"; type -P "$prog_name" || true)"
    step "wget in your PATH, in lookup order"
    while IFS= read -r path; do
        ver="$("$path" --version 2>/dev/null | head -n1 || true)"
        [[ "$ver" =~ ([0-9]+(\.[0-9]+)+) ]] && ver="${BASH_REMATCH[1]}"
        if [[ "$path" == "$target" ]]; then
            printf '    %s%-28s %-8s installed by this script%s\n' "$GREEN" "$path" "${ver:-unknown}" "$NC"
        else
            printf '    %-28s %s\n' "$path" "${ver:-unknown}"
        fi
    done < <( (PATH="$user_path"; type -aP "$prog_name" || true) | awk '!seen[$0]++')

    if [[ "$first" != "$target" ]]; then
        echo
        if [[ -n "$first" ]]; then
            warn "Running \"wget\" will start $first, not $target."
        else
            warn "$install_dir/bin is not in PATH."
        fi
        warn "Put the new one first by adding this to the end of ~/.bashrc:"
        warn "    export PATH=\"$install_dir/bin:\$PATH\""
        warn "or remove the copy that is ahead of it. Then run: hash -r"
    fi
}

activate_release() {
    local link target answer old
    old=""
    link="/usr/local/bin/$prog_name"
    target="$install_dir/bin/$prog_name"
    [[ $(installed_version) == "$version" ]] || fail "Installed $prog_name failed its version check."
    if [[ -L $link ]]; then
        old=$(readlink -- "$link")
        [[ $old =~ ^/usr/local/programs/$prog_name-([0-9]+(\.[0-9]+)*|latest)/bin/$prog_name$ ]] || fail "Unrelated link: $link"
    elif [[ -e $link ]]; then
        [[ -f $link ]] || fail "Refusing to replace $link."
        printf 'Replace %s with a link to %s? Type yes to replace it. ' "$link" "$target"
        if ! read -r answer || [[ $answer != yes ]]; then
            warn "Kept $link and all previous releases."
            return 0
        fi
    fi
    if [[ $old != "$target" ]]; then
        sudo mkdir -p -- /usr/local/bin
        sudo ln -sfnT -- "$target" "$link"
    fi
    [[ $link -ef $target ]] || fail "Could not activate $target."
    remove_releases "$version"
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

remove_releases() {
    if [[ -z ${1:-} ]]; then
        remove_group all "$@"
        return
    fi
    remove_group older "$@"
    remove_group newer "$@"
}

remove_group() {
    local base pkg dir entry answer folder link dest name orphan config line changed refresh current candidate group order
    local -a roots=() links=() destinations=() lines=()
    group=$1
    shift
    order=-VCu
    if [[ $group == newer ]]; then order=-rVCu; fi
    current=${1:-}
    base=/usr/local/programs

    pkg="wget"
    for dir in "$base/$pkg-"*; do
        [[ -d $dir && ! -L $dir && -f $dir/bin/wget ]] || continue
        entry="$dir/.gnu-installer"
        [[ ${dir#"$base/$pkg-"} =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]] || continue
        [[ -n $current || -z $version || $dir == "/usr/local/programs/$prog_name-$version" ]] || continue
        if [[ -n $current ]]; then
            candidate=${dir##*-}
            [[ $candidate != latest ]] || continue
            printf '%s\n' "$candidate" "$current" | sort "$order" || continue
        fi
        if ! wgetrc_unchanged "$dir" "$current"; then
            warn "Keeping $dir because its wgetrc is modified or unverified."
            continue
        fi
        if [[ -e $entry || -L $entry ]]; then
            [[ -f $entry && ! -L $entry && $(head -n 1 -- "$entry") == @(build-wget.sh|build-all-gnu.sh) ]] || continue
        fi
        roots+=("$dir")
    done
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
                [[ -z $version || $name == "$pkg-$version" ]] || continue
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
    done
    if (( ${#roots[@]} == 0 && ${#links[@]} == 0 )); then
        return 0
    fi
    if [[ -n $current ]]; then
        printf 'Remove these %s release directories and their matching links?\n' "$group"
    else
        printf 'Remove the following release directories and matching links?\n'
    fi
    if (( ${#roots[@]} )); then printf '  %s\n' "${roots[@]}"; fi
    if (( ${#links[@]} )); then printf '  %s\n' "${links[@]}"; fi
    if [[ $dry_run == true ]]; then return 0; fi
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
        for config in /etc/ld.so.conf.d/custom_{libs,wget}.conf; do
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
                        printf '%s\n' "${lines[@]}" | sudo tee "$config" >/dev/null
                    else
                        sudo unlink -- "$config"
                    fi
                    refresh=true
                fi
            fi
        done
        "${admin[@]}" rm -rf -- "$dir"
        printf 'Removed %s\n' "$dir"
    done
    if [[ $refresh == true ]]; then sudo ldconfig; fi
}

cleanup() {
    [[ -n "$tmp_manifest" ]] && rm -f -- "$tmp_manifest"
    [[ -n "$probe_dir" ]] && rm -rf -- "$probe_dir"
    [[ $keep_build == true || -z $work_dir ]] && return 0
    cd / || return 1
    rm -rf -- "$work_dir"
    item "Build files" "removed"
}

# Build with the newest compiler, and when a compile step fails, start over
# with the next one. A failed configure, or anything else going wrong, stops
# the run as before: only a compile failure is a reason to change compilers.
build_with_compilers() {
    local i last_failure
    last_failure=""
    for (( i = 0; i < ${#cc_paths[@]}; i++ )); do
        use_compiler "$i"
        if ! compiler_works; then
            warn "Skipping $cc_name $cc_version ($CC): it cannot build a simple test program. --verbose shows why."
            continue
        fi
        failed_step="" failed_status=0 failed_log="" built_binary=""
        # The number keeps two compilers with the same name apart
        log_dir="$work_dir/logs/$(( i + 1 ))-$cc_name"
        mkdir -p "$log_dir"

        select_flags
        show_flags
        step "Build with $cc_name $cc_version"
        if [[ "$use_metalink" == true ]]; then build_libmetalink; fi
        if [[ -z "$failed_step" ]]; then build_wget; fi
        [[ -n "$failed_step" ]] || return 0

        last_failure="$failed_step failed with $cc_name $cc_version (exit $failed_status), log: $failed_log"
        # Leave the directories before removing them, and keep what
        # configure found, since its own log is inside them
        cd "$work_dir" || fail "Cannot change to $work_dir"
        if [[ -f "$work_dir/libmetalink/config.log" ]]; then
            cp -- "$work_dir/libmetalink/config.log" "$log_dir/libmetalink-config.log"
        fi
        if [[ -f "$src_dir/build/config.log" ]]; then
            cp -- "$src_dir/build/config.log" "$log_dir/wget-config.log"
        fi
        rm -rf -- "$work_dir/libmetalink" "$deps_dir" "$src_dir/build"
        if (( i + 1 < ${#cc_paths[@]} )); then
            warn "$last_failure"
            warn "Trying the next compiler, ${cc_names[i+1]} ${cc_versions[i+1]} (${cc_paths[i+1]})."
        fi
    done

    [[ -n "$last_failure" ]] || fail "None of the installed $compiler compilers can build a simple test program. Run again with --verbose to see why."
    fail "wget $version could not be built with any installed $compiler compiler. Last failure: $last_failure. Use --keep-build to keep the logs in $work_dir/logs."
}

main() {
    local current versions i first_ok managed
    first_ok=false

    parse_args "$@"
    managed=false
    if [[ $install_dir == "$default_dir" ]]; then managed=true; fi
    if [[ $managed == true && $action == uninstall ]]; then
        remove_releases
        exit 0
    fi
    if [[ $action == uninstall ]]; then
        trap - ERR
        uninstall_wget
        exit 0
    fi
    case "$action" in
        list)
            versions="$(list_versions)" || fail "Could not get the release list from the GNU servers."
            step "Stable releases of wget"
            block "$(tr '\n' ' ' <<<"$versions")" | sed 's/^    //'
            exit 0
            ;;
        check)     check_version || exit "$?"; exit 0 ;;
        *)         ;;
    esac

    (( EUID != 0 )) || fail "You must run this script without root or sudo."
    trap cleanup EXIT
    setup_toolchain

    # The version lookup needs curl. On a bare system install the packages first.
    if ! command -v curl >/dev/null; then
        discover_compilers
        required_packages
    fi

    step "Prepare"
    if [[ -z "$version" ]]; then
        version="$(latest_version)" || fail "Could not get the release list from the GNU servers. Use --version to pick one."
        item "Version" "$version (latest stable release)"
    else
        item "Version" "$version"
    fi
    if [[ $managed == true ]]; then
        [[ $version =~ $version_regex ]] || fail "Invalid release number: $version"
        install_dir="/usr/local/programs/$prog_name-$version"
        [[ ! -L $install_dir && $(realpath -m -- "$install_dir") == "$install_dir" ]] || fail "Refusing redirected prefix: $install_dir"
        if [[ -e $install_dir/.gnu-installer || -L $install_dir/.gnu-installer ]]; then
            [[ -f $install_dir/.gnu-installer && ! -L $install_dir/.gnu-installer &&
               $(head -n 1 -- "$install_dir/.gnu-installer") == @(build-wget.sh|build-all-gnu.sh) ]] || fail "Unrelated installation: $install_dir"
        fi
        manifest_file="$install_dir/share/$prog_name/install_manifest.txt"
    fi
    current="$(installed_version)" || current=""
    item "Installed" "${current:-none} in $install_dir"

    # Check this before touching APT so that repeat runs are fast and change nothing
    if [[ "$current" == "$version" && "$force" == false ]]; then
        item "Result" "${GREEN}already up to date${NC}, use --force to rebuild"
        if [[ $managed == true && $dry_run != true ]]; then activate_release; fi
        path_report
        exit 0
    fi

    # Fail now, before anything is downloaded or built
    check_prefix_access
    [[ "$install_dir" == "/usr" ]] && warn "Installing into /usr overwrites the files of the APT wget package."
    discover_compilers
    required_packages
    # Installing packages can add a compiler (build-essential brings gcc)
    if [[ "$packages_installed" == true ]]; then discover_compilers; fi

    if [[ "${#cc_paths[@]}" -gt 0 ]]; then
        use_compiler 0
        item "Compiler" "$cc_name $cc_version ($CC)"
        if (( ${#cc_paths[@]} > 1 )); then
            item_wrapped "Fallbacks" "${cc_names[*]:1}"
        fi
    elif [[ "$dry_run" == true ]]; then
        item "Compiler" "no $compiler found in ${compiler_dirs[*]} yet"
    elif [[ "$install_deps" == false ]]; then
        fail "No $compiler compiler was found in ${compiler_dirs[*]}. Install one, or run without --no-deps."
    else
        fail "No $compiler compiler was found in ${compiler_dirs[*]}, even after installing the packages."
    fi
    item "TLS library" "$ssl_backend"
    item "CPU target" "$([[ "$portable" == true ]] && echo "portable, any CPU of this architecture" || echo "native, tuned for this PC")"
    item "Options" "metalink: $use_metalink, translations: $use_nls, tests: $run_tests"

    if [[ "$dry_run" == true ]]; then
        item "Signature" "$([[ "$verify_sig" == true ]] && echo "will be checked with gpgv" || echo "will NOT be checked")"
        (( ${#admin[@]} )) && item "Needs sudo" "yes, to write to $install_dir"
        if [[ "${#cc_paths[@]}" -gt 0 ]]; then
            make_probe_dir
            for (( i = 0; i < ${#cc_paths[@]}; i++ )); do
                use_compiler "$i"
                if compiler_works; then
                    first_ok=true
                    break
                fi
                warn "Skipping $cc_name $cc_version ($CC): it cannot build a simple test program."
            done
            if [[ "$first_ok" == true ]]; then
                select_flags
                show_flags
            elif [[ "$packages_missing" == true ]]; then
                log "The compilers are tested once the missing packages are installed."
            else
                log "None of the $compiler compilers found can build a simple test program."
            fi
        else
            log "The compiler and its flags are chosen once one is installed."
        fi
        step "Dry run finished"
        log "Nothing was downloaded, built, or installed."
        exit 0
    fi

    require_commands

    mkdir -p -- "$build_base"
    work_dir=$(mktemp -d -- "$build_base/wget-build-script.XXXXXX")
    src_dir="$work_dir/src" deps_dir="$work_dir/deps" stage_dir="$work_dir/stage"

    download_wget
    if [[ "$use_metalink" == true ]]; then download_libmetalink; fi
    make_probe_dir
    build_with_compilers
    verify_binary
    [[ "$use_hardening" == true ]] && hardening_report
    [[ "$run_tests" == true ]] && run_test_suite
    install_wget
    if [[ $managed == true ]]; then activate_release; fi
    path_report

    step "Done"
    item "Result" "${GREEN}wget $version installed${NC}${current:+ (replaced $current)} in ${SECONDS}s"
    item "Uninstall" "${0##*/} --remove -i $install_dir"
    if [[ "$keep_build" == true ]]; then
        item "Build files" "kept at $work_dir"
    fi
}

main "$@"
