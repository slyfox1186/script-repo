#!/usr/bin/env bash
#
# 02-filesystem.sh
#
# Navigates, creates, finds, lists, copies, deletes, syncs and backs up files.
#

# ==============================================================================
# NAVIGATION
# ==============================================================================

# cd wrapper: every successful directory change is also recorded on the
# directory stack, so `dirs -v` lists where you have been and `popd` returns to
# the previous folder. Options such as -P, -L and -- reach the builtin
# unchanged.
# Lists the new folder only when typed at the prompt, so functions that call cd,
# or capture its output, get a plain directory change.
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
    local file template confirm
    local -A templates=()
    file="$1"
    template="$2"

    templates=(
        ["bash"]="#!/usr/bin/env bash\n\n# Description: \n# Author: $(whoami)\n# Date: $(date +%Y-%m-%d)\n\n"
        ["python"]="#!/usr/bin/env python3\n\n\"\"\"\nDescription: \nAuthor: $(whoami)\nDate: $(date +%Y-%m-%d)\n\"\"\"\n\n"
        ["html"]="<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n    <meta charset=\"UTF-8\">\n    <meta name=\"viewport\" content=\"width=device-width, initial-scale=1.0\">\n    <title>Document</title>\n</head>\n<body>\n    \n</body>\n</html>"
        ["ts"]="/**\n * Description: \n * Author: $(whoami)\n * Date: $(date +%Y-%m-%d)\n */\n\n"
    )

    if [[ -z "$file" ]]; then
        read -rp "Enter filename: " file
        echo "Available templates: ${!templates[*]}"
        read -rp "Enter template type (or press Enter for none): " template
    fi

    if [[ -L $file || ( -e $file && ! -f $file ) ]]; then
        printf 'Expected a regular file: %s\n' "$file" >&2
        return 1
    fi
    if [[ -f "$file" ]]; then
        echo "File already exists: $file"
        read -rp "Overwrite? (y/N): " confirm
        [[ "$confirm" != "y" ]] && return 1
    fi

    if [[ -n "$template" && -n "${templates[$template]}" ]]; then
        printf '%b\n' "${templates[$template]}" > "$file" || return
        echo "Created $file with $template template"
    else
        touch -- "$file" || return
        echo "Created empty file: $file"
    fi

    if [[ $template == bash || $template == python ]]; then
        chmod u+x -- "$file" || return
    fi
    clear; ls -1AhFv --color --group-directories-first
}

# Smart directory creation with git init option
mdir_enhanced() {
    local dir init_git confirm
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

    mkdir -p -- "$dir" || return
    cd -- "$dir" || return

    if [[ "$init_git" == "y" ]]; then
        git init -b main || return
        if [[ ! -e README.md && ! -L README.md ]]; then
            printf '# %s\n' "${PWD##*/}" > README.md || return
            echo "Created README.md"
        fi

        if [[ ! -e .gitignore && ! -L .gitignore ]]; then
            cat > .gitignore << 'EOF' || return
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
    fi

    echo "Created directory: $dir"
    clear; ls -1AhFv --color --group-directories-first
}


# ==============================================================================
# FIND FILES
# ==============================================================================

ffind() {
    local fname ftype fpath
    local -a find_args=()
    fname="${1-}"
    ftype="${2-}"
    fpath="${3-}"

    if (($# == 0)); then
        read -r -p "Enter the name to search for: " fname
        read -r -p "Enter a type of FILE (d|f|blank for any): " ftype
        read -r -p "Enter the starting path (blank for current directory): " \
            fpath
    fi
    if [[ -z "$fname" ]]; then
        echo "A name to search for is required."
        return 1
    fi
    fpath=${fpath:-.}

    [[ $fpath != -* ]] || fpath=./$fpath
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
    local fname ftype fpath max_depth case_sensitive results result size modified items
    local -a find_args=()
    fname="$1"
    ftype="$2"
    fpath="${3:-.}"
    max_depth="$4"
    case_sensitive="$5"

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

    if [[ ! -d "$fpath" ]]; then
        echo "Invalid search path: $fpath"
        return 1
    fi

    [[ $fpath != -* ]] || fpath=./$fpath
    find_args=("$fpath")

    if [[ -n $max_depth ]]; then
        [[ $max_depth =~ ^[0-9]+$ ]] || { echo "Invalid maximum depth." >&2; return 2; }
        find_args+=(-maxdepth "$max_depth")
    fi

    if [[ "$case_sensitive" == "y" ]]; then
        find_args+=(-name "$fname")
    else
        find_args+=(-iname "$fname")
    fi

    case "$ftype" in
        f|file) find_args+=(-type f) ;;
        d|dir|directory) find_args+=(-type d) ;;
        l|link) find_args+=(-type l) ;;
        ''|any) ;;
        *) echo "Invalid type: $ftype" >&2; return 2 ;;
    esac

    echo "Searching for '$fname' in $fpath..."
    echo "Command: find ${find_args[*]}"
    echo

    results=0
    while IFS= read -r -d '' result; do
        ((++results))

        if [[ -f "$result" ]]; then
            size=$(du -h "$result" 2>/dev/null | cut -f1)
            modified=$(stat -c '%Y' "$result" 2>/dev/null |
                xargs -I {} date -d '@{}' '+%Y-%m-%d %H:%M')
            echo "$result ($size, modified: $modified)"
        elif [[ -d "$result" ]]; then
            items=$(find "$result" -mindepth 1 -maxdepth 1 -printf . | wc -c)
            echo "$result ($items items)"
        else
            echo "$result"
        fi
    done < <(find "${find_args[@]}" -print0)
    wait "$!" || return 1

    echo
    if [[ $results -eq 0 ]]; then
        echo "No results found"
    else
        echo "Found $results result(s)"
    fi
}

