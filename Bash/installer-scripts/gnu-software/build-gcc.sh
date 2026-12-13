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

gnu_curl() {
    local agent
    agent=$(chrome_user_agent) || return 1
    command curl -q --fail --location --show-error --retry 3 --retry-delay 2 \
        --connect-timeout 15 --max-time 600 --proto '=https' --proto-redir '=https' \
        --user-agent "$agent" "$@"
}

gnu_wget() {
    local agent
    agent=$(chrome_user_agent) || return 1
    command wget --timeout=30 --tries=3 --https-only \
        --user-agent="$agent" "$@"
}

# Strict error handling
set -euo pipefail

# Set up file descriptors early for logging
exec 3>&1 4>&2

# GitHub: https://github.com/slyfox1186/script-repo/blob/main/Bash/installer-scripts/gnu-software/build-gcc.sh
# Purpose: Build GNU GCC
# GCC versions available: 10-15
# Features: Automatically sources the latest release of each version.
# Updated: 06.02.2025
# Script version: 1.9

# Initialize secure temporary build directory
saved_binary_root="$PWD"
build_dir=""
packages=""
workspace=""
default_target_arch="x86_64-linux-gnu" # Default, can be overridden by detected pc_type
target_arch="" # Will be set by pc_type
debug_mode=0
declare -a selected_versions=()
dry_run=0
enable_multilib_flag=0 # Renamed to avoid conflict with --enable-multilib configure option
keep_build_dir=0
log_file=""
optimization_level='-O3'
save_binaries=0
static_build=0
verbose=0
generic_build=0
user_prefix=""
pc_type="" # Will be auto-detected or use default_target_arch
cuda_check=""

# Available major GCC versions
versions=(10 11 12 13 14 15)

# ANSI color codes
CYAN='\033[0;36m'
GREEN='\033[1;32m'
RED='\033[0;31m'
YELLOW='\033[1;33m'
NC='\033[0m' # No color

# Logging function - defined early since it's used in variable initialization
log() {
    local level message timestamp color_prefix nc_suffix log_line
    level="$1"
    shift
    message="$*"
    timestamp="$(date +"%Y-%m-%d %H:%M:%S")"
    color_prefix=""
    nc_suffix=""

    # Determine if we are writing to a tty for console output
    if [[ -t 3 || (-n "$log_file" && "$verbose" -eq 1) ]]; then # Check original stdout or if logging to file but verbose
        case "$level" in
            DEBUG) color_prefix="$CYAN" ;;
            INFO) color_prefix="$GREEN" ;;
            WARNING) color_prefix="$YELLOW" ;;
            ERROR) color_prefix="$RED" ;;
        esac
        nc_suffix="$NC"
    fi

    log_line="[$level $timestamp] $message"
    
    # Log to file if specified
    if [[ -n "$log_file" ]]; then
        echo "$log_line" >> "$log_file"
    fi

    # Log to original stdout/stderr based on level and verbosity
    case "$level" in
        DEBUG)
            if [[ "$debug_mode" -eq 1 ]]; then
                echo -e "${color_prefix}${log_line}${nc_suffix}" >&3
            fi
            ;;
        INFO)
            if [[ "$verbose" -eq 1 || "$debug_mode" -eq 1 ]]; then
                echo -e "${color_prefix}${log_line}${nc_suffix}" >&3
            fi
            ;;
        WARNING)
            echo -e "${color_prefix}${log_line}${nc_suffix}" >&4 # Warnings always to stderr
            ;;
        ERROR)
            echo -e "${color_prefix}${log_line}${nc_suffix}" >&4 # Errors always to stderr
            ;;
    esac
}

setup_logging() {
    if [[ -n "$log_file" ]]; then
        # Create log directory if it doesn't exist
        mkdir -p "$(dirname "$log_file")" || fail "Failed to create log directory: $(dirname "$log_file")"
        # Clear existing log file
        : > "$log_file" || fail "Failed to create log file: $log_file"
        # Redirect stderr to log file as well
        exec 3>&1 4>&2 # Save original stdout and stderr
        exec 1>> "$log_file"
        exec 2>> "$log_file"
        log "INFO" "Logging started to $log_file. Original stdout/stderr saved."
    fi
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
${heading}GNU COMPILER COLLECTION INSTALLER${reset}
  ${heading}Usage${reset}  ${command}./build-gcc.sh${reset} [OPTIONS]

${heading}OPTIONS${reset}
  ${command}    --dry-run${reset}          Preview build steps without compiling GCC.
  ${command}-p, --prefix${reset} ${value}DIR${reset}       Parent for gcc-VERSION directories.
  ${command}-O${reset} ${value}LEVEL${reset}               Choose 0, 1, 2, 3, fast, g or s. Default is 3.
  ${command}-g, --generic${reset}          Use generic CPU tuning.
  ${command}    --enable-multilib${reset}  Build for multiple target ABIs.
  ${command}    --static${reset}           Build static executables.
  ${command}-s, --save${reset}             Save binaries when using --static.
  ${command}-k, --keep-build-dir${reset}   Keep the build directory.
  ${command}-l, --log-file${reset} ${value}FILE${reset}    Write output to FILE, replacing its contents.
  ${command}-v, --verbose${reset}          Show progress messages.
  ${command}    --debug${reset}            Trace shell commands.
      ${command}--remove${reset}           Remove GCC releases and links under this prefix.
  ${command}-h, --help${reset}             Show this menu and exit.

${heading}BUILD SETTINGS${reset}
  ${value}JOBS${reset}     Build jobs. Leaves two processors free when possible.
  Build files go in a private directory under ${value}/tmp${reset}.
  ${value}CHROME_UA_PLATFORM=linux${reset}  Use Linux Chrome. ${value}CHROME_UA_TTL=0${reset} refreshes now.

${heading}EXAMPLES${reset}
  ${command}./build-gcc.sh${reset}                 Choose GCC versions interactively.
  ${command}./build-gcc.sh --generic -O 2${reset}  Use generic tuning and -O2.

Run as a normal user. The installer uses sudo when needed.
Default install path   ${value}/usr/local/programs/gcc-VERSION${reset}
EOF
}

