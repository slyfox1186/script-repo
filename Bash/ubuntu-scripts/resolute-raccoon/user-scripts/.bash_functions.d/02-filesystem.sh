#!/usr/bin/env bash
#
# 02-filesystem.sh
#
# Navigates, creates, finds, lists, copies, deletes, syncs and backs up files.
#

# ==============================================================================
# NAVIGATION
# ==============================================================================

# cd wrapper: every successful directory change is also recorded on the directory stack, so
# `dirs -v` lists where you have been and `popd` returns to the previous folder. Options such
# as -P, -L and -- reach the builtin unchanged.
# Lists the new folder only when typed at the prompt, so functions that call cd, or
# capture its output, get a plain directory change.
cd() {
    builtin cd "$@" || return
    builtin pushd -n "$OLDPWD" > /dev/null
    if [[ -t 1 && ${#FUNCNAME[@]} -eq 1 ]]; then
        clear
        ls -1AhFv --color=auto --group-directories-first
    fi
    return 0
}


# ==============================================================================
# CREATE FILES AND FOLDERS
# ==============================================================================

mf() {
    local file
    file="${1-}"

    if [[ -z "$file" ]]; then
        read -r -p "Enter filename: " file || return 1
    fi
    [[ -n "$file" ]] || return 1
    touch -- "$file" || return
    clear; ls -1AhFv --color --group-directories-first
}

mdir() {
    local dir
    dir="${1-}"

    if [[ -z "$dir" ]]; then
        read -r -p "Enter directory name: " dir || return 1
    fi
    [[ -n "$dir" ]] || return 1
    mkdir -p -- "$dir" && cd -- "$dir" || return
    clear; ls -1AhFv --color --group-directories-first
}

# Enhanced file creation with templates
mf_enhanced() {
    local file template
    local -A templates
    file="$1"
    template="$2"

    # Define file templates
    templates=(
        ["bash"]="#!/usr/bin/env bash\n\n# Description: \n# Author: $(whoami)\n# Date: $(date +%Y-%m-%d)\n\n"
        ["python"]="#!/usr/bin/env python3\n\n\"\"\"\nDescription: \nAuthor: $(whoami)\nDate: $(date +%Y-%m-%d)\n\"\"\"\n\n"
        ["html"]="<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n    <meta charset=\"UTF-8\">\n    <meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\">\n    <title>Document</title>\n</head>\n<body>\n    \n</body>\n</html>"
        ["js"]="/**\n * Description: \n * Author: $(whoami)\n * Date: $(date +%Y-%m-%d)\n */\n\n"
    )

    if [[ -z "$file" ]]; then
        read -rp "Enter filename: " file
        echo "Available templates: ${!templates[*]}"
        read -rp "Enter template type (or press Enter for none): " template
    fi

    if [[ -f "$file" ]]; then
        echo "File already exists: $file"
        read -rp "Overwrite? (y/N): " confirm
        [[ "$confirm" != "y" ]] && return 1
    fi

    # Create file with template if specified
    if [[ -n "$template" && -n "${templates[$template]}" ]]; then
        echo -e "${templates[$template]}" > "$file"
        echo "Created $file with $template template"
    else
        touch "$file"
        echo "Created empty file: $file"
    fi

    chmod 755 "$file"
    clear; ls -1AhFv --color --group-directories-first
}

# Smart directory creation with git init option
mdir_enhanced() {
    local dir init_git
    dir="$1"
    init_git="$2"

    if [[ -z "$dir" ]]; then
        read -rp "Enter directory name: " dir
        read -rp "Initialize git repository? (y/N): " init_git
    fi

    if [[ -d "$dir" ]]; then
        echo "Directory already exists: $dir"
        read -rp "Continue anyway? (y/N): " confirm
        [[ "$confirm" != "y" ]] && return 1
    fi

    mkdir -p "$dir"
    cd "$dir" || return 1

    if [[ "$init_git" == "y" ]]; then
        git init
        echo "# $(basename "$PWD")" > README.md
        echo "Created README.md"

        # Create basic .gitignore
        cat > .gitignore << 'EOF'
# OS generated files
.DS_Store
.DS_Store?
._*
.Spotlight-V100
.Trashes
ehthumbs.db
Thumbs.db

# Editor files
*.swp
*.swo
*~

# Log files
*.log

# Temporary files
*.tmp
*.temp
EOF
        echo "Created .gitignore"
    fi

    echo "Created directory: $dir"
    clear; ls -1AhFv --color --group-directories-first
}


# ==============================================================================
# FIND FILES
# ==============================================================================

ffind() {
    local fname ftype fpath
    local -a find_args
    fname="${1-}"
    ftype="${2-}"
    fpath="${3-}"

    if (($# == 0)); then
        read -r -p "Enter the name to search for: " fname
        read -r -p "Enter a type of FILE (d|f|blank for any): " ftype
        read -r -p "Enter the starting path (blank for current directory): " fpath
    fi
    if [[ -z "$fname" ]]; then
        echo "A name to search for is required."
        return 1
    fi
    fpath=${fpath:-.}

    find_args=("$fpath" -iname "$fname")
    if [[ -n "$ftype" ]]; then
        case "$ftype" in
            d|f) find_args+=(-type "$ftype") ;;
            *)
                echo "Invalid FILE type. Please use \"d\" for directories or \"f\" for files."
                return 1
                ;;
        esac
    fi

    command find "${find_args[@]}"
}

# Improved find with better error handling and features
ffind_enhanced() {
    local fname ftype fpath max_depth case_sensitive
    local -a find_args
    fname="$1"
    ftype="$2"
    fpath="${3:-.}"
    max_depth="$4"
    case_sensitive="$5"

    # Interactive mode if no arguments
    if [[ "$#" -eq 0 ]]; then
        echo "Enhanced Find Utility"
        echo "======================="
        read -rp "Search term: " fname
        echo "File types: [f]ile, [d]irectory, [l]ink, [any]"
        read -rp "Type (default: any): " ftype
        read -rp "Search path (default: current dir): " fpath
        read -rp "Max depth (default: unlimited): " max_depth
        read -rp "Case sensitive? (y/N): " case_sensitive

        fpath="${fpath:-.}"
    fi

    # Validate search path
    if [[ ! -d "$fpath" ]]; then
        echo "Invalid search path: $fpath"
        return 1
    fi

    # Build find command
    find_args=("$fpath")

    # Add max depth
    if [[ -n "$max_depth" && "$max_depth" =~ ^[0-9]+$ ]]; then
        find_args+=(-maxdepth "$max_depth")
    fi

    # Add name search (case sensitivity)
    if [[ "$case_sensitive" == "y" ]]; then
        find_args+=(-name "$fname")
    else
        find_args+=(-iname "$fname")
    fi

    # Add type filter
    case "$ftype" in
        f|file) find_args+=(-type f) ;;
        d|dir|directory) find_args+=(-type d) ;;
        l|link) find_args+=(-type l) ;;
    esac

    echo "Searching for '$fname' in $fpath..."
    echo "Command: find ${find_args[*]}"
    echo

    # Execute find and format output
    local results
    results=0
    while IFS= read -r result; do
        ((results++))

        # Get file info
        if [[ -f "$result" ]]; then
            local size modified
            size=$(du -h "$result" 2>/dev/null | cut -f1)
            modified=$(stat -c '%Y' "$result" 2>/dev/null | xargs -I {} date -d '@{}' '+%Y-%m-%d %H:%M')
            echo "$result ($size, modified: $modified)"
        elif [[ -d "$result" ]]; then
            local items
            items=$(find "$result" -maxdepth 1 2>/dev/null | wc -l)
            echo "$result ($((items-1)) items)"
        else
            echo "$result"
        fi
    done < <(find "${find_args[@]}" 2>/dev/null)

    echo
    if [[ $results -eq 0 ]]; then
        echo "No results found"
    else
        echo "Found $results result(s)"
    fi
}