# Smart file search with content preview
search_files() {
    local search_term file_pattern search_path show_content results matches file status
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

    [[ $search_path != -* ]] || search_path=./$search_path
    results=0
    status=0
    while IFS= read -r -d '' file; do
        if matches=$(grep -c -- "$search_term" "$file"); then
            ((++results))
        else
            case $? in
                1) continue ;;
                *) status=1; continue ;;
            esac
        fi
        printf '%s (%s matches)\n' "$file" "$matches"
        if [[ $show_content == y ]]; then
            echo "   Preview:"
            grep -nm 3 -- "$search_term" "$file" | sed 's/^/   /'
            echo
        fi
    done < <(find "$search_path" -name "$file_pattern" -type f -print0)
    wait "$!" || return 1
    (( status == 0 )) || return 1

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
ls_interactive() { dfl "$@"; }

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
    keep_count=$(find . -maxdepth 1 -type f -printf . | wc -c)
    echo "The total directory file count is (non-recursive): $keep_count"
    echo
}

count_dirr() {
    local keep_count
    clear
    keep_count=$(find . -type f -printf . | wc -c)
    echo "The total directory file count is (recursive): $keep_count"
    echo
}

count_lines() (
    set -o pipefail
    if [[ -z ${1-} ]]; then
        printf 'Usage: count_lines "filename"\n' >&2
        return 1
    fi
    find . -type f -name "$1" -exec wc -l --total=never -- {} + |
        sort -nr |
        awk '{n=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); sub(/^\.\//, ""); print NR ". " $0 ": " n " lines"}'
)

count_chars() (
    set -o pipefail
    if [[ -z ${1-} ]]; then
        printf 'Usage: count_chars "filename"\n' >&2
        return 1
    fi
    find . -type f -name "$1" -exec wc -m --total=never -- {} + |
        sort -nr |
        awk '{n=$1; sub(/^[[:space:]]*[0-9]+[[:space:]]+/, ""); sub(/^\.\//, ""); print NR ". " $0 ": " n " chars"}'
)

