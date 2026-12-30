#!/usr/bin/env bash
# Script to scan one or more directories for broken soft links and delete them.
# Every folder is searched, and each link is judged by where it is really read from.

LOG=/var/log/delete-broken-links.log

# Places that hold a target only while a drive is connected
DRIVES=(/run/media /media /mnt)

# Why the link judged last must be kept; empty when it is broken
REASON=""

# Function to display the help menu
show_help() {
    local bold cyan green yellow red reset
    bold=""
    cyan=""
    green=""
    yellow=""
    red=""
    reset=""

    # Color only a terminal, so piped or redirected help stays plain text
    if [[ -t 1 && -z "${NO_COLOR+set}" ]]; then
        bold=$'\e[1m'
        cyan=$'\e[36m'
        green=$'\e[32m'
        yellow=$'\e[33m'
        red=$'\e[31m'
        reset=$'\e[0m'
    fi

    cat <<EOF
${bold}${0##*/}${reset}
Find and delete broken soft links in one or more directories.

${bold}${yellow}USAGE${reset}
  sudo $0 ${green}--dir${reset} ${cyan}DIRECTORY${reset} [${cyan}DIRECTORY${reset} ...] [${green}--recursive${reset}] [${green}--dry-run${reset}] [${green}--verbose${reset}]
  $0 ${green}--help${reset}

${bold}${yellow}OPTIONS${reset}
  ${green}-d${reset}, ${green}--dir${reset} ${cyan}DIRECTORY${reset} ...   Directories to scan, top level only
  ${green}-r${reset}, ${green}--recursive${reset}           Scan all subdirectories too
  ${green}-n${reset}, ${green}--dry-run${reset}             List the broken links without deleting them
  ${green}-v${reset}, ${green}--verbose${reset}             Name every link that is kept, not only how many
  ${green}-h${reset}, ${green}--help${reset}                Show this help and exit

${bold}${yellow}EXAMPLES${reset}
  Clean one directory:
    sudo $0 ${green}--dir${reset} ${cyan}/usr/local/bin${reset}

  Clean several directories:
    sudo $0 ${green}--dir${reset} ${cyan}/usr/local/bin /usr/local/lib${reset}

  Clean a directory and everything below it:
    sudo $0 ${green}--dir${reset} ${cyan}/usr/local/lib${reset} ${green}--recursive${reset}

  List the broken links first, without deleting anything:
    sudo $0 ${green}--dir${reset} ${cyan}/usr/local/lib${reset} ${green}--recursive --dry-run${reset}

${bold}${yellow}NOTES${reset}
  ${red}Links are deleted immediately, with no confirmation prompt.${reset}
  Only the broken links are removed. Working links and regular files are kept.

  Every folder is searched. A link whose target seems to be missing is kept when:
    - it works inside the container or system folder it was made for
    - an installed package, a container image or a git repository put it there
    - it points to a drive that is not connected
    - it points to a device, or a file that is only there while a program runs
    - it is not a path at all, such as a lock that holds a process number
  Other mounted drives are searched only when you name them.

  Every deletion is saved in $LOG
  as a command that puts the link back.
  Root is required for everything except ${green}--help${reset}.
EOF
}

# Function to print the mount point that holds a path, even if the path is gone
mount_of() {
    local path
    path=$1
    while [[ ! -e "$path" ]]; do
        path=${path%/*}
        path=${path:-/}
    done
    stat -c %m -- "$path"
}

# Function to find out from the folders above a link who put it there and where it is read.
# Sets REASON when the link is not broken there.
judge_by_folders() {
    local link target root up inside
    link=$1
    target=$2
    root=${link%/*}

    while [[ -n "$root" ]]; do
        up=${root%/*}
        inside=${link#"$root"/}

        case "${root##*/}" in
            fs|diff)
                # containerd keeps "work" beside a layer, Docker and Podman keep "link"
                if [[ -d "$up/work" || -f "$up/link" ]]; then
                    REASON="part of a container image"
                fi
                ;;
            files)
                if [[ -f "$up/metadata" && -f "$up/deploy" ]]; then
                    REASON="part of an installed Flatpak"
                fi
                ;;
            _data)
                if [[ "$target" == /* ]]; then
                    REASON="read inside a container that uses this volume"
                fi
                ;;
        esac

        if [[ "$target" == /* && "$root$target" != "$link" && ( -e "$root$target" || -L "$root$target" ) ]]; then
            REASON="works inside the system folder it was made for"
        elif [[ -f "$root/.ref" ]]; then
            # Flatpak and Steam lock this file while a container uses the folder
            REASON="part of a container that programs run in"
        elif [[ -f "$root/mtree.txt.gz" ]] && zgrep -qF "./$inside " "$root/mtree.txt.gz"; then
            REASON="on the file list of Steam"
        elif [[ -d "$root/package" ]] && grep -qsF "$inside," "$root"/package/*.installed; then
            REASON="on the file list of Steam"
        elif [[ -f "$root/info/paths.json" ]] && grep -qF "\"$inside\"" "$root/info/paths.json"; then
            REASON="part of a Conda package"
        elif [[ -d "$root/conda-meta" ]] && grep -qsF "\"$inside\"" "$root"/conda-meta/*.json; then
            REASON="part of a Conda package"
        elif [[ -e "$root/.git" ]] && git --literal-pathspecs -c safe.directory='*' -c core.fsmonitor=false \
            -C "$root" ls-files --error-unmatch -- "$inside" &>/dev/null; then
            REASON="tracked by git"
        fi

        if [[ -n "$REASON" ]]; then
            return
        fi
        root=$up
    done
}

# Function to judge one link. Sets REASON to why it must be kept, or to nothing if it is broken.
judge() {
    local link target filesystem name top next final error place on_drive
    link=$1
    target=$2
    filesystem=$3
    name=${link##*/}
    REASON=""

    case "$filesystem" in
        tmpfs|ramfs|devtmpfs|devpts|proc|sysfs|cgroup*|debugfs|tracefs|configfs|securityfs|bpf|nsfs)
            REASON="held in memory by the system or a running program"
            return
            ;;
    esac

    # Programs store a value in a link because making one is atomic: a process, an address, a checksum
    if [[ "$target" =~ ^[0-9]+$ || "$target" =~ ^[0-9a-f]{32,}$ || "$target" =~ ^[^/]*@ ||
        "$target" =~ ^([^/]*[^/:])?:([^:]|$) || "$target" =~ ^"$HOSTNAME"-[0-9]+$ ]]; then
        REASON="holds a value, not a path"
        return
    fi
    if [[ "$name" =~ ^[0-9a-f]{32,}(\.|$) ]]; then
        REASON="a stored copy, filed under its checksum"
        return
    fi

    judge_by_folders "$link" "$target"
    if [[ -n "$REASON" ]]; then
        return
    fi

    # Any other error, such as a server that is down, says nothing about the target
    error=$(LC_ALL=C stat -L -- "$link" 2>&1 >/dev/null)
    if [[ "$error" == *"Too many levels of symbolic links" ]]; then
        # It leads back to itself, so following it would never end
        final=$link
    elif [[ "$error" =~ (No such file or directory|Not a directory)$ ]]; then
        # In a chain of links, the last one decides
        next=$target
        if [[ "$next" != /* ]]; then
            next=${link%/*}/$next
        fi
        if [[ -L "$next" ]]; then
            next=$(realpath -ms -- "$next")
            judge "$next" "$(readlink -- "$next")" "$filesystem"
            return
        fi
        final=$(realpath -m -- "$link")
    else
        REASON="target exists or cannot be checked"
        return
    fi

    on_drive=false
    for place in "${DRIVES[@]}"; do
        if [[ "$final" == "$place"/* ]]; then
            on_drive=true
            if [[ "$(mount_of "$final")" != "$place"* ]]; then
                REASON="points to a drive that is not connected"
                return
            fi
        fi
    done

    if [[ "$on_drive" == false && "$final" =~ ^/(dev|proc|run|sys|tmp)/ ]]; then
        REASON="points to a device or a file that is only there at times"
        return
    fi
    # SQLite makes these files beside an open database and removes them afterwards
    if [[ "$final" =~ ^(.+)-(wal|shm|journal)$ && -f "${BASH_REMATCH[1]}" ]]; then
        REASON="points to a device or a file that is only there at times"
        return
    fi

    top=${final#/}
    top=/${top%%/*}
    if [[ "$target" == /* && "$top" != "$final" && ! -e "$top" ]]; then
        REASON="made for another system, this one has no $top"
        return
    fi

    if command -v pacman >/dev/null && pacman -Qo -- "$link" &>/dev/null; then
        REASON="part of an installed package"
        return
    fi
    # Debian packages may list /usr/lib/x as /lib/x
    if command -v dpkg-query >/dev/null && dpkg-query -S "$link" "${link#/usr}" 2>/dev/null | grep -q .; then
        REASON="part of an installed package"
    fi
}

# Function to save the command that puts a link back
save_link() {
    local owner target
    owner=$(stat -c %u:%g -- "$1") || return 1
    target=$(readlink -- "$1") || return 1
    printf 'ln -sT -- %q %q && chown -h %s %q # %(%F %T)T\n' "$target" "$1" "$owner" "$1" -1 >>"$LOG"
}

# Function to delete broken soft links
delete_broken_links() {
    local dir recursive dry_run verbose broken_links filesystem link target reason
    local -a depth=()
    local -A kept=()
    dir=$(realpath -e -- "$1") || return
    recursive=$2
    dry_run=$3
    verbose=$4
    broken_links=0

    if [[ "$recursive" != true ]]; then
        depth=(-maxdepth 1)
    fi

    echo "Processing directory: $dir"

    # Find and delete broken soft links
    while IFS= read -r -d '' filesystem && IFS= read -r -d '' link && IFS= read -r -d '' target; do
        judge "$link" "$target" "$filesystem"
        if [[ -n "$REASON" ]]; then
            ((kept["$REASON"]++))
            if [[ "$verbose" == true ]]; then
                echo "Kept ($REASON): $link -> $target"
            fi
        elif [[ "$dry_run" == true ]]; then
            echo "Broken: $link -> $target"
            ((broken_links++))
        elif ! save_link "$link"; then
            echo "Error: Not deleted, because it could not be saved in $LOG: $link"
        elif rm -- "$link"; then
            echo "Deleted: $link -> $target"
            ((broken_links++))
        else
            echo "Error deleting: $link"
        fi
    done < <(find "$dir" -xdev -ignore_readdir_race "${depth[@]}" -xtype l -printf '%F\0%p\0%l\0')

    if [[ $broken_links -eq 0 ]]; then
        echo "No broken links found in directory: $dir"
    elif [[ "$dry_run" == true ]]; then
        echo "Total broken links found in $dir: $broken_links (nothing was deleted)"
    else
        echo "Total broken links deleted in $dir: $broken_links (saved in $LOG)"
    fi
    if [[ ${#kept[@]} -gt 0 ]]; then
        echo "Kept, because they are not broken where they are used:"
        for reason in "${!kept[@]}"; do
            printf '%8d  %s\n' "${kept[$reason]}" "$reason"
        done | sort -rn
    fi
    echo
}

# Main script
main() {
    local dir recursive dry_run verbose mount
    local -a dirs=()
    recursive=false
    dry_run=false
    verbose=false

    # Parse arguments
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --dir|-d)
                shift
                while [[ "$#" -gt 0 && "$1" != -* ]]; do
                    dirs+=("$1")
                    shift
                done
                ;;
            --dir=*)
                dirs+=("${1#*=}")
                shift
                ;;
            --recursive|-r)
                recursive=true
                shift
                ;;
            --dry-run|-n)
                dry_run=true
                shift
                ;;
            --verbose|-v)
                verbose=true
                shift
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                echo "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done

    # Check if script is run as root
    if [[ "$EUID" -ne 0 ]]; then
        echo "This script must be run as root or using sudo."
        exit 1
    fi

    # Check if directories are provided
    if [[ ${#dirs[@]} -eq 0 ]]; then
        echo "Error: No directories specified."
        show_help
        exit 1
    fi

    while IFS= read -r mount; do
        DRIVES+=("$mount")
    done < <(findmnt --fstab -no TARGET | grep '^/.')

    # Process each directory
    for dir in "${dirs[@]}"; do
        # Check if directory exists
        if [[ ! -d "$dir" ]]; then
            echo "Error: Directory does not exist: $dir"
            continue
        fi

        # Delete broken soft links
        delete_broken_links "$dir" "$recursive" "$dry_run" "$verbose"
    done
}

# Call the main function
main "$@"#!/usr/bin/env bash
# Script to scan one or more directories for broken soft links and delete them.

# Function to display the help menu
show_help() {
    local bold cyan green yellow red reset
    bold=""
    cyan=""
    green=""
    yellow=""
    red=""
    reset=""

    # Color only a terminal, so piped or redirected help stays plain text
    if [[ -t 1 && -z "${NO_COLOR+set}" ]]; then
        bold=$'\e[1m'
        cyan=$'\e[36m'
        green=$'\e[32m'
        yellow=$'\e[33m'
        red=$'\e[31m'
        reset=$'\e[0m'
    fi

    cat <<EOF
${bold}${0##*/}${reset}
Find and delete broken soft links in one or more directories.

${bold}${yellow}USAGE${reset}
  sudo $0 ${green}--dir${reset} ${cyan}DIRECTORY${reset} [${cyan}DIRECTORY${reset} ...] [${green}--recursive${reset}]
  $0 ${green}--help${reset}

${bold}${yellow}OPTIONS${reset}
  ${green}-d${reset}, ${green}--dir${reset} ${cyan}DIRECTORY${reset} ...   Directories to scan, top level only
  ${green}-r${reset}, ${green}--recursive${reset}           Scan all subdirectories too
  ${green}-h${reset}, ${green}--help${reset}                Show this help and exit

${bold}${yellow}EXAMPLES${reset}
  Clean one directory:
    sudo $0 ${green}--dir${reset} ${cyan}/usr/local/bin${reset}

  Clean several directories:
    sudo $0 ${green}--dir${reset} ${cyan}/usr/local/bin /usr/local/lib${reset}

  Clean a directory and everything below it:
    sudo $0 ${green}--dir${reset} ${cyan}/usr/local/lib${reset} ${green}--recursive${reset}

  List the broken links first, without deleting anything:
    sudo find ${cyan}/usr/local/bin${reset} -maxdepth 1 -xtype l
    Leave out -maxdepth 1 to preview a ${green}--recursive${reset} run.

${bold}${yellow}NOTES${reset}
  ${red}Links are deleted immediately, with no confirmation prompt.${reset}
  Only the broken links are removed. Working links and regular files are kept.
  Root is required for everything except ${green}--help${reset}.
EOF
}