# Smart file search with content preview
search_files() {
    local search_term file_pattern search_path show_content
    search_term="$1"
    file_pattern="${2:-*}"
    search_path="${3:-.}"
    show_content="${4:-n}"

    if [[ -z "$search_term" ]]; then
        echo "Usage: search_files <search_term> [file_pattern] [path] [show_content]"
        echo "Example: search_files 'function' '*.sh' /home/user y"
        return 1
    fi

    echo "Searching for '$search_term' in $file_pattern files"
    echo "Path: $search_path"
    echo "=================================================="
    echo

    local results
    results=0
    while IFS= read -r file; do
        ((results++))
        local matches
        matches=$(grep -c "$search_term" "$file" 2>/dev/null)
        echo "$file ($matches matches)"

        if [[ "$show_content" == "y" ]]; then
            echo "   Preview:"
            grep -n "$search_term" "$file" 2>/dev/null | head -3 | sed 's/^/   /'
            echo
        fi
    done < <(find "$search_path" -name "$file_pattern" -type f -exec grep -l "$search_term" {} \; 2>/dev/null)

    if [[ $results -eq 0 ]]; then
        echo "No files found containing '$search_term'"
    else
        echo "Found $results file(s) containing '$search_term'"
    fi
}


# ==============================================================================
# LISTINGS AND COUNTS
# ==============================================================================