# Get system space specs
fs_info() {
    local show_inode specific_dir threshold show_summary OPTIND opt OPTARG \
        source size used avail pcent mount usage color inodes iused ifree
    show_inode=0
    specific_dir=""
    threshold=80
    show_summary=0

    OPTIND=1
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

    if [[ ! $threshold =~ ^([0-9]{1,2}|100)$ ]]; then
        echo "fs_info: threshold must be an integer from 0 to 100." >&2
        return 2
    fi
    if [[ -n "$specific_dir" && "$specific_dir" == -* ]]; then
        echo "Error: The -d option requires a valid directory argument, not '$specific_dir'."
        return 1
    fi

    if [[ -n "$specific_dir" ]]; then
        echo -e "\nDisk usage for directory: $specific_dir"
        du -sh "$specific_dir" 2>/dev/null
    fi

    echo -e "\nFilesystem usage:"
    echo -e "Filesystem\tSize\tUsed\tAvail\tUse%\tMounted on"
    while read -r source size used avail pcent mount; do
        usage=${pcent%\%}
        if [[ ! $usage =~ ^[0-9]+$ ]]; then
            color=""
        elif (( 10#$usage >= 10#$threshold )); then
            color="\033[0;31m"
        else
            color="\033[0;32m"
        fi
        echo -e \
            "$source\t$size\t$used\t$avail\t${color}${pcent}\033[0m\t$mount"
    done < <(df -h --output=source,size,used,avail,pcent,target | tail -n +2)

    if [[ "$show_inode" -eq 1 ]]; then
        echo -e "\nInode usage:"
        echo -e "Filesystem\tInodes\tIUsed\tIFree\tIUse%\tMounted on"
        while read -r source inodes iused ifree pcent mount; do
            usage=${pcent%\%}
            if [[ ! $usage =~ ^[0-9]+$ ]]; then
                color=""
            elif (( 10#$usage >= 10#$threshold )); then
                color="\033[0;31m"
            else
                color="\033[0;32m"
            fi
            echo -e \
                "$source\t$inodes\t$iused\t$ifree\t${color}${pcent}\033[0m\t$mount"
        done < <(df -h --output=source,itotal,iused,iavail,ipcent,target |
            tail -n +2)
    fi

    if [[ "$show_summary" -eq 1 ]]; then
        echo -e "\nOverall summary:"
        df -h --total | tail -n 1
    fi
}


# ==============================================================================
# COPY AND MOVE
# ==============================================================================

# Copy or move a file or folder into ~/tmp, keeping its name, ownership and
# permissions.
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

copy_this() (
  local src dest DRY_RUN QUIET script_dir p
  local -a INCLUDE=() EXCLUDE=() cmd=()
  dest=
  DRY_RUN=false
  QUIET=false

  script_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  src="$script_dir"   # default source

  _ce_usage() {
    cat <<EOF
Usage: copy_this -d <dest> [options]

Defaults to copying from the directory where this function lives:
  Source  $src

Required:
  -d <dir>        Destination directory

Options:
  -i <pattern>    Include only these patterns (repeatable)
  -e <pattern>    Exclude these patterns (repeatable)
  -n              Dry-run (show what would happen)
  -q              Quiet (no rsync -v)
  -h              Show this help and exit

Examples:
  # Copy only .sh from this script's dir into '../out/', excluding nothing:
  copy_this -i '*.sh' -d ../out/

  # Copy everything except .py:
  copy_this -e '*.py' -d ../out/

  # Dry-run: include .txt, exclude .log
  copy_this -i '*.txt' -e '*.log' -d ../out/ -n
EOF
  }

  while [[ $# -gt 0 ]]; do
    case $1 in
      --include=*|--exclude=*|--dest=*|--destination=*)
        set -- "${1%%=*}" "${1#*=}" "${@:2}" ;;
    esac
    case $1 in
      -i|--include|-e|--exclude|-d|--dest|--destination)
        if [[ -z ${2-} || $2 == -* ]]; then
          printf 'copy_this: %s needs a value\n' "$1" >&2
          return 2
        fi ;;
    esac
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

  if [[ -z "${dest:-}" ]]; then
    echo "Error: -d <dest> is required." >&2
    _ce_usage; return 1
  fi

  if ! command -v rsync &>/dev/null; then
    echo "Error: rsync not found in PATH." >&2
    return 1
  fi

  _check_copy_destination "$src" "$dest" contents || return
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

  cmd+=(-- "$src"/ "$dest"/)

  echo "Running: ${cmd[*]}"
  "${cmd[@]}"
)


# ==============================================================================
# DELETE
# ==============================================================================

# Succeeds when PATH is /, $HOME, an ancestor of $HOME, or a top-level system
# directory.
_is_protected_path() {
    local path
    path=$(realpath -m -- "$1") || return 0
    case "$path" in
        /|/bin|/boot|/dev|/etc|/home|/lib|/lib32|/lib64|/media|/mnt|/opt| \
            /proc|/root|/run|/sbin|/snap|/srv|/sys|/tmp|/usr|/usr/*|/var)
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
    local path
    local -a files=()

    if (($# == 0)); then
        clear
        ls -1AvhF --color --group-directories-first
        echo
        while IFS= read -r -p "File path (blank to finish): " path && [[ -n $path ]]; do
            files+=("$path")
        done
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
    local -a dirs=()

    if (($# == 0)); then
        clear
        ls -1AvhF --color --group-directories-first
        echo
        while IFS= read -r -p "Directory path (blank to finish): " path && [[ -n $path ]]; do
            dirs+=("$path")
        done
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

# Take ownership of the current directory tree. Directories and files that are
# already executable stay traversable or runnable; plain files do not become
# executable.
toa() {
    local answer
    if _is_protected_path "$PWD"; then
        printf 'Refusing to change ownership of %s.\n' "$PWD" >&2
        return 1
    fi
    read -r -p "Take ownership of everything under $PWD? [y/N] " answer ||
        return 1
    [[ $answer == [yY] || $answer == [yY][eE][sS] ]] || return 1
    sudo chown -R -- "$USER:$USER" "$PWD" &&
        sudo chmod -R u+rwX -- "$PWD" || return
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
        if [[ -L $file ]] || _is_protected_path "$file" ||
            ! sudo chown -- "$USER:$USER" "$file"; then
            echo "Cannot take ownership of: $file"
            return 1
        fi
        chmod 777 -- "$file" || return 1
    done
    clear
    ls -1AvhF --color --group-directories-first
}

# Defaults come from the umask, as if the item had just been created. Scripts
# and programs keep execute so they still run. Only items you own are changed,
# because a system file's correct mode (such as 600 on a secret) cannot be
# inferred from the umask.
resetperms() (
    local recursive dry_run arg target item mask file_mode exec_mode dir_mode \
        want current magic b status changed same skipped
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
        printf '  %s-h%s, %s--help%s        Show this help\n\n' \
            "$c" "$n" "$c" "$n"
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
            # Only regular files are read: opening a FIFO or device would block
            # forever.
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
                printf \
                    'resetperms: unknown option %s (see resetperms --help)\n' \
                    "$arg" >&2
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
            [[ $target != -* ]] || target=./$target
            while IFS= read -r -d '' item; do
                _resetperms_one "$item"
            done < <(find -P "$target" -print0)
            wait "$!" || status=1
        else
            _resetperms_one "$target"
        fi
    done

    b='Would change'
    (( dry_run == 1 )) || b='Changed'
    printf '%s %d, already default %d, skipped %d\n' \
        "$b" "$changed" "$same" "$skipped"
    return "$status"
)


# ==============================================================================
# RSYNC
# ==============================================================================

_check_copy_destination() {
    local src dest
    [[ -n $2 ]] || return 1
    src=$(realpath -e -- "$1") || return
    dest=$(realpath -m -- "$2") || return
    if [[ $src == / || $dest/ == "$src/"* || ( $3 == relative && ${dest%/}/${src##*/} == "$src" ) ]]; then
        printf 'Choose a destination that avoids copying the source into itself.\n' >&2
        return 1
    fi
}

