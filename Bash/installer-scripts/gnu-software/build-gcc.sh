#!/usr/bin/env bash

# GitHub: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/gnu-software/build-gcc.sh
# Purpose: Build GNU GCC from signed release tarballs
# GCC versions available: 10-16
# Features: Automatically sources the latest release of each major version.
# Updated: 12.15.2026
# Script version: 2.5

# TMPDIR is the variable Linux tools read (mktemp, gcc, sort, Python's tempfile).
TMPDIR=/tmp
export TMPDIR

chrome_user_agent() {
    local source_path lookup_path script_text helper_url rc
    helper_url='https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user-agent-lookup.sh'
    rc=0
    source_path=$(realpath -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null) || source_path=""
    lookup_path="${source_path%/Bash/*}/Bash/misc/user-agent-lookup.sh"
    if [[ $source_path == */Bash/* && -f $lookup_path ]]; then
        bash "$lookup_path" "$@" || rc=$?
        if (( rc != 0 )); then
            printf 'User-Agent helper %s failed with exit code %s.\n' "$lookup_path" "$rc" >&2
            return 1
        fi
    else
        script_text=$(curl -qfsS -m 2 "$helper_url") || rc=$?
        if (( rc != 0 )); then
            printf 'Could not download the User-Agent helper (curl exit code %s; 28 means it timed out after 2 seconds): %s\n' "$rc" "$helper_url" >&2
            return 1
        fi
        if [[ $script_text != '#!/usr/bin/env bash'* ]]; then
            printf 'The downloaded User-Agent helper does not start with a bash shebang, so it was not run: %s\n' "$helper_url" >&2
            return 1
        fi
        bash -c "$script_text" user-agent-lookup.sh "$@" || rc=$?
        if (( rc != 0 )); then
            printf 'User-Agent helper from %s failed with exit code %s.\n' "$helper_url" "$rc" >&2
            return 1
        fi
    fi
}

ua_options=()
user_agent=""
for ua_option in "$@"; do
    shift
    case $ua_option in
        --linux|--refresh-ua) ua_options+=("$ua_option") ;;
        *) set -- "$@" "$ua_option" ;;
    esac
done

# Look up the User-Agent once; every later download reuses it.
resolve_user_agent() {
    if [[ -z $user_agent ]]; then
        user_agent=$(chrome_user_agent "${ua_options[@]}") || return 1
        if [[ -z $user_agent ]]; then
            printf 'The User-Agent helper succeeded but printed nothing.\n' >&2
            return 1
        fi
    fi
}

gnu_curl() {
    resolve_user_agent || return 1
    command curl -q --fail --location --show-error --retry 3 --retry-delay 2 \
        --connect-timeout 15 --max-time 600 --proto '=https' --proto-redir '=https' \
        --user-agent "$user_agent" "$@"
}

gnu_wget() {
    resolve_user_agent || return 1
    command wget --timeout=30 --tries=3 --https-only \
        --user-agent="$user_agent" "$@"
}

# Strict error handling
set -euo pipefail

# Keep the original console streams on fd 3 (stdout) and fd 4 (stderr).
exec 3>&1 4>&2

SCRIPT_VERSION="2.5"
saved_binary_root="$PWD"
default_prefix_root="/usr/local/programs"
default_target_arch="x86_64-linux-gnu" # Used only when the host triplet cannot be detected
build_dir=""
workspace=""
target_arch=""
gcc_listing=""
debug_mode=0
dry_run=0
enable_multilib_flag=0
generic_build=0
keep_build_dir=0
log_file=""
optimization_level='-O3'
save_binaries=0
static_build=0
user_prefix=""
verbose=0
summary_failed=0
current_build="" # Set inside each version's build subshell
overall_start_time=0
declare -a selected_versions=() result_versions=() result_codes=()

# Available major GCC versions
versions=(10 11 12 13 14 15 16)

# ANSI color codes
CYAN='\033[0;36m'
GREEN='\033[1;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m' # No color

strip_colors() {
    sed 's/\x1b\[[0-9;]*m//g'
}

# Levels: DEBUG (--debug), INFO (--verbose), NOTICE (always shown),
# WARNING and ERROR (always shown on stderr). Log files never get color codes.
log() {
    local level line color fd
    color="" fd=3
    level=$1
    shift
    line="[$level $(date +"%Y-%m-%d %H:%M:%S")] $*"
    if [[ -n $log_file ]]; then
        printf '%b\n' "$line" | strip_colors >> "$log_file"
    fi
    case $level in
        DEBUG) (( debug_mode )) || return 0; color=$CYAN ;;
        INFO) (( verbose || debug_mode )) || return 0; color=$GREEN ;;
        NOTICE) color=$GREEN ;;
        WARNING) color=$YELLOW; fd=4 ;;
        ERROR) color=$RED; fd=4 ;;
    esac
    if [[ -t $fd && -z ${NO_COLOR:-} ]]; then
        printf '%b\n' "${color}${line}${NC}" >&"$fd"
    else
        printf '%b\n' "$line" | strip_colors >&"$fd"
    fi
}

# Plain console output (used for the summary). Also copied to the log file.
say() {
    if [[ -n $log_file ]]; then
        printf '%b\n' "$*" | strip_colors >> "$log_file"
    fi
    if [[ -t 3 && -z ${NO_COLOR:-} ]]; then
        printf '%b\n' "$*" >&3
    else
        printf '%b\n' "$*" | strip_colors >&3
    fi
}

setup_logging() {
    [[ -n $log_file ]] || return 0
    : > "$log_file" || fail "Failed to create log file: $log_file. Check the path and its permissions."
    exec 1>>"$log_file" 2>&1
    log INFO "Logging started to $log_file."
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
${heading}GNU COMPILER COLLECTION INSTALLER${reset} v${SCRIPT_VERSION} (GCC ${versions[0]}-${versions[-1]})
  ${heading}Usage${reset}  ${command}./build-gcc.sh${reset} [OPTIONS]

${heading}OPTIONS${reset}
  ${command}    --dry-run${reset}          Show what would be installed. Changes nothing.
  ${command}-p, --prefix${reset} ${value}DIR${reset}       Install to DIR/gcc-VERSION.
  ${command}-O${reset} ${value}LEVEL${reset}               Build optimization (0-3, fast, g, s). Default: 3.
  ${command}-g, --generic${reset}          Build GCC to run on any CPU, not only this one.
  ${command}    --enable-multilib${reset}  Also build 32-bit (-m32) support.
  ${command}    --static${reset}           Link GCC's own programs statically. Experimental.
  ${command}-s, --save${reset}             With --static, also save copies of the main tools
                         in ./gcc-VERSION-static-binaries.
  ${command}-k, --keep-build-dir${reset}   Keep the /tmp build folder after exit, for debugging.
  ${command}-l, --log-file${reset} ${value}FILE${reset}    Write full output to FILE (overwritten each run).
  ${command}-v, --verbose${reset}          Show each step and command as it runs.
  ${command}    --debug${reset}            Trace every shell command (set -x).
  ${command}    --remove${reset}           Uninstall releases under the prefix. Asks first.
                         Add --dry-run to only list them.
  ${command}-h, --help${reset}             Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS=N${reset}        Parallel make jobs. Default: CPU count minus 2.
  ${value}--linux${reset}       Download as Linux Chrome (default: Windows Chrome).
  ${value}--refresh-ua${reset}  Look up the current Chrome version instead of using the cache.
  Build files go in /tmp/build-gcc.XXXXXX, deleted on exit unless -k.

${heading}EXAMPLES${reset}
  ${command}./build-gcc.sh${reset}                 Choose GCC versions interactively.
  ${command}./build-gcc.sh --generic -O 2${reset}  Use generic tuning and -O2.
  ${command}JOBS=8 ./build-gcc.sh -v${reset}       Use 8 build jobs and show progress.

Older and newer releases are listed separately. Enter keeps them.
Run as a normal user. The installer uses sudo when needed.
Default install path   ${value}${default_prefix_root}/gcc-VERSION${reset}
                       Missing directories are created automatically.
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
    local base pkg dir entry answer preview folder link dest name orphan config line changed refresh current candidate group order
    local -a roots=() admin=() links=() destinations=() lines=()
    group=$1
    shift
    order=-VCu
    if [[ $group == newer ]]; then order=-rVCu; fi
    current=$1
    shift
    [[ -n $current || $# -gt 0 ]] || return 0
    base=$default_prefix_root
    preview=0
    while (( $# )); do
        case $1 in
            --remove) shift ;;
            -h|--help) usage; return 0 ;;
            -p|--prefix)
                [[ ${2:-} == /* && $2 != / ]] || { printf 'Use an absolute prefix other than /.\n' >&2; return 2; }
                base=$(realpath -m -- "$2")
                [[ $base != / ]] || { printf 'The prefix %s resolves to /, which cannot be used.\n' "$2" >&2; return 2; }
                shift 2 ;;
            --prefix=*) set -- "${1%%=*}" "${1#*=}" "${@:2}" ;;
            --dry-run) preview=1; shift ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    pkg="gcc"
    for dir in "$base/$pkg-"*; do
        [[ -d $dir && ! -L $dir ]] || continue
        entry="$dir/.gnu-installer"
        [[ ${dir#"$base/$pkg-"} =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]] || continue
        if [[ -n $current ]]; then
            candidate=${dir##*-}
            [[ $candidate != latest && $current =~ ^[0-9]+(\.[0-9]+)*$ ]] || continue
            [[ ${candidate%%.*} == "${current%%.*}" ]] || continue
            printf '%s\n' "$candidate" "$current" | sort "$order" || continue
        fi
        if [[ -e $entry || -L $entry ]]; then
            [[ -f $entry && ! -L $entry && $(head -n 1 -- "$entry") == build-gcc.sh ]] || continue
        elif [[ -n $current && ! -f "$dir/bin/gcc-${current%%.*}" ]]; then
            continue
        fi
        roots+=("$dir")
    done
    if [[ -n $current && ${#roots[@]} -eq 0 ]]; then return 0; fi
    for folder in "/usr/local/bin" "/usr/local/lib/pkgconfig"; do
        [[ -d $folder ]] || continue
        while IFS= read -r -d '' link && IFS= read -r -d '' dest; do
            [[ $dest == */bin/* || $dest == */lib/pkgconfig/*.pc ]] || continue
            [[ $dest == "$base/"* && $dest != */../* && $dest != */.. ]] || continue
            name=${dest#"$base/"}
            name=${name%%/*}
            orphan="$base/$name"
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
    if (( preview )); then return 0; fi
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
        # Older versions of this script registered libraries here.
        config="/etc/ld.so.conf.d/custom-${dir##*/}.conf"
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
                    printf '%s\n' "${lines[@]}" | "${admin[@]}" tee "$config" >/dev/null
                else
                    "${admin[@]}" unlink -- "$config"
                fi
                refresh=true
            fi
        fi
        "${admin[@]}" rm -rf -- "$dir"
        printf 'Removed %s\n' "$dir"
    done
    if [[ $refresh == true ]]; then "${admin[@]}" ldconfig; fi
}

if [[ ${BASH_SOURCE[0]:-$0} == "$0" ]]; then
    trap 'printf "\nCancelled.\n" >&2; exit 130' INT
fi

for option in "$@"; do
    if [[ $option == --remove ]]; then
        remove_status=0
        remove_installs "" "$@" || remove_status=$?
        exit "$remove_status"
    fi
done

fail() {
    log ERROR "$1"
    if [[ -n $current_build ]]; then
        log ERROR "GCC $current_build was not installed. Moving on to the next selected version, if any."
    fi
    log ERROR "To report a bug, create an issue at: https://github.com/slyfox1186/script-repo/issues"
    if [[ -n $log_file ]]; then
        printf '%b\n' "View $log_file for more details." >&4
    fi
    exit 1 # The EXIT trap removes the build directory unless --keep-build-dir is set.
}

# In a dry run a resource shortfall is reported, not fatal.
resource_problem() {
    if (( dry_run )); then
        log WARNING "$1"
    else
        fail "$1"
    fi
}

format_duration() {
    printf '%02d:%02d:%02d' $(( $1 / 3600 )) $(( $1 / 60 % 60 )) $(( $1 % 60 ))
}

parse_args() {
    local log_dir
    while (( $# )); do
        case $1 in
            --log-file=*|--prefix=*)
                set -- "${1%%=*}" "${1#*=}" "${@:2}"
                ;;
            --debug)
                debug_mode=1
                set -x
                shift
                ;;
            --dry-run)
                dry_run=1
                shift
                ;;
            --enable-multilib)
                enable_multilib_flag=1
                shift
                ;;
            -g|--generic)
                generic_build=1
                shift
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            -i|--install)
                # Both build modes already install the full tree and link its tools.
                shift
                ;;
            -k|--keep-build-dir)
                keep_build_dir=1
                shift
                ;;
            -l|--log-file)
                if [[ -z ${2:-} || $2 == -* ]]; then
                    fail "Log file path is missing for -l option."
                fi
                log_dir=$(dirname -- "$2")
                if [[ ! -d $log_dir ]]; then
                    mkdir -p -- "$log_dir" || fail "Log file directory does not exist and cannot be created: $log_dir"
                elif [[ ! -w $log_dir ]]; then
                    fail "Log file directory is not writable: $log_dir"
                fi
                if [[ -f $2 && ! -w $2 ]]; then
                    fail "Log file exists but is not writable: $2"
                elif [[ -f $2 ]]; then
                    log WARNING "Log file already exists and will be overwritten: $2"
                fi
                log_file=$(realpath -m -- "$2")
                shift 2
                ;;
            -O)
                if [[ -z ${2:-} || $2 == -* ]]; then
                    fail "Optimization level is missing for -O option."
                fi
                case $2 in
                    0|1|2|3|fast|g|s) optimization_level="-O$2" ;;
                    *) fail "Invalid optimization level: $2. Valid values are: 0, 1, 2, 3, fast, g, s" ;;
                esac
                shift 2
                ;;
            -p|--prefix)
                if [[ -z ${2:-} || $2 == -* ]]; then
                    fail "Prefix directory is missing for -p option."
                fi
                [[ $2 == /* ]] || fail "Prefix must be an absolute path starting with '/'. Value: $2"
                # The install step uses sudo, so the prefix does not need to be writable by the user.
                user_prefix=$(realpath -m -- "$2")
                [[ $user_prefix != / ]] || fail "Do not use / as the prefix."
                shift 2
                ;;
            -s|--save)
                save_binaries=1
                shift
                ;;
            --static)
                static_build=1
                shift
                ;;
            -v|--verbose)
                verbose=1
                shift
                ;;
            *)
                fail "Unknown option: $1. Use -h or --help for usage information."
                ;;
        esac
    done
    if (( save_binaries && ! static_build )); then
        fail "The --save option can only be used with --static."
    fi
}

# Run a command with its output captured to a temporary file. On failure the
# last lines are shown and the full output is kept. Returns the exit status.
run_cmd() {
    local rc out_file kept_file level
    rc=0
    level=${run_cmd_level:-ERROR}
    log DEBUG "Executing command: $*"
    if (( dry_run )); then
        log INFO "Dry run: would execute: $*"
        return 0
    fi
    if (( debug_mode )); then
        "$@" || rc=$?
        return "$rc"
    fi
    if (( verbose )); then
        printf '+ %s\n' "$*" >&3
        if [[ -n $log_file ]]; then
            printf '+ %s\n' "$*" >> "$log_file"
        fi
    fi
    if ! out_file=$(mktemp "${build_dir:-$TMPDIR}/cmd-output.XXXXXX" 2>/dev/null); then
        log WARNING "Could not create a temp file to capture command output (is the disk full?). Showing the output directly."
        "$@" || rc=$?
        return "$rc"
    fi
    "$@" >"$out_file" 2>&1 || rc=$?
    if (( rc != 0 )); then
        log "$level" "Command failed with exit code $rc: $*"
        if [[ -s $out_file ]]; then
            log "$level" "Last 40 lines of output:"
            tail -n 40 -- "$out_file" >&4
            if [[ -n $log_file ]]; then
                cat -- "$out_file" >> "$log_file"
                log "$level" "Full output was appended to $log_file"
            # Keep the output outside the build directory, which may be cleaned up.
            elif kept_file=$(mktemp --suffix=.log "$TMPDIR/build-gcc-failed-XXXXXX" 2>/dev/null) &&
                 cp -- "$out_file" "$kept_file"; then
                log "$level" "Full output saved to $kept_file"
            fi
        fi
    elif (( verbose )) && [[ -n $log_file ]]; then
        cat -- "$out_file" >> "$log_file"
    fi
    rm -f -- "$out_file"
    return "$rc"
}

# For optional steps: a failure is reported as a warning and the caller continues.
try_cmd() {
    run_cmd_level=WARNING run_cmd "$@"
}

set_path() {
    if [[ -d /usr/lib/ccache ]]; then
        PATH="/usr/lib/ccache:$PATH"
    fi
    export PATH
    log DEBUG "Updated PATH: $PATH"
}

set_environment() {
    log INFO "Setting build environment variables..."
    CFLAGS="$optimization_level -pipe"
    if (( ! generic_build )); then
        if gcc -march=native -E - </dev/null >/dev/null 2>&1; then
            CFLAGS+=" -march=native"
        else
            log WARNING "The system gcc does not accept -march=native, so GCC will be built with generic tuning. Pass --generic to skip this check."
        fi
    fi
    CFLAGS+=" -fstack-protector-strong"
    CXXFLAGS=$CFLAGS

    # _FORTIFY_SOURCE needs optimization and only produces warnings at -O0.
    CPPFLAGS=""
    if [[ $optimization_level != -O0 ]]; then
        CPPFLAGS="-D_FORTIFY_SOURCE=2"
    fi

    LDFLAGS="-Wl,-z,relro -Wl,-z,now"
    if [[ -d /usr/lib/$target_arch ]]; then
        LDFLAGS+=" -L/usr/lib/$target_arch"
    elif [[ -d /usr/lib64 && $target_arch == *64* ]]; then
        LDFLAGS+=" -L/usr/lib64"
    fi
    if (( static_build )); then
        LDFLAGS="-static $LDFLAGS"
    fi

    CC="gcc"
    CXX="g++"
    export CC CXX CFLAGS CPPFLAGS CXXFLAGS LDFLAGS
    log DEBUG "CC=$CC CXX=$CXX CFLAGS=$CFLAGS CPPFLAGS=$CPPFLAGS LDFLAGS=$LDFLAGS"
}

get_make_threads() {
    local threads
    if [[ -n ${JOBS:-} ]]; then
        printf '%s\n' "$JOBS"
        return 0
    fi
    threads=$(( $(nproc 2>/dev/null || echo 1) - 2 ))
    (( threads >= 1 )) || threads=1
    printf '%s\n' "$threads"
}

install_prefix_for() {
    printf '%s/gcc-%s\n' "${user_prefix:-$default_prefix_root}" "$1"
}

verify_signature() {
    local file source_url verification_dir
    file=$1
    source_url=$2
    [[ $source_url == https://ftp.gnu.org/gnu/* ]] || { log ERROR "Signature source must be the GNU HTTPS server."; return 1; }
    verification_dir=$(mktemp -d "$build_dir/gcc-verify.XXXXXX") || { log ERROR "Could not create a signature check folder in $build_dir (disk full or not writable?)."; return 1; }

    # A private keyring avoids changing the user's keys.
    if ! gnu_curl -fsSL -o "$verification_dir/archive.sig" "$source_url.sig" ||
       ! gnu_curl -fsSL -o "$verification_dir/gnu-keyring.gpg" "https://ftp.gnu.org/gnu/gnu-keyring.gpg"; then
        log ERROR "Could not download the signature or GNU keyring for $file. Check your internet connection and try again."
        rm -rf -- "$verification_dir"
        return 1
    fi
    if ! run_cmd gpgv --homedir "$verification_dir" --keyring "$verification_dir/gnu-keyring.gpg" \
        "$verification_dir/archive.sig" "$file"; then
        log ERROR "Signature verification failed for $file, so it was not used. The download may be corrupt or tampered with. Try again later; if it keeps failing, report it to the GNU project."
        rm -rf -- "$verification_dir"
        return 1
    fi
    rm -rf -- "$verification_dir"
    log INFO "GNU signature verified for $file."
}

check_system_resources() {
    local required_ram_mb available_ram_mb required_disk_gb available_disk_gb count
    count=${#selected_versions[@]}
    log INFO "Checking system resources..."

    required_ram_mb=2000
    # free translates its row labels (German prints Speicher:), so parse it in the C locale.
    available_ram_mb=$(LC_ALL=C free -m 2>/dev/null | awk '/^Mem:/ {print $7}' || true)
    [[ $available_ram_mb =~ ^[0-9]+$ ]] || fail "Could not read available RAM from 'free -m' (got '${available_ram_mb}'). Is the procps package installed?"
    if (( available_ram_mb < required_ram_mb )); then
        resource_problem "Not enough free RAM: ${available_ram_mb}MB available, ${required_ram_mb}MB needed. Close other programs and re-run."
    fi

    # Each version's source and build trees are deleted after it installs,
    # so only one version needs room at a time unless --keep-build-dir is set.
    if (( keep_build_dir )); then
        required_disk_gb=$(( 25 * count + 5 ))
    else
        required_disk_gb=$(( 25 + 5 + count - 1 ))
    fi
    available_disk_gb=$(LC_ALL=C df -P -BG -- "$build_dir" 2>/dev/null | awk 'NR==2 {sub(/G$/, "", $4); print $4}' || true)
    [[ $available_disk_gb =~ ^[0-9]+$ ]] || fail "Could not read free disk space for $build_dir from 'df' (got '${available_disk_gb}')."
    if (( available_disk_gb < required_disk_gb )); then
        if (( keep_build_dir )); then
            resource_problem "Not enough free space in /tmp: ${available_disk_gb}G available, ${required_disk_gb}G needed. Free up space, build fewer versions at once, or drop --keep-build-dir (it keeps every version's build tree)."
        else
            resource_problem "Not enough free space in /tmp: ${available_disk_gb}G available, ${required_disk_gb}G needed. Free up space in /tmp and re-run."
        fi
    fi
    log INFO "RAM available: ${available_ram_mb}MB. Disk available: ${available_disk_gb}G (estimated need: ${required_disk_gb}G)."
}

# Remove target-prefixed names such as x86_64-linux-gnu-gcc-15. When an
# unprefixed copy of the same program already exists, the duplicate is deleted;
# otherwise the file is renamed.
trim_binaries() {
    local version bin_dir file new_name
    version=$1
    bin_dir="$(install_prefix_for "$version")/bin"
    if [[ ! -d $bin_dir ]]; then
        log WARNING "Binary directory $bin_dir not found. Skipping trimming."
        return 0
    fi
    if [[ -z $target_arch ]]; then
        log WARNING "The machine type is unknown, so target-prefixed program names in $bin_dir were left as they are. The compiler works either way."
        return 0
    fi
    log INFO "Trimming the $target_arch- prefix from programs in $bin_dir"
    for file in "$bin_dir/$target_arch"-*; do
        [[ -f $file || -L $file ]] || continue
        new_name="$bin_dir/${file##*/"$target_arch"-}"
        if [[ -e $new_name || -L $new_name ]]; then
            if [[ $file -ef $new_name ]] || cmp -s -- "$file" "$new_name"; then
                try_cmd sudo rm -f -- "$file" || log WARNING "Could not remove the duplicate $file. It is harmless; remove it yourself with: sudo rm -f '$file'"
            else
                log WARNING "Keeping $file because $new_name is a different program."
            fi
        else
            try_cmd sudo mv -- "$file" "$new_name" || log WARNING "Could not rename $file. Rename it yourself with: sudo mv '$file' '$new_name'"
        fi
    done
}