# Display files in a directory with various sort options
ls_interactive() {
  local choice
  if [[ -z "$1" ]]; then
    echo "Please provide the full path of a folder as an argument."
    return 1
  fi

  if [[ ! -d "$1" ]]; then
    echo "The provided path is not a valid directory."
    return 1
  fi

  echo "How do you want to display the files?"
  echo "1. By name"
  echo "2. By date installed"
  echo "3. By date modified"
  echo "4. By date accessed"
  echo "5. By date created"
  echo "6. By size"

  read -rp "Enter your choice (1-6): " choice

  case $choice in
    1)
      ls -1 "$1"
      ;;
    2)
      ls -1tr "$1"
      ;;
    3)
      ls -1t "$1"
      ;;
    4)
      ls -1u "$1"
      ;;
    5)
      ls -1U "$1"
      ;;
    6)
      ls -1S "$1"
      ;;
    *)
      echo "Invalid choice. Please enter a number between 1 and 6."
      ;;
  esac
}

dfl() {
    local choice

    if [[ -z "${1-}" ]]; then
        echo "Please provide the full path of a folder as an argument."
        return 1
    fi
    if [[ ! -d "$1" ]]; then
        echo "The provided path is not a valid directory."
        return 1
    fi

    echo "How do you want to display the files?"
    echo "1. By name"
    echo "2. By date modified, oldest first"
    echo "3. By date modified, newest first"
    echo "4. By date accessed, newest first"
    echo "5. By date created, newest first"
    echo "6. By size, largest first"

    read -r -p "Enter your choice (1-6): " choice

    case $choice in
        1) ls -1 -- "$1" ;;
        2) ls -1tr -- "$1" ;;
        3) ls -1t -- "$1" ;;
        4) ls -1tu -- "$1" ;;
        5) ls -1t --time=birth -- "$1" ;;
        6) ls -1S -- "$1" ;;
        *)
            echo "Invalid choice. Please enter a number between 1 and 6."
            return 1
            ;;
    esac
}

# Count every item (files, folders, links) directly inside the current folder.
countf() {
    local item_count
    clear
    item_count=$(find . -mindepth 1 -maxdepth 1 -printf . | wc -c)
    echo "There are $item_count items in this folder"
}

count_dir() {
    local keep_count
    keep_count=$(find . -maxdepth 1 -type f | wc -l)
    echo "The total directory file count is (non-recursive): $keep_count"
    echo
}

count_dirr() {
    local keep_count
    clear
    keep_count=$(find . -type f | wc -l)
    echo "The total directory file count is (recursive): $keep_count"
    echo
}

