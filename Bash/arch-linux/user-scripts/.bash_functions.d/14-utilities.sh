#!/usr/bin/env bash
#
# 14-utilities.sh
#
# Lists these functions, reloads shell files, copies to the clipboard, and other small tools.
#

# ==============================================================================
# FUNCTION HELP
# ==============================================================================

# Helper function to show category
_show_category() {
    local category bash_func_dir
    category="$1"
    bash_func_dir="$HOME/.bash_functions.d"

    # Find the file matching the category
    local _nullglob_state
    _nullglob_state=$(shopt -p nullglob)
    shopt -s nullglob
    for script in "$bash_func_dir"/*.sh; do
        local filename
        filename=$(basename "$script")
        if [[ "$filename" =~ $category ]] || [[ "${categories[$filename]}" =~ $category ]]; then
            echo "Functions in $filename:"
            echo

            while IFS= read -r func_name; do
                local desc
                desc="${func_descriptions[$func_name]:-Function: $func_name}"
                printf "  %-20s %s\n" "$func_name" "$desc"
            done < <(grep -oP '^(?:function\s+)?\s*[\w-]+\s*\(\)' "$script" | sed -E 's/^(function[[:space:]]+)?\s*([a-zA-Z0-9_-]+)\s*\(\)/\2/' | sort)

            eval "$_nullglob_state"
            return 0
        fi
    done
    eval "$_nullglob_state"

    echo "Category '$category' not found"
}

# Helper function to search functions
_search_functions() {
    local search_term bash_func_dir found
    search_term="$1"
    bash_func_dir="$HOME/.bash_functions.d"
    found=0

    local _nullglob_state
    _nullglob_state=$(shopt -p nullglob)
    shopt -s nullglob
    for script in "$bash_func_dir"/*.sh; do
        local filename
        filename=$(basename "$script")

        # Search function names
        while IFS= read -r func_name; do
            if [[ "$func_name" =~ $search_term ]]; then
                local desc
                desc="${func_descriptions[$func_name]:-Function in $filename}"
                printf "  %-20s %s\n" "$func_name" "$desc"
                ((found++))
            fi
        done < <(grep -oP '^(?:function\s+)?\s*[\w-]+\s*\(\)' "$script" | sed -E 's/^(function[[:space:]]+)?\s*([a-zA-Z0-9_-]+)\s*\(\)/\2/')

        # Search function content if function name doesn't match
        if grep -q "$search_term" "$script" 2>/dev/null; then
            while IFS= read -r func_name; do
                if ! [[ "$func_name" =~ $search_term ]]; then
                    local func_body
                    func_body=$(sed -n "/^$func_name()/,/^}/p" "$script" 2>/dev/null)
                    if [[ "$func_body" =~ $search_term ]]; then
                        local desc
                        desc="${func_descriptions[$func_name]:-Contains '$search_term' in $filename}"
                        printf "  %-20s %s\n" "$func_name" "$desc"
                        ((found++))
                    fi
                fi
            done < <(grep -oP '^(?:function\s+)?\s*[\w-]+\s*\(\)' "$script" | sed -E 's/^(function[[:space:]]+)?\s*([a-zA-Z0-9_-]+)\s*\(\)/\2/')
        fi
    done
    eval "$_nullglob_state"

    if [[ $found -eq 0 ]]; then
        echo "No functions found matching '$search_term'"
    else
        echo
        echo "Found $found function(s) matching '$search_term'"
    fi
}

# Enhanced function listing with categories, search, and better UX
func_help() {
    local search_term show_category
    local -A categories=() func_descriptions=()
    search_term="$1"
    show_category="$2"

    # Function categories and descriptions
    categories=(
        ["01-gui-apps.sh"]="GUI Applications"
        ["02-filesystem.sh"]="File System"
        ["03-text-processing.sh"]="Text Processing"
        ["04-compression.sh"]="Archives and Compression"
        ["05-package-management.sh"]="Package Management"
        ["06-system-admin.sh"]="System Administration"
        ["07-process-management.sh"]="Process Management"
        ["08-dev-tools.sh"]="Development Tools"
        ["09-file-analysis.sh"]="File Analysis"
        ["10-security.sh"]="Security"
        ["11-networking.sh"]="Networking"
        ["12-multimedia.sh"]="Multimedia"
        ["13-ai-tools.sh"]="AI Tools"
        ["14-utilities.sh"]="Utilities"
    )

    # Function descriptions (comprehensive list)
    func_descriptions=(
        # Master functions
        ["func_help"]="Enhanced function discovery and help system"
        ["func_search"]="Quick function search by term"
        ["func_cat"]="Show functions by category"
        ["func_list"]="List all available functions"
        ["func_info"]="Detailed information about specific function"
        ["func_stats"]="Statistics about function library"

        # System monitoring & diagnostics
        ["sys_monitor"]="Real-time system monitoring dashboard"
        ["find_large"]="Find large files consuming disk space"
        ["file_size"]="Line/word/byte counts for specific target files"
        ["sys_cleanup"]="Comprehensive system cleanup"
        ["sys_info"]="Advanced system information display"
        ["perf_snapshot"]="System performance snapshot"
        ["monitor_process"]="Monitor specific process in real-time"

        # Backup & recovery
        ["quick_backup"]="Quick file/directory backup utility"
        ["list_backups"]="List all available backups"

        # Network utilities
        ["net_info"]="Enhanced network information display"
        ["port_scan"]="Quick port scanner with range support"
        ["speed_test"]="Network speed and connectivity test"

        # Git utilities
        ["git_status_all"]="Git status for all repositories in directory"
        ["git_quick_commit"]="Quick git commit with auto-generated messages"
        ["git_utils"]="Comprehensive git utility functions"

        # Docker utilities
        ["docker_cleanup"]="Enhanced Docker cleanup (containers, images, volumes)"
        ["docker_manager"]="Interactive Docker container manager"

        # Log analysis
        ["analyze_logs"]="Analyze system logs for errors and patterns"
        ["watch_log"]="Watch log files in real-time with color coding"

        # Enhanced file operations
        ["mf_enhanced"]="Enhanced file creation with templates"
        ["mdir_enhanced"]="Smart directory creation with git init option"
        ["ffind_enhanced"]="Advanced find with better features and UI"
        ["search_files"]="Smart file search with content preview"

        # Project management
        ["create_project"]="Create new projects with templates (bash/python/node/html)"
        ["proc_manager"]="Enhanced process management utility"

        # Existing system utilities
        ["sbrc"]="Refresh bash configuration and display directory"
        ["fs_info"]="Display filesystem usage with color coding and options"
        ["test_gcc"]="Test GCC compiler installation"
        ["test_clang"]="Test Clang compiler installation"
        ["sc"]="Shellcheck validation with enhanced output"
        ["ffind"]="Safe find command with interactive prompts"
        ["mf"]="Create file with proper permissions"
        ["mdir"]="Create directory and navigate to it"
        ["town"]="Take ownership of files/directories"
        ["toa"]="Take ownership of all files in current directory"
        ["fix_up"]="Fix user folder permissions (SSH, GPG)"
        ["count_dir"]="Count files in directory (non-recursive)"
        ["count_dirr"]="Count files in directory (recursive)"
        ["countf"]="Count items in current folder"
        ["rmd"]="Remove directory with confirmation"
        ["rmf"]="Remove file with confirmation"
        ["cpf"]="Copy file to ~/tmp with proper ownership"
        ["mvf"]="Move file to ~/tmp with proper ownership"
        ["ls_interactive"]="Interactive directory listing with sort options"

        # Development tools
        ["gcc_native"]="Check GCC native compilation settings"
        ["c_cmake"]="CMake configuration with curses GUI"
        ["pkg-config-path"]="Show pkg-config search paths"
        ["show_rpath"]="Show binary runpath information"
        ["pipu"]="Update all pip packages"

        # Utility functions
        ["rdvc"]="Reddit downvote calculator"
        ["airules"]="AI helper rules for bash scripting"
        ["testapi"]="Read-only Hugging Face and OpenRouter key checks"
        ["script_repo"]="GitHub script repository installer menu"
        ["rftn"]="Refresh thumbnail cache"
    )

    # Display usage if no arguments
    if [[ $# -eq 0 ]]; then
        echo "Function Help - Enhanced Bash Function Discovery"
        echo "=================================================="
        echo
        echo "Usage: func_help [search_term] [category]"
        echo
        echo "Examples:"
        echo "  func_help                    # Show all functions by category"
        echo "  func_help git               # Search for functions containing 'git'"
        echo "  func_help '' dev_tools      # Show all development tools"
        echo "  func_help docker            # Search for docker-related functions"
        echo
        echo "Available categories:"
        for file in "${!categories[@]}"; do
            echo "  - ${categories[$file]}"
        done
        echo
        echo "Quick shortcuts:"
        echo "  - func_list          # Simple function list"
        echo "  - func_search <term> # Quick search"
        echo "  - func_cat <category># Show category"
        return 0
    fi

    # Header
    echo "Bash Function Library"
    echo "========================"
    echo

    # If searching for specific term
    if [[ -n "$search_term" && "$search_term" != "''" ]]; then
        echo "Search results for: '$search_term'"
        echo "-----------------------------------"
        _search_functions "$search_term"
        return 0
    fi

    # If showing specific category
    if [[ -n "$show_category" ]]; then
        echo "Category: $show_category"
        echo "------------------------"
        _show_category "$show_category"
        return 0
    fi

    # Show all functions by category
    echo "All Functions by Category"
    echo "----------------------------"

    local bash_func_dir
    bash_func_dir="$HOME/.bash_functions.d"
    [[ ! -d "$bash_func_dir" ]] && { echo "Bash functions directory not found"; return 1; }

    local _nullglob_state
    _nullglob_state=$(shopt -p nullglob)
    shopt -s nullglob
    for script in "$bash_func_dir"/*.sh; do
        local filename
        filename=$(basename "$script")
        local category
        category="${categories[$filename]:-Unknown Category}"

        echo
        echo "$category ($filename)"
        echo "$(printf '─%.0s' {1..50})"

        # Extract function names and show with descriptions
        while IFS= read -r func_name; do
            local desc
            desc="${func_descriptions[$func_name]:-Function: $func_name}"
            printf "  %-20s %s\n" "$func_name" "$desc"
        done < <(grep -oP '^(?:function\s+)?\s*[\w-]+\s*\(\)' "$script" | sed -E 's/^(function[[:space:]]+)?\s*([a-zA-Z0-9_-]+)\s*\(\)/\2/' | sort)
    done
    eval "$_nullglob_state"

    echo
    echo "Tip: Use 'func_help <search_term>' to find specific functions"
    echo "Tip: Use 'func_help '' <category>' to show specific category"
}

# Alias for backward compatibility
alias list_func='func_help'

# Simple function list (replaces list_loaded_functions)
func_list() {
    echo "All Available Functions"
    echo "========================="
    declare -F | awk '{print $3}' | sort | nl -w3 -s'. '
    echo
    echo "Total functions: $(declare -F | wc -l)"
}

alias list_loaded_functions='func_list'

# Quick function search
func_search() {
    local search_term
    search_term="$1"
    [[ -z "$search_term" ]] && { echo "Usage: func_search <search_term>"; return 1; }

    func_help "$search_term"
}

# Function to show detailed information about a specific function
func_info() {
    local func_name
    func_name="$1"
    [[ -z "$func_name" ]] && { echo "Usage: func_info <function_name>"; return 1; }

    # Check if function exists
    if ! declare -F "$func_name" &>/dev/null; then
        echo "Function '$func_name' not found"
        return 1
    fi

    echo "Function Information: $func_name"
    echo "=================================="
    echo

    # Find the source file
    local bash_func_dir source_file
    bash_func_dir="$HOME/.bash_functions.d"
    source_file=""

    local _nullglob_state
    _nullglob_state=$(shopt -p nullglob)
    shopt -s nullglob
    for script in "$bash_func_dir"/*.sh; do
        if grep -q "^$func_name()" "$script" 2>/dev/null; then
            source_file="$script"
            break
        fi
    done
    eval "$_nullglob_state"

    if [[ -n "$source_file" ]]; then
        echo "Source file: $(basename "$source_file")"
        echo "Full path: $source_file"
        echo

        # Show function definition
        echo "Function definition:"
        echo "----------------------"
        declare -f "$func_name"
        echo

        # Show description if available
        local desc
        desc="${func_descriptions[$func_name]}"
        if [[ -n "$desc" ]]; then
            echo "Description: $desc"
        fi
    else
        echo "Source file not found in $bash_func_dir"
        echo "Function definition:"
        echo "----------------------"
        declare -f "$func_name"
    fi
}

# Quick stats about the function library
func_stats() {
    echo "Bash Function Library Statistics"
    echo "==================================="
    echo

    local bash_func_dir total_files total_functions
    bash_func_dir="$HOME/.bash_functions.d"
    total_files=0
    total_functions=0
    # Declare local associative array so non-numeric filename keys work in this scope
    local -A stats_categories=()
    stats_categories=(
        ["01-gui-apps.sh"]="GUI Applications"
        ["02-filesystem.sh"]="File System"
        ["03-text-processing.sh"]="Text Processing"
        ["04-compression.sh"]="Archives and Compression"
        ["05-package-management.sh"]="Package Management"
        ["06-system-admin.sh"]="System Administration"
        ["07-process-management.sh"]="Process Management"
        ["08-dev-tools.sh"]="Development Tools"
        ["09-file-analysis.sh"]="File Analysis"
        ["10-security.sh"]="Security"
        ["11-networking.sh"]="Networking"
        ["12-multimedia.sh"]="Multimedia"
        ["13-ai-tools.sh"]="AI Tools"
        ["14-utilities.sh"]="Utilities"
    )

    local _nullglob_state
    _nullglob_state=$(shopt -p nullglob)
    shopt -s nullglob
    for script in "$bash_func_dir"/*.sh; do
        ((total_files++))
        local func_count
        func_count=$(grep -c '^[[:space:]]*[a-zA-Z_][a-zA-Z0-9_]*[[:space:]]*()' "$script" 2>/dev/null || echo 0)
        total_functions=$((total_functions + func_count))

        local filename
        filename=$(basename "$script")
        local category
        category="${stats_categories[$filename]:-Unknown}"
        printf "  %-30s %2d functions\n" "$category" "$func_count"
    done
    eval "$_nullglob_state"

    echo
    echo "Summary:"
    echo "  - Total files: $total_files"
    echo "  - Total functions: $total_functions"
    echo "  - Average functions per file: $((total_functions / total_files))"
    echo
    echo "Use 'func_help' to explore available functions"
}

# Show functions by category
func_cat() {
    local category
    category="$1"
    [[ -z "$category" ]] && { echo "Usage: func_cat <category>"; return 1; }

    func_help "" "$category"
}


# ==============================================================================
# SHELL FILES
# ==============================================================================

sbrc() {
    # Sourcing ~/.bashrc can cd to $HOME, so put the cwd back afterwards.
    local _pwd
    _pwd="$PWD"
    source "$HOME/.bashrc"
    [[ "$PWD" != "$_pwd" && -d "$_pwd" ]] && { cd "$_pwd" || return; }
    clear; ls -1AhFv --color --group-directories-first
}

spro() {
    # shellcheck source=/dev/null
    if source "$HOME/.profile"; then
        clear; ls -1AhFv --color --group-directories-first
        echo "The command was a success!"
    else
        echo "The command failed!"
        return 1
    fi
}

# Clear Bash History, in memory and in the history file.
clearh() {
    history -c && history -w
    clear; ls -1AhFv
    echo -e "\n${GREEN}Bash History Cleared${NC}"
}


# ==============================================================================
# CLIPBOARD
# ==============================================================================

# USAGE: cfc <file name here>
cfc() {
    clear

    if [[ -z "$1" ]]; then
        clear
        echo "The command syntax is shown below"
        echo "cfc INPUT"
        echo "Example: cfc $PWD"
        echo
        return 1
    else
        xclip -i -rmlastnl -selection clipboard < "$1"
    fi
}

# USAGE: cfp <file name here>
cfp() {
    local pipe
    if [[ -z "$*" ]]; then
        clear
        echo "The command syntax is shown below"
        echo "cfp INPUT"
        echo "Example: cfp $PWD"
        echo
        return 1
    else
        pipe="$*"
    fi

    readlink -fn "$pipe" | xclip -i -selection clipboard
    clear
}

# EXAMPLE: ct This is so cool
# OUTPUT WHEN PASTED: This is so cool
ct() {
    local pipe
    if [[ -z "$*" ]]; then
        echo
        echo "The command syntax is shown below"
        echo "ct INPUT"
        echo "Example: ct $PWD"
        echo
        return 1
    else
        pipe="$*"
    fi
    echo "$pipe" | xclip -i -rmlastnl -selection clipboard
}


# ==============================================================================
# TIME
# ==============================================================================

# Get current time
st() {
    date +%r
}

# Add this to ~/.bashrc or ~/.bash_aliases, then run `source ~/.bashrc`
gettime() {
  # Color setup
  local CYAN RESET
  CYAN=$(tput setaf 6)
  RESET=$(tput sgr0)

  # Time & date
  local local_time date_full utc_time epoch
  local_time=$(date +"%H:%M:%S")
  date_full=$(date +"%A, %d %B %Y")
  utc_time=$(date -u +"%H:%M:%S")
  epoch=$(date +%s)

  # Day-of-year and ISO week
  local day_year week_num
  day_year=$(date +"%j")
  week_num=$(date +"%V")

  # Timezone detection
  if command -v timedatectl &>/dev/null; then
    local tz_name
    tz_name=$(timedatectl show -p Timezone --value)
  else
    local tz_name
    tz_name=$(date +"%Z")
  fi
  local tz_offset
  tz_offset=$(date +"%:::z")

  # Uptime
  local up
  up=$(uptime -p | sed 's/up //')

  # Output
  echo -e "${CYAN}Local Time:${RESET}    ${local_time}"
  echo -e "${CYAN}Date:${RESET}          ${date_full}"
  echo -e "${CYAN}Timezone:${RESET}      ${tz_name} (UTC${tz_offset})"
  echo -e "${CYAN}UTC Time:${RESET}      ${utc_time}"
  echo -e "${CYAN}Epoch:${RESET}         ${epoch}"
  echo -e "${CYAN}Day of Year:${RESET}   ${day_year}"
  echo -e "${CYAN}ISO Week #:${RESET}    ${week_num}"
  echo -e "${CYAN}Uptime:${RESET}        ${up}"
}

# Optional shortcut:
alias ti='gettime'


# ==============================================================================
# SCRIPT DOWNLOADS
# ==============================================================================

# GitHub Script-Repo Script Menu
script_repo() {
  echo "Select a script to install:"
  options=(
    [1]="Linux Build Menu"
    [2]="Build All GNU Scripts"
    [3]="Build All GitHub Scripts"
    [4]="Install GCC Latest Version"
    [5]="Install Clang"
    [6]="Install Latest 7-Zip Version"
    [7]="Install ImageMagick 7"
    [8]="Compile FFmpeg from Source"
    [9]="Install OpenSSL Latest Version"
    [10]="Install Rust Programming Language"
    [11]="Install Essential Build Tools"
    [12]="Install Aria2 with Enhanced Configurations"
    [13]="Update Pacman Mirrorlist"
    [14]="Customize Your Shell Environment"
    [15]="Install Adobe Fonts System-Wide"
    [16]="Arch Package Downloader"
    [17]="Install Tilix"
    [18]="Install Python 3.12.0"
    [19]="Update WSL2 with the Latest Linux Kernel"
    [20]="Enhance GParted with Extra Functionality"
    [21]="Quit"
  )

  select opt in "${options[@]}"; do
    case "$opt" in
      "Linux Build Menu")
        bash <(curl -fsSL "https://build-menu.optimizethis.net")
        break
        ;;
      "Build All GNU Scripts")
        bash <(curl -fsSL "https://build-all-gnu.optimizethis.net")
        break
        ;;
      "Build All GitHub Scripts")
        bash <(curl -fsSL "https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/installer-scripts/github-projects/build-all-git.sh")
        break
        ;;
      "Install GCC Latest Version")
        wget --show-progress -cqO install_gcc.py "https://gcc.optimizethis.net"
        python3 install_gcc.py
        break
        ;;
      "Install Clang")
        wget --show-progress -cqO build-clang.sh "https://build-clang.optimizethis.net"
        sudo bash build-clang.sh --help
        echo
        local clang_args_str
        local -a clang_args_arr=()
        read -rp "Enter your chosen arguments: (e.g. -c -v 17.0.6): " clang_args_str
        # shellcheck disable=SC2206
        read -ra clang_args_arr <<< "$clang_args_str"
        sudo bash build-clang.sh "${clang_args_arr[@]}"
        break
        ;;
      "Install Latest 7-Zip Version")
        bash <(curl -fsSL "https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/installer-scripts/slyfox1186-scripts/7zip-installer.sh")
        break
        ;;
      "Install ImageMagick 7")
        [[ -d imagemagick-build-script/.git ]] || git clone "https://github.com/slyfox1186/imagemagick-build-script.git" || return 1
        (cd imagemagick-build-script && git pull --ff-only && python3 build-magick.py --build) || return 1
        break
        ;;
      "Compile FFmpeg from Source")
        [[ -d ffmpeg-build-script/.git ]] || git clone "https://github.com/slyfox1186/ffmpeg-build-script.git" || return 1
        local ff_args_str
        local -a ff_args_arr=()
        (
            cd ffmpeg-build-script || exit 1
            git pull --ff-only || exit 1
            clear
            python3 build-ffmpeg.py --help
            read -rp "Enter your chosen arguments: (e.g. --build --enable-gpl-and-non-free --latest): " ff_args_str
            # shellcheck disable=SC2206
            read -ra ff_args_arr <<< "$ff_args_str"
            python3 build-ffmpeg.py "${ff_args_arr[@]}"
        ) || return 1
        break
        ;;
      "Install OpenSSL Latest Version")
        wget --show-progress -cqO build-openssl.sh "https://ossl.optimizethis.net"
        echo
        local openssl_args_str
        local -a openssl_args_arr=()
        read -rp "Enter arguments for OpenSSL (e.g., '-v 3.1.5'): " openssl_args_str
        # shellcheck disable=SC2206
        read -ra openssl_args_arr <<< "$openssl_args_str"
        sudo bash build-openssl.sh "${openssl_args_arr[@]}"
        break
        ;;
      "Install Rust Programming Language")
        curl --proto '=https' --tlsv1.2 -sSf https://sh.rustup.rs | sh
        break
        ;;
      "Install Essential Build Tools")
        wget --show-progress -cqO build-tools.sh "https://build-tools.optimizethis.net"
        sudo bash build-tools.sh
        break
        ;;
      "Install Aria2 with Enhanced Configurations")
        sudo wget --show-progress -cqO build-aria2.sh "https://aria2.optimizethis.net"
        sudo bash build-aria2.sh
        break
        ;;
      "Update Pacman Mirrorlist")
        sudo reflector --latest 20 --sort rate --save /etc/pacman.d/mirrorlist
        break
        ;;
      "Customize Your Shell Environment")
        bash <(curl -fsSL "https://user-scripts.optimizethis.net")
        break
        ;;
      "Install Adobe Fonts System-Wide")
        bash <(curl -fsSL "https://adobe-fonts.optimizethis.net")
        break
        ;;
      "Arch Package Downloader")
        local pkg_name
        read -rp "Enter a package name (e.g., clang): " pkg_name
        sudo pacman -S "$pkg_name"
        break
        ;;
      "Install Tilix")
        echo 'Tilix is in the AUR, not the official repositories. Install it with an AUR helper, for example: yay -S tilix'
        break
        ;;
      "Install Python 3.12.0")
        wget --show-progress -cqO build-python3.sh "https://python3.optimizethis.net"
        sudo bash build-python3.sh
        break
        ;;
      "Update WSL2 with the Latest Linux Kernel")
        wget --show-progress -cqO build-wsl2-kernel.sh "https://wsl.optimizethis.net"
        sudo bash build-wsl2-kernel.sh
        break
        ;;
      "Enhance GParted with Extra Functionality")
        bash <(curl -fsSL "https://gparted.optimizethis.net")
        break
        ;;
      "Quit")
        break
        ;;
      *) echo "Invalid option $REPLY";;
    esac
  done
}

aie() {
    local arg1 arg2
    arg1="$1"
    arg2="$2"

    [[ ! -f $HOME/custom-scripts/instructions-existing.sh ]] && {
        echo "Please create or install the bash script: $HOME/custom-scripts/instructions-existing.sh"
        return 1
    }

    bash "$HOME/custom-scripts/instructions-existing.sh" "$arg1" "$arg2"
}


# ==============================================================================
# MISCELLANEOUS
# ==============================================================================

box_out_banner() {
    local line message space width
    message="$*"
    width=$((${#message} + 2))
    printf -v space '%*s' "$width" ''
    line=${space// /-}

    if [[ -t 1 ]] && command -v tput &>/dev/null; then
        tput bold
        tput setaf 3
    fi
    printf ' %s\n|%s|\n| ' "$line" "$space"
    if [[ -t 1 ]] && command -v tput &>/dev/null; then
        tput setaf 4
    fi
    printf '%s' "$message"
    if [[ -t 1 ]] && command -v tput &>/dev/null; then
        tput setaf 3
    fi
    printf ' |\n|%s|\n %s\n' "$space" "$line"
    if [[ -t 1 ]] && command -v tput &>/dev/null; then
        tput sgr0
    fi
}

# Reloading Bash leaves deleted functions in memory. Preserve unrelated definitions.
if [[ $(declare -f display_help) == *"Calculate the number of downvotes on a Reddit post."* ]]; then
    unset -f display_help
fi

# Reddit Downvote Calculator
rdvc() {
    declare -A args
    while [[ "$#" -gt 0 ]]; do
        case "$1" in
            -u|--upvotes) args["total_upvotes"]="$2"; shift 2 ;;
            -p|--percentage) args["upvote_percentage"]="$2"; shift 2 ;;
            -h|--help)
                echo "Usage: rdvc [OPTIONS]"
                echo "Calculate Reddit downvotes based on total upvotes and upvote percentage."
                echo
                echo "Options:"
                echo "  -u, --upvotes       Set the total number of upvotes"
                echo "  -p, --percentage    Set the upvote percentage"
                echo "  -h, --help          Display this help message"
                echo
                return 0
                ;;
            *)
                echo "Error: Unknown option '$1'."
                echo "Use -h or --help for usage information."
                return 1
                ;;
        esac
    done

    if [[ -z ${args["total_upvotes"]} || -z ${args["upvote_percentage"]} ]]; then
        echo "Error: Missing required arguments."
        echo "Use -h or --help for usage information."
        return 1
    fi

    local total_upvotes upvote_percentage downvotes i lower_limit next_lower_limit
    local next_lower_limit_adjusted total_votes total_votes_rounded upvote_percentage_decimal
    total_upvotes="${args["total_upvotes"]}"
    upvote_percentage="${args["upvote_percentage"]}"

    upvote_percentage_decimal=$(bc <<< "scale=4; $upvote_percentage / 100")
    total_votes=$(bc <<< "scale=2; $total_upvotes / $upvote_percentage_decimal")
    total_votes_rounded=$(bc <<< "($total_votes + 0.5) / 1")
    downvotes=$(bc <<< "$total_votes_rounded - $total_upvotes")

    echo -e "Upvote percentage ranges for the first $total_upvotes downvotes:"
    for ((i=1; i<=total_upvotes; i++)); do
        lower_limit=$(bc <<< "scale=2; $total_upvotes / ($total_upvotes + $i) * 100")
        if [[ $i -lt $total_upvotes ]]; then
            next_lower_limit=$(bc <<< "scale=2; $total_upvotes / ($total_upvotes + $i + 1) * 100")
            next_lower_limit_adjusted=$(bc <<< "scale=2; $next_lower_limit + 0.01")
            echo "Downvotes $i: ${lower_limit}% to $next_lower_limit_adjusted%"
        else
            echo "Downvotes $i: ${lower_limit}% and lower"
        fi
    done

    echo
    echo "Total upvotes: $total_upvotes"
    echo "Upvote percentage: $upvote_percentage%"
    echo "Calculated downvotes: $downvotes"
}

perf_snapshot() {
    echo "System Performance Snapshot"
    echo "==============================="
    echo "Timestamp: $(date)"
    echo

    # CPU usage
    echo "CPU Usage:"
    top -bn1 | grep "Cpu(s)" | awk '{printf "  %s\n", $2}'

    # Memory usage
    echo
    echo "Memory Usage:"
    free -h | awk 'NR==2{printf "  Used: %s/%s (%.1f%%)\n", $3, $2, ($3/$2)*100}'

    # Load average
    echo
    echo "Load Average:"
    uptime | awk -F'load average:' '{printf "  %s\n", $2}'

    # Disk I/O
    echo
    echo "Disk Usage:"
    df -h / | awk 'NR==2{printf "  Root: %s/%s (%s)\n", $3, $2, $5}'

    # Top processes by CPU
    echo
    echo "Top CPU Processes:"
    ps aux --sort=-%cpu | head -6 | tail -5 | awk '{printf "  %-12s %5s%% %s\n", $1, $3, $11}'

    # Top processes by memory
    echo
    echo "Top Memory Processes:"
    ps aux --sort=-%mem | head -6 | tail -5 | awk '{printf "  %-12s %5s%% %s\n", $1, $4, $11}'
}

watch_log() {
    local log_file
    log_file="${1:-/var/log/syslog}"

    if [[ ! -f "$log_file" ]]; then
        echo "Log file not found: $log_file"
        return 1
    fi

    echo "Watching log file: $log_file"
    echo "Press Ctrl+C to stop"
    echo "================================"

    tail -f "$log_file" | while read -r line; do
        # Color code different log levels
        if [[ "$line" =~ [Ee]rror ]]; then
            echo -e "\033[31m$line\033[0m"  # Red for errors
        elif [[ "$line" =~ [Ww]arning ]]; then
            echo -e "\033[33m$line\033[0m"  # Yellow for warnings
        elif [[ "$line" =~ [Ii]nfo ]]; then
            echo -e "\033[32m$line\033[0m"  # Green for info
        else
            echo "$line"
        fi
    done
}

# Expand common Conda, Git, and Pip shortcuts at the start of a command line.
_command_shortcut_completion() {
    case "${COMP_WORDS[0]}" in
        ca)    COMPREPLY=('conda activate ') ;;
        ci)    COMPREPLY=('conda install ') ;;
        cel)   COMPREPLY=('conda env list ') ;;
        cc)    COMPREPLY=('conda create --name ') ;;
        crm)   COMPREPLY=('conda env remove --name ') ;;
        cr)    COMPREPLY=('conda run --name ') ;;
        cu)    COMPREPLY=('conda update ') ;;
        gad)   COMPREPLY=('git add ') ;;
        gc)    COMPREPLY=('git clone ') ;;
        gcm)   COMPREPLY=('git commit --message ') ;;
        gp)    COMPREPLY=('git pull ') ;;
        gps)   COMPREPLY=('git push ') ;;
        gst)   COMPREPLY=('git status --short --branch ') ;;
        pipc)  COMPREPLY=('pip check ') ;;
        pipf)  COMPREPLY=('pip freeze ') ;;
        pipi)  COMPREPLY=('pip install ') ;;
        plist) COMPREPLY=('pip list ') ;;
        preq)  COMPREPLY=('pip install --requirement ') ;;
        pshow) COMPREPLY=('pip show ') ;;
        pipun) COMPREPLY=('pip uninstall ') ;;
        pipiu) COMPREPLY=('pip install --upgrade ') ;;
        *)     COMPREPLY=(); return 0 ;;
    esac

    compopt -o noquote -o nospace
}

# Keep Bash's normal command and filename completion as the fallback.
complete -o bashdefault -o default -F _command_shortcut_completion -I