# Only dedicated release directories may be removed as a unit.
remove_installs() {
    local base pkg dir entry answer preview folder link dest name orphan config line changed refresh
    local -a roots=() admin=() links=() destinations=() lines=()
    base=/usr/local/programs
    preview=0
    while (( $# )); do
        case $1 in
            --remove) shift ;;
            -h|--help) usage; return 0 ;;
            -p|--prefix)
                [[ ${2:-} == /* && $2 != / ]] || { printf 'Use an absolute prefix other than /.\n' >&2; return 2; }
                base=$(realpath -m -- "$2")
                [[ $base != / ]] || return 2
                shift 2 ;;
            --dry-run) preview=1; shift ;;
            *) printf 'Cannot combine --remove with %s.\n' "$1" >&2; return 2 ;;
        esac
    done

    pkg="gcc"
    for dir in "$base/$pkg-"*; do
        [[ -d $dir && ! -L $dir ]] || continue
        entry="$dir/.gnu-installer"
        [[ ${dir#"$base/$pkg-"} =~ ^([0-9]+(\.[0-9]+)*|latest)$ ]] || continue
        if [[ -e $entry || -L $entry ]]; then
            [[ -f $entry && ! -L $entry && $(head -n 1 -- "$entry") == build-gcc.sh ]] || continue
        fi
        roots+=("$dir")
    done
    for folder in "/usr/local/bin" "/usr/local/lib/pkgconfig"; do
        [[ -d $folder ]] || continue
        while IFS= read -r -d '' link && IFS= read -r -d '' dest; do
            [[ $dest == */bin/* || $dest == */lib/pkgconfig/*.pc ]] || continue
            [[ $dest == "$base/"* && $dest != */../* && $dest != */.. ]] || continue
            name=${dest#"$base/"}
            name=${name%%/*}
            orphan="$base/$name"
            if [[ ! -e $orphan && ! -L $orphan ]]; then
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
    printf 'Remove the following release directories and matching links?\n'
    if (( ${#roots[@]} )); then printf '  %s\n' "${roots[@]}"; fi
    if (( ${#links[@]} )); then printf '  %s\n' "${links[@]}"; fi
    if (( preview )); then return 0; fi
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
    refresh=false
    for dir in "${roots[@]}"; do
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

for option in "$@"; do
    case $option in
        --remove) remove_installs "$@"; exit 0 ;;
    esac
done

fail() {
    log "ERROR" "$1"
    log "ERROR" "To report a bug, create an issue at: ${CYAN}https://github.com/slyfox1186/script-repo/issues${NC}"
    # If logging to file, also print error to original stderr
    if [[ -n "$log_file" ]]; then
        echo -e "${RED}[ERROR $(date +"%Y-%m-%d %H:%M:%S")] $1${NC}" >&4
        echo -e "${RED}View $log_file for more details.${NC}" >&4
    fi
    # Perform cleanup if keep_build_dir is not set, to avoid leaving partial builds
    if [[ "$keep_build_dir" -ne 1 && -d "$build_dir" ]]; then
        log "INFO" "Attempting to cleanup $build_dir due to failure..."
        rm -rf "$build_dir"
    fi
    exit 1
}

parse_args() {
    local log_dir prefix_path prefix_parent
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --debug)
                debug_mode=1
                set -x # Enable shell debug mode
                shift
                ;;
            --dry-run)
                dry_run=1
                shift
                ;;
            --enable-multilib)
                enable_multilib_flag=1 # This is for the GCC configure script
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
            -k|--keep-build-dir)
                keep_build_dir=1
                shift
                ;;
            -l|--log-file)
                if [[ -z ${2:-} || $2 == -* ]]; then
                    fail "Log file path is missing for -l option."
                fi
                # Check if directory is writable, or can be created
                log_dir="$(dirname "$2")"
                if [[ ! -d "$log_dir" ]]; then
                    if mkdir -p "$log_dir"; then
                        log "INFO" "Created log directory: $log_dir"
                    else
                        fail "Log file directory does not exist and cannot be created: $log_dir"
                    fi
                elif [[ ! -w "$log_dir" ]]; then
                     fail "Log file directory is not writable: $log_dir"
                fi

                if [[ -f "$2" && ! -w "$2" ]]; then
                     fail "Log file exists but is not writable: $2"
                elif [[ -f "$2" ]]; then
                    # This warning will go to console before redirection if log_file is not yet set
                    echo -e "${YELLOW}[WARNING] Log file already exists and will be overwritten: $2${NC}"
                fi
                log_file=$(realpath -m -- "$2")
                shift 2
                ;;
            -O)
                if [[ -z ${2:-} || $2 == -* ]]; then
                    fail "Optimization level is missing for -O option."
                fi
                case "$2" in
                    0|1|2|3|fast|g|s)
                        optimization_level="-O$2"
                        ;;
                    *)
                        fail "Invalid optimization level: $2. Valid values are: 0, 1, 2, 3, fast, g, s"
                        ;;
                esac
                shift 2
                ;;
            -p|--prefix)
                if [[ -z ${2:-} || $2 == -* ]]; then
                    fail "Prefix directory is missing for -p option."
                fi
                if [[ ! "$2" =~ ^/ ]]; then
                    fail "Prefix must be an absolute path starting with '/'. Value: $2"
                fi
                # Check if parent of prefix is writable, or if prefix itself is writable if it exists
                prefix_path="$2"
                prefix_parent="$(dirname "$prefix_path")"
                if [[ -d "$prefix_path" ]]; then
                    if [[ ! -w "$prefix_path" ]]; then
                        fail "Prefix directory exists but is not writable: $prefix_path. Check permissions or run with sudo for 'make install' if needed (script itself should not be sudo)."
                    fi
                elif [[ ! -w "$prefix_parent" ]]; then
                    fail "Parent directory of prefix is not writable: $prefix_parent. Cannot create $prefix_path."
                fi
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
    if [[ "$save_binaries" -eq 1 && "$static_build" -eq 0 ]]; then
        fail "The --save option can only be used with --static."
    fi
}

verbose_logging_cmd() {
    local retval output
    log "DEBUG" "Executing command: $*"
    if [[ $dry_run -eq 1 ]]; then
        log "INFO" "Dry run: would execute: $*"
        return 0
    fi

    retval=0
    if [[ $debug_mode -eq 1 ]]; then
        "$@" || retval=$?
    else
        if [[ $verbose -eq 1 && -z $log_file ]]; then
            printf '+ %s\n' "$*" >&3
        fi
        output=$("$@" 2>&1) || retval=$?
        if (( retval != 0 )); then
            log "ERROR" "Command output on failure:\n$output"
        elif [[ $verbose -eq 1 && -n $log_file ]]; then
            printf '%s\n' "$output" >> "$log_file"
        fi
    fi
    if (( retval != 0 )); then
        fail "Command failed with exit code $retval: $*"
    fi
}


set_path() {
    log "INFO" "Setting PATH..."
    # Prepend ccache and workspace bin to PATH
    PATH="/usr/lib/ccache:$workspace/bin:$PATH"
    export PATH
    log "DEBUG" "Updated PATH: $PATH"
}

set_pkg_config_path() {
    log "INFO" "Setting PKG_CONFIG_PATH..."
    local new_pkg_config_path
    # Common paths
    new_pkg_config_path="/usr/local/lib/pkgconfig:/usr/local/lib64/pkgconfig:/usr/local/share/pkgconfig:/usr/lib/pkgconfig:/usr/lib64/pkgconfig:/usr/share/pkgconfig"
    # CUDA paths (if relevant)
    new_pkg_config_path+=":/usr/local/cuda/lib64/pkgconfig:/usr/local/cuda/lib/pkgconfig:/opt/cuda/lib64/pkgconfig:/opt/cuda/lib/pkgconfig"
    # Arch-specific paths
    new_pkg_config_path+=":/usr/lib/$target_arch/pkgconfig" # Use detected target_arch
    if [[ "$target_arch" == "x86_64-linux-gnu" ]]; then # Add common cross-compile/multiarch paths if primary is x86_64
        new_pkg_config_path+=":/usr/lib/i386-linux-gnu/pkgconfig:/usr/lib/arm-linux-gnueabihf/pkgconfig:/usr/lib/aarch64-linux-gnu/pkgconfig"
    fi
    
    PKG_CONFIG_PATH="$new_pkg_config_path${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}" # Prepend new paths
    export PKG_CONFIG_PATH
    log "DEBUG" "Updated PKG_CONFIG_PATH: $PKG_CONFIG_PATH"
}

set_environment() {
    log "INFO" "Setting build environment variables..."
    
    # Base CFLAGS
    CFLAGS="$optimization_level -pipe"
    CXXFLAGS="$optimization_level -pipe"
    
    # Add architecture-specific flags
    if [[ "$generic_build" -eq 0 ]]; then
        # Check if march=native is supported by the current compiler
        if gcc --help=target 2>&1 | grep -q 'march.*native' || gcc -march=native -E - </dev/null >/dev/null 2>&1; then
            CFLAGS+=" -march=native"
            CXXFLAGS+=" -march=native"
        else
            log "WARNING" "-march=native not supported by current GCC, using generic tuning."
        fi
    fi
    
    CFLAGS+=" -fstack-protector-strong"
    CXXFLAGS+=" -fstack-protector-strong"
    
    CPPFLAGS="-D_FORTIFY_SOURCE=2"

    # Base LDFLAGS, common for static and dynamic
    LDFLAGS="-Wl,-z,relro -Wl,-z,now"
    # Add library path for the target architecture if it's standard
    if [[ -d "/usr/lib/$target_arch" ]]; then
         LDFLAGS+=" -L/usr/lib/$target_arch"
    elif [[ -d "/usr/lib64" && "$target_arch" == *64* ]]; then # Fallback for systems like Fedora
         LDFLAGS+=" -L/usr/lib64"
    elif [[ -d "/usr/lib" ]]; then
         LDFLAGS+=" -L/usr/lib"
    fi

    if [[ "$static_build" -eq 1 ]]; then
        LDFLAGS="-static $LDFLAGS" # Prepend -static
    fi

    CC="gcc" # Use system gcc for bootstrapping if needed, or the one being built
    CXX="g++"
    export CC CXX CFLAGS CPPFLAGS CXXFLAGS LDFLAGS

    log "DEBUG" "CC=$CC, CXX=$CXX"
    log "DEBUG" "CFLAGS=$CFLAGS"
    log "DEBUG" "CXXFLAGS=$CXXFLAGS"
    log "DEBUG" "CPPFLAGS=$CPPFLAGS"
    log "DEBUG" "LDFLAGS=$LDFLAGS"

    # CUDA check for offload targets
    # Prefer command -v for checking nvcc
    if command -v nvcc &>/dev/null; then
        local nvcc_path
        nvcc_path=$(command -v nvcc)
        cuda_check="--enable-offload-targets=nvptx-none" # Generic, specific target might need nvcc path
        log "INFO" "CUDA (nvcc) found at $nvcc_path. Enabling nvptx offload target."
    else
        cuda_check=""
        log "INFO" "CUDA (nvcc) not found. nvptx offload target will not be configured."
    fi
}

get_make_threads() {
    local available_cores threads
    if [[ -n ${JOBS:-} ]]; then
        printf "%s\n" "$JOBS"
        return 0
    fi
    available_cores="$(nproc 2>/dev/null || echo 1)"
    threads="$((available_cores - 2))"

    # Leave two cores free when possible, allowing single-core hosts.
    if [ "$threads" -lt 1 ]; then
        threads="1"
    fi

    echo "$threads"
}

verify_checksum() {
    local file version source_url verification_dir
    file="$1"
    version="$2"
    source_url="${3:-https://ftp.gnu.org/gnu/gcc/gcc-$version/gcc-$version.tar.xz}"
    [[ "$source_url" == https://ftp.gnu.org/gnu/* ]] || { log "ERROR" "Signature source must be the GNU HTTPS server."; return 1; }
    verification_dir=$(mktemp -d "$build_dir/gcc-verify.XXXXXX") || return 1

    # A private keyring avoids changing the user's keys and sharing logs in /tmp.
    if ! gnu_curl -fsSL -o "$verification_dir/archive.sig" "$source_url.sig" ||
       ! gnu_curl -fsSL -o "$verification_dir/gnu-keyring.gpg" "https://ftp.gnu.org/gnu/gnu-keyring.gpg"; then
        log "ERROR" "Could not download verification files for $file."
        rm -rf -- "$verification_dir"
        return 1
    fi
    if ! gpgv --homedir "$verification_dir" --keyring "$verification_dir/gnu-keyring.gpg" \
        "$verification_dir/archive.sig" "$file"; then
        log "ERROR" "Signature verification failed for $file. The source was not accepted."
        rm -rf -- "$verification_dir"
        return 1
    fi
    rm -rf -- "$verification_dir"
    log "INFO" "GNU signature verified for $file."
}


check_system_resources() {
    local required_ram_mb available_ram_mb required_disk_gb_general build_dir_parent
    local available_disk_gb
    log "INFO" "Checking system resources..."
    # Overall basic check (can be run early)
    required_ram_mb=2000 # Minimum RAM in MB
    available_ram_mb=$(free -m | awk '/^Mem:/ {print $7}')
    if [[ "$available_ram_mb" -lt "$required_ram_mb" ]]; then
        fail "Insufficient RAM. Required: ${required_ram_mb}MB, Available: ${available_ram_mb}MB"
    fi
    log "INFO" "Available RAM: ${available_ram_mb}MB (Required: ${required_ram_mb}MB)"

    # Disk space check specifically for the build directory partition
    # This is a more general check; a more specific one is done per GCC version later.
    required_disk_gb_general=10 # Minimum free space in GB for /tmp or build_dir parent
    build_dir_parent=$(dirname "$build_dir")
    available_disk_gb=$(df -BG "$build_dir_parent" | awk 'NR==2 {print $4}' | sed 's/G//')
    if [[ "$available_disk_gb" -lt "$required_disk_gb_general" ]]; then
        fail "Insufficient disk space in $build_dir_parent. Required: ${required_disk_gb_general}G, Available: ${available_disk_gb}G"
    fi
    log "INFO" "Available disk space in $build_dir_parent: ${available_disk_gb}G (General minimum: ${required_disk_gb_general}G)"
}

check_disk_space_for_selected_versions() {
    local required_space_per_version_gb safety_margin_gb total_required_space_gb build_fs
    local available_space_gb recommended_space_gb
    if [[ "${#selected_versions[@]}" -eq 0 ]]; then
        log "WARNING" "No versions selected, skipping specific disk space check."
        return
    fi

    log "INFO" "Checking disk space for selected GCC versions..."
    required_space_per_version_gb=25 # Estimated GB per GCC version (source, build, install)
    safety_margin_gb=5             # Flat safety margin in GB
    total_required_space_gb=$((required_space_per_version_gb * ${#selected_versions[@]} + safety_margin_gb))
    
    build_fs=$(df -P "$build_dir" | awk 'NR==2 {print $1}')
    log "INFO" "Build directory $build_dir is on filesystem: $build_fs"

    available_space_gb=$(df -BG "$build_dir" | awk 'NR==2 {print $4}' | sed 's/G//')

    log "INFO" "Estimated disk space required for ${#selected_versions[@]} version(s): ${total_required_space_gb}GB."
    log "INFO" "Available disk space on filesystem for $build_dir: ${available_space_gb}GB."

    if [[ "$available_space_gb" -lt "$total_required_space_gb" ]]; then
        fail "Insufficient disk space. Required: ${total_required_space_gb}GB for ${#selected_versions[@]} selected versions, Available: ${available_space_gb}GB on the filesystem for $build_dir."
    fi
    
    recommended_space_gb=$((total_required_space_gb + (total_required_space_gb / 10))) # 10% buffer
    if [[ "$available_space_gb" -lt "$recommended_space_gb" ]]; then
        log "WARNING" "Disk space is adequate but might be tight. Recommended: ${recommended_space_gb}GB, Available: ${available_space_gb}GB. Ensure no other large files are created during the build."
    fi
    log "INFO" "Disk space check passed for selected versions."
}


trim_binaries() {
    local bin_dir install_dir version example_file new_name_example new_name
    version="$1" # Full version string
    if [[ -z "$user_prefix" ]]; then
        install_dir="/usr/local/programs/gcc-$version"
    else
        install_dir="${user_prefix%/}/gcc-$version" # Remove trailing slash from user_prefix if any
    fi

    bin_dir="$install_dir/bin"
    log "INFO" "Trimming binary filenames in $bin_dir (removing $target_arch- prefix)"

    if [[ ! -d "$bin_dir" ]]; then
        log "WARNING" "Binary directory $bin_dir not found. Skipping trimming."
        return
    fi

    if [[ "$dry_run" -eq 1 ]]; then
        log "INFO" "Dry run: would rename $target_arch-* binaries in $bin_dir"
        # Example of what would be logged for one file
        example_file=$(find "$bin_dir" -name "$target_arch-*" -print -quit)
        if [[ -n "$example_file" ]]; then
            new_name_example="${example_file##*/}"
            new_name_example="${new_name_example#"$target_arch"-}"
            log "INFO" "Dry run example: would rename $example_file to $bin_dir/$new_name_example"
        fi
        return
    fi

    # Ensure target_arch is not empty to prevent accidentally renaming all files
    if [[ -z "$target_arch" ]]; then
        log "ERROR" "target_arch is not set. Cannot trim binaries safely. Skipping."
        return
    fi

    pushd "$bin_dir" >/dev/null || { log "ERROR" "Failed to cd into $bin_dir"; return; }
    for file in "$target_arch"-*; do
        if [[ -f "$file" || -L "$file" ]]; then # Handle files and symlinks
            new_name="${file#"$target_arch"-}"
            # Check if a file with the new name already exists and is not a symlink to the current file
            if [[ -e "$new_name" && "$file" != "$(readlink -f "$new_name")" ]]; then
                log "WARNING" "File $new_name already exists and is not the target of $file. Skipping rename of $file."
            else
                log "INFO" "Renaming $file to $new_name"
                if sudo mv "$file" "$new_name"; then
                    log "INFO" "Renamed $file to $new_name successfully."
                else
                    log "ERROR" "Failed to rename $file to $new_name."
                fi
            fi
        fi
    done
    popd >/dev/null
}