count_lines() {
    if [[ -z "$1" ]]; then
        echo "Usage: count_lines \"<filename>\""
        return 1
    fi

    local FILENAME
    FILENAME="$1"

    find ./ -type f -name "$FILENAME" -exec wc -l {} + 2>/dev/null |
    grep -v total |
    sort -nr |
    awk '{sub(/^\.\//, "", $2); print NR ". " $2 ": " $1 " lines"}'
}

count_chars() {
    if [[ -z "$1" ]]; then
        echo "Usage: count_chars \"<filename>\""
        return 1
    fi

    local FILENAME
    FILENAME="$1"

    find ./ -type f -name "$FILENAME" -exec wc -m {} + 2>/dev/null |
    grep -v total |
    sort -nr |
    awk '{sub(/^\.\//, "", $2); print NR ". " $2 ": " $1 " chars"}'
}

# Get system space specs
fs_info() {
    # Default values
    local show_inode specific_dir threshold show_summary
    show_inode=0
    specific_dir=""
    threshold=80
    show_summary=0

    # Parse options
    local OPTIND
    while getopts "id:t:s" opt; do
        case $opt in
            i) show_inode=1 ;;
            d) specific_dir="$OPTARG" ;;
            t) threshold="$OPTARG" ;;
            s) show_summary=1 ;;
            *)
                echo "Usage: fs_info [-i] [-d directory] [-t threshold] [-s]"
                return 1
                ;;
        esac
    done
    shift $((OPTIND - 1))

    # Validate the directory argument to ensure it isn't another option
    if [[ -n "$specific_dir" && "$specific_dir" == -* ]]; then
        echo "Error: The -d option requires a valid directory argument, not '$specific_dir'."
        return 1
    fi

    # Optionally display disk usage for a specific directory,
    # suppressing errors (e.g. Permission denied)
    if [[ -n "$specific_dir" ]]; then
         echo -e "\nDisk usage for directory: $specific_dir"
         du -sh "$specific_dir" 2>/dev/null
    fi

    # Display file system usage (human-readable) using process substitution
    echo -e "\nFilesystem usage:"
    echo -e "Filesystem\tSize\tUsed\tAvail\tUse%\tMounted on"
    local source size used avail pcent mount usage color inodes iused ifree
    while read -r source size used avail pcent mount; do
         # Remove the '%' sign for numeric comparison
         usage=${pcent%\%}
         if [[ "$usage" -ge "$threshold" ]]; then
             color="\033[0;31m"  # Red if usage is at or above threshold
         else
             color="\033[0;32m"  # Green if below threshold
         fi
         echo -e "$source\t$size\t$used\t$avail\t${color}${pcent}\033[0m\t$mount"
    done < <(df -h --output=source,size,used,avail,pcent,target | tail -n +2)

    # Optionally display inode usage if the -i flag is provided
    if [[ "$show_inode" -eq 1 ]]; then
         echo -e "\nInode usage:"
         echo -e "Filesystem\tInodes\tIUsed\tIFree\tIUse%\tMounted on"
         while read -r source inodes iused ifree pcent mount; do
              usage=${pcent%\%}
              if [[ "$usage" -ge "$threshold" ]]; then
                  color="\033[0;31m"
              else
                  color="\033[0;32m"
              fi
              echo -e "$source\t$inodes\t$iused\t$ifree\t${color}${pcent}\033[0m\t$mount"
         done < <(df -ih --output=source,inodes,iused,ifree,pcent,target | tail -n +2)
    fi

    # Optionally display an overall summary if the -s flag is used
    if [[ "$show_summary" -eq 1 ]]; then
         echo -e "\nOverall summary:"
         df -h --total | tail -n 1
    fi
}


# ==============================================================================
# COPY AND MOVE
# ==============================================================================

