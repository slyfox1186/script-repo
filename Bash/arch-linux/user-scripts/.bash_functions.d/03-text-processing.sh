#!/usr/bin/env bash
#
# 03-text-processing.sh
#
# Removes duplicate lines, edits with sed, searches text, and views or compares
# files.
#
# Needs ripgrep, bat and perl; gnome-text-editor is optional. bat is the pacman
# version on JDESKTOP and Ubuntu's batcat elsewhere.
#

# ==============================================================================
# DUPLICATE LINES
# ==============================================================================

# Remove consecutive duplicate lines: output to the terminal.
dedupe_consecutive_lines() {
    if (( $# != 1 )); then
        printf 'Usage: dedupe_consecutive_lines FILE\n' >&2
        return 1
    fi
    awk 'NR == 1 || ("x" f) != ("x" $0) { print; f = $0 }' < "$1"
}

# Remove duplicate lines: output to the terminal.
dedupe_lines() {
    if (( $# != 1 )); then
        printf 'Usage: dedupe_lines FILE\n' >&2
        return 1
    fi
    awk '!seen["x" $0]++' < "$1"
}

# Remove trailing spaces and duplicate lines in place, then open the result.
_dedupe_trimmed() {
    local file
    if (( $# != 1 )) || [[ ! -f ${1-} ]]; then
        printf 'Usage: %s FILE\n' "${FUNCNAME[1]}" >&2
        return 1
    fi
    file=$1
    [[ $file == /* ]] || file="./$file"
    perl -i -ne 'my $end = s/(\r?\n)\z// ? $1 : ""; s/[ \t]+\z//; print $_, $end unless $seen{$_}++' -- "$file" || return
    if ! command -v gnome-text-editor &>/dev/null; then
        printf 'File updated: %s (gnome-text-editor is not installed)\n' "$1"
    elif [[ ${FUNCNAME[1]} == rmdl ]]; then
        gnome-text-editor -- "$file"
    else
        gnome-text-editor -- "$file" &>/dev/null &
    fi
}

dedupe_trimmed_file() { _dedupe_trimmed "$@"; }

# Remove consecutive duplicate lines: outputs to terminal
rmdc() { dedupe_consecutive_lines "$@"; }

# Remove all duplicate lines: outputs to terminal
rmd_lines() { dedupe_lines "$@"; }

rmdl() { _dedupe_trimmed "$@"; }


# ==============================================================================
# FIND AND REPLACE
# ==============================================================================

# Build one GNU sed substitution. PATTERN stays a basic regular expression;
# REPLACEMENT is literal, so &, \ and \1 are inserted as typed.
_text_sed_expression() {
    local delimiter expression replacement
    delimiter=$'\037'
    if (( $# != 2 )) || [[ -z $1 || $1 == *"$delimiter"* ||
        $1 == *$'\n'* ]]; then
        printf 'Expected a nonempty single-line search pattern without ASCII 31.\n' >&2
        return 2
    fi
    replacement=$(printf '%s.' "$2" | command sed -z 's/[\\&\x1f\n]/\\&/g') ||
        return
    expression="s${delimiter}${1}${delimiter}${replacement%.}${delimiter}g"
    # Reject a pattern sed cannot compile, such as a trailing backslash that
    # would escape the closing delimiter, before any file is touched.
    if ! command sed -e "$expression" -- /dev/null >/dev/null; then
        return 2
    fi
    printf '%s' "$expression"
}

# Usage: fsed [PATTERN REPLACEMENT]
# Replaces a sed basic regular expression in every file directly inside the
# current folder.
# Replacement text is literal, and paths work without manual escaping.
fsed() {
    local answer expression file pattern replacement status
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

    expression=$(_text_sed_expression "$pattern" "$replacement") || return 1
    mapfile -d '' files < <(find . -maxdepth 1 -type f -print0) || return 1
    wait "$!" || return 1
    for file in "${files[@]}"; do
        if command grep -q -- "$pattern" "$file"; then
            matched+=("$file")
        else
            status=$?
            (( status == 1 )) || return "$status"
        fi
    done
    if ((${#matched[@]} == 0)); then
        printf 'No file in %s contains: %s\n' "$PWD" "$pattern"
        return 1
    fi
    printf 'Files to change:\n'
    printf '  %s\n' "${matched[@]}"
    read -r -p 'Apply the replacement to these files? [y/N] ' answer || return 1
    [[ $answer == [yY] || $answer == [yY][eE][sS] ]] || return 1

    command sed -i -e "$expression" -- "${matched[@]}"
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

  local expression ext extList replace search
  local -a exts=()
  search="$1"
  replace="$2"
  extList="$3"

  # Convert the semicolon-separated list to an array.
  IFS=';' read -r -a exts <<< "$extList"

  # Build the find command parameters dynamically.
  local -a find_args=()
  find_args=(.)
  find_args+=(-type f)

  # Build grouped extension tests, ignoring empty entries.
  find_args+=( \( )
  for ext in "${exts[@]}"; do
    ext=${ext//[[:space:]]/}
    ext=${ext#.}
    [[ -n $ext ]] || continue
    [[ ${find_args[-1]} == '(' ]] || find_args+=(-o)
    find_args+=(-name "*.${ext}")
  done
  if [[ ${find_args[-1]} == '(' ]]; then
    printf 'Error: At least one file extension is required.\n' >&2
    return 1
  fi
  find_args+=( \) )

  expression=$(_text_sed_expression "$search" "$replace") || return 1
  find_args+=(-exec sed -i -e "$expression" -- {} +)

  # Execute the find command.
  find "${find_args[@]}"
}

rpt() {
  # usage text
  local usage
  usage="Usage: rpt <find_text> <replace_text> <ext1;ext2;...> [exclude1;exclude2;...]

  Quickly find-and-replace across multiple file extensions.

  Arguments:
    find_text        Basic regular expression to search for
    replace_text     Literal replacement text (use '' for deletion)
    ext1;ext2;...    Semicolon-separated list of file extensions (no leading dot)
    exclude1;...     (Optional) Semicolon-separated list of extended path regexes to skip

  Examples:
    # strip all 'foo' in .js/.ts but skip node_modules and dist
    rpt 'foo' '' 'js;ts' 'node_modules;dist'

    # rename 'oldName' to 'newName' in .py
    rpt 'oldName' 'newName' 'py'
  "

  # show help
  if [[ "${1-}" == "-h" || "${1-}" == "--help" ]]; then
    printf "%s\n" "$usage"
    return 0
  fi

  # need at least 3 args
  if (( $# < 3 || $# > 4 )); then
    printf "Error: expected three or four arguments.\n\n%s\n" "$usage" >&2
    return 1
  fi

  local exclude_list exclude_regex expression ext ext_list file find_text rc \
      replace_text status
  local -a excludes=() exts=() files=() find_args=()
  find_text=$1
  replace_text=$2
  ext_list=$3
  exclude_list=${4-}
  exclude_regex=''
  status=0

  expression=$(_text_sed_expression "$find_text" "$replace_text") || return 1

  # Build and validate the exclusion regex, preserving regex semantics.
  if [[ -n $exclude_list ]]; then
    IFS=';' read -ra excludes <<< "$exclude_list"
    for ext in "${excludes[@]}"; do
      [[ -n $ext ]] || continue
      exclude_regex+="${exclude_regex:+|}$ext"
    done
    if [[ -n $exclude_regex ]]; then
      rc=0
      [[ '' =~ $exclude_regex ]] || rc=${PIPESTATUS[0]}
      if (( rc == 2 )); then
        printf 'Error: Invalid exclusion regular expression.\n' >&2
        return 1
      fi
    fi
  fi

  IFS=';' read -ra exts <<< "$ext_list"
  find_args=(. -type f \( )
  for ext in "${exts[@]}"; do
    ext=${ext//[[:space:]]/}
    ext=${ext#.}
    [[ -n $ext ]] || continue
    [[ ${find_args[-1]} == '(' ]] || find_args+=(-o)
    find_args+=(-name "*.${ext}")
  done
  if [[ ${find_args[-1]} == '(' ]]; then
    printf 'Error: At least one file extension is required.\n' >&2
    return 1
  fi
  find_args+=( \) -print0 )

  # Null delimiters preserve spaces, tabs, and newlines in filenames.
  mapfile -d '' files < <(find "${find_args[@]}") || return 1
  wait "$!" || return 1
  for file in "${files[@]}"; do
    if [[ -n $exclude_regex && $file =~ $exclude_regex ]]; then
      continue
    fi
    command sed -i -e "$expression" -- "$file" || status=1
  done
  return "$status"
}

# Usage: rm_curly FILE...
# Text-based rewrite, not a shell parser; review changes to quoted or escaped
# text.
# Rewrites ${name} as $name only where the next character cannot extend the
# name, so ${name}_suffix, ${10} and every other brace are left untouched.
rm_curly() {
    local file status
    status=0

    if (( $# == 0 )); then
        printf 'Usage: rm_curly FILE...\n' >&2
        return 1
    fi

    for file in "$@"; do
        if [[ -f "$file" ]]; then
            [[ $file == /* ]] || file="./$file"
            if perl -i -pe \
                's/\$\{([A-Za-z_][A-Za-z0-9_]*|[0-9])\}(?![A-Za-z0-9_])/\$$1/g' \
                -- "$file"; then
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
# Text-based rewrite, not a shell parser; review the diff before applying.
# Shows the effect of rewriting $name and $1 as ${name} and ${1}, then
# optionally applies it.
bvar() {
    local choice fname
    local -a expressions=() statuses=()
    if (( $# > 1 )); then
        printf 'Usage: bvar [FILE]\n' >&2
        return 1
    fi
    fname="${1-}"
    expressions=(-e "s/\\\$([A-Za-z_][A-Za-z0-9_]*)/\${\\1}/g"
        -e "s/\\\$([0-9])/\${\\1}/g")

    if [[ -z "$fname" ]]; then
        read -r -p "Please enter the file path: " fname || return 1
    fi
    if [[ ! -f "$fname" ]]; then
        printf 'File not found: %s\n' "$fname" >&2
        return 1
    fi

    [[ $fname == /* ]] || fname="./$fname"
    if sed -E "${expressions[@]}" -- "$fname" |
        diff -u --label "$fname" --label "$fname (braced)" -- "$fname" -; then
        statuses=("${PIPESTATUS[@]}")
    else
        statuses=("${PIPESTATUS[@]}")
    fi
    if (( statuses[0] != 0 || statuses[1] > 1 )); then
        printf 'Error: Could not preview changes.\n' >&2
        return 1
    fi
    if (( statuses[1] == 0 )); then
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
    echo "Install the ripgrep package with pacman or apt." >&2
    return 1
  fi

  if (( $# < 1 || $# > 2 )) || [[ -z ${1-} ]]; then
    echo "Usage: _rg \"<search_pattern>\" [\"<exclude_type1;exclude_type2>\"]" >&2
    return 1
  fi

  # --- 2. Build Arguments ---
  local exclude_types_string search_term type
  local -a exclude_types=() rg_args=()
  search_term="$1"
  exclude_types_string="${2-}"

  # If an exclude string is provided, process it
  if [[ -n "$exclude_types_string" ]]; then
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
  command rg "${rg_args[@]}" --line-number -- "$search_term" .
}

# Alias to pass both arguments
alias _rg='ripgrep'

# ripgrep_search - A versatile ripgrep function for recursive pattern matching
# Usage: ripgrep_search [options] pattern1 [pattern2 ...]
ripgrep_search() {
    local file pattern result status
    local -a pattern_files=() patterns=() rg_options=()
    result=1

    while (($#)); do
        case "$1" in
            -h|--help)
                cat << 'HELP'
ripgrep_search - A versatile ripgrep function for recursive pattern matching

USAGE:
    ripgrep_search [options] pattern1 [pattern2 ...]
    ripgrep_search [options] -- pattern1 [pattern2 ...]

OPTIONS:
    -h, --help              Show this help message
    -f FILE                 Read patterns from a file (searched separately)
    -e PATTERN              Add a pattern, including one that starts with "-"
    [rg-options]            Common ripgrep options (e.g., -i, -A 3, -B 3, --type py)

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
    Common options taking a value accept it as the next argument; long options
    also accept --option=value.
HELP
                return 0
                ;;
            --)
                shift
                patterns+=("$@")
                break
                ;;
            -e|--regexp)
                (($# >= 2)) || {
                    printf 'Error: %s needs a pattern\n' "$1" >&2
                    return 1
                }
                patterns+=("$2")
                shift 2
                ;;
            --regexp=*)
                patterns+=("${1#*=}")
                shift
                ;;
            -e?*)
                patterns+=("${1#-e}")
                shift
                ;;
            -f|--file)
                (($# >= 2)) || {
                    printf 'Error: %s needs a file\n' "$1" >&2
                    return 1
                }
                pattern_files+=("$2")
                shift 2
                ;;
            --file=*)
                pattern_files+=("${1#*=}")
                shift
                ;;
            -f?*)
                pattern_files+=("${1#-f}")
                shift
                ;;
            -A|-B|-C|-t|-T|-g|-m|-M|-j|-d|-E|-r|--after-context|\
            --before-context|--context|--type|--type-not|--type-add|\
            --type-clear|--glob|--iglob|--max-count|--max-columns|--max-depth|\
            --max-filesize|--threads|--encoding|--sort|--sortr|--replace|\
            --context-separator|--field-match-separator|\
            --field-context-separator|--path-separator|--colors|--color|\
            --engine|--ignore-file|--pre|--pre-glob|--dfa-size-limit|\
            --regex-size-limit|--hostname-bin|--hyperlink-format)
                (($# >= 2)) || {
                    printf 'Error: %s needs a value\n' "$1" >&2
                    return 1
                }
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

    if (( ${#patterns[@]} == 0 && ${#pattern_files[@]} == 0 )); then
        echo "Error: At least one pattern must be provided"
        echo "Use -h or --help for usage information"
        return 1
    fi

    if ! command -v rg &>/dev/null; then
        printf 'Error: Install the ripgrep package with pacman or apt.\n' >&2
        return 2
    fi

    for pattern in "${patterns[@]}"; do
        printf '=== Searching for: %s ===\n' "$pattern"
        if command rg -n --with-filename --heading --hidden --no-ignore-vcs \
            --glob '!.git' --glob '!.hg' --glob '!.svn' \
            --glob '!node_modules' --glob '!dist' --glob '!.next' \
            "${rg_options[@]}" -e "$pattern" -- .; then
            result=0
        else
            status=$?
            (( status == 1 )) || return "$status"
        fi
        printf '\n'
    done
    for file in "${pattern_files[@]}"; do
        printf '=== Searching using pattern file: %s ===\n' "$file"
        if command rg -n --with-filename --heading --hidden --no-ignore-vcs \
            --glob '!.git' --glob '!.hg' --glob '!.svn' \
            --glob '!node_modules' --glob '!dist' --glob '!.next' \
            "${rg_options[@]}" -f "$file" -- .; then
            result=0
        else
            status=$?
            (( status == 1 )) || return "$status"
        fi
        printf '\n'
    done
    return "$result"
}

# Alias for quick access
alias rgs='ripgrep_search'

# Search for string in files
findtext() {
  # Initialize flag variables and the search pattern
  local arg case_exact end_options pattern whole_word
  case_exact=0
  end_options=0
  pattern=""
  whole_word=0
  # Iterate over all arguments
  for arg in "$@"; do
    if (( end_options )); then
      if [[ -n $pattern ]]; then
        printf 'Unexpected argument: %s\n' "$arg" >&2
        return 1
      fi
      pattern=$arg
      continue
    fi
    case "$arg" in
      --) end_options=1 ;;
      -w|--word)
        whole_word=1
        ;;
      -c|--case|-e|--exact)
        case_exact=1
        ;;
      -*)
        # If an unknown option is encountered, warn the user.
        echo "Unknown option: $arg"
        echo "Usage: findtext [-w|--word] [-c|--case] (ts, tsx, js, py files) \"<search string>\""
        return 1
        ;;
      *)
        # The first non-option argument is the search pattern
        if [[ -z "$pattern" ]]; then
          pattern="$arg"
        else
          echo "Unexpected argument: $arg"
          echo "Usage: findtext [-w|--word] [-c|--case] (ts, tsx, js, py files) \"<search string>\""
          return 1
        fi
        ;;
    esac
  done

  # Make sure a pattern was provided
  if [[ -z "$pattern" ]]; then
    echo "Usage: findtext [-w|--word] [-c|--case] (ts, tsx, js, py files) \"<search string>\""
    return 1
  fi

  # Clear the terminal screen
  if [[ -t 1 && ${TERM:-dumb} != dumb ]]; then
    clear || true
  fi

  # Set up the basic grep arguments.
  # -rn: search recursively and show line numbers.
  # --color=auto: highlight matches.
  local -a args=()
  args=( "-rn" "--color=auto" )

  # By default, search is case-insensitive unless a case-exact flag is given.
  if [[ $case_exact -eq 0 ]]; then
    args+=( "-i" )
  fi

  # If whole-word matching is enabled, add the -w flag.
  if [[ $whole_word -eq 1 ]]; then
    args+=( "-w" )
  fi

  local ext ext_list
  local -a exts=()
  # Specify file extensions to search: ts, tsx, js, and py.
  ext_list="ts;tsx;js;py"
  IFS=';' read -ra exts <<< "$ext_list"
  for ext in "${exts[@]}"; do
    args+=( "--include=*.$ext" )
  done

  # Append the search pattern and the current directory.
  args+=( -- "$pattern" "." )

  # Exclude unwanted directories before searching.
  command grep --exclude-dir=node_modules --exclude-dir=dist \
      --exclude-dir=disabled "${args[@]}"
}

# Recursively search for a string, with optional extension filter and path
# exclusion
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
  if [[ "${1-}" == "-h" || "${1-}" == "--help" ]]; then
    printf "%s\n" "$usage"; return 0
  fi

  local avoid_str case_sensitive e exclude_str extensions included pattern x
  local -a args=() excls=() exts=() statuses=()
  case_sensitive=false
  if [[ ${1-} == --case ]]; then
    case_sensitive=true
    shift
  fi
  if [[ ${1-} == -- ]]; then
    shift
  fi

  if (( $# < 1 || $# > 4 )) || [[ -z ${1-} ]]; then
    printf 'Error: Expected a nonempty search pattern and up to three optional arguments.\n\n%s\n' "$usage" >&2
    return 1
  fi

  pattern=$1
  avoid_str=${2-}
  extensions=${3-}
  exclude_str=${4-}
  args=(-rn)
  if [[ -t 1 && ! -v NO_COLOR ]]; then args+=(--color=always); else args+=(--color=never); fi

  if ! $case_sensitive; then
    args+=(-i)
  fi

  if [[ -n $extensions ]]; then
    included=0
    IFS=';' read -ra exts <<< "$extensions"
    for e in "${exts[@]}"; do
      e=${e//[[:space:]]/}
      e=${e#.}
      [[ -n $e ]] || continue
      args+=(--include="*.$e")
      included=1
    done
    if (( ! included )); then
      printf 'Error: At least one file extension is required.\n' >&2
      return 1
    fi
  fi

  if [[ -n $exclude_str ]]; then
    IFS=';' read -ra excls <<< "$exclude_str"
    for x in "${excls[@]}"; do
      [[ -n $x ]] && args+=(--exclude="*${x}*" --exclude-dir="*${x}*")
    done
  fi

  if [[ -n $avoid_str ]]; then
    # Compare plain text so an ANSI sequence cannot split an excluded string.
    if command grep "${args[@]}" -- "$pattern" . |
        SST_AVOID="$avoid_str" awk '
          BEGIN { n = split(ENVIRON["SST_AVOID"], avoid, ";") }
          {
            plain = $0
            gsub(/\033\[[0-9;]*[mK]/, "", plain)
            for (i = 1; i <= n; i++)
              if (length(avoid[i]) && index(plain, avoid[i])) next
            print
            found = 1
          }
          END { exit !found }'; then
      statuses=("${PIPESTATUS[@]}")
    else
      statuses=("${PIPESTATUS[@]}")
    fi
    if (( statuses[0] > 1 || statuses[1] > 1 )); then
      return 2
    fi
    return "${statuses[1]}"
  else
    command grep "${args[@]}" -- "$pattern" .
  fi
}

find_any() {
  local color dir
  local -a dirs=() existing=()
  color=0
  dirs=(./src/frontend ./src/backend)
  if [[ -t 1 && ${TERM:-dumb} != dumb && ! -v NO_COLOR ]]; then
    color=1
  fi
  for dir in "${dirs[@]}"; do
    [[ -d $dir ]] && existing+=("$dir")
  done
  if (( ${#existing[@]} == 0 )); then
    printf 'Error: Neither ./src/frontend nor ./src/backend exists.\n' >&2
    return 1
  fi

  # Text-based heuristic, not a TypeScript parser: ignore text after the first
  # //.
  find "${existing[@]}" -type d -name node_modules -prune -o \
    -type f \( -name '*.ts' -o -name '*.tsx' \) -exec awk -v color="$color" '
      {
        code = $0
        sub(/\/\/.*/, "", code)
        if (code !~ /(^|[^[:alnum:]_])any([^[:alnum:]_]|$)/) next
        rest = $0
        if (color) {
          # Match word starts while retaining punctuation and scanning the remainder.
          out = ""
          while (match(code, /(^|[^[:alnum:]_])any([^[:alnum:]_]|$)/)) {
            pos = RSTART + (substr(code, RSTART, 3) == "any" ? 0 : 1)
            out = out substr(code, 1, pos - 1) "\033[31;1many\033[0m"
            code = substr(code, pos + 3)
          }
          comment = index($0, "//")
          rest = out code (comment ? substr($0, comment) : "")
          printf "\033[34m%s\033[0m:\033[33m%d\033[0m:%s\n", FILENAME, FNR, rest
        } else {
          printf "%s:%d:%s\n", FILENAME, FNR, rest
        }
      }
    ' {} +
}

# Text search with optional recursion, filters and context.
greps() (
    # --------------------------------------------------------------------------
    # Terminal colors (help and error messages only; grep colors its own output)
    # --------------------------------------------------------------------------

    local cyan error_reset green orange red reset
    cyan=''
    error_reset=''
    green=''
    orange=''
    red=''
    reset=''

    if [[ ${TERM:-dumb} != dumb && ! -v NO_COLOR ]]; then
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

    local added arg case_sensitive fast glob has_inline item match_mode option \
        output_mode pattern
    local search_dir show_help suffix value color min_depth max_depth \
        recursive full_path
    local -a depth_args=() grep_args=() fast_dirs=() items=() positional=() \
        exclude_dirs=()
    local -a include_dirs=()
    added=0
    case_sensitive=1
    fast=0
    has_inline=0
    match_mode=''
    output_mode=''
    pattern=''
    search_dir="$(pwd)" || return 2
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

            -c|--case-off) case_sensitive=0 ;;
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

            -l|--files|--count|-o|--only-match|-q|--quiet)
                if [[ -n $output_mode ]]; then
                    printf '%s Use only one of -l, --count, -o, or -q.\n' "$err" >&2
                    return 2
                fi
                case $option in
                    -l|--files)      output_mode='--files-with-matches' ;;
                    --count)         output_mode='--count' ;;
                    -o|--only-match) output_mode='--only-matching' ;;
                    *)               output_mode='--quiet' ;;
                esac
                ;;

            # Options requiring a nonnegative integer
            # ------------------------------------------------------------------

            -C|--context|-A|--after|-B|--before|-m|--max-count|--min-depth|\
            --max-depth)
                if [[ ! $value =~ ^[0-9]+$ ]]; then
                    printf '%s %s requires a nonnegative integer.\n' \
                        "$err" "$option" >&2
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
                    IFS=$' \t\n' read -r item <<< "$item"
                    [[ -z $item ]] && continue

                    case $option in
                        -t|--type)
                            if [[ -z ${item#.} || $item == */* ]]; then
                                printf '%s Invalid file extension: %s\n' \
                                    "$err" "$item" >&2
                                return 2
                            fi
                            grep_args+=("--include=*.${item#.}")
                            ;;
                        -I|--include)     grep_args+=("--include=$item") ;;
                        -X|--exclude)     grep_args+=("--exclude=$item") ;;
                        --include-dir)
                            include_dirs+=("--include-dir=$item") ;;
                        -D|--exclude-dir) exclude_dirs+=("$item") ;;
                    esac

                    added=1
                done

                if (( ! added )); then
                    printf '%s %s requires a nonempty value.\n' \
                        "$err" "$option" >&2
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
        echo "  Matches literal text and respects case by default."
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
        echo "  -c, --case-off                    Ignore case when matching text"
        echo "  -w, --word                        Match whole words only"
        echo "  -x, --exact-line                  Match complete lines only"
        echo "  -E, --regex                       Extended regular expressions"
        echo "  -P, --perl                        Perl-compatible regular expressions"
        echo "  -v, --invert                      Display nonmatching lines"
        echo
        echo "${cyan}OUTPUT CONTROL${reset} (use at most one of -l, --count, -o, -q)"
        echo "  -l, --files                       Display matching file paths only"
        echo "      --count                       Count matching lines per file"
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
        echo "  ${green}greps -c \"timeout\"${reset}"
        echo "      Match timeout, Timeout and TIMEOUT"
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
        printf '%s Expected exactly one search pattern, got %d.\n' \
            "$err" "${#positional[@]}" >&2
        printf 'Usage: greps [OPTIONS] [--] "search text"\n' >&2
        return 2
    fi

    pattern=${positional[0]}

    if [[ -z $pattern || $pattern == *$'\n'* ]]; then
        printf '%s Search pattern must be nonempty and single-line.\n' \
            "$err" >&2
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

    # Stay inside this function subshell so grep can emit relative paths
    # directly.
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
                printf '%s -D %s would exclude the search directory.\n' \
                    "$err" "$glob" >&2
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
        printf '%s --include-dir requires -r or a positive depth limit.\n' \
            "$err" >&2
        return 2
    fi
    if [[ $min_depth =~ ^0+$ && -z $max_depth ]] &&
        (( ${#include_dirs[@]} == 0 )); then
        grep_args=(--recursive "${grep_args[@]}")
        # With no explicit root, GNU grep omits the leading ./ on recursive
        # matches.
        (( full_path )) && grep_args+=("$search_dir")
    else
        depth_args=(--depth "$min_depth" "$max_depth")
        (( full_path )) || search_dir=.
        grep_args=("${include_dirs[@]}" "${grep_args[@]}" "$search_dir")
    fi
    if [[ -t 1 && -t 0 && $output_mode != --quiet &&
        ${TERM:-dumb} != dumb ]]; then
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

# `type -P` returns the on-disk binary path, ignoring this function shadow.
if [[ -f /etc/arch-release ]]; then
    bat() {
        if ! type -P bat &>/dev/null; then
            echo "Installing bat now."
            sudo pacman -S --needed bat || return
        fi

        command bat "$@"
    }
else
    # Ubuntu's bat package installs the program as batcat.
    bat() {
        if ! type -P batcat &>/dev/null; then
            echo "Installing bat now."
            sudo apt update && sudo apt -y install bat || return
        fi

        command batcat "$@"
    }
fi

batn() { bat -n "$@"; }