save_static_binaries() {
    local version short_version install_dir save_dir copied_count not_found_count source_file program
    local -a programs_to_save=()
    (( static_build && save_binaries )) || return 0
    version=$1
    short_version=${version%%.*}
    install_dir=$(install_prefix_for "$version")
    save_dir="$saved_binary_root/gcc-${version}-static-binaries"

    log NOTICE "Saving static binaries from $install_dir/bin to $save_dir"
    if (( dry_run )); then
        return 0
    fi
    if ! try_cmd mkdir -p -- "$save_dir"; then
        log WARNING "Could not create $save_dir, so no static binaries were saved. Check that you can write to $saved_binary_root. The programs are still installed in $install_dir/bin."
        return 0
    fi

    programs_to_save=(
        "cpp-$short_version" "g++-$short_version" "gcc-$short_version"
        "gcc-ar-$short_version" "gcc-nm-$short_version" "gcc-ranlib-$short_version"
        "gcov-$short_version" "gcov-dump-$short_version" "gcov-tool-$short_version"
        "gfortran-$short_version"
    )
    copied_count=0
    not_found_count=0
    for program in "${programs_to_save[@]}"; do
        source_file="$install_dir/bin/$program"
        if [[ -f $source_file ]]; then
            # Plain cp keeps the saved copies owned by the user.
            if try_cmd cp -f -- "$source_file" "$save_dir/"; then
                copied_count=$(( copied_count + 1 ))
            else
                log WARNING "Could not copy $source_file. Copy it yourself with: cp '$source_file' '$save_dir/'"
            fi
        else
            log INFO "Static binary not found (may be normal for the enabled languages): $source_file"
            not_found_count=$(( not_found_count + 1 ))
        fi
    done
    if (( copied_count )); then
        log NOTICE "Saved $copied_count static binaries to $save_dir"
    else
        log WARNING "No static binaries were copied. Searched for $not_found_count files."
    fi
}