# Function to delete broken soft links
delete_broken_links() {
    local dir recursive broken_links
    local -a depth=()
    dir=$1
    recursive=$2
    broken_links=0

    if [[ "$recursive" != true ]]; then
        depth=(-maxdepth 1)
    fi

    echo "Processing directory: $dir"
    
    # Find and delete broken soft links
    while IFS= read -r -d '' link; do
        if [[ -e "$link" ]]; then
            echo "Error: False positive, not deleting: $link"
        else
            echo "Deleting broken link: $link"
            if rm "$link"; then
                echo "Deleted: $link"
                ((broken_links++))
            else
                echo "Error deleting: $link"
            fi
        fi
    done < <(find "$dir" "${depth[@]}" -xtype l -print0 2>/dev/null)
    
    if [[ $broken_links -eq 0 ]]; then
        echo "No broken links found in directory: $dir"
    else
        echo "Total broken links deleted in $dir: $broken_links"
    fi
    echo
}

# Main script
main() {
    local dir recursive
    local -a dirs=()
    recursive=false

    # Parse arguments
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            --dir|-d)
                shift
                while [[ "$#" -gt 0 && "$1" != -* ]]; do
                    dirs+=("$1")
                    shift
                done
                ;;
            --dir=*)
                dirs+=("${1#*=}")
                shift
                ;;
            --recursive|-r)
                recursive=true
                shift
                ;;
            --help|-h)
                show_help
                exit 0
                ;;
            *)
                echo "Unknown option: $1"
                show_help
                exit 1
                ;;
        esac
    done

    # Check if script is run as root
    if [[ "$EUID" -ne 0 ]]; then
        echo "This script must be run as root or using sudo."
        exit 1
    fi

    # Check if directories are provided
    if [[ ${#dirs[@]} -eq 0 ]]; then
        echo "Error: No directories specified."
        show_help
        exit 1
    fi

    # Process each directory
    for dir in "${dirs[@]}"; do
        # Check if directory exists
        if [[ ! -d "$dir" ]]; then
            echo "Error: Directory does not exist: $dir"
            continue
        fi

        # Delete broken soft links
        delete_broken_links "$dir" "$recursive"
    done
}

# Call the main function
main "$@"