# Copy or move a file or folder into ~/tmp, keeping its name, ownership and permissions.
cpf() {
    (($# > 0)) || { printf 'Usage: cpf PATH...\n' >&2; return 1; }
    mkdir -p -- "$HOME/tmp" && cp -a -- "$@" "$HOME/tmp/" || return
    clear; ls -1AhFv --color --group-directories-first
}

mvf() {
    (($# > 0)) || { printf 'Usage: mvf PATH...\n' >&2; return 1; }
    mkdir -p -- "$HOME/tmp" && mv -- "$@" "$HOME/tmp/" || return
    clear; ls -1AhFv --color --group-directories-first
}

# Define this function in your ~/.bashrc (or source it from a script file)
copy_this() {
  local src dest DRY_RUN QUIET script_dir
  local -a INCLUDE=() EXCLUDE=()
  DRY_RUN=false
  QUIET=false

  # Determine the directory where this function was defined (i.e. the script/rc file)
  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  src="$script_dir"   # default source

  # Usage helper
  _ce_usage() {
    cat <<EOF
Usage: copy_this -d <dest> [options]

Defaults to copying from the directory where this function lives:
  Source → $src

Required:
  -d <dir>        Destination directory

Options:
  -i <pattern>    Include only these patterns (repeatable)
  -e <pattern>    Exclude these patterns (repeatable)
  -n              Dry-run (show what would happen)
  -q              Quiet (no rsync -v)
  -h              Show this help and exit

Examples:
  # Copy only .sh from this script's dir into 'out/', excluding nothing:
  copy_this -i '*.sh' -d out/

  # Copy everything except .py:
  copy_this -e '*.py' -d out/

  # Dry-run: include .txt, exclude .log
  copy_this -i '*.txt' -e '*.log' -d out/ -n
EOF
  }

  # Parse args
  while [[ $# -gt 0 ]]; do
    case $1 in
      -i|--include)
        INCLUDE+=("$2"); shift 2 ;;
      -e|--exclude)
        EXCLUDE+=("$2"); shift 2 ;;
      -d|--dest|--destination)
        dest="$2"; shift 2 ;;
      -n|--dry-run)
        DRY_RUN=true; shift ;;
      -q|--quiet)
        QUIET=true; shift ;;
      -h|--help)
        _ce_usage; return 0 ;;
      *)
        echo "Error: Unknown option '$1'" >&2
        _ce_usage; return 1 ;;
    esac
  done

  # Check required
  if [[ -z "${dest:-}" ]]; then
    echo "Error: -d <dest> is required." >&2
    _ce_usage; return 1
  fi

  # Ensure rsync is available
  if ! command -v rsync &>/dev/null; then
    echo "Error: rsync not found in PATH." >&2
    return 1
  fi

  # Build rsync command
  local -a cmd=()
  cmd=(rsync -a)
  $QUIET || cmd+=(-v)
  $DRY_RUN && cmd+=(--dry-run)

  if (( ${#INCLUDE[@]} )); then
    cmd+=(--include='*/')
    for p in "${INCLUDE[@]}"; do cmd+=(--include="$p"); done
    for p in "${EXCLUDE[@]}"; do cmd+=(--exclude="$p"); done
    cmd+=(--exclude='*')
  else
    for p in "${EXCLUDE[@]}"; do cmd+=(--exclude="$p"); done
  fi

  cmd+=("$src"/ "$dest"/)

  echo "Running: ${cmd[*]}"
  "${cmd[@]}"
}


# ==============================================================================
# DELETE
# ==============================================================================

# Succeeds when PATH is /, $HOME, an ancestor of $HOME, or a top-level system directory.
_is_protected_path() {
    local path
    path=$(realpath -m -- "$1") || return 0
    case "$path" in
        /|/bin|/boot|/dev|/etc|/home|/lib|/lib32|/lib64|/media|/mnt|/opt|/proc|/root|/run|/sbin|/snap|/srv|/sys|/tmp|/usr|/usr/*|/var)
            return 0 ;;
    esac
    [[ "$HOME/" == "$path/"* ]]
}

# Shows the targets and asks before deleting with sudo.
_confirm_delete() {
    local answer
    printf 'About to delete with sudo:\n'
    printf '  %s\n' "$@"
    read -r -p 'Delete these? [y/N] ' answer || return 1
    [[ $answer == [yY] || $answer == [yY][eE][sS] ]]
}

rmf() {
    local -a files

    if (($# == 0)); then
        clear
        ls -1AvhF --color --group-directories-first
        echo
        read -r -a files -p "Enter the file path(s) to delete: "
    else
        files=("$@")
    fi

    ((${#files[@]} > 0)) || return 1
    _confirm_delete "${files[@]}" || return 1
    sudo rm -- "${files[@]}" || return
    echo
    ls -1AvhF --color --group-directories-first
}

rmd() {
    local path
    local -a dirs

    if (($# == 0)); then
        clear
        ls -1AvhF --color --group-directories-first
        echo
        read -r -a dirs -p "Enter the directory path(s) to delete: "
    else
        dirs=("$@")
    fi

    ((${#dirs[@]} > 0)) || return 1
    for path in "${dirs[@]}"; do
        if [[ -z "$path" ]] || _is_protected_path "$path"; then
            printf 'Refusing unsafe directory target: %q\n' "$path" >&2
            return 1
        fi
    done
    _confirm_delete "${dirs[@]}" || return 1
    sudo rm -rf -- "${dirs[@]}" || return
    echo
    ls -1AvhF --color --group-directories-first
}


# ==============================================================================
# OWNERSHIP AND PERMISSIONS
# ==============================================================================

# Take ownership of the current directory tree. Directories and files that are already
# executable stay traversable or runnable; plain files do not become executable.
toa() {
    local answer
    if _is_protected_path "$PWD"; then
        printf 'Refusing to change ownership of %s.\n' "$PWD" >&2
        return 1
    fi
    read -r -p "Take ownership of everything under $PWD? [y/N] " answer || return 1
    [[ $answer == [yY] || $answer == [yY][eE][sS] ]] || return 1
    sudo chown -R -- "$USER:$USER" "$PWD" && sudo chmod -R u+rwX,go+rX -- "$PWD" || return
    clear; ls -1AvhF --color --group-directories-first
}

town() {
    local file

    (($# > 0)) || { printf 'Usage: town PATH...\n' >&2; return 1; }
    for file in "$@"; do
        if [[ ! -e "$file" ]]; then
            echo "File does not exist: $file"
            return 1
        fi
        if ! sudo chown -- "$USER:$USER" "$file" || ! sudo chmod 755 -- "$file"; then
            echo "Failed to change ownership and permissions of: $file"
            return 1
        fi
    done
    clear
    ls -1AvhF --color --group-directories-first
}

# Defaults come from the umask, as if the item had just been created. Scripts and programs
# keep execute so they still run. Only items you own are changed, because a system file's
# correct mode (such as 600 on a secret) cannot be inferred from the umask.
resetperms() {
    local recursive dry_run arg target item mask file_mode exec_mode dir_mode
    local want current magic b status changed same skipped
    local -a targets=()
    recursive=0
    dry_run=0
    status=0
    changed=0
    same=0
    skipped=0

    _resetperms_help() {
        local b c n
        b=''
        c=''
        n=''
        if [[ -t 1 && ! -v NO_COLOR ]]; then
            b=$'\033[1m'
            c=$'\033[36m'
            n=$'\033[0m'
        fi
        printf '%sresetperms%s  Reset files and folders to their default permissions\n\n' "$b" "$n"
        printf '%sUSAGE%s\n' "$b" "$n"
        printf '  resetperms [OPTIONS] PATH...\n\n'
        printf '%sOPTIONS%s\n' "$b" "$n"
        printf '  %s-r%s, %s--recursive%s   Also reset everything inside each folder\n' "$c" "$n" "$c" "$n"
        printf '  %s-n%s, %s--dry-run%s     Show what would change without changing it\n' "$c" "$n" "$c" "$n"
        printf '  %s-h%s, %s--help%s        Show this help\n\n' "$c" "$n" "$c" "$n"
        printf '%sDEFAULTS%s (umask %s)\n' "$b" "$n" "$(umask)"
        printf '  Files                    %03o\n' "$(( 0666 & ~8#$(umask) ))"
        printf '  Scripts (#!) and ELF     %03o\n' "$(( 0777 & ~8#$(umask) ))"
        printf '  Folders                  %03o\n\n' "$(( 0777 & ~8#$(umask) ))"
        printf '%sSKIPPED%s\n' "$b" "$n"
        printf '  Symlinks, items owned by someone else (run town first), your home folder\n'
        printf '  and top-level system folders.\n\n'
        printf '%sEXAMPLES%s\n' "$b" "$n"
        printf '  resetperms notes.txt ~/tmp/report.pdf   Named files, relative or full paths\n'
        printf '  resetperms *.jpg                         Every .jpg in this folder\n'
        printf '  resetperms -r ~/tmp/project              A folder and everything in it\n'
        printf '  resetperms -n -r .                       Preview this folder tree\n'
    }

    # One item: work out its default mode, then change it or report it.
    _resetperms_one() {
        item=$1
        if [[ -L $item ]]; then
            skipped=$((skipped + 1))
            return 0
        fi
        if [[ ! -O $item ]]; then
            printf 'Not yours, skipped: %s\n' "$item" >&2
            skipped=$((skipped + 1))
            return 0
        fi
        if [[ -d $item ]]; then
            want=$dir_mode
        else
            want=$file_mode
            # Only regular files are read: opening a FIFO or device would block forever.
            if [[ -f $item ]]; then
                magic=''
                LC_ALL=C IFS= read -r -n 4 -d '' magic < "$item" 2>/dev/null
                if [[ $magic == '#!'* || $magic == $'\x7fELF' ]]; then
                    want=$exec_mode
                fi
            fi
        fi
        current=$(stat -c %a -- "$item") || { status=1; return 0; }
        if (( 8#$current == 8#$want )); then
            same=$((same + 1))
            return 0
        fi
        # Five digits make GNU chmod also clear setuid and setgid on folders.
        if (( dry_run == 0 )) && ! chmod "00$want" -- "$item"; then
            status=1
            return 0
        fi
        printf '  %s -> %s  %s\n' "$current" "$want" "$item"
        changed=$((changed + 1))
    }

    while (($# > 0)); do
        arg=$1
        case "$arg" in
            -r|--recursive) recursive=1 ;;
            -n|--dry-run) dry_run=1 ;;
            -h|--help) _resetperms_help; return 0 ;;
            --recursive=*|--dry-run=*|--help=*)
                printf 'resetperms: %s takes no value\n' "${arg%%=*}" >&2
                return 2 ;;
            --) shift; targets+=("$@"); break ;;
            -?*)
                printf 'resetperms: unknown option %s (see resetperms --help)\n' "$arg" >&2
                return 2 ;;
            *) targets+=("$arg") ;;
        esac
        shift
    done
    if ((${#targets[@]} == 0)); then
        printf 'Usage: resetperms [-r] [-n] PATH...  (resetperms --help for more)\n' >&2
        return 2
    fi

    mask=$(umask)
    printf -v file_mode '%03o' "$(( 0666 & ~8#$mask ))"
    printf -v exec_mode '%03o' "$(( 0777 & ~8#$mask ))"
    dir_mode=$exec_mode

    for target in "${targets[@]}"; do
        if [[ ! -e $target && ! -L $target ]]; then
            printf 'Not found: %s\n' "$target" >&2
            status=1
            continue
        fi
        if _is_protected_path "$target"; then
            printf 'Refusing to change %s\n' "$target" >&2
            status=1
            continue
        fi
        if (( recursive == 1 )) && [[ -d $target && ! -L $target ]]; then
            while IFS= read -r -d '' item; do
                _resetperms_one "$item"
            done < <(find -P "$target" -print0)
        else
            _resetperms_one "$target"
        fi
    done

    b='Would change'
    (( dry_run == 1 )) || b='Changed'
    printf '%s %d, already default %d, skipped %d\n' "$b" "$changed" "$same" "$skipped"
    unset -f _resetperms_help _resetperms_one
    return "$status"
}



# ==============================================================================
# RSYNC
# ==============================================================================

# rsync -R copies the path after "/./", so inserting it before the last component recreates
# only the source folder itself inside the destination, not its full absolute path.
_rsync_relative_source() {
    local source
    source=$(realpath -e -- "$1") || return
    printf '%s/./%s\n' "${source%/*}" "${source##*/}"
}

rsr() {
    local destination source modified_source

    echo "This rsync command recursively copies the source folder into the chosen destination."
    echo "The original files stay in the source folder. To move them instead, use 'rsrd'."
    echo
    read -r -p "Enter the source path: " source || return 1
    read -r -p "Enter the destination path: " destination || return 1
    modified_source=$(_rsync_relative_source "$source") || return
    echo

    rsync -aR --acls --mkpath --info=progress2 -- "$modified_source" "$destination"
}

rsrd() {
    local answer destination source modified_source

    echo "This rsync command recursively moves the source folder into the chosen destination."
    echo "Each source file is DELETED after it has been copied. To keep them, use 'rsr'."
    echo
    read -r -p "Enter the source path: " source || return 1
    read -r -p "Enter the destination path: " destination || return 1
    modified_source=$(_rsync_relative_source "$source") || return
    source=${modified_source/\/.\//\/}
    if _is_protected_path "$source"; then
        printf 'Refusing to move %s.\n' "$source" >&2
        return 1
    fi
    read -r -p "Move $source into $destination? [y/N] " answer || return 1
    [[ $answer == [yY] || $answer == [yY][eE][sS] ]] || return 1
    echo

    rsync -aR --acls --mkpath --info=progress2 --remove-source-files -- "$modified_source" "$destination" || return
    # --remove-source-files leaves the emptied folder tree behind.
    find "$source" -depth -type d -empty -delete
}


# ==============================================================================
# BACKUPS
# ==============================================================================

# Quick backup utility
quick_backup() {
    local source_path backup_name backup_dir
    source_path="$1"
    backup_name="${2:-backup_$(date +%Y%m%d_%H%M%S)}"
    backup_dir="$HOME/backups"

    if [[ -z "$source_path" ]]; then
        echo "Usage: quick_backup <source_path> [backup_name]"
        echo "Example: quick_backup /home/user/project my_project_backup"
        return 1
    fi

    if [[ ! -e "$source_path" ]]; then
        echo "Source path does not exist: $source_path"
        return 1
    fi

    # Create backup directory if it doesn't exist
    [[ ! -d "$backup_dir" ]] && mkdir -p "$backup_dir"

    echo "Creating backup: $backup_name"
    echo "================================="
    echo "Source: $source_path"
    echo "Destination: $backup_dir/$backup_name.tar.gz"
    echo

    # Create compressed backup
    if tar -czf "$backup_dir/$backup_name.tar.gz" -C "$(dirname "$source_path")" "$(basename "$source_path")"; then
        local backup_size
        backup_size=$(du -h "$backup_dir/$backup_name.tar.gz" | cut -f1)
        echo "Backup created successfully!"
        echo "Size: $backup_size"
        echo "Location: $backup_dir/$backup_name.tar.gz"
    else
        echo "Backup failed!"
        return 1
    fi
}

# List all backups
list_backups() {
    local backup_dir
    backup_dir="$HOME/backups"

    if [[ ! -d "$backup_dir" ]]; then
        echo "No backup directory found at $backup_dir"
        return 1
    fi

    echo "Available Backups"
    echo "==================="

    if [[ -z "$(ls -A "$backup_dir" 2>/dev/null)" ]]; then
        echo "No backups found"
        return 0
    fi

    ls -lht "$backup_dir" | awk 'NR>1 {
        size = $5
        date = $6 " " $7 " " $8
        name = $9
        printf "%-15s %-20s %s\n", size, date, name
    }'
}