download_source_file() {
    local url file download_path attempt max_attempts rc reason
    url=$1
    file=${url##*/}
    download_path="$build_dir/$file"
    max_attempts=3

    if (( dry_run )); then
        log NOTICE "Dry run: would download and verify $url"
        return 0
    fi

    for (( attempt = 1; attempt <= max_attempts; attempt++ )); do
        log NOTICE "Downloading $file (attempt $attempt of $max_attempts)"
        rm -f -- "$download_path"
        rc=0
        gnu_wget --progress=bar:force:noscroll -O "$download_path" "$url" || rc=$?
        if (( rc == 0 )); then
            # A bad signature is not retried: it means the file is not trustworthy.
            verify_signature "$download_path" "$url" || return 1
            return 0
        fi
        case $rc in
            3) reason="could not write $download_path" ;;
            4) reason="network failure" ;;
            5) reason="SSL certificate check failed" ;;
            8) reason="server returned an error, such as 404 Not Found" ;;
            *) reason="see the wget output above" ;;
        esac
        log WARNING "Download attempt $attempt for $file failed (wget exit code $rc: $reason)."
        if (( attempt < max_attempts )); then
            sleep 5
        fi
    done
    rm -f -- "$download_path"
    log ERROR "Failed to download $file after $max_attempts attempts: $url. Check your internet connection or try again later."
    return 1
}