# rsync -R copies the path after "/./", so inserting it before the last
# component recreates only the source folder itself inside the destination, not
# its full absolute path.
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
    _check_copy_destination "$source" "$destination" relative || return
    modified_source=$(_rsync_relative_source "$source") || return
    echo

    rsync -aR --acls --mkpath --info=progress2 -- \
        "$modified_source" "$destination"
}

rsrd() {
    local answer destination source modified_source

    echo "This rsync command recursively moves the source folder into the chosen destination."
    echo "Each source file is DELETED after it has been copied. To keep them, use 'rsr'."
    echo
    read -r -p "Enter the source path: " source || return 1
    read -r -p "Enter the destination path: " destination || return 1
    _check_copy_destination "$source" "$destination" relative || return
    modified_source=$(_rsync_relative_source "$source") || return
    source=${modified_source/\/.\//\/}
    if _is_protected_path "$source"; then
        printf 'Refusing to move %s.\n' "$source" >&2
        return 1
    fi
    read -r -p "Move $source into $destination? [y/N] " answer || return 1
    [[ $answer == [yY] || $answer == [yY][eE][sS] ]] || return 1
    echo

    rsync -aR --acls --mkpath --info=progress2 --remove-source-files -- \
        "$modified_source" "$destination" || return
    # --remove-source-files leaves the emptied folder tree behind.
    find "$source" -depth -type d -empty -delete
}


# ==============================================================================
# BACKUPS
# ==============================================================================

# Quick backup utility
quick_backup() (
    local source_path backup_name backup_dir backup_size archive temp
    source_path="${1-}"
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

    if [[ -d $source_path && ! -L $source_path ]]; then
        source_path=$(realpath -e -- "$source_path") || return
        if [[ $(realpath -m -- "$backup_dir")/ == "${source_path%/}/"* ]]; then
            printf 'Backup destination is inside the source: %s\n' "$backup_dir" >&2
            return 1
        fi
    fi
    if [[ $backup_name == */* ]]; then
        printf 'Expected a backup name without a path.\n' >&2
        return 1
    fi
    mkdir -p -- "$backup_dir" || return
    archive=$backup_dir/$backup_name.tar.gz
    if [[ -e $archive || -L $archive ]]; then
        printf 'Backup already exists: %s\n' "$archive" >&2
        return 1
    fi
    temp=$(mktemp -- "$backup_dir/.backup.XXXXXXXX") || return
    trap 'rm -f -- "$temp"' EXIT

    echo "Creating backup: $backup_name"
    echo "================================="
    echo "Source: $source_path"
    echo "Destination: $backup_dir/$backup_name.tar.gz"
    echo

    tar -czf "$temp" -C "$(dirname -- "$source_path")" -- "$(basename -- "$source_path")" || return
    ln -T -- "$temp" "$archive" || return
    backup_size=$(du -h -- "$archive" | cut -f1)
    printf 'Backup created successfully!\nSize: %s\nLocation: %s\n' "$backup_size" "$archive"
)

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

    find "$backup_dir" -mindepth 1 -maxdepth 1 ! -name '.*' \
        -printf '%T@ %s %TY-%Tm-%Td %TH:%TM %f\0' |
        sort -zrn | cut -z -d ' ' -f2- | numfmt -z --to=iec | tr '\0' '\n'
}