save_static_binaries() {
    local install_dir save_dir version short_version copied_count not_found_count source_file
    version="$1" # Full version string
    short_version="${version%%.*}" # e.g. 13

    if [[ -z "$user_prefix" ]]; then
        install_dir="/usr/local/programs/gcc-$version"
    else
        install_dir="${user_prefix%/}/gcc-$version"
    fi

    save_dir="$saved_binary_root/gcc-${version}-static-binaries"

    if [[ "$static_build" -eq 1 && "$save_binaries" -eq 1 ]]; then
        log "INFO" "Saving static binaries from $install_dir/bin to $save_dir"
        if [[ "$dry_run" -eq 1 ]]; then
            log "INFO" "Dry run: would create $save_dir and copy static binaries into it."
            return
        fi
        
        verbose_logging_cmd mkdir -p "$save_dir" || fail "Failed to create directory $save_dir"

        # Define core programs to save, ensure they use the program-suffix if applicable
        # The program-suffix is -$short_version. The program-prefix is $target_arch-
        # After trimming, the prefix is gone.
        local -a programs_to_save=()
        programs_to_save=(
            "cpp-$short_version" "g++-$short_version" "gcc-$short_version"
            "gcc-ar-$short_version" "gcc-nm-$short_version" "gcc-ranlib-$short_version"
            "gcov-$short_version" "gcov-dump-$short_version" "gcov-tool-$short_version"
            # Add other language compilers if built and static
            # These might not all be present or relevant depending on --enable-languages
            "gfortran-$short_version"
        )

        copied_count=0
        not_found_count=0
        for program_base_name in "${programs_to_save[@]}"; do
            source_file="$install_dir/bin/$program_base_name"
            if [[ -f "$source_file" ]]; then
                if verbose_logging_cmd sudo cp -f "$source_file" "$save_dir/"; then
                    log "INFO" "Copied $program_base_name to $save_dir"
                    ((copied_count += 1))
                else
                    log "WARNING" "Failed to copy $source_file to $save_dir"
                fi
            else
                log "WARNING" "Static binary not found (or not expected): $source_file"
                ((not_found_count += 1))
            fi
        done

        if [[ "$copied_count" -gt 0 ]]; then
            log "INFO" "Successfully saved $copied_count static binaries to $save_dir"
        else
            log "WARNING" "No static binaries were copied. Searched for $not_found_count files."
        fi
        [[ "$not_found_count" -gt 0 ]] && log "INFO" "$not_found_count expected binaries were not found (this may be normal depending on enabled languages)."
    fi
    return 0
}

download_source_file() {
    local url file version download_status max_attempts attempt download_path
    url="$1"
    file=$(basename "$url")
    version="$2" # Expect full version string e.g. 13.2.0
    max_attempts=3
    attempt=1
    download_path="$build_dir/$file"

    log "INFO" "Preparing to download $file for GCC $version."

    while [[ $attempt -le $max_attempts ]]; do
        log "INFO" "Download attempt $attempt of $max_attempts for $file."
        # Check if file exists and is valid (simple tar -tf check)
        if [[ -f "$download_path" ]]; then
            log "INFO" "File $download_path already exists. Verifying integrity..."
            if tar -tf "$download_path" &>/dev/null; then
                log "INFO" "Existing file $download_path seems valid. Skipping download."
                if [[ "$dry_run" -eq 0 ]]; then
                    if ! verify_checksum "$download_path" "$version" "$url"; then
                        log "WARNING" "Checksum verification failed for existing file $download_path. Will attempt re-download."
                        rm -f "$download_path" || { log "ERROR" "Failed to remove corrupted existing file: $download_path"; return 1; }
                    else
                        log "INFO" "Checksum for existing file $download_path verified."
                        return 0 # File exists and is valid
                    fi
                else
                    log "INFO" "Dry run: Would verify checksum for existing file $download_path"
                    return 0
                fi
            else
                log "WARNING" "Existing file $download_path appears to be corrupted. Removing and retrying download..."
                if [[ "$keep_build_dir" -eq 0 || "$dry_run" -eq 0 ]]; then # Remove if not keeping or not dry run
                    rm -f "$download_path" || { log "ERROR" "Failed to remove corrupted existing file: $download_path"; return 1; }
                else
                    log "WARNING" "Keeping corrupted file $download_path due to -k flag. Please remove manually and try again."
                    return 1
                fi
            fi
        fi # End of existing file check

        # File does not exist or was removed, proceed to download
        if [[ ! -f "$download_path" ]]; then
            log "INFO" "Downloading $file from $url ..."
            if [[ "$dry_run" -eq 1 ]]; then
                log "INFO" "Dry run: would download $url to $download_path"
                return 0 # Simulate successful download for dry run
            fi
            # Use wget with progress, timeout, and continue options
            # -T for timeout, -c for continue
            download_status=0
            gnu_wget --progress=bar:force:noscroll -T 60 -c -O "$download_path" "$url" || download_status=$?
            if (( download_status != 0 )); then
                log "WARNING" "Download attempt $attempt for $file failed (wget exit code: $download_status)."
                if [[ "$keep_build_dir" -eq 0 ]]; then
                    # Remove partial download if not keeping build dir
                    log "INFO" "Removing potentially partial download: $download_path"
                    rm -f "$download_path"
                else
                    log "WARNING" "Keeping potentially partial download $download_path due to -k flag."
                fi
                
                if [[ $attempt -eq $max_attempts ]]; then
                    fail "Failed to download $file after $max_attempts attempts. Please check network or URL: $url"
                fi
                log "INFO" "Retrying download in 5 seconds..."
                sleep 5
                ((attempt += 1))
                continue # Retry download
            else
                log "INFO" "Successfully downloaded $file."
                # Verify integrity of newly downloaded file
                if ! tar -tf "$download_path" &>/dev/null; then
                    log "WARNING" "Downloaded file $download_path is corrupted after successful wget."
                     if [[ "$keep_build_dir" -eq 0 ]]; then
                        log "INFO" "Removing corrupted download: $download_path"
                        rm -f "$download_path"
                    else
                        log "WARNING" "Keeping corrupted download $download_path due to -k flag."
                    fi
                    if [[ $attempt -eq $max_attempts ]]; then
                         fail "Failed to download a valid $file after $max_attempts attempts (corrupted after download)."
                    fi
                    log "INFO" "Retrying download for corrupted file..."
                    sleep 2
                    ((attempt += 1))
                    continue # Retry download
                else
                    log "INFO" "Downloaded file $download_path integrity verified (tar -tf)."
                    # Perform checksum verification
                    if ! verify_checksum "$download_path" "$version" "$url"; then
                         fail "Checksum verification failed for downloaded file $download_path" # fail will exit
                    fi
                    return 0 # Successful download and verification
                fi
            fi
        fi # End of ! -f download_path
    done # End of while loop

    # Should not be reached if download succeeds or fails definitively
    fail "Failed to download $file after $max_attempts attempts (unexpected state)."
}