# Only switch links to the same command or metadata from a sibling GCC release.
gcc_link_matches() {
    local old base release relative
    old=$(readlink -- "$1") || return 1
    base=${2%/*}
    [[ $old == "$base/gcc-"* ]] || return 1
    release=${old#"$base/gcc-"}
    release=${release%%/*}
    [[ $release =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]] || return 1
    relative=${old#"$base/gcc-$release/"}
    [[ $relative == "$3" || ( $3 == bin/* && $relative == "$3-${release%%.*}" ) ]]
}

create_symlinks() {
    local version short_version install_dir symlink_target_dir symlink_count skipped_symlinks base_symlink_name symlink_path executable symlink_name unchanged_symlinks
    local -a symlinks_to_try=()
    version=$1
    short_version=${version%%.*}
    install_dir=$(install_prefix_for "$version")
    symlink_target_dir="/usr/local/bin"

    if [[ ! -d $install_dir/bin ]]; then
        log WARNING "Installation binary directory $install_dir/bin not found for GCC $version. Cannot create symlinks."
        return 0
    fi
    log INFO "Creating symlinks in $symlink_target_dir for GCC $version..."
    if [[ ! -d $symlink_target_dir ]]; then
        try_cmd sudo mkdir -p -- "$symlink_target_dir" || { log WARNING "Could not create $symlink_target_dir, so no links were added. Use the compilers from $install_dir/bin or add that folder to PATH."; return 0; }
    fi

    symlink_count=0
    unchanged_symlinks=0
    skipped_symlinks=0
    for executable in "$install_dir/bin/"*; do
        [[ -f $executable && -x $executable ]] || continue
        executable=${executable##*/}
        # gcc-15 gets two links: gcc and gcc-15. Unsuffixed programs get one.
        base_symlink_name=${executable%-"$short_version"}
        [[ -n $base_symlink_name ]] || base_symlink_name=$executable
        symlinks_to_try=("$base_symlink_name")
        if [[ $base_symlink_name != "$executable" ]]; then
            symlinks_to_try+=("$executable")
        fi

        for symlink_name in "${symlinks_to_try[@]}"; do
            symlink_path="$symlink_target_dir/$symlink_name"
            if [[ -e $symlink_path && ! -L $symlink_path ]]; then
                log WARNING "Not linking $symlink_path because a regular file is already there. Move it aside and re-run if you want the link."
                skipped_symlinks=$(( skipped_symlinks + 1 ))
                continue
            fi
            if [[ -L $symlink_path && $(readlink -f -- "$symlink_path") == "$(readlink -f -- "$install_dir/bin/$executable")" ]]; then
                unchanged_symlinks=$(( unchanged_symlinks + 1 ))
                continue
            fi
            if [[ -L $symlink_path ]] && ! gcc_link_matches "$symlink_path" "$install_dir" "bin/$symlink_name"; then
                log WARNING "Keeping unrelated symlink at $symlink_path."
                skipped_symlinks=$(( skipped_symlinks + 1 ))
                continue
            fi
            if try_cmd sudo ln -sfnT -- "$install_dir/bin/$executable" "$symlink_path"; then
                symlink_count=$(( symlink_count + 1 ))
            else
                skipped_symlinks=$(( skipped_symlinks + 1 ))
                log WARNING "Could not create $symlink_path. Create it yourself with: sudo ln -sfn '$install_dir/bin/$executable' '$symlink_path'"
            fi
        done
    done
    log NOTICE "GCC $version links in $symlink_target_dir: $symlink_count created or updated, $unchanged_symlinks already correct, $skipped_symlinks skipped."
}

