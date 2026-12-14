#!/usr/bin/env bash
#
# 03-text-processing.sh
#
# Removes duplicate lines, edits with sed, searches text, and views or compares files.
#

# ==============================================================================
# DUPLICATE LINES
# ==============================================================================

# Remove consecutive duplicate lines: output to the terminal.
dedupe_consecutive_lines() {
    awk 'f!=$0{print;f=$0}' "$1"
}

# Remove duplicate lines: output to the terminal.
dedupe_lines() {
    awk '!seen[$0]++' "$1"
}

# Remove trailing spaces and duplicate lines in place, then open the result.
dedupe_trimmed_file() {
    perl -i -lne "s/\s*$//; print if ! \$x{\$_}++" "$1" || return
    gnome-text-editor "$1" &>/dev/null &
}

# Remove consecutive duplicate lines: outputs to terminal
rmdc() {
    awk 'f!=$0{print;f=$0}' "$1"
}

# Removed all duplicate lines: outputs to terminal
rmd_lines() {
    awk '!seen[$0]++' "$1"
}

# Remove all duplicate lines and removes trailing spaces before comparing: replaces the file
rmdl() {
    perl -i -lne "s/\s*$//; print if ! \$x{\$_}++" "$1"
    gnome-text-editor "$1"
}


# ==============================================================================
# FIND AND REPLACE
# ==============================================================================