create_symlinks() {
    local version short_version install_dir symlink_target_dir symlink_count skipped_symlinks
    local base_symlink_name symlink_path
    version="$1" # Full version string
    short_version="${version%%.*}"
    
    if [[ -z "$user_prefix" ]]; then
        install_dir="/usr/local/programs/gcc-$version"
    else
        install_dir="${user_prefix%/}/gcc-$version"
    fi

    symlink_target_dir="/usr/local/bin" # Standard location for user-installed symlinks

    if [[ ! -d "$install_dir/bin" ]]; then
        log "WARNING" "Installation binary directory $install_dir/bin not found for GCC $version. Cannot create symlinks."
        return
    fi

    log "INFO" "Creating symlinks in $symlink_target_dir for GCC $version executables from $install_dir/bin..."
    log "INFO" "Note: Symlinks will be like 'gcc' (pointing to gcc-$short_version if suffix was used and trimmed) or 'gcc-$short_version'."

    # Ensure symlink target directory exists and is writable by current user (or sudo will handle it)
    if [[ ! -d "$symlink_target_dir" ]]; then
        log "WARNING" "$symlink_target_dir does not exist. Attempting to create."
        # Try creating with sudo, as /usr/local/bin often requires it
        if ! verbose_logging_cmd sudo mkdir -p "$symlink_target_dir"; then
            log "ERROR" "Failed to create symlink target directory $symlink_target_dir. Check permissions."
            return
        fi
    fi
     if [[ ! -w "$symlink_target_dir" ]]; then
        log "INFO" "$symlink_target_dir is not writable by current user. Sudo will be used for symlinks."
    fi


    symlink_count=0
    local -a created_symlinks=()
    skipped_symlinks=0

    # Iterate over executables in the installation's bin directory
    # We expect binaries to be named e.g. gcc-13, g++-13 after --program-suffix and trimming
    pushd "$install_dir/bin" >/dev/null || { log "ERROR" "Failed to cd to $install_dir/bin"; return; }
    for executable_in_path in * ; do
        if [[ -f "$executable_in_path" && -x "$executable_in_path" ]]; then
            # Determine the base name for the symlink
            # e.g., if file is "gcc-13", symlink could be "gcc" or "gcc-13"
            # If file is "gcov-tool-13", symlink could be "gcov-tool" or "gcov-tool-13"
            base_symlink_name="${executable_in_path%-"$short_version"}" # try removing suffix "gcc-13" -> "gcc"
            
            # If removing suffix results in empty name or same name (no suffix), use original name
            if [[ -z "$base_symlink_name" || "$base_symlink_name" == "$executable_in_path" ]]; then
                 base_symlink_name="$executable_in_path" # e.g. for 'gfortran' if it was an unsuffixed binary
            fi

            # Create symlink without version suffix if it makes sense (e.g. gcc, g++)
            # Also create versioned symlink (e.g. gcc-13)
            local -a symlinks_to_try=()
            symlinks_to_try+=("$base_symlink_name") # e.g., gcc
            if [[ "$base_symlink_name" != "$executable_in_path" ]]; then # if "gcc" is different from "gcc-13"
                symlinks_to_try+=("$executable_in_path") # e.g., gcc-13
            fi
            
            for symlink_name in "${symlinks_to_try[@]}"; do
                symlink_path="$symlink_target_dir/$symlink_name"
                # Check if a conflicting file/symlink already exists
                if [[ -e "$symlink_path" && ! -L "$symlink_path" ]]; then
                    log "WARNING" "A non-symlink file already exists at $symlink_path. Skipping symlink creation for $symlink_name."
                    ((skipped_symlinks += 1))
                    continue
                fi
                # If it's a symlink, check if it already points to the correct executable
                if [[ -L "$symlink_path" && "$(readlink -f "$symlink_path")" == "$(readlink -f "$executable_in_path")" ]]; then
                    log "INFO" "Symlink $symlink_path already exists and points to the correct executable. Skipping."
                    ((skipped_symlinks += 1))
                    continue
                fi

                if [[ "$dry_run" -eq 1 ]]; then
                    log "INFO" "Dry run: would create/update symlink: sudo ln -sfnT -- $install_dir/bin/$executable_in_path $symlink_path"
                    ((symlink_count += 1))
                else
                    log "INFO" "Creating symlink: $symlink_path -> $install_dir/bin/$executable_in_path"
                    if verbose_logging_cmd sudo ln -sfnT -- "$install_dir/bin/$executable_in_path" "$symlink_path"; then
                        created_symlinks+=("$symlink_path")
                        ((symlink_count += 1))
                    else
                        log "ERROR" "Failed to create symlink $symlink_path"
                    fi
                fi
            done
        fi
    done
    popd >/dev/null

    if [[ "$symlink_count" -gt 0 ]]; then
        log "INFO" "Created/updated $symlink_count symlinks for GCC $version in $symlink_target_dir."
        [[ "$verbose" -eq 1 && ${#created_symlinks[@]} -gt 0 ]] && log "DEBUG" "Symlinks: ${created_symlinks[*]}"
    else
        log "INFO" "No new symlinks were created for GCC $version."
    fi
    [[ "$skipped_symlinks" -gt 0 ]] && log "INFO" "$skipped_symlinks symlinks were skipped (e.g. already exist or conflict)."
    return 0
}


install_dependencies() {
    log "INFO" "Checking and installing system dependencies..."
    # Core build tools, compilers for bootstrap, and common libraries
    # Broader list, some might be build-essential dependencies
    local -a required_pkgs=() pkgs_to_install=()
    required_pkgs=(
        build-essential # Installs gcc, g++, make, dpkg-dev etc.
        binutils # For as, ld
        gawk m4 flex bison texinfo patch # GNU utilities for configure/build
        curl wget # For downloading sources
        ca-certificates gpgv # For HTTPS downloads and GNU signature checks
        ccache # To speed up recompilations
        libtool libtool-bin autoconf automake # Autotools
        zlib1g-dev # For zlib
        libisl-dev # For ISL (Graphite loop optimizations)
        libzstd-dev # For zstd compression, if GCC enables it
    )

    if [[ "$enable_multilib_flag" -eq 1 && "$target_arch" == "x86_64-linux-gnu" ]]; then
        log "INFO" "Multilib flag is set, adding i386 development packages to dependency list."
        required_pkgs+=(libc6-dev-i386) # linux-libc-dev:i386 might be too specific or problematic
                                        # Ensure the system compiler can handle this.
    fi

    log "INFO" "Checking status of required packages: ${required_pkgs[*]}"
    for pkg in "${required_pkgs[@]}"; do
        # dpkg-query is faster for checking individual packages
        if ! dpkg-query -W -f='${Status}' "$pkg" 2>/dev/null | grep -q "ok installed"; then
            log "INFO" "Package $pkg is not installed."
            pkgs_to_install+=("$pkg")
        fi
    done

    if [[ "${#pkgs_to_install[@]}" -gt 0 ]]; then
        log "INFO" "Missing required packages: ${pkgs_to_install[*]}"
        if [[ "$dry_run" -eq 1 ]]; then
            log "INFO" "Dry run: would attempt to install ${pkgs_to_install[*]}"
        else
            log "INFO" "Attempting to install missing packages. This may require sudo password."
            if ! verbose_logging_cmd sudo apt-get update; then
                fail "Failed to update package lists (apt-get update)."
            fi
            if ! verbose_logging_cmd sudo DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends "${pkgs_to_install[@]}"; then
                fail "Failed to install some required packages: ${pkgs_to_install[*]}. Please install them manually and retry."
            fi
            log "INFO" "Successfully installed missing packages."
        fi
    else
        log "INFO" "All required system dependencies appear to be installed."
    fi
}

download_gcc_prerequisites() {
    local recipe tools_dir downloader downloader_path status agent
    agent=$(chrome_user_agent) || return 1
    recipe="$1"
    [[ -x "$recipe" ]] || { log "ERROR" "Missing executable prerequisite recipe: $recipe"; return 1; }
    tools_dir=$(mktemp -d "$build_dir/prerequisite-tools.XXXXXX") || return 1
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
        if [[ "$downloader" == curl ]]; then
            printf 'exec %q -q --fail --location --show-error --connect-timeout 15 --max-time 600 --retry 3 --proto "=https" --proto-redir "=https" --user-agent %q %s\n' \
                "$downloader_path" "$agent" "\"\${args[@]}\"" >> "$tools_dir/$downloader"
        else
            printf 'exec %q --no-config --timeout=30 --tries=3 --user-agent=%q %s\n' \
                "$downloader_path" "$agent" "\"\${args[@]}\"" >> "$tools_dir/$downloader"
        fi
        chmod 700 "$tools_dir/$downloader"
    done
    # Upstream still verifies its prerequisites against the signed source's checksums.
    if PATH="$tools_dir:$PATH" verbose_logging_cmd "$recipe"; then
        status=0
    else
        status=$?
    fi
    rm -rf -- "$tools_dir"
    return "$status"
}

get_latest_gcc_release_version() {
    local major_version cache_file cache_age_seconds cache_timestamp current_time age
    local cached_release_version ftp_url latest_release_version listing
    major_version="$1" # e.g., 13
    cache_file="$build_dir/.gcc_version_cache"
    cache_age_seconds=3600  # Cache for 1 hour

    # Create cache directory if it doesn't exist
    mkdir -p "$build_dir" || { log "ERROR" "Failed to create cache directory $build_dir"; return 1; }

    # Check if cache exists and is fresh
    if [[ -f "$cache_file" ]]; then
        cache_timestamp=$(stat -c %Y "$cache_file" 2>/dev/null || date +%s) # Get mod time or current if error
        current_time=$(date +%s)
        age=$((current_time - cache_timestamp))

        if [[ $age -lt $cache_age_seconds ]]; then
            # Use cached version if available for this major version
            cached_release_version=$(grep "^gcc-${major_version}:" "$cache_file" | cut -d: -f2 || true)
            if [[ -n "$cached_release_version" ]]; then
                log "INFO" "Using cached latest release for GCC $major_version: $cached_release_version (cache age: $age seconds)"
                echo "$cached_release_version"
                return 0
            fi
        else
            log "INFO" "Cache file $cache_file is stale (age: $age seconds). Refreshing."
        fi
    fi

    log "INFO" "Fetching latest release version for GCC $major_version from ftp.gnu.org..."
    ftp_url="https://ftp.gnu.org/gnu/gcc/"
    
    # Fetch directory listing, filter for gcc-MAJOR.MINOR.PATCH/, sort, and get the last one.
    # Regex matches gcc-MAJOR. (any digits for minor/patch) /
    # Example: gcc-13.2.0/
    # The sed commands strip "gcc-" and the trailing "/"
    if ! listing=$(gnu_curl -fsSL "$ftp_url"); then
        log "ERROR" "Failed to fetch directory listing from $ftp_url"
        return 1
    fi

    latest_release_version=$(echo "$listing" |
                            grep -oP "gcc-${major_version}\.[0-9]+\.[0-9]+/" |
                            sed -e 's/gcc-//' -e 's/\///' |
                            sort -rV | sed -n '1p'
                        )

    if [[ -n "$latest_release_version" ]]; then
        log "INFO" "Latest release found for GCC $major_version: $latest_release_version"
        # Update cache: Remove old entry for this major version and add new one
        if [[ -f "$cache_file" ]]; then
            sed -i "/^gcc-${major_version}:/d" "$cache_file" # Remove old entry
        fi
        echo "gcc-${major_version}:$latest_release_version" >> "$cache_file"
        echo "$latest_release_version"
        return 0
    else
        log "ERROR" "Failed to determine the latest release for GCC $major_version from $ftp_url."
        return 1
    fi
}


post_build_cleanup_and_config() {
    local version_string short_version install_prefix libexec_subdir candidate_dir ld_conf_file
    local lib_path lib64_path ld_paths_added
    version_string="$1" # Full version e.g. 13.2.0
    short_version="${version_string%%.*}" # e.g. 13
    if [[ -z "$user_prefix" ]]; then
        install_prefix="/usr/local/programs/gcc-$version_string"
    else
        install_prefix="${user_prefix%/}/gcc-$version_string"
    fi

    log "INFO" "Performing post-build tasks for GCC $version_string installed at $install_prefix..."

    # Run libtool --finish
    # Path for libexec varies: $install_prefix/libexec/gcc/$target_arch/$version_string or $install_prefix/libexec/gcc/$pc_type/$short_version
    # The actual path for libtool --finish is often where cc1, cc1plus etc. are.
    libexec_subdir="$install_prefix/libexec/gcc/$target_arch/$version_string" # Common pattern
     if [[ ! -d "$libexec_subdir" ]]; then
        # Fallback to using short_version if full version_string dir doesn't exist
        libexec_subdir="$install_prefix/libexec/gcc/$target_arch/$short_version"
        if [[ ! -d "$libexec_subdir" ]]; then
            log "WARNING" "Could not find standard libexec directory for libtool --finish at $libexec_subdir or with full version string. Probing..."
            # More robustly find a likely candidate directory
            candidate_dir=$(find "$install_prefix/libexec/gcc/" -mindepth 2 -maxdepth 2 -type d -name "$short_version" -print -quit || find "$install_prefix/libexec/gcc/" -mindepth 2 -maxdepth 2 -type d -name "$version_string" -print -quit)
            if [[ -n "$candidate_dir" && -d "$candidate_dir" ]]; then
                libexec_subdir="$candidate_dir"
                log "INFO" "Found candidate libexec dir: $libexec_subdir"
            else
                log "ERROR" "Failed to find a suitable directory for libtool --finish under $install_prefix/libexec/gcc/. Skipping libtool --finish."
                libexec_subdir="" # Ensure it's empty so we don't proceed
            fi
        fi
    fi

    if [[ -n "$libexec_subdir" && -d "$libexec_subdir" ]]; then
        if [[ "$dry_run" -eq 1 ]]; then
            log "INFO" "Dry run: would run sudo libtool --finish $libexec_subdir"
        else
            log "INFO" "Running libtool --finish in $libexec_subdir"
            if ! verbose_logging_cmd sudo libtool --finish "$libexec_subdir"; then
                log "WARNING" "libtool --finish command failed for $libexec_subdir. This might or might not be critical."
            else
                log "INFO" "libtool --finish completed successfully for $libexec_subdir."
            fi
        fi
    else
        log "WARNING" "Skipped libtool --finish as a suitable directory was not found for GCC $version_string."
    fi

    # Update dynamic linker cache
    log "INFO" "Updating dynamic linker cache for GCC $version_string libraries..."
    ld_conf_file="/etc/ld.so.conf.d/custom-gcc-$version_string.conf"
    lib_path="$install_prefix/lib"
    lib64_path="$install_prefix/lib64" # Common for 64-bit systems

    if [[ "$dry_run" -eq 1 ]]; then
        [[ -d "$lib_path" ]] && log "INFO" "Dry run: would add $lib_path to $ld_conf_file"
        [[ -d "$lib64_path" ]] && log "INFO" "Dry run: would add $lib64_path to $ld_conf_file"
        log "INFO" "Dry run: would run sudo ldconfig"
    else
        # Create/update ld.so.conf.d file
        # Ensure we have permissions to write to /etc/ld.so.conf.d/
        # Check if directory exists and is writable (usually requires sudo)
        if [[ ! -w "$(dirname "$ld_conf_file")" ]]; then
            log "INFO" "$(dirname "$ld_conf_file") is not writable by current user. Sudo will be used."
        fi
        
        # Clear existing conf file for this version to avoid duplicates if script re-run
        verbose_logging_cmd sudo rm -f "$ld_conf_file"

        ld_paths_added=0
        if [[ -d "$lib_path" ]]; then
            if echo "$lib_path" | verbose_logging_cmd sudo tee -a "$ld_conf_file" >/dev/null; then
                log "INFO" "Added $lib_path to $ld_conf_file"
                ((ld_paths_added += 1))
            else
                log "ERROR" "Failed to add $lib_path to $ld_conf_file"
            fi
        fi
        if [[ -d "$lib64_path" ]]; then
             if echo "$lib64_path" | verbose_logging_cmd sudo tee -a "$ld_conf_file" >/dev/null; then
                log "INFO" "Added $lib64_path to $ld_conf_file"
                ((ld_paths_added += 1))
            else
                log "ERROR" "Failed to add $lib64_path to $ld_conf_file"
            fi
        fi

        if [[ "$ld_paths_added" -gt 0 ]]; then
            log "INFO" "Running ldconfig to update linker cache..."
            if ! verbose_logging_cmd sudo ldconfig; then
                log "ERROR" "sudo ldconfig failed. Dynamic linker cache might not be up-to-date."
            else
                log "INFO" "ldconfig completed successfully."
            fi
        else
            log "INFO" "No library paths found in $install_prefix/lib or $install_prefix/lib64. ld.so.conf.d file not created/updated."
        fi
    fi

    # Create symlinks for executables
    create_symlinks "$version_string"
    
    # Create additional soft links for pkgconfig files
    create_additional_pkgconfig_links "$install_prefix"
}

create_additional_pkgconfig_links() {
    local install_prefix pkgconfig_source_dir pkgconfig_target_dir pc_files_count linked_count
    local base_name target_link
    install_prefix="$1"
    pkgconfig_source_dir="$install_prefix/lib/pkgconfig"
    pkgconfig_target_dir="/usr/local/lib/pkgconfig" # A common place

    log "INFO" "Checking for pkg-config files in $pkgconfig_source_dir to link to $pkgconfig_target_dir."

    if [[ ! -d "$pkgconfig_source_dir" ]]; then
        log "INFO" "No pkgconfig directory found at $pkgconfig_source_dir. Skipping linking of .pc files."
        return
    fi
    
    if [[ "$dry_run" -eq 1 ]]; then
        # Count potential files for dry run log
        pc_files_count=$(find "$pkgconfig_source_dir" -type f -name '*.pc' 2>/dev/null | wc -l)
        if [[ "$pc_files_count" -gt 0 ]]; then
            log "INFO" "Dry run: would find $pc_files_count .pc files in $pkgconfig_source_dir and attempt to symlink them to $pkgconfig_target_dir."
        else
            log "INFO" "Dry run: no .pc files found in $pkgconfig_source_dir."
        fi
        return
    fi

    # Ensure target directory exists
    if [[ ! -d "$pkgconfig_target_dir" ]]; then
        log "INFO" "Pkgconfig target directory $pkgconfig_target_dir does not exist. Attempting to create with sudo."
        verbose_logging_cmd sudo mkdir -p "$pkgconfig_target_dir" || {
            log "ERROR" "Failed to create pkgconfig target directory $pkgconfig_target_dir. Skipping .pc file linking."
            return
        }
    fi
    
    linked_count=0
    find "$pkgconfig_source_dir" -type f -name '*.pc' | while IFS= read -r pc_file; do
        base_name=$(basename "$pc_file")
        target_link="$pkgconfig_target_dir/$base_name"
        
        # Check if a conflicting file/symlink already exists
        if [[ -e "$target_link" && ! -L "$target_link" ]]; then
            log "WARNING" "A non-symlink file already exists at $target_link. Skipping symlink for $pc_file."
            continue
        fi
        if [[ -L "$target_link" && "$(readlink -f "$target_link")" == "$(readlink -f "$pc_file")" ]]; then
            log "INFO" "Pkgconfig symlink $target_link already exists and is correct. Skipping."
            continue
        fi

        log "INFO" "Linking $pc_file to $target_link"
        if verbose_logging_cmd sudo ln -sfnT -- "$pc_file" "$target_link"; then
            ((linked_count += 1))
        else
            log "ERROR" "Failed to link $pc_file to $target_link."
        fi
    done

    if [[ "$linked_count" -gt 0 ]]; then
        log "INFO" "Successfully linked $linked_count pkg-config (.pc) files to $pkgconfig_target_dir."
    else
        log "INFO" "No new pkg-config files were linked from $pkgconfig_source_dir."
    fi
}


build_status_log() {
    local package version status
    package="$1"
    version="$2"
    status="$3" # e.g., "SUCCESS", "FAILURE", "CONFIG_START", "BUILD_START", "INSTALL_START"
    log "INFO" "STATUS: Package: $package, Version: $version, Stage: $status"
}


cleanup_temporary_folders() {
    if [[ "$keep_build_dir" -eq 1 ]]; then
        log "INFO" "Keeping temporary build folders in $build_dir as requested via -k or --keep-build-dir."
        return 0
    fi
    
    if [[ "$dry_run" -eq 1 ]]; then
        # The preview creates its own private workspace and release cache.
        rm -rf -- "$build_dir"
        return 0
    fi

    if [[ -d "$build_dir" ]]; then
        log "INFO" "Cleaning up temporary build directory: $build_dir..."
        # Be careful not to delete log file if it's inside build_dir (it shouldn't be by default)
        # or saved binaries if they were put there.
        # This removes the entire $build_dir. User should save binaries elsewhere or use -k.
        if sudo rm -rf "$build_dir"; then
            log "INFO" "Successfully removed temporary build directory $build_dir."
        else
            # Attempt to remove contents first if rm -rf on directory fails (e.g. due to busy sub-mount)
            log "WARNING" "Failed to remove $build_dir directly. Attempting to remove its contents..."
            if sudo find "$build_dir" -mindepth 1 -delete; then
                 sudo rm -rf "$build_dir" # Try removing the empty dir again
                 log "INFO" "Successfully removed contents of $build_dir."
            else
                fail "Failed to clean up temporary build directory $build_dir or its contents. Please remove it manually."
            fi
        fi
    else
        log "INFO" "Temporary build directory $build_dir not found. No cleanup needed or already cleaned."
    fi
}

install_required_autoconf() {
    if ! command -v autoconf &>/dev/null; then
        log "WARNING" "autoconf not found. It should have been installed by install_dependencies. Check system."
    else
        local autoconf_version
        autoconf_version=$(autoconf --version | sed -n '1p')
        log "INFO" "Found autoconf: $autoconf_version. Assuming it's sufficient."
    fi
}

select_gcc_versions_to_build() {
    local choice single_choice_idx custom_input custom_input_no_spaces start end entry i v
    local -a raw_entries=() sorted_unique_versions=()
    # selected_versions is a global array
    selected_versions=() # Clear previous selections if any

    echo -e "\n${GREEN}Select the GCC major version(s) to install (available: ${versions[*]}):${NC}" >&3
    echo -e "${CYAN}1. A single major version${NC}" >&3
    echo -e "${CYAN}2. Multiple major versions (comma-separated or ranges, e.g., 12,14 or 11-13)${NC}" >&3
    echo -e "${CYAN}3. All available major versions${NC}" >&3
    echo >&3 # Newline for readability

    while true; do
        read -r -p "Enter your choice (1-3): " choice || fail "No GCC selection received."
        if [[ "$choice" =~ ^[1-3]$ ]]; then
            break
        fi
        echo -e "${RED}Invalid choice. Please enter 1, 2, or 3.${NC}" >&3
    done

    case "$choice" in
        1)
            echo -e "\n${GREEN}Available GCC major versions:${NC}" >&3
            for ((i=0; i<${#versions[@]}; i++)); do
                echo -e "${CYAN}$((i+1)). GCC ${versions[i]}${NC}" >&3
            done
            echo >&3
            while true; do
                read -r -p "Enter the number for the GCC version you want (1-${#versions[@]}): " single_choice_idx || fail "No GCC selection received."
                if [[ "$single_choice_idx" =~ ^[1-9][0-9]*$ ]] && \
                   ((single_choice_idx >= 1 && single_choice_idx <= ${#versions[@]})); then
                    selected_versions+=("${versions[$((single_choice_idx-1))]}")
                    break
                fi
                echo -e "${RED}Invalid selection. Please enter a number between 1 and ${#versions[@]}.${NC}" >&3
            done
            ;;
        2)
            while true; do
                read -r -p "Enter comma-separated versions or ranges (e.g., 11,14 or 10-12): " custom_input || fail "No GCC selection received."
                if [[ -z "$custom_input" ]]; then
                    echo -e "${RED}Input cannot be empty.${NC}" >&3
                    continue
                fi
                # Basic validation for allowed characters
                if [[ "$custom_input" =~ ^[0-9,\ -]+$ ]]; then # Allow digits, commas, hyphens, spaces
                    # Remove spaces for easier parsing
                    custom_input_no_spaces=${custom_input// /}
                    break
                fi
                echo -e "${RED}Invalid input format. Please use only numbers, commas, hyphens, and spaces (e.g., 11, 14 or 10-12).${NC}" >&3
            done
            
            IFS=',' read -ra raw_entries <<< "$custom_input_no_spaces"
            for entry in "${raw_entries[@]}"; do
                if [[ $entry =~ ^([0-9]+)-([0-9]+)$ ]]; then # Range: X-Y
                    start=${BASH_REMATCH[1]}
                    end=${BASH_REMATCH[2]}
                    if (( 10#$start > 10#$end )); then
                        log "WARNING" "Invalid range $entry. Skipping."
                        continue
                    fi
                    for v in "${versions[@]}"; do
                        if (( v >= 10#$start && v <= 10#$end )); then
                            selected_versions+=("$v")
                        fi
                    done
                elif [[ $entry =~ ^[0-9]+$ ]]; then # Single number
                    if [[ " ${versions[*]} " == *" $entry "* ]]; then
                        selected_versions+=("$entry")
                    else
                        log "WARNING" "Major version $entry is not available and will be skipped."
                    fi
                else
                    log "WARNING" "Invalid entry '$entry'. Skipping."
                fi
            done
            ;;
        3)
            log "INFO" "Selected all available GCC major versions."
            selected_versions=("${versions[@]}")
            ;;
    esac

    # Deduplicate selected_versions and sort them
    if [[ "${#selected_versions[@]}" -gt 0 ]]; then
        mapfile -t sorted_unique_versions < <(printf "%s\n" "${selected_versions[@]}" | sort -un)
        selected_versions=("${sorted_unique_versions[@]}")
        log "INFO" "Final selected GCC major versions to build: ${selected_versions[*]}"
    else
        fail "No valid GCC major versions were selected. Exiting."
    fi
}

build_gcc_version() {
    local full_version_string major_version install_prefix gcc_source_dir gcc_build_dir gcc_tarball
    local gcc_download_url threads make_start_time make_end_time make_duration
    local duration_human_readable
    full_version_string="$1" # e.g., 13.2.0
    major_version="${full_version_string%%.*}" # e.g., 13
    gcc_source_dir="$workspace/gcc-$full_version_string"
    gcc_build_dir="$gcc_source_dir/build-gcc" # Separate build dir inside source tree

    build_status_log "GCC" "$full_version_string" "BUILD_PROCESS_START"

    if [[ -z "$user_prefix" ]]; then
        install_prefix="/usr/local/programs/gcc-$full_version_string"
    else
        install_prefix="${user_prefix%/}/gcc-$full_version_string" # Ensure no double slashes
    fi
    log "INFO" "Installation prefix for GCC $full_version_string will be: $install_prefix"

    if [[ -L $install_prefix ]]; then
        fail "Refusing to install through a linked prefix: $install_prefix"
    fi

    # --- Download GCC Source ---
    gcc_tarball="gcc-$full_version_string.tar.xz"
    gcc_download_url="https://ftp.gnu.org/gnu/gcc/gcc-$full_version_string/$gcc_tarball"
    if ! download_source_file "$gcc_download_url" "$full_version_string"; then
        fail "Failed to download or verify GCC $full_version_string source."
    fi

    if [[ "$dry_run" -eq 1 ]]; then
        log "INFO" "Dry run: Would proceed to extract, configure, build, and install GCC $full_version_string."
        build_status_log "GCC" "$full_version_string" "DRY_RUN_COMPLETE"
        return 0 # End of dry run for this version
    fi

    # --- Extract Source ---
    build_status_log "GCC" "$full_version_string" "EXTRACT_START"
    log "INFO" "Extracting $gcc_tarball to $workspace..."
    # Clean up old source dir first to ensure fresh extraction
    if [[ -d "$gcc_source_dir" ]]; then
        log "INFO" "Removing existing source directory: $gcc_source_dir"
        rm -rf "$gcc_source_dir" || fail "Failed to remove existing source directory: $gcc_source_dir"
    fi
    if ! verbose_logging_cmd tar -Jxf "$build_dir/$gcc_tarball" -C "$workspace"; then
        fail "Failed to extract $gcc_tarball."
    fi
    log "INFO" "Successfully extracted GCC $full_version_string to $gcc_source_dir"
    build_status_log "GCC" "$full_version_string" "EXTRACT_SUCCESS"

    cd "$gcc_source_dir" || fail "Failed to change directory to $gcc_source_dir"

    # --- Download Prerequisites ---
    build_status_log "GCC" "$full_version_string" "PREREQUISITES_DOWNLOAD_START"
    log "INFO" "Downloading GCC prerequisites using ./contrib/download_prerequisites..."
    if [[ -f "./contrib/download_prerequisites" ]]; then
        # Some older GCC versions might not have this script or might have issues with it.
        # Modify environment for the script if necessary (e.g., proxy)
        # HTTP_PROXY="$http_proxy" HTTPS_PROXY="$https_proxy" FTP_PROXY="$ftp_proxy" 
        if ! download_gcc_prerequisites "$gcc_source_dir/contrib/download_prerequisites"; then
            fail "GCC prerequisite downloads or checksum checks failed. Configuration was stopped."
        else
            log "INFO" "Successfully downloaded prerequisites."
            build_status_log "GCC" "$full_version_string" "PREREQUISITES_DOWNLOAD_SUCCESS"
        fi
    else
        fail "The signed GCC source has no prerequisite download recipe."
    fi
    
    # --- Configure GCC ---
    build_status_log "GCC" "$full_version_string" "CONFIGURE_START"
    log "INFO" "Configuring GCC $full_version_string..."
    # Create a separate build directory (out-of-source build is recommended)
    rm -rf "$gcc_build_dir" # Clean previous attempt
    mkdir -p "$gcc_build_dir" || fail "Failed to create build directory: $gcc_build_dir"
    cd "$gcc_build_dir" || fail "Failed to change directory to $gcc_build_dir"

    local -a configure_options=()
    # Common options for all versions
    # Using detected $target_arch for build, host, target for native compilation
    configure_options+=(
        "--prefix=$install_prefix"
        "--build=$target_arch"
        "--host=$target_arch"
        "--target=$target_arch"
        "--enable-languages=all" # Build all supported languages; can be restricted e.g. c,c++,fortran,lto,ada,go,d
        "--disable-bootstrap"    # Faster build, assumes a working C/C++ compiler is present. For robust production, bootstrap is better.
        "--enable-checking=release" # Minimal checks for release build
        "--disable-nls"          # No native language support (smaller, faster build)
        "--enable-shared"        # Build shared libraries
        "--enable-threads=posix" # Enable POSIX threads
        "--with-system-zlib"     # Use system zlib
        # ISL is usually needed for Graphite loop optimizations
        "--with-isl=/usr"        # Assuming libisl-dev is installed at /usr
        # Multilib option based on flag
        # Default is often --disable-multilib if not specified, but explicitly set for clarity
        # Note: some targets/configs might not support multilib or it might be default.
    )
    if [[ "$enable_multilib_flag" -eq 1 ]]; then
        configure_options+=("--enable-multilib")
        log "INFO" "Multilib support is explicitly enabled for GCC configure."
    else
        configure_options+=("--disable-multilib")
        log "INFO" "Multilib support is explicitly disabled for GCC configure."
    fi

    # Tuning: generic or native
    if [[ "$generic_build" -eq 1 ]]; then
        configure_options+=("--with-tune=generic")
    elif [[ "$target_arch" == "x86_64"* || "$target_arch" == "amd64"* ]]; then
        # For x86_64, 'native' might be too specific if binaries are moved.
        # 'generic' or a specific family like 'haswell', 'skylake' etc. could be better for wider use.
        # Let's default to generic if not march=native in CFLAGS, or allow GCC to pick.
        # If CFLAGS has march=native, GCC configure usually respects that for internal compiler build.
        # No specific --with-tune=native as it can be problematic.
        log "INFO" "Using CFLAGS/CXXFLAGS for tuning (e.g. -march=native if set), or GCC defaults."
    fi

    # Static build specific configure options (less common for full GCC)
    if [[ "$static_build" -eq 1 ]]; then
        log "INFO" "Static build requested: Adding LDFLAGS for static linking to configure and possibly other flags."
        # LDFLAGS="-static" is already set in environment if static_build=1
        # Some recommend --disable-shared --enable-static for a truly static toolchain, but this can be complex.
        # For now, relying on LDFLAGS and will see. Full static GCC is tricky.
        # May need to adjust for libstdc++ static linking: --with-default-libstdcxx-abi=static (?)
    fi
    
    # Add CUDA offload target if nvcc was found
    [[ -n "$cuda_check" ]] && configure_options+=("$cuda_check")

    # Program prefix/suffix to version binaries, e.g., gcc-13, g++-13
    # $target_arch-gcc-$major_version is also common if prefix is used.
    # We will use suffix only, and trim_binaries will handle general $target_arch prefix later if it appears.
    # configure_options+=("--program-prefix=${target_arch}-") # Avoid this if trim_binaries is used for this
    configure_options+=("--program-suffix=-$major_version")
    configure_options+=("--with-gcc-major-version-only") # For libdir naming like lib/gcc/13 instead of lib/gcc/13.2.0

    # Add any version-specific configure options
    case "$major_version" in
        9|10|11) 
            # Older versions might have different defaults or supported options
            # Example: --enable-default-pie might not be default or supported.
            configure_options+=("--enable-default-pie") # Position Independent Executables by default
            configure_options+=("--enable-gnu-unique-object")
            ;;
        12) 
            configure_options+=("--enable-default-pie")
            configure_options+=("--enable-gnu-unique-object")
            configure_options+=("--with-link-serialization=2") # Improves LTO link times
            ;;
        13|14) 
            configure_options+=("--enable-default-pie")
            configure_options+=("--enable-gnu-unique-object")
            configure_options+=("--with-link-serialization=2")
            configure_options+=("--enable-cet") # Intel Control-flow Enforcement Technology
            # --enable-host-pie might be relevant if building host tools PIE
            ;;
        15)
            # Assuming GCC 15 will be similar to 13/14 but this is speculative
            log "WARNING" "Configure options for GCC 15 are based on GCC 13/14 and are speculative."
            configure_options+=("--enable-default-pie")
            configure_options+=("--enable-gnu-unique-object")
            configure_options+=("--with-link-serialization=2")
            configure_options+=("--enable-cet")
            # Check GCC 15 documentation for any new or changed options when it's released.
            ;;
        *)  
            log "WARNING" "No version-specific configure options defined for GCC major version $major_version. Using common options."
            ;;
    esac
    
    # Log the final configure command
    log "INFO" "Running configure with options:"
    # Print each option on a new line for readability in logs
    printf " ../configure \\\n" # Relative path to configure from build dir
    for opt in "${configure_options[@]}"; do
        printf "   %s \\\n" "$opt"
    done
    printf "\n" # End of command

    # Execute configure
    if ! ../configure "${configure_options[@]}"; then
        # If configure fails, config.log in the build directory ($gcc_build_dir/config.log) is key
        log "ERROR" "GCC configure script failed. Check $gcc_build_dir/config.log for details."
        # Offer to keep build dir for inspection
        [[ "$keep_build_dir" -eq 0 ]] && log "ERROR" "To preserve build files for debugging, re-run with -k or --keep-build-dir."
        build_status_log "GCC" "$full_version_string" "CONFIGURE_FAILURE"
        fail "GCC $full_version_string configure failed." # fail exits
    fi
    log "INFO" "GCC $full_version_string configuration completed successfully."
    build_status_log "GCC" "$full_version_string" "CONFIGURE_SUCCESS"

    # --- Build GCC (make) ---
    build_status_log "GCC" "$full_version_string" "MAKE_START"
    log "INFO" "Building GCC $full_version_string (make). This will take a significant amount of time..."
    threads=$(get_make_threads)
    log "INFO" "Using $threads threads for make (make -j$threads)."

    make_start_time=$(date +%s)

    # The 'make_gcc' function from original script is refactored here
    # Simpler make call; verbose_logging_cmd handles detailed output/errors
    if ! verbose_logging_cmd make "-j$threads"; then
        log "WARNING" "Parallel make (-j$threads) failed for GCC $full_version_string."
        log "INFO" "Attempting single-threaded make (make). This will be slower."
        build_status_log "GCC" "$full_version_string" "MAKE_PARALLEL_FAILURE_RETRYING_SINGLE"
        if ! verbose_logging_cmd make; then
            make_end_time=$(date +%s)
            make_duration=$((make_end_time - make_start_time))
            log "ERROR" "Single-threaded make also failed for GCC $full_version_string after $make_duration seconds."
            log "ERROR" "Check the output above or the log file for detailed error messages from make."
            [[ "$keep_build_dir" -eq 0 ]] && log "ERROR" "To preserve build files for debugging, re-run with -k or --keep-build-dir."
            build_status_log "GCC" "$full_version_string" "MAKE_FAILURE"
            fail "GCC $full_version_string build (make) failed."
        fi
    fi
    make_end_time=$(date +%s)
    make_duration=$((make_end_time - make_start_time))
    duration_human_readable=$(printf "%02d:%02d:%02d" $((make_duration/3600)) $(( (make_duration/60)%60)) $((make_duration%60)) )
    log "INFO" "GCC $full_version_string build (make) completed successfully in $duration_human_readable (Total $make_duration seconds)."
    build_status_log "GCC" "$full_version_string" "MAKE_SUCCESS"

    # --- Install GCC (make install) ---
    build_status_log "GCC" "$full_version_string" "INSTALL_START"
    # Strip binaries in the private build tree before copying them into the prefix.
    log "INFO" "Staging GCC $full_version_string for $install_prefix"
    if ! verbose_logging_cmd make "DESTDIR=$gcc_build_dir/stage" install-strip; then
        log "ERROR" "Could not stage GCC $full_version_string."
        build_status_log "GCC" "$full_version_string" "INSTALL_FAILURE"
        fail "GCC $full_version_string installation failed."
    fi
    [[ -d $gcc_build_dir/stage$install_prefix/bin ]] || fail "The staged GCC binaries are missing."
    verbose_logging_cmd sudo mkdir -p -- "$install_prefix"
    verbose_logging_cmd sudo cp -a --no-preserve=ownership -- "$gcc_build_dir/stage$install_prefix/." "$install_prefix/"
    printf '%s\n' 'build-gcc.sh' > "$build_dir/installer-record"
    sudo install -m 0644 "$build_dir/installer-record" "$install_prefix/.gnu-installer"
    log "INFO" "GCC $full_version_string installation completed successfully to $install_prefix."
    build_status_log "GCC" "$full_version_string" "INSTALL_SUCCESS"
    
    # --- Post-installation tasks ---
    build_status_log "GCC" "$full_version_string" "POST_BUILD_TASKS_START"
    trim_binaries "$full_version_string"
    post_build_cleanup_and_config "$full_version_string"
    save_static_binaries "$full_version_string" # Save static binaries if requested
    build_status_log "GCC" "$full_version_string" "POST_BUILD_TASKS_SUCCESS"

    log "INFO" "Successfully built and installed GCC $full_version_string."
    build_status_log "GCC" "$full_version_string" "BUILD_PROCESS_SUCCESS"
    cd "$build_dir" # Return to base build dir
}

# --- Main Script Execution ---
main() {
    local overall_start_time overall_end_time overall_duration full_release_ver
    local overall_duration_human successful_builds failed_builds skipped_builds total_builds
    local full_version_string install_prefix build_status status_indicator status_color
    local installed_version gcc_features gcc_target success_rate build_dir_size log_size
    local install_path version_num
    local -a build_results=() installation_paths=()
    # Ensure original std descriptors are saved if logging is enabled later
    exec 3>&1 4>&2 

    # Parse arguments first, as they might enable debug/verbose or set log file
    parse_args "$@"
    [[ -z ${JOBS:-} || $JOBS =~ ^[1-9][0-9]*$ ]] || fail "JOBS must be a positive integer."

    # Try to determine the system's architecture triplet
    pc_type="$(gcc -dumpmachine 2>/dev/null || true)"
    if [[ -z "$pc_type" ]]; then
        # Fallback if gcc is not available or fails to report
        log "WARNING" "Could not auto-detect machine type using 'gcc -dumpmachine'."
        # Attempt to get it from 'cc'
        pc_type="$(cc -dumpmachine 2>/dev/null || true)"
        if [[ -z "$pc_type" ]]; then
            log "WARNING" "Could not auto-detect machine type using 'cc -dumpmachine'. Using default: $default_target_arch"
            pc_type="$default_target_arch"
        else
            log "INFO" "Auto-detected machine type using 'cc -dumpmachine': $pc_type"
        fi
    else
        log "INFO" "Auto-detected machine type using 'gcc -dumpmachine': $pc_type"
    fi
    target_arch="$pc_type" # Use detected pc_type as the target architecture

    log "INFO" "Machine type (pc_type/target_arch) set to: $target_arch"

    # Setup logging if -l option was used
    # This must happen after parse_args and before extensive logging
    if [[ -n "$log_file" ]]; then
        setup_logging # This will redirect stdout/stderr
    fi

    log "INFO" "Starting GCC Build Script v$SCRIPT_VERSION"
    log "INFO" "Script PID: $$"
    log "INFO" "Dry run mode: $dry_run"
    log "INFO" "Debug mode: $debug_mode"
    log "INFO" "Verbose mode: $verbose"
    log "INFO" "Keep build directory: $keep_build_dir"
    log "INFO" "Installation prefix (if set): $user_prefix"
    log "INFO" "Static build: $static_build"
    log "INFO" "Save static binaries: $save_binaries"
    log "INFO" "Optimization level for GCC build: $optimization_level"
    log "INFO" "Target architecture (pc_type/target_arch): $target_arch"


    if [[ "$EUID" -eq 0 ]]; then
        fail "This script must NOT be run as root or with sudo directly. Sudo is used internally for specific commands like 'make install' or 'apt install'."
    fi
    
    build_dir=$(mktemp -d -- /tmp/build-gcc.XXXXXX) || fail "Failed to create a private build directory."
    CCACHE_TEMPDIR="$build_dir/ccache-tmp"
    export CCACHE_TEMPDIR
    packages="$build_dir/packages"
    workspace="$build_dir/workspace"
    # Create subdirectories (packages, workspace)
    mkdir -p "$packages" "$workspace" || fail "Failed to create $packages or $workspace subdirectories."
    
    check_system_resources # Basic RAM and general disk check

    # Setup environment variables (PATH, PKG_CONFIG_PATH, CFLAGS, etc.)
    set_path
    set_pkg_config_path
    set_environment # Sets CFLAGS, LDFLAGS etc. for building GCC itself

    install_dependencies # Install build-essential, autoconf, etc.
    install_required_autoconf # Check/install specific autoconf if ever needed

    select_gcc_versions_to_build # Populates `selected_versions` array

    # Check disk space AFTER versions are selected
    check_disk_space_for_selected_versions

    if [[ "${#selected_versions[@]}" -eq 0 ]]; then
        log "INFO" "No GCC versions to build. Exiting."
        exit 0
    fi

    log "INFO" "Starting build process for selected GCC major versions: ${selected_versions[*]}"
    overall_start_time=$(date +%s)

    for major_ver in "${selected_versions[@]}"; do
        log "INFO" "--- Processing GCC major version: $major_ver ---"
        full_release_ver=$(get_latest_gcc_release_version "$major_ver")
        
        if [[ -z "$full_release_ver" ]]; then
            log "ERROR" "Could not determine the latest release for GCC $major_ver. Skipping this version."
            build_status_log "GCC" "$major_ver (Major)" "VERSION_LOOKUP_FAILURE"
            continue
        fi
        log "INFO" "Latest release for GCC $major_ver is $full_release_ver."
        
        build_gcc_version "$full_release_ver" # This function contains the full build logic per version
    done
    
    overall_end_time=$(date +%s)
    overall_duration=$((overall_end_time - overall_start_time))
    overall_duration_human=$(printf "%02d:%02d:%02d" $((overall_duration/3600)) $(( (overall_duration/60)%60)) $((overall_duration%60)) )

    log "INFO" "All selected GCC versions have been processed."
    log "INFO" "Total script execution time: $overall_duration_human (Total $overall_duration seconds)."

    log "INFO" "--- GCC Build Script Finished ---"
    
    # ==========================================================================
    # COMPREHENSIVE BUILD SUMMARY REPORT
    # ==========================================================================
    
    log "INFO" ""
    log "INFO" "┌─────────────────────────────────────────────────────────────────────────────────┐"
    log "INFO" "│                         GCC BUILD SUMMARY REPORT                               │"
    log "INFO" "└─────────────────────────────────────────────────────────────────────────────────┘"
    log "INFO" ""
    
    # Initialize tracking arrays and counters
    successful_builds=0
    failed_builds=0
    skipped_builds=0
    total_builds=${#selected_versions[@]}
    
    # Process each selected version to determine final status
    for major_ver in "${selected_versions[@]}"; do
        # Get the actual version string by calling the version lookup function
        # This will use the cache if available (1 hour cache) to avoid repeated network calls
        full_version_string=$(get_latest_gcc_release_version "$major_ver")

        # If version lookup fails, log error and skip this version in summary
        if [[ -z "$full_version_string" ]]; then
            log "ERROR" "Failed to determine version for GCC $major_ver in summary report. Skipping."
            continue
        fi
        
        # Determine installation prefix
        if [[ -z "$user_prefix" ]]; then
            install_prefix="/usr/local/programs/gcc-$full_version_string"
        else
            install_prefix="${user_prefix%/}/gcc-$full_version_string"
        fi
        
        # Check build status indicators
        build_status="UNKNOWN"
        status_indicator="[UNKNOWN]"
        status_color="$YELLOW"
        
        if [[ "$dry_run" -eq 1 ]]; then
            build_status="DRY_RUN_COMPLETED"
            status_indicator="[DRY RUN]"
            status_color="$CYAN"
            ((skipped_builds += 1))
        elif [[ -d "$install_prefix/bin" && -x "$install_prefix/bin/gcc-$major_ver" ]]; then
            # Check if GCC binary exists and is executable
            if "$install_prefix/bin/gcc-$major_ver" --version &>/dev/null; then
                build_status="SUCCESS"
                status_indicator="[OK]"
                status_color="$GREEN"
                ((successful_builds += 1))
                
                # Get installed GCC version
                installed_version=$("$install_prefix/bin/gcc-$major_ver" --version 2>/dev/null | grep -oP '\d+\.\d+\.\d+' | sed -n '1p' || true)
                if [[ -n "$installed_version" ]]; then
                    full_version_string="$installed_version"
                fi
            else
                build_status="PARTIAL_FAILURE"
                status_indicator="[PARTIAL]"
                status_color="$YELLOW"
                ((failed_builds += 1))
            fi
        elif [[ -d "$install_prefix" ]]; then
            build_status="INCOMPLETE"
            status_indicator="[INCOMPLETE]"
            status_color="$YELLOW"
            ((failed_builds += 1))
        else
            build_status="FAILED"
            status_indicator="[FAILED]"
            status_color="$RED"
            ((failed_builds += 1))
        fi
        
        # Store results for detailed display
        build_results+=("$status_indicator GCC $full_version_string - $build_status")
        installation_paths+=("$install_prefix")
        
        # Display individual result
        log "INFO" "${status_color}$status_indicator GCC $full_version_string${NC}"
        log "INFO" "   Status: $build_status"
        log "INFO" "   Location: $install_prefix"
        if [[ "$build_status" == "SUCCESS" ]]; then
            # Show compiler capabilities for successful builds
            gcc_features=$("$install_prefix/bin/gcc-$major_ver" -v 2>&1 | sed -n 's/^Configured with: //p' || true)
            gcc_features="${gcc_features:0:60}"
            [[ -n "$gcc_features" ]] && log "INFO" "   Features: ${gcc_features}..."
            
            # Show target architecture
            gcc_target=$("$install_prefix/bin/gcc-$major_ver" -dumpmachine 2>/dev/null)
            [[ -n "$gcc_target" ]] && log "INFO" "   Target: $gcc_target"
        fi
        log "INFO" ""
    done
    
    # ==========================================================================
    # SUMMARY STATISTICS
    # ==========================================================================
    
    log "INFO" "┌─────────────────────────────────────────────────────────────────────────────────┐"
    log "INFO" "│                            BUILD STATISTICS                                    │"
    log "INFO" "└─────────────────────────────────────────────────────────────────────────────────┘"
    log "INFO" ""
    log "INFO" "Total Versions Requested: $total_builds"
    log "INFO" "${GREEN}Successful Builds: $successful_builds${NC}"
    log "INFO" "${RED}Failed Builds: $failed_builds${NC}"
    if [[ "$dry_run" -eq 1 ]]; then
        log "INFO" "${CYAN}Dry Run Completed: $skipped_builds${NC}"
    fi
    log "INFO" ""
    
    # Success Rate Calculation
    if [[ $total_builds -gt 0 ]]; then
        if [[ "$dry_run" -eq 1 ]]; then
            log "INFO" "Success Rate: N/A (Dry Run Mode)"
        else
            success_rate=$(( (successful_builds * 100) / total_builds ))
            if [[ $success_rate -ge 90 ]]; then
                log "INFO" "${GREEN}Success Rate: ${success_rate}% (Excellent)${NC}"
            elif [[ $success_rate -ge 70 ]]; then
                log "INFO" "${YELLOW}Success Rate: ${success_rate}% (Good)${NC}"
            else
                log "INFO" "${RED}Success Rate: ${success_rate}% (Needs Attention)${NC}"
            fi
        fi
    fi
    
    # ==========================================================================
    # RESOURCE USAGE SUMMARY
    # ==========================================================================
    
    log "INFO" ""
    log "INFO" "┌─────────────────────────────────────────────────────────────────────────────────┐"
    log "INFO" "│                           RESOURCE USAGE                                       │"
    log "INFO" "└─────────────────────────────────────────────────────────────────────────────────┘"
    log "INFO" ""
    
    # Execution Time
    log "INFO" "Total Execution Time: $overall_duration"
    
    # Disk Space Usage
    if [[ -d "$build_dir" ]]; then
        build_dir_size=$(du -sh "$build_dir" 2>/dev/null | cut -f1)
        [[ -n "$build_dir_size" ]] && log "INFO" "Build Directory Size: $build_dir_size"
        log "INFO" "Build Directory: $build_dir"
    fi
    
    # Log File Location
    if [[ -n "$log_file" ]]; then
        log_size=$(du -sh "$log_file" 2>/dev/null | cut -f1)
        [[ -n "$log_size" ]] && log "INFO" "Log File Size: $log_size"
        log "INFO" "Detailed Log: $log_file"
    fi
    
    # ==========================================================================
    # NEXT STEPS & RECOMMENDATIONS
    # ==========================================================================
    
    log "INFO" ""
    log "INFO" "┌─────────────────────────────────────────────────────────────────────────────────┐"
    log "INFO" "│                      NEXT STEPS & RECOMMENDATIONS                              │"
    log "INFO" "└─────────────────────────────────────────────────────────────────────────────────┘"
    log "INFO" ""
    
    if [[ $successful_builds -gt 0 ]]; then
        log "INFO" "Successfully built GCC versions are ready for use!"
        log "INFO" ""
        log "INFO" "To use your new GCC installations:"
        for i in "${!build_results[@]}"; do
            if [[ "${build_results[i]}" == *" - SUCCESS" ]]; then
                install_path="${installation_paths[i]}"
                version_num=$(echo "${build_results[i]}" | grep -oP 'GCC \K\d+\.\d+\.\d+')
                log "INFO" "   - GCC $version_num: export PATH=\"$install_path/bin:\$PATH\""
            fi
        done
        log "INFO" ""
        log "INFO" "Consider adding your preferred version to ~/.bashrc or ~/.profile"
    fi
    
    if [[ $failed_builds -gt 0 ]]; then
        log "INFO" "For failed builds:"
        log "INFO" "   - Check the detailed log above for error messages"
        log "INFO" "   - Verify system dependencies are installed"
        log "INFO" "   - Ensure sufficient disk space and memory"
        log "INFO" "   - Try building individual versions to isolate issues"
        if [[ -n "$log_file" ]]; then
            log "INFO" "   - Review detailed logs in: $log_file"
        fi
    fi
    
    if [[ "$dry_run" -eq 1 ]]; then
        log "INFO" "Dry run completed successfully!"
        log "INFO" "   - Remove --dry-run flag to perform actual builds"
        log "INFO" "   - All prerequisites and configurations look good"
    fi
    
    log "INFO" ""
    log "INFO" "For support and bug reports:"
    log "INFO" "   ${CYAN}https://github.com/slyfox1186/script-repo/issues${NC}"
    log "INFO" ""
    log "INFO" "=========================================================================="


    cleanup_temporary_folders

    # Restore original stdout/stderr if they were redirected
    if [[ -n "$log_file" ]]; then
        exec 1>&3 2>&4
        exec 3>&- 4>&-
        echo "Script finished. Logging was directed to $log_file"
    fi
    
    trap - ERR DEBUG EXIT # Clear traps
    [[ $failed_builds -eq 0 ]] || exit 1
    exit 0
}

# Global SCRIPT_VERSION, used in main's log
SCRIPT_VERSION="1.9"

# Call main function with all script arguments
main "$@"