install_dependencies() {
    local pkg
    local -a required_pkgs=() pkgs_to_install=()
    log INFO "Checking system dependencies..."
    required_pkgs=(
        build-essential binutils                 # gcc, g++, make, as, ld, readelf
        gawk m4 flex bison texinfo patch         # Tools used by GCC's configure and build
        bzip2 xz-utils                           # Source and prerequisite archives
        curl wget ca-certificates gpgv           # Downloads and GNU signature checks
        ccache                                   # Faster rebuilds
        zlib1g-dev libzstd-dev                   # --with-system-zlib and zstd LTO compression
    )
    if (( enable_multilib_flag )) && [[ $(uname -m) == x86_64 ]]; then
        required_pkgs+=(libc6-dev-i386)
    fi

    if ! command -v dpkg-query >/dev/null 2>&1; then
        log WARNING "dpkg-query not found. Automatic dependency installation supports Debian and Ubuntu only. Install these yourself if needed: ${required_pkgs[*]}"
        return 0
    fi
    for pkg in "${required_pkgs[@]}"; do
        if [[ $(dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null) != *"ok installed"* ]]; then
            pkgs_to_install+=("$pkg")
        fi
    done

    if (( ${#pkgs_to_install[@]} == 0 )); then
        log INFO "All required system dependencies are installed."
        return 0
    fi
    log NOTICE "Installing missing packages: ${pkgs_to_install[*]}"
    run_cmd sudo apt-get update ||
        fail "apt-get update failed. Check your internet connection and the package sources in /etc/apt/, then re-run."
    run_cmd sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${pkgs_to_install[@]}" ||
        fail "Package installation failed. Install them yourself with 'sudo apt-get install ${pkgs_to_install[*]}', then re-run."
}

download_gcc_prerequisites() {
    local recipe tools_dir downloader downloader_path status
    recipe=$1
    [[ -x $recipe ]] || { log ERROR "Missing executable prerequisite recipe: $recipe"; return 1; }
    resolve_user_agent || { log ERROR "Could not determine a User-Agent string."; return 1; }
    tools_dir=$(mktemp -d "$build_dir/prerequisite-tools.XXXXXX") || { log ERROR "Could not create a download wrapper folder in $build_dir (disk full or not writable?)."; return 1; }
    for downloader in curl wget; do
        downloader_path=$(type -P "$downloader") || continue
        cat > "$tools_dir/$downloader" <<'WRAPPER'
#!/usr/bin/env bash
args=()
for arg in "$@"; do
    case "$arg" in
        http://gcc.gnu.org/pub/gcc/infrastructure/*|ftp://gcc.gnu.org/pub/gcc/infrastructure/*)
            arg="https://${arg#*://}" ;;
    esac
    args+=("$arg")
done
WRAPPER
        if [[ $downloader == curl ]]; then
            printf 'exec %q -q --fail --location --show-error --connect-timeout 15 --max-time 600 --retry 3 --proto "=https" --proto-redir "=https" --user-agent %q %s\n' \
                "$downloader_path" "$user_agent" "\"\${args[@]}\"" >> "$tools_dir/$downloader"
        else
            printf 'exec %q --no-config --timeout=30 --tries=3 --user-agent=%q %s\n' \
                "$downloader_path" "$user_agent" "\"\${args[@]}\"" >> "$tools_dir/$downloader"
        fi
        chmod 700 "$tools_dir/$downloader"
    done
    # Upstream still verifies its prerequisites against the signed source's checksums.
    status=0
    PATH="$tools_dir:$PATH" run_cmd "$recipe" || status=$?
    rm -rf -- "$tools_dir"
    return "$status"
}

# Print the newest X.Y.Z release for a major version from the cached GNU listing.
latest_release_for() {
    local major latest
    major=$1
    latest=$(grep -oE "gcc-${major}\.[0-9]+\.[0-9]+/" <<< "$gcc_listing" |
             sed -e 's/^gcc-//' -e 's/\/$//' | sort -uV | tail -n 1 || true)
    [[ -n $latest ]] || return 1
    printf '%s\n' "$latest"
}

# Make programs built by the new compiler find its own libstdc++ and libgcc_s
# through an rpath in the compiler's specs file. This replaces the old
# /etc/ld.so.conf.d entry, which made every program on the system load these
# libraries (and could break system programs when an older GCC was installed).
configure_runtime_rpath() {
    local version major prefix gcc_bin specs_dir specs_tmp test_bin rpath dir hint
    local -a dirs=()
    version=$1
    major=${version%%.*}
    prefix=$(install_prefix_for "$version")
    gcc_bin="$prefix/bin/gcc-$major"
    hint="Programs built with gcc-$major may then need LD_LIBRARY_PATH=$prefix/lib64 to run."

    if (( dry_run )); then
        log INFO "Dry run: would add a runtime library path for $prefix to the specs of gcc-$major"
        return 0
    fi
    if [[ ! -x $gcc_bin ]]; then
        log WARNING "$gcc_bin not found. Skipping the runtime library path setup. $hint"
        return 0
    fi
    for dir in lib64 lib lib32 libx32; do
        if compgen -G "$prefix/$dir/libstdc++.so*" >/dev/null || compgen -G "$prefix/$dir/libgcc_s.so*" >/dev/null; then
            dirs+=("$prefix/$dir")
        fi
    done
    if (( ${#dirs[@]} == 0 )); then
        log INFO "No shared runtime libraries found under $prefix. Skipping the runtime library path setup. $hint"
        return 0
    fi
    rpath=$(IFS=:; printf '%s' "${dirs[*]}")
    if [[ $rpath =~ [[:space:]%{}] ]]; then
        log WARNING "The library path $rpath contains characters that cannot go in a specs file. Skipping. $hint"
        return 0
    fi

    if ! specs_dir=$("$gcc_bin" -print-libgcc-file-name 2>/dev/null); then
        log WARNING "'$gcc_bin -print-libgcc-file-name' failed. Skipping the runtime library path setup. $hint"
        return 0
    fi
    specs_dir=$(dirname -- "$specs_dir")
    [[ $specs_dir == "$prefix/"* ]] || { log WARNING "Unexpected library directory $specs_dir. Skipping the runtime library path setup. $hint"; return 0; }
    specs_tmp="$build_dir/specs-$version"
    # -dumpspecs prints the built-in specs even when a specs file already exists.
    if ! "$gcc_bin" -dumpspecs |
        awk -v rp="%{!static:%{!static-pie:-rpath $rpath}}" \
            'prev == "*link_libgcc:" { $0 = $0 " " rp } { print; prev = $0 }' > "$specs_tmp"; then
        log WARNING "'$gcc_bin -dumpspecs' failed or $specs_tmp could not be written. Skipping the runtime library path setup. $hint"
        return 0
    fi
    if ! grep -qF -- "-rpath $rpath" "$specs_tmp"; then
        log WARNING "Could not find the link_libgcc spec for gcc-$major. Skipping the runtime library path setup. $hint"
        return 0
    fi
    try_cmd sudo install -m 0644 -- "$specs_tmp" "$specs_dir/specs" || { log WARNING "Could not install $specs_dir/specs. $hint"; return 0; }

    test_bin="$build_dir/rpath-test-$major"
    if printf 'int main(void) { return 0; }\n' | "$gcc_bin" -x c - -o "$test_bin" 2>/dev/null &&
       grep -qF -- "${dirs[0]}" < <(readelf -d "$test_bin" 2>/dev/null); then
        log INFO "Programs built with gcc-$major will load runtime libraries from $rpath"
    else
        log WARNING "The runtime library path check for gcc-$major did not pass, so $specs_dir/specs was removed. $hint"
        try_cmd sudo rm -f -- "$specs_dir/specs" || true
    fi
    rm -f -- "$test_bin"
}

# Older versions of this script added the install to the global loader cache.
remove_legacy_ld_config() {
    local ld_conf_file
    ld_conf_file="/etc/ld.so.conf.d/custom-gcc-$1.conf"
    [[ -f $ld_conf_file ]] || return 0
    log NOTICE "Removing the old global loader entry $ld_conf_file (replaced by an rpath in the compiler specs)."
    if try_cmd sudo rm -f -- "$ld_conf_file"; then
        try_cmd sudo ldconfig || log WARNING "ldconfig failed after removing $ld_conf_file. Run 'sudo ldconfig' yourself."
    else
        log WARNING "Could not remove the old loader entry $ld_conf_file. Remove it yourself with: sudo rm -f '$ld_conf_file' && sudo ldconfig"
    fi
}

create_additional_pkgconfig_links() {
    local install_prefix pkgconfig_source_dir pkgconfig_target_dir linked_count base_name target_link pc_file
    install_prefix=$1
    pkgconfig_source_dir="$install_prefix/lib/pkgconfig"
    pkgconfig_target_dir="/usr/local/lib/pkgconfig"
    [[ -d $pkgconfig_source_dir ]] || return 0

    if [[ ! -d $pkgconfig_target_dir ]]; then
        try_cmd sudo mkdir -p -- "$pkgconfig_target_dir" || { log WARNING "Could not create $pkgconfig_target_dir, so no pkg-config links were added. Point PKG_CONFIG_PATH at $pkgconfig_source_dir if you need them."; return 0; }
    fi
    linked_count=0
    while IFS= read -r -d '' pc_file; do
        base_name=${pc_file##*/}
        target_link="$pkgconfig_target_dir/$base_name"
        if [[ -e $target_link && ! -L $target_link ]]; then
            log WARNING "A non-symlink file already exists at $target_link. Skipping $pc_file."
            continue
        fi
        if [[ -L $target_link && $(readlink -f -- "$target_link") == "$(readlink -f -- "$pc_file")" ]]; then
            continue
        fi
        if [[ -L $target_link ]] && ! gcc_link_matches "$target_link" "$install_prefix" "${pc_file#"$install_prefix/"}"; then
            log WARNING "Keeping unrelated symlink at $target_link."
            continue
        fi
        if try_cmd sudo ln -sfnT -- "$pc_file" "$target_link"; then
            linked_count=$(( linked_count + 1 ))
        else
            log WARNING "Could not create $target_link. Create it yourself with: sudo ln -sfn '$pc_file' '$target_link'"
        fi
    done < <(find "$pkgconfig_source_dir" -type f -name '*.pc' -print0)
    log INFO "Linked $linked_count pkg-config files into $pkgconfig_target_dir."
}

post_build_config() {
    local version
    version=$1
    remove_legacy_ld_config "$version"
    configure_runtime_rpath "$version"
    create_symlinks "$version"
    create_additional_pkgconfig_links "$(install_prefix_for "$version")"
}

select_gcc_versions_to_build() {
    local choice single_choice_idx custom_input start end entry i v
    local -a raw_entries=() sorted_unique_versions=()
    selected_versions=()

    say "\n${GREEN}Select the GCC major version(s) to install (available: ${versions[*]}):${NC}"
    say "${CYAN}1. A single major version${NC}"
    say "${CYAN}2. Multiple major versions (comma-separated or ranges, e.g., 12,14 or 11-13)${NC}"
    say "${CYAN}3. All available major versions${NC}"
    say ""

    # read -p writes its prompt to stderr, which may point at the log file.
    while true; do
        read -r -p "Enter your choice (1-3): " choice 2>&4 || fail "No input received for the GCC version prompt. Run the script in a terminal so you can choose versions."
        [[ $choice =~ ^[1-3]$ ]] && break
        say "${RED}Invalid choice. Please enter 1, 2, or 3.${NC}"
    done

    case $choice in
        1)
            say "\n${GREEN}Available GCC major versions:${NC}"
            for (( i = 0; i < ${#versions[@]}; i++ )); do
                say "${CYAN}$(( i + 1 )). GCC ${versions[i]}${NC}"
            done
            say ""
            while true; do
                read -r -p "Enter the number for the GCC version you want (1-${#versions[@]}): " single_choice_idx 2>&4 || fail "No input received for the GCC version prompt. Run the script in a terminal so you can choose versions."
                if [[ $single_choice_idx =~ ^[1-9][0-9]*$ ]] && (( single_choice_idx <= ${#versions[@]} )); then
                    selected_versions+=("${versions[single_choice_idx - 1]}")
                    break
                fi
                say "${RED}Invalid selection. Please enter a number between 1 and ${#versions[@]}.${NC}"
            done
            ;;
        2)
            while true; do
                read -r -p "Enter comma-separated versions or ranges (e.g., 11,14 or 10-12): " custom_input 2>&4 || fail "No input received for the GCC version prompt. Run the script in a terminal so you can choose versions."
                custom_input=${custom_input// /}
                [[ -n $custom_input && $custom_input =~ ^[0-9,-]+$ ]] && break
                say "${RED}Use only numbers, commas, hyphens, and spaces (e.g., 11, 14 or 10-12).${NC}"
            done
            IFS=',' read -ra raw_entries <<< "$custom_input"
            for entry in "${raw_entries[@]}"; do
                if [[ $entry =~ ^([0-9]+)-([0-9]+)$ ]]; then
                    start=$(( 10#${BASH_REMATCH[1]} ))
                    end=$(( 10#${BASH_REMATCH[2]} ))
                    if (( start > end )); then
                        log WARNING "Invalid range $entry. Skipping."
                        continue
                    fi
                    for v in "${versions[@]}"; do
                        if (( v >= start && v <= end )); then
                            selected_versions+=("$v")
                        fi
                    done
                elif [[ $entry =~ ^[0-9]+$ ]]; then
                    if [[ " ${versions[*]} " == *" $(( 10#$entry )) "* ]]; then
                        selected_versions+=("$(( 10#$entry ))")
                    else
                        log WARNING "Major version $entry is not available and will be skipped."
                    fi
                elif [[ -n $entry ]]; then
                    log WARNING "Invalid entry '$entry'. Skipping."
                fi
            done
            ;;
        3)
            selected_versions=("${versions[@]}")
            ;;
    esac

    if (( ${#selected_versions[@]} == 0 )); then
        fail "No valid GCC major versions were selected. Exiting."
    fi
    mapfile -t sorted_unique_versions < <(printf '%s\n' "${selected_versions[@]}" | sort -un)
    selected_versions=("${sorted_unique_versions[@]}")
    log NOTICE "Selected GCC major versions: ${selected_versions[*]}"
}

# Run after dependencies are installed so a fresh system still finds gcc.
detect_target_arch() {
    local compiler
    for compiler in gcc cc; do
        if target_arch=$("$compiler" -dumpmachine 2>/dev/null) && [[ -n $target_arch ]]; then
            log INFO "Detected machine type with '$compiler -dumpmachine': $target_arch"
            return 0
        fi
    done
    target_arch=$default_target_arch
    log WARNING "Could not detect the machine type with gcc or cc. Using the default: $target_arch. If this machine is not x86_64, install build-essential and re-run."
}

build_gcc_version() {
    local version major install_prefix gcc_source_dir gcc_build_dir gcc_tarball gcc_download_url threads start_time opt
    local -a configure_options=()
    version=$1
    major=${version%%.*}
    install_prefix=$(install_prefix_for "$version")
    gcc_source_dir="$workspace/gcc-$version"
    gcc_build_dir="$gcc_source_dir/build-gcc"
    gcc_tarball="gcc-$version.tar.xz"
    gcc_download_url="https://ftp.gnu.org/gnu/gcc/gcc-$version/$gcc_tarball"

    log NOTICE "GCC $version: install prefix is $install_prefix"
    [[ ! -L $install_prefix ]] || fail "$install_prefix is a symlink, so the install was refused. Remove the link or choose another location with -p DIR."

    download_source_file "$gcc_download_url" || fail "Could not download or verify the GCC $version source (details above)."
    if (( dry_run )); then
        log NOTICE "Dry run: would extract, configure, build, and install GCC $version."
        log NOTICE "Dry run: would link tools from $install_prefix/bin into /usr/local/bin."
        return 0
    fi

    log NOTICE "GCC $version: extracting source"
    rm -rf -- "$gcc_source_dir"
    run_cmd tar -Jxf "$build_dir/$gcc_tarball" -C "$workspace" ||
        fail "Could not extract $gcc_tarball. The disk may be full (check with df -h /tmp)."
    cd "$gcc_source_dir" || fail "Failed to change directory to $gcc_source_dir"

    log NOTICE "GCC $version: downloading prerequisites (GMP, MPFR, MPC, ISL)"
    [[ -f ./contrib/download_prerequisites ]] || fail "GCC $version has no contrib/download_prerequisites script, so its libraries cannot be fetched. This release is not supported by this script."
    download_gcc_prerequisites "$gcc_source_dir/contrib/download_prerequisites" ||
        fail "Downloading GMP, MPFR, MPC or ISL failed, or a checksum did not match. Check access to https://gcc.gnu.org/pub/gcc/infrastructure/ and re-run with -v to see each download."

    mkdir -p -- "$gcc_build_dir" || fail "Failed to create build directory: $gcc_build_dir"
    cd "$gcc_build_dir" || fail "Failed to change directory to $gcc_build_dir"

    # ISL comes from download_prerequisites and is built in-tree, matching the
    # version this GCC release expects.
    configure_options=(
        "--prefix=$install_prefix"
        "--build=$target_arch"
        "--host=$target_arch"
        "--target=$target_arch"
        "--enable-languages=all"     # Languages whose host tools are missing (Ada, D) are skipped automatically
        "--disable-bootstrap"        # Faster build that relies on the working system compiler
        "--enable-checking=release"
        "--disable-nls"
        "--enable-shared"
        "--enable-threads=posix"
        "--with-system-zlib"
        "--enable-default-pie"
        "--enable-gnu-unique-object"
        "--program-suffix=-$major"   # gcc-15, g++-15, and so on
        "--with-gcc-major-version-only"
    )
    if (( enable_multilib_flag )); then
        configure_options+=("--enable-multilib")
    else
        configure_options+=("--disable-multilib")
    fi
    if (( generic_build )); then
        configure_options+=("--with-tune=generic")
    fi
    if (( major >= 12 )); then
        configure_options+=("--with-link-serialization=2") # Limits parallel LTO links during the build
    fi
    # Intel CET only exists on x86. Passing it on other targets stops configure.
    if (( major >= 13 )) && [[ $target_arch == x86_64-* || $target_arch == i?86-* ]]; then
        configure_options+=("--enable-cet")
    fi
    if (( static_build )); then
        log WARNING "Static build requested. A fully static GCC is not an upstream-supported setup and may fail."
    fi

    log NOTICE "GCC $version: configuring"
    log INFO "Configure command: ../configure"
    for opt in "${configure_options[@]}"; do
        log INFO "    $opt"
    done
    if ! run_cmd ../configure "${configure_options[@]}"; then
        if (( keep_build_dir )); then
            log ERROR "Check $gcc_build_dir/config.log for details."
        else
            log ERROR "Re-run with --keep-build-dir to keep $gcc_build_dir/config.log for debugging."
        fi
        fail "GCC $version configure failed."
    fi

    threads=$(get_make_threads)
    log NOTICE "GCC $version: compiling with $threads jobs. This can take a long time."
    start_time=$(date +%s)
    if ! run_cmd make "-j$threads"; then
        # make resumes where it stopped, so a single-job pass shows a clean error.
        log WARNING "Parallel make failed. Continuing with one job to isolate the error."
        run_cmd make -j1 || fail "GCC $version failed to compile. If the system ran out of memory, re-run with fewer jobs (JOBS=2). Add --keep-build-dir -l build.log to keep the build tree and the full log."
    fi
    log NOTICE "GCC $version: compiled in $(format_duration $(( $(date +%s) - start_time )))"

    # Strip binaries in the private build tree before copying them into the prefix.
    log NOTICE "GCC $version: installing to $install_prefix"
    rm -rf -- "$gcc_build_dir/stage"
    run_cmd make "DESTDIR=$gcc_build_dir/stage" install-strip ||
        fail "'make install-strip' failed for GCC $version. Check free space in /tmp (df -h /tmp)."
    [[ -d $gcc_build_dir/stage$install_prefix/bin ]] ||
        fail "'make install-strip' finished but $gcc_build_dir/stage$install_prefix/bin is missing. Re-run with --keep-build-dir to inspect the stage folder."
    run_cmd sudo mkdir -p -- "$install_prefix" ||
        fail "Could not create $install_prefix. Check sudo access, permissions and free disk space."
    run_cmd sudo cp -a --no-preserve=ownership -- "$gcc_build_dir/stage$install_prefix/." "$install_prefix/" ||
        fail "Could not copy GCC $version into $install_prefix. Check free space there (df -h $(dirname -- "$install_prefix"))."
    # The marker only helps --remove, which also handles folders without it.
    if ! { printf '%s\n' 'build-gcc.sh' > "$build_dir/installer-record" &&
           try_cmd sudo install -m 0644 -- "$build_dir/installer-record" "$install_prefix/.gnu-installer"; }; then
        log WARNING "Could not write $install_prefix/.gnu-installer. The install is fine, and --remove still works without it."
    fi

    trim_binaries "$version"
    post_build_config "$version"
    save_static_binaries "$version"

    cd "$build_dir" || fail "Failed to change directory to $build_dir"
    if (( ! keep_build_dir )); then
        # Free the space before the next version starts.
        rm -rf -- "$gcc_source_dir" "${build_dir:?}/$gcc_tarball"
    fi
    if [[ $install_prefix == "$default_prefix_root/gcc-$version" ]] && "$install_prefix/bin/gcc-${version%%.*}" --version >/dev/null; then
        remove_installs "$version" >&3 2>&4
    fi
    log NOTICE "GCC $version: finished"
}

print_summary() {
    local i version major prefix gcc_bin status target ok failed
    local -a ok_prefixes=() ok_versions=()
    ok=0 failed=0

    say ""
    say "${CYAN}==================== GCC BUILD SUMMARY ====================${NC}"
    for i in "${!result_versions[@]}"; do
        version=${result_versions[i]}
        major=${version%%.*}
        prefix=$(install_prefix_for "$version")
        gcc_bin="$prefix/bin/gcc-$major"
        if (( dry_run )); then
            status="${CYAN}[DRY RUN]${NC}"
        elif [[ ${result_codes[i]} == lookup ]]; then
            status="${RED}[FAILED: no release found]${NC}"
            failed=$(( failed + 1 ))
        elif [[ ${result_codes[i]} == 0 ]] && "$gcc_bin" --version >/dev/null 2>&1; then
            status="${GREEN}[OK]${NC}"
            ok=$(( ok + 1 ))
            ok_prefixes+=("$prefix")
            ok_versions+=("$version")
        elif [[ ${result_codes[i]} == 0 ]]; then
            status="${RED}[FAILED: gcc-$major is missing or does not run]${NC}"
            failed=$(( failed + 1 ))
        else
            status="${RED}[FAILED: exit ${result_codes[i]}]${NC}"
            failed=$(( failed + 1 ))
        fi
        if [[ ${result_codes[i]} == lookup ]]; then
            say "  $status GCC $version"
        else
            say "  $status GCC $version  $prefix"
        fi
        if [[ $status == *"[OK]"* ]]; then
            target=$("$gcc_bin" -dumpmachine 2>/dev/null || true)
            say "        Target: ${target:-unknown}"
        fi
    done
    say ""
    say "  Requested: ${#result_versions[@]}   Succeeded: $ok   Failed: $failed"
    say "  Total time: $(format_duration $(( $(date +%s) - overall_start_time )))"
    if [[ -n $log_file ]]; then
        say "  Log file: $log_file"
    fi
    if (( ok )); then
        say ""
        say "  To put one release first in PATH:"
        for i in "${!ok_prefixes[@]}"; do
            say "    GCC ${ok_versions[i]}: PATH=\"${ok_prefixes[i]}/bin:\$PATH\""
        done
    fi
    if (( failed )); then
        say ""
        say "  For failed builds, check the errors above, re-run one version with"
        say "  --keep-build-dir -l build.log, and inspect config.log in the build tree."
    fi
    if (( dry_run )); then
        say ""
        say "  Dry run finished. Remove --dry-run to build."
    fi
    say ""
    say "  Bug reports: https://github.com/slyfox1186/script-repo/issues"
    say "${CYAN}===========================================================${NC}"
    summary_failed=$failed
}

cleanup_on_exit() {
    local status
    status=$1 # Passed in by the trap; "local" would reset $? if read here
    if [[ -n $build_dir && -d $build_dir ]]; then
        if (( keep_build_dir && ! dry_run )); then
            log NOTICE "Keeping build files in $build_dir as requested."
        else
            rm -rf -- "$build_dir" || log WARNING "Could not remove $build_dir. Remove it yourself with: rm -rf '$build_dir'"
        fi
    fi
    exit "$status"
}

main() {
    local major version rc

    parse_args "$@"
    [[ -z ${JOBS:-} || $JOBS =~ ^[1-9][0-9]*$ ]] || fail "JOBS must be a positive integer, for example: JOBS=8 ./build-gcc.sh"
    if (( EUID == 0 )); then
        fail "This script must NOT be run as root or with sudo directly. Sudo is used internally where needed."
    fi
    setup_logging

    log INFO "Starting GCC Build Script v$SCRIPT_VERSION (PID $$)"
    log INFO "Dry run: $dry_run | Debug: $debug_mode | Verbose: $verbose | Keep build dir: $keep_build_dir"
    log INFO "Prefix: $(install_prefix_for VERSION) | Static: $static_build | Save static binaries: $save_binaries"
    log INFO "Optimization level for building GCC: $optimization_level"

    select_gcc_versions_to_build

    trap 'cleanup_on_exit $?' EXIT
    trap 'exit 143' TERM
    build_dir=$(mktemp -d -- /tmp/build-gcc.XXXXXX) || fail "Failed to create a build directory in /tmp. Check that /tmp is writable and has free space (df -h /tmp)."
    workspace="$build_dir/workspace"
    mkdir -p -- "$workspace" || fail "Failed to create $workspace. Check free space in /tmp (df -h /tmp)."
    CCACHE_TEMPDIR="$build_dir/ccache-tmp"
    export CCACHE_TEMPDIR

    check_system_resources
    install_dependencies
    detect_target_arch
    set_path
    set_environment

    resolve_user_agent || fail "Could not get a browser User-Agent string, which every download needs. See the message above, check your internet connection, and re-run."
    gcc_listing=$(gnu_curl -fsSL "https://ftp.gnu.org/gnu/gcc/") || fail "Could not fetch the GCC release list from https://ftp.gnu.org/gnu/gcc/. Check your internet connection. If the server is down, try again later."

    overall_start_time=$(date +%s)
    for major in "${selected_versions[@]}"; do
        if ! version=$(latest_release_for "$major"); then
            log ERROR "No gcc-$major.x.y release is listed at https://ftp.gnu.org/gnu/gcc/. Skipping GCC $major."
            result_versions+=("$major")
            result_codes+=("lookup")
            continue
        fi
        log NOTICE "Latest release for GCC $major is $version."

        # A subshell keeps one failed version from stopping the others.
        # errexit is switched off around it (not inside it) so set -e still
        # works within the build.
        set +e
        ( set -e; current_build=$version; build_gcc_version "$version" )
        rc=$?
        set -e
        if (( rc == 130 || rc == 143 )); then
            exit "$rc"
        fi
        result_versions+=("$version")
        result_codes+=("$rc")
    done

    print_summary

    if [[ -n $log_file ]]; then
        exec 1>&3 2>&4
    fi
    (( summary_failed == 0 )) || exit 1
    exit 0
}

# Run main when executed or piped to bash, but not when sourced for testing.
if [[ ${BASH_SOURCE[0]:-$0} == "$0" ]]; then
    main "$@"
fi