# Usage: fsed [PATTERN REPLACEMENT]
# Replaces a sed basic regular expression in every file directly inside the current folder.
# A "/" in either argument is escaped, so paths work without manual quoting.
fsed() {
    local answer pattern replacement
    local -a files=() matched=()

    if (($# == 0)); then
        read -r -p "Enter the original text: " pattern || return 1
        read -r -p "Enter the replacement text: " replacement || return 1
        echo
    elif (($# == 2)); then
        pattern=$1
        replacement=$2
    else
        printf 'Usage: fsed [PATTERN REPLACEMENT]\n' >&2
        return 1
    fi
    if [[ -z "$pattern" ]]; then
        printf 'The original text cannot be empty.\n' >&2
        return 1
    fi

    mapfile -d '' files < <(find . -maxdepth 1 -type f -print0)
    ((${#files[@]})) && mapfile -d '' matched < <(grep -lZ -- "$pattern" "${files[@]}")
    if ((${#matched[@]} == 0)); then
        printf 'No file in %s contains: %s\n' "$PWD" "$pattern"
        return 1
    fi
    printf 'Files to change:\n'
    printf '  %s\n' "${matched[@]}"
    read -r -p 'Apply the replacement to these files? [y/N] ' answer || return 1
    [[ $answer == [yY] || $answer == [yY][eE][sS] ]] || return 1

    sed -i -- "s/${pattern//\//\\/}/${replacement//\//\\/}/g" "${matched[@]}"
}

mysed() {
  # Check for help flag when passed as the only argument
  if [[ "$#" -eq 1 ]] && { [[ "$1" == "--help" ]] || [[ "$1" == "-h" ]]; }; then
    echo "Usage: mysed 'search_pattern' 'replacement' 'ext1;ext2;...'"
    echo ""
    echo "This function recursively finds files with the specified extensions and"
    echo "performs an in-place substitution of all occurrences of search_pattern"
    echo "with replacement using sed."
    echo ""
    echo "Example:"
    echo "  mysed 'https://old-site\\.example\\.com' 'https://new-site.example.com/' 'ts;tsx;js'"
    return 0
  fi

  if [[ "$#" -ne 3 ]]; then
    echo "Usage: mysed 'search_pattern' 'replacement' 'ext1;ext2;...'"
    return 1
  fi

  local search replace extList i ext
  local -a exts
  search="$1"
  replace="$2"
  extList="$3"

  # Convert the semicolon-separated list to an array.
  IFS=';' read -r -a exts <<< "$extList"

  # Build the find command parameters dynamically.
  local -a find_args=()
  find_args=(.)
  find_args+=(-type f)

  # Begin the grouped file extension tests.
  find_args+=( \( )
  for i in "${!exts[@]}"; do
    # Trim any whitespace in the extension in case it exists.
    ext="${exts[$i]//[[:space:]]/}"
    find_args+=(-name "*.${ext}")
    if [[ "$i" -lt $(( ${#exts[@]} - 1 )) ]]; then
      find_args+=(-o)
    fi
  done
  find_args+=( \) )

  # Append the sed command to replace all matches in place.
  find_args+=(-exec sed -i "s|${search}|${replace}|g" {} +)

  # Execute the find command.
  find "${find_args[@]}"
}

rpt() {
  # usage text
  local usage
  usage="Usage: rpt <find_text> <replace_text> <ext1;ext2;...> [exclude1;exclude2;...]

  Quickly find-and-replace across multiple file extensions.

  Arguments:
    find_text        The literal (or regex) text to search for
    replace_text     The text to replace it with (use '' for deletion)
    ext1;ext2;...    Semicolon-separated list of file extensions (no leading dot)
    exclude1;...     (Optional) Semicolon-separated list of path patterns to skip

  Examples:
    # strip all 'foo' in .js/.ts but skip node_modules and dist
    rpt 'foo' '' 'js;ts' 'node_modules;dist'

    # rename 'oldName'→'newName' in .py
    rpt 'oldName' 'newName' 'py'
  "

  # show help
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    printf "%s\n" "$usage"
    return 0
  fi

  # need at least 3 args
  if [[ $# -lt 3 ]]; then
    printf "Error: too few arguments.\n\n%s\n" "$usage" >&2
    return 1
  fi

  local find_text replace_text ext_list exclude_list ext file
  local -a excludes exts
  find_text="$1"
  replace_text="$2"
  ext_list="$3"
  exclude_list="${4:-}"

  # build exclude regex if provided
  local exclude_regex
  exclude_regex=""
  if [[ -n "$exclude_list" ]]; then
    IFS=';' read -ra excludes <<< "$exclude_list"
    exclude_regex=$(printf "%s|" "${excludes[@]}")
    exclude_regex=${exclude_regex%|}
  fi

  # split extensions
  IFS=';' read -ra exts <<< "$ext_list"

  # run replace
  for ext in "${exts[@]}"; do
    find . -type f -name "*.${ext}" \
      | {
          if [[ -n "$exclude_regex" ]]; then
            grep -Ev "$exclude_regex"
          else
            cat
          fi
        } \
      | while IFS= read -r file; do
          sed -i "s/${find_text}/${replace_text}/g" "$file"
        done
  done
}

# Usage: rm_curly FILE...
# Rewrites ${name} as $name only where the next character cannot extend the name, so
# ${name}_suffix, ${10} and every other brace are left untouched.
rm_curly() {
    local file status
    status=0

    for file in "$@"; do
        if [[ -f "$file" ]]; then
            if perl -i -pe 's/\$\{([A-Za-z_][A-Za-z0-9_]*|[0-9])\}(?![A-Za-z0-9_])/\$$1/g' -- "$file"; then
                printf 'Modified file: %s\n' "$file"
            else
                status=1
            fi
        else
            printf 'File not found: %s\n' "$file" >&2
            status=1
        fi
    done
    return "$status"
}

# Usage: bvar [FILE]
# Shows the effect of rewriting $name and $1 as ${name} and ${1}, then optionally applies it.
bvar() {
    local choice fname
    local -a expressions=()
    fname="${1-}"
    expressions=(-e "s/\\\$([A-Za-z_][A-Za-z0-9_]*)/\${\\1}/g" -e "s/\\\$([0-9])/\${\\1}/g")

    if [[ -z "$fname" ]]; then
        read -r -p "Please enter the file path: " fname || return 1
    fi
    if [[ ! -f "$fname" ]]; then
        printf 'File not found: %s\n' "$fname" >&2
        return 1
    fi

    if sed -E "${expressions[@]}" -- "$fname" | diff -u --label "$fname" --label "$fname (braced)" -- "$fname" -; then
        printf 'No unbraced variables found.\n'
        return 0
    fi

    printf "\n%s\n\n%s\n%s\n\n" \
        "Do you want to permanently change this file?" \
        "[1] Yes" \
        "[2] Exit"
    read -r -p "Your choices are (1 or 2): " choice || return 1
    case "$choice" in
        1) sed -E -i "${expressions[@]}" -- "$fname" ;;
        *) return 0 ;;
    esac
}


# ==============================================================================
# SEARCH
# ==============================================================================

ripgrep() {
  # --- 1. Pre-flight Checks ---
  if ! command -v rg &> /dev/null; then
    echo "Error: 'ripgrep' (rg) is not installed or not in your PATH." >&2
    return 1
  fi

  if [[ -z "$1" ]]; then
    echo "Usage: _rg \"<search_pattern>\" [\"<exclude_type1;exclude_type2>\"]" >&2
    return 1
  fi

  # --- 2. Build Arguments ---
  local search_term exclude_types_string type
  local -a rg_args=()
  search_term="$1"
  exclude_types_string="$2"

  # If an exclude string is provided, process it
  if [[ -n "$exclude_types_string" ]]; then
    local exclude_types
    IFS=';' read -ra exclude_types <<< "$exclude_types_string"

    for type in "${exclude_types[@]}"; do
      if [[ -n "$type" ]]; then
        # Use ripgrep's built-in type system to exclude file types
        rg_args+=(--type-not "$type")
      fi
    done
  fi

  # --- 3. Execute Search ---
  # The --fixed-strings flag has been removed to allow for regex/glob patterns.
  # The search term is now treated as a regular expression by default.
  rg "${rg_args[@]}" --line-number -- "$search_term"
}

# Alias to pass both arguments
alias _rg='ripgrep'

# ripgrep_search - A versatile ripgrep function for recursive pattern matching
# Usage: ripgrep_search [options] pattern1 [pattern2 ...]
ripgrep_search() {
    local arg pattern
    local -a rg_options=() patterns=()

    for arg in "$@"; do
        if [[ "$arg" == "--" ]]; then
            break
        fi
        if [[ "$arg" == "-h" ]] || [[ "$arg" == "--help" ]]; then
            cat << 'HELP'
ripgrep_search - A versatile ripgrep function for recursive pattern matching

USAGE:
    ripgrep_search [options] pattern1 [pattern2 ...]
    ripgrep_search [options] -- pattern1 [pattern2 ...]

OPTIONS:
    -h, --help              Show this help message
    -e PATTERN              Add a pattern, including one that starts with "-"
    [rg-options]            Any ripgrep options (e.g., -i, -A 3, -B 3, --type py)

EXAMPLES:
    ripgrep_search "error" "warning"
        Search for both "error" and "warning" patterns

    ripgrep_search -i "TODO" "FIXME"
        Search case-insensitively for TODO and FIXME

    ripgrep_search --type py "import.*requests"
        Search for import patterns only in Python files

    ripgrep_search -A 3 -B 3 "function.*main"
        Show 3 lines before and after matching function main patterns

    rgs "error" "warning"
        Use the short alias (rgs)

NOTE:
    All searches are recursive and show line numbers, filenames, and headings by default.
    Searches include hidden files (--hidden) and ignore VCS ignore files (--no-ignore-vcs).
    Results automatically exclude common directories: node_modules, dist, .next
    Each pattern is searched separately with clear section headers.
    Options that take a value accept it as the next argument or after "=".
HELP
            return 0
        fi
    done

    while (($#)); do
        case "$1" in
            --)
                shift
                patterns+=("$@")
                break
                ;;
            -e|--regexp)
                (($# >= 2)) || { printf 'Error: %s needs a pattern\n' "$1" >&2; return 1; }
                patterns+=("$2")
                shift 2
                ;;
            -A|-B|-C|-t|-T|-g|-m|-M|-j|-d|-E|-r|-f|--after-context|--before-context|--context|\
            --type|--type-not|--type-add|--type-clear|--glob|--iglob|--max-count|--max-columns|\
            --max-depth|--max-filesize|--threads|--encoding|--sort|--sortr|--replace|--file|\
            --context-separator|--field-match-separator|--path-separator|--colors|--color)
                (($# >= 2)) || { printf 'Error: %s needs a value\n' "$1" >&2; return 1; }
                rg_options+=("$1" "$2")
                shift 2
                ;;
            -*)
                rg_options+=("$1")
                shift
                ;;
            *)
                patterns+=("$1")
                shift
                ;;
        esac
    done

    if ((${#patterns[@]} == 0)); then
        echo "Error: At least one pattern must be provided"
        echo "Use -h or --help for usage information"
        return 1
    fi

    for pattern in "${patterns[@]}"; do
        echo "=== Searching for: $pattern ==="
        rg -n --with-filename --heading --hidden --no-ignore-vcs \
            --glob '!node_modules' --glob '!dist' --glob '!.next' \
            "${rg_options[@]}" -e "$pattern" -- .
        echo ""
    done
}

# Alias for quick access
alias rgs='ripgrep_search'

# Search for string in files
findtext() {
  # Initialize flag variables and the search pattern
  local whole_word case_exact pattern
  whole_word=0
  case_exact=0
  pattern=""

  # Iterate over all arguments
  for arg in "$@"; do
    case "$arg" in
      -w|--word)
        whole_word=1
        ;;
      -c|--case|-e|--exact)
        case_exact=1
        ;;
      -*)
        # If an unknown option is encountered, warn the user.
        echo "Unknown option: $arg"
        echo "Usage: findtext [options] \"<search string>\""
        return 1
        ;;
      *)
        # The first non-option argument is the search pattern
        if [[ -z "$pattern" ]]; then
          pattern="$arg"
        else
          echo "Unexpected argument: $arg"
          echo "Usage: findtext [options] \"<search string>\""
          return 1
        fi
        ;;
    esac
  done

  # Make sure a pattern was provided
  if [[ -z "$pattern" ]]; then
    echo "Usage: findtext [options] \"<search string>\""
    return 1
  fi

  # Clear the terminal screen
  clear

  # Set up the basic grep arguments.
  # -rn: search recursively and show line numbers.
  # --color=always: highlight matches.
  local -a args=()
  args=( "-rn" "--color=always" )

  # By default, search is case-insensitive unless a case-exact flag is given.
  if [[ $case_exact -eq 0 ]]; then
    args+=( "-i" )
  fi

  # If whole-word matching is enabled, add the -w flag.
  if [[ $whole_word -eq 1 ]]; then
    args+=( "-w" )
  fi

  local ext exts
  # Specify file extensions to search: ts, tsx, and js.
  local ext_list
  ext_list="ts;tsx;js;py"
  IFS=';' read -ra exts <<< "$ext_list"
  for ext in "${exts[@]}"; do
    args+=( "--include=*.$ext" )
  done

  # Append the search pattern and the current directory.
  args+=( "$pattern" "." )

  # Execute grep with the constructed arguments,
  # then filter out unwanted directories (node_modules, dist, disabled).
  grep "${args[@]}" | grep -Ev 'node_modules/|dist/|disabled/'
}

# Recursively search for a string, with optional extension filter and path exclusion
sst() {
  local usage
  usage="Usage: sst [--case] <search_pattern> \
[avoid_patterns separated by ';'] \
[extensions separated by ';'] \
[exclude_patterns separated by ';']

Quickly search files, excluding certain lines and paths.

Options:
  --case          Case-sensitive match (default is case-insensitive).
  -h, --help      Show this help and exit.

Arguments:
  search_pattern      Text (or regex) to find.
  avoid_patterns      (Optional) Semicolon list of strings; any result line containing these is dropped.
  extensions          (Optional) Semicolon list of extensions to include, e.g. 'ts;js;py'.
  exclude_patterns    (Optional) Semicolon list of path substrings to skip files/dirs."

  # Help
  if [[ "$1" == "-h" || "$1" == "--help" ]]; then
    printf "%s\n" "$usage"; return 0
  fi

  # Case flag?
  local case_sensitive
  case_sensitive=false
  if [[ "$1" == "--case" ]]; then
    case_sensitive=true
    shift
  fi

  # Must have at least a pattern
  if [[ $# -lt 1 ]]; then
    printf "Error: missing <search_pattern>.\n\n%s\n" "$usage" >&2
    return 1
  fi

  local pattern avoid_str extensions exclude_str
  pattern="$1"; shift
  avoid_str="$1"; shift || true
  extensions="$1"; shift || true
  exclude_str="$1"; shift || true

  # Build grep args
  local -a args=()
  args=( -rn --color=always )

  # default to case-insensitive unless --case passed
  if ! $case_sensitive; then
    args+=( -i )
  fi

  # always whole-word match
  args+=( -w )

  # Include only specified extensions
  if [[ -n "$extensions" ]]; then
    IFS=';' read -ra exts <<< "$extensions"
    for e in "${exts[@]}"; do
      args+=( --include="*.$e" )
    done
  fi

  # Exclude paths
  if [[ -n "$exclude_str" ]]; then
    IFS=';' read -ra excls <<< "$exclude_str"
    for x in "${excls[@]}"; do
      args+=( --exclude="*${x}*" --exclude-dir="*${x}*" )
    done
  fi

  # Run grep, then drop any lines containing avoid_patterns
  if [[ -n "$avoid_str" ]]; then
    IFS=';' read -ra avoids <<< "$avoid_str"
    local -a vopts=()
    vopts=( -vF )
    for a in "${avoids[@]}"; do
      vopts+=( -e "$a" )
    done
    grep "${args[@]}" -- "$pattern" | grep "${vopts[@]}"
  else
    grep "${args[@]}" -- "$pattern"
  fi
}

find_any() {
  local -a dirs=()
  dirs=(./src/frontend ./src/backend)
  # 1) find standalone "any" in TS/TSX
  # 2) feed into awk for filtering and colouring
  grep -RIn --color=never '\bany\b' "${dirs[@]}" --exclude-dir=node_modules --include='*.ts' --include='*.tsx' | awk -F: '
  {
    file=$1; line=$2
    # Rebuild the code text (fields 3..end)
    rest = substr($0, length(file)+length(line)+3)

    # Find positions of "//" comment and the first "any"
    cpos = match(rest, /\/\//)
    apos = match(rest, /\bany\b/)

    # If "any" is inside a comment, skip it
    if (cpos && apos > cpos) {
      next
    }

    # Highlight "any" in bold red
    gsub(/\bany\b/, "\033[31;1m&\033[0m", rest)

    # Print file:line:code with colours
    printf("\033[34m%s\033[0m:\033[33m%s\033[0m:%s\n",
           file, line, rest)
  }
  '
}

# Text search with optional recursion, filters and context.
greps() (
    # --------------------------------------------------------------------------
    # Terminal colors (help and error messages only; grep colors its own output)
    # --------------------------------------------------------------------------

    local orange cyan green red reset error_reset
    orange=''
    cyan=''
    green=''
    red=''
    reset=''
    error_reset=''

    if [[ ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
        if [[ -t 1 ]]; then
            orange=$'\e[1;38;5;208m'
            cyan=$'\e[1;36m'
            green=$'\e[32m'
            reset=$'\e[0m'
        fi

        if [[ -t 2 ]]; then
            red=$'\e[1;31m'
            error_reset=$'\e[0m'
        fi
    fi

    # Error prefix; messages are printed with: printf '%s ...\n' "$err" ... >&2
    local err
    err="${red}Error:${error_reset}"

    # --------------------------------------------------------------------------
    # Default configuration
    # --------------------------------------------------------------------------

    local arg glob item option search_dir suffix value added case_sensitive fast has_inline
    local show_help match_mode output_mode pattern color min_depth max_depth recursive full_path
    local -a depth_args=() grep_args=() fast_dirs=() items=() positional=() exclude_dirs=()
    local -a include_dirs=()
    match_mode=''
    output_mode=''
    pattern=''
    added=0
    case_sensitive=0
    fast=0
    has_inline=0
    search_dir="$(pwd)"
    show_help=0
    recursive=0
    full_path=0
    min_depth=0
    max_depth=''
    
    # Options that take a value, space-delimited with padding for lookups.
    local value_options
    value_options=' -C --context -A --after -B --before -m --max-count -t --type'
    value_options+=' -d --directory -I --include -X --exclude -D --exclude-dir --include-dir'
    value_options+=' --min-depth --max-depth '
    value_options=${value_options//$'\n'/ }

    (( $# == 0 )) && show_help=1

    # --------------------------------------------------------------------------
    # Command-line option parsing
    # --------------------------------------------------------------------------

    while (( $# > 0 )); do
        arg=$1
        has_inline=0

        # Split --option=value into option and value.
        if [[ $arg == --?*=* ]]; then
            option=${arg%%=*}
            value=${arg#*=}
            has_inline=1
        else
            option=$arg
        fi

        # Fetch the value for options that need one.
        if [[ $value_options == *" $option "* ]]; then
            if (( ! has_inline )); then
                if (( $# < 2 )); then
                    printf '%s %s requires a value.\n' "$err" "$option" >&2
                    return 2
                fi
                value=$2
                shift
            fi
        elif (( has_inline )); then
            printf '%s %s does not take a value.\n' "$err" "$option" >&2
            return 2
        fi

        case $option in

            # General options
            # ------------------------------------------------------------------

            -h|--help) show_help=1 ;;

            -r|--recursive) recursive=1 ;;

            -F|--fast) fast=1 ;;

            -d|--directory) search_dir=$value ;;

            -f|--full-path) full_path=1 ;;

            # Pattern matching
            # ------------------------------------------------------------------

            -s|--case-sensitive) case_sensitive=1 ;;

            -w|--word) grep_args+=(--word-regexp) ;;

            -x|--exact-line) grep_args+=(--line-regexp) ;;

            -E|--regex|-P|--perl)
                if [[ -n $match_mode ]]; then
                    printf '%s Use only one of -E or -P.\n' "$err" >&2
                    return 2
                fi
                case $option in
                    -E|--regex) match_mode='--extended-regexp' ;;
                    *)          match_mode='--perl-regexp' ;;
                esac
                ;;

            -v|--invert) grep_args+=(--invert-match) ;;

            # Output control (mutually exclusive)
            # ------------------------------------------------------------------

            -l|--files|-c|--count|-o|--only-match|-q|--quiet)
                if [[ -n $output_mode ]]; then
                    printf '%s Use only one of -l, -c, -o, or -q.\n' "$err" >&2
                    return 2
                fi
                case $option in
                    -l|--files)      output_mode='--files-with-matches' ;;
                    -c|--count)      output_mode='--count' ;;
                    -o|--only-match) output_mode='--only-matching' ;;
                    *)               output_mode='--quiet' ;;
                esac
                ;;

            # Options requiring a nonnegative integer
            # ------------------------------------------------------------------

            -C|--context|-A|--after|-B|--before|-m|--max-count|--min-depth|--max-depth)
                if [[ ! $value =~ ^[0-9]+$ ]]; then
                    printf '%s %s requires a nonnegative integer.\n' "$err" "$option" >&2
                    return 2
                fi

                case $option in
                    --min-depth)    min_depth=$value ;;
                    --max-depth)    max_depth=$value ;;
                    -C|--context)   grep_args+=("--context=$value") ;;
                    -A|--after)     grep_args+=("--after-context=$value") ;;
                    -B|--before)    grep_args+=("--before-context=$value") ;;
                    -m|--max-count) grep_args+=("--max-count=$value") ;;
                esac
                ;;

            # File filtering (each accepts a comma-separated list)
            # ------------------------------------------------------------------

            -t|--type|-I|--include|-X|--exclude|-D|--exclude-dir|--include-dir)
                IFS=, read -r -a items <<< "$value"
                added=0

                for item in "${items[@]}"; do
                    # Trim surrounding whitespace so "py, sh" also works.
                    read -r item <<< "$item"
                    [[ -z $item ]] && continue

                    case $option in
                        -t|--type)
                            if [[ -z ${item#.} || $item == */* ]]; then
                                printf '%s Invalid file extension: %s\n' "$err" "$item" >&2
                                return 2
                            fi
                            grep_args+=("--include=*.${item#.}")
                            ;;
                        -I|--include)     grep_args+=("--include=$item") ;;
                        -X|--exclude)     grep_args+=("--exclude=$item") ;;
                        --include-dir)    include_dirs+=("--include-dir=$item") ;;
                        -D|--exclude-dir) exclude_dirs+=("$item") ;;
                    esac

                    added=1
                done

                if (( ! added )); then
                    printf '%s %s requires a nonempty value.\n' "$err" "$option" >&2
                    return 2
                fi
                ;;

            # End of option processing
            # ------------------------------------------------------------------

            --)
                shift
                positional+=("$@")
                break
                ;;

            # Unknown options
            # ------------------------------------------------------------------

            -?*)
                printf '%s Unknown option: %s\n' "$err" "$option" >&2
                printf 'Run greps --help for available options.\n' >&2
                return 2
                ;;

            # Search pattern
            # ------------------------------------------------------------------

            *) positional+=("$arg") ;;

        esac

        shift
    done

    # --------------------------------------------------------------------------
    # Help menu
    # --------------------------------------------------------------------------

    if (( show_help )); then
        echo "${orange}GREPS${reset} - Search text files"
        echo
        echo "${cyan}USAGE${reset}"
        echo '  greps [OPTIONS] [--] "search text"'
        echo '  greps -h|--help'
        echo
        echo "${cyan}DESCRIPTION${reset}"
        echo "  By default, searches the starting directory only, including hidden files."
        echo "  Paths are relative to the search directory, including when using -d."
        echo "  Matches literal text without regard to case unless specified."
        echo "  Skips binary files, devices, FIFOs, sockets, and nested symlinks."
        echo "  Value options also accept --option=value."
        echo
        echo "${cyan}INTERACTIVE RESULTS${reset}"
        echo "  Esc, q, Ctrl+C                    Exit and stop the search"
        echo "  Drag, then Ctrl+Shift+C           Copy selected text in the terminal"
        echo "  c                                 Toggle selection when a scrollbar is visible"
        echo "  Left mouse button                 Drag the scrollbar or click its track"
        echo "  Mouse wheel                       Scroll three rows per step"
        echo "  Arrows or j / k                   Scroll down or up one row"
        echo "  Home / End                        Jump to the first or last page"
        echo "  Space / b                         Page forward or back"
        echo "  A scrollbar appears only when the results exceed one screen."
        echo
        echo "${cyan}GENERAL OPTIONS${reset}"
        echo "  -h, --help                        Display this help menu"
        echo "  -d, --directory DIR               Search a specific directory"
        echo "  -f, --full-path                   Show absolute paths with each match"
        echo "  -r, --recursive                   Search all levels unless a depth limit is set"
        echo "  -F, --fast                        Skip VCS, dependency, cache, and build directories"
        echo "  --                                End option processing"
        echo
        echo "${cyan}RECURSION DEPTH${reset}"
        echo "  --min-depth N                     First directory level to search"
        echo "  --max-depth N                     Last directory level to search"
        echo "  The starting directory is level 0. Both limits are inclusive."
        echo "  A positive depth enables recursion without -r."
        echo
        echo "${cyan}PATTERN MATCHING${reset}"
        echo "  -s, --case-sensitive              Enable case-sensitive matching"
        echo "  -w, --word                        Match whole words only"
        echo "  -x, --exact-line                  Match complete lines only"
        echo "  -E, --regex                       Extended regular expressions"
        echo "  -P, --perl                        Perl-compatible regular expressions"
        echo "  -v, --invert                      Display nonmatching lines"
        echo
        echo "${cyan}OUTPUT CONTROL${reset} (use at most one of -l, -c, -o, -q)"
        echo "  -l, --files                       Display matching file paths only"
        echo "  -c, --count                       Count matching lines per file"
        echo "  -o, --only-match                  Display only matching text"
        echo "  -q, --quiet                       Suppress output and return exit status"
        echo "  -m, --max-count NUM               Limit matching lines per file"
        echo
        echo "${cyan}CONTEXT CONTROL${reset}"
        echo "  -C, --context NUM                 Show lines before and after matches"
        echo "  -A, --after NUM                   Show lines after matches"
        echo "  -B, --before NUM                  Show lines before matches"
        echo
        echo "${cyan}FILE FILTERING${reset} (separate multiple values with commas)"
        echo "  -t, --type EXT[,EXT...]           Search these extensions (py,sh,txt)"
        echo "  -I, --include GLOB[,GLOB...]      Include matching filenames ('*.conf,*.ini')"
        echo "  -X, --exclude GLOB[,GLOB...]      Exclude matching filenames ('*.bak,*.old')"
        echo "  --include-dir GLOB[,GLOB...]      Search matching subtrees (src,tests)"
        echo "  -D, --exclude-dir GLOB[,GLOB...]  Exclude matching directories (logs,tmp)"
        echo "  Use -r or a positive depth for subfolders. Exclusions take priority."
        echo
        echo "${cyan}EXAMPLES${reset}"
        echo "  ${green}greps \"timeout\"${reset}"
        echo "      Search only the current directory"
        echo "  ${green}greps -r \"timeout\"${reset}"
        echo "      Search the current directory and all subdirectories"
        echo "  ${green}greps -r -f --include-dir src,tests -D cache \"timeout\"${reset}"
        echo "      Show full paths under src and tests, skipping cache folders"
        echo "  ${green}greps --min-depth 1 --max-depth 3 \"timeout\"${reset}"
        echo "      Search one to three directories below the starting directory"
        echo "  ${green}greps -r -F -t py \"import\"${reset}"
        echo "      Search Python source files, skipping dependencies"
        echo "  ${green}greps -r -t py,sh,txt -D logs,tmp \"TODO\"${reset}"
        echo "      Search several file types, skipping two directories"
        echo "  ${green}greps -I '*.conf,*.ini' -X '*.bak,*.old' \"port\"${reset}"
        echo "      Search config files, skipping backup copies"
        echo "  ${green}greps -C 3 \"connection refused\"${reset}"
        echo "      Display matches with three surrounding lines"
        echo "  ${green}greps -r -d ~/.config -l \"agent-instructions\"${reset}"
        echo "      Find configuration files containing specific text"
        echo "  ${green}greps -E 'error|failed|fatal'${reset}"
        echo "      Search for multiple patterns using regex"
        echo "  ${green}greps -- \"--verbose\"${reset}"
        echo "      Search for text that begins with a dash"
        echo
        echo "${cyan}EXIT STATUS${reset}"
        echo "  0    Matches found"
        echo "  1    No matches found"
        echo "  2    Invalid input or search error"
        echo "  130  Interrupted with Ctrl+C"

        return 0
    fi

    # --------------------------------------------------------------------------
    # Argument validation
    # --------------------------------------------------------------------------

    if (( ${#positional[@]} != 1 )); then
        printf '%s Expected exactly one search pattern, got %d.\n' "$err" "${#positional[@]}" >&2
        printf 'Usage: greps [OPTIONS] [--] "search text"\n' >&2
        return 2
    fi

    pattern=${positional[0]}

    if [[ -z $pattern || $pattern == *$'\n'* ]]; then
        printf '%s Search pattern must be nonempty and single-line.\n' "$err" >&2
        return 2
    fi

    # --------------------------------------------------------------------------
    # Resolve and validate search directory (absolute, normalized, no CDPATH)
    # --------------------------------------------------------------------------

    if [[ ! -d $search_dir ]]; then
        printf '%s Directory does not exist: %s\n' "$err" "$search_dir" >&2
        return 2
    fi

    if [[ ! -r $search_dir || ! -x $search_dir ]]; then
        printf '%s Directory is not readable: %s\n' "$err" "$search_dir" >&2
        return 2
    fi

    # Stay inside this function subshell so grep can emit relative paths directly.
    [[ $search_dir == /* ]] || search_dir="./$search_dir"
    CDPATH='' builtin cd -- "$search_dir" || return 2
    search_dir=$PWD

    # --------------------------------------------------------------------------
    # Directory exclusions
    #
    # GNU grep also applies --exclude-dir to the starting directory, matching
    # the glob against every trailing part of its path. Without this check,
    # "greps -F" run inside a folder named build, or "-D '*cache*'" run under
    # ~/.cache, would silently search nothing.
    # --------------------------------------------------------------------------

    if (( fast )); then
        fast_dirs=(
            .git .svn .hg node_modules .venv venv coverage
            __pycache__ .cache .pytest_cache .mypy_cache
            .ruff_cache .next .nuxt dist build target vendor
        )

        # Searching inside one of these on purpose: do not exclude it.
        for glob in "${fast_dirs[@]}"; do
            [[ $glob == "${search_dir##*/}" ]] && continue
            grep_args+=("--exclude-dir=$glob")
        done
    fi

    for glob in "${exclude_dirs[@]}"; do
        suffix=$search_dir

        while :; do
            # Unquoted on purpose: glob is a pattern.
            # shellcheck disable=SC2053
            if [[ $suffix == $glob ]]; then
                printf '%s -D %s would exclude the search directory.\n' "$err" "$glob" >&2
                printf 'Use a narrower pattern.\n' >&2
                return 2
            fi
            [[ $suffix == */* ]] || break
            suffix=${suffix#*/}
        done

        grep_args+=("--exclude-dir=$glob")
    done

    # --------------------------------------------------------------------------
    # Apply search configuration
    # --------------------------------------------------------------------------

    grep_args+=(
        --binary-files=without-match
        --devices=skip
        --line-number
        --with-filename
        "${match_mode:---fixed-strings}"
    )

    (( case_sensitive )) || grep_args+=(--ignore-case)
    [[ -n $output_mode ]] && grep_args+=("$output_mode")

    # --------------------------------------------------------------------------
    # Execute search
    # --------------------------------------------------------------------------

    grep_args+=(--regexp="$pattern" --)
    color=auto
    [[ -v NO_COLOR ]] && color=never
    if (( ! recursive )) && [[ $min_depth =~ ^0+$ ]]; then
        max_depth=${max_depth:-0}
    fi
    if (( ${#include_dirs[@]} )) && [[ $max_depth =~ ^0+$ ]]; then
        printf '%s --include-dir requires -r or a positive depth limit.\n' "$err" >&2
        return 2
    fi
    if [[ $min_depth =~ ^0+$ && -z $max_depth ]] && (( ${#include_dirs[@]} == 0 )); then
        grep_args=(--recursive "${grep_args[@]}")
        # With no explicit root, GNU grep omits the leading ./ on recursive matches.
        (( full_path )) && grep_args+=("$search_dir")
    else
        depth_args=(--depth "$min_depth" "$max_depth")
        (( full_path )) || search_dir=.
        grep_args=("${include_dirs[@]}" "${grep_args[@]}" "$search_dir")
    fi
    if [[ -t 1 && -t 0 && $output_mode != --quiet && ${TERM:-dumb} != dumb ]]; then
        [[ $color == auto ]] && color=always
    elif (( ${#depth_args[@]} == 0 )); then
        command grep --color="$color" "${grep_args[@]}"
        return
    fi

    "$HOME/miniconda3/bin/python" -I "$HOME/.bash_functions.d/greps_pager.py" \
        "${depth_args[@]}" --color="$color" "${grep_args[@]}"
)


# ==============================================================================
# VIEW AND COMPARE
# ==============================================================================

# `type -P` returns the on-disk binary path, ignoring this function shadow
bat() {
    if ! type -P bat &>/dev/null; then
        echo "Installing bat now."
        sudo pacman -Syu
        sudo pacman -S bat
    fi

    command bat "$@"
}

batn() { bat -n "$@"; }
