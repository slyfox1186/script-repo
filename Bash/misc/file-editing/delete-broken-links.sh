#!/usr/bin/env bash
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
