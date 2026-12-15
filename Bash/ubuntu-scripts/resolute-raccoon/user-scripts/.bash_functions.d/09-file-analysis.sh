#!/usr/bin/env bash
#
# 09-file-analysis.sh
#
# Finds the largest files, images and videos.
#

# ==============================================================================
# LARGE FILES
# ==============================================================================

big_file() (
    local count
    count="${1:-20}"

    [[ "$count" =~ ^[1-9][0-9]*$ ]] || {
        printf 'Usage: big_file [POSITIVE_COUNT]\n' >&2
        return 1
    }
    set -o pipefail
    find . -type f -print0 | du -h --null --files0-from=- |
        LC_ALL=C sort -zrh | sed -z -n "1,${count}p" | tr '\0' '\n'
)

big_files() {
    local count
    count="${1-}"
    if [[ -z "$count" ]]; then
        read -r -p 'Number of results: ' count || return 1
    fi
    [[ "$count" =~ ^[1-9][0-9]*$ ]] || {
        printf 'Usage: big_files [POSITIVE_COUNT]\n' >&2
        return 1
    }
    printf 'Largest Folders:\n'
    (
        set -o pipefail
        du -h --max-depth=1 --null . | LC_ALL=C sort -zrh |
            sed -z -n "1,${count}p" | tr '\0' '\n'
    ) || return
    printf '\nLargest Files:\n'
    big_file "$count"
}

# Usage: large_files [EXTENSION]
# Lists every file with EXTENSION under the current folder, largest first, with
# full paths.
large_files() {
    local choice
    choice="${1-}"

    if [[ -z "$choice" ]]; then
        read -r -p "Enter the file extension to search for (without a dot): " \
            choice || return 1
    fi
    choice=${choice#.}
    if [[ -z "$choice" ]]; then
        printf 'Usage: large_files EXTENSION\n' >&2
        return 1
    fi

    find "$PWD" -type f -iname "*.$choice" -printf '%s\t%p\n' |
        sort -t $'\t' -k1,1nr |
        numfmt -d $'\t' --field=1 --to=iec |
        less -FRX
}

# A unified function to find large files or directories with flexible options.
# The big_file and media shortcuts keep their own output formats.
find_large() (
    set -o pipefail
    local count min_size type_filter search_mode option
    count=10
    min_size=""
    type_filter=""
    search_mode="file" # 'file' or 'dir'

    # Simple and portable argument parsing
    while [[ "$#" -gt 0 ]]; do
        case $1 in
            --count=*|--min-size=*|--type=*)
                set -- "${1%%=*}" "${1#*=}" "${@:2}" ;;
        esac
        case $1 in
            -c|--count|-s|--min-size|-t|--type)
                option=$1
                if [[ -z ${2-} || $2 == -* ]]; then
                    printf 'find_large: %s needs a value\n' "$option" >&2
                    return 2
                fi
                case $option in
                    -c|--count) count=$2 ;;
                    -s|--min-size) min_size=$2 ;;
                    -t|--type) type_filter=$2 ;;
                esac
                shift ;;
            --dir) search_mode="dir" ;;
            -h|--help)
                echo "Usage: find_large [options]"
                echo "Options:"
                echo "  -c, --count N        Show top N results (default: 10)."
                echo "  -s, --min-size SIZE  Filter by minimum size (e.g., 10M, 1G)."
                echo "  -t, --type EXT       Filter by file extension (e.g., jpg, mp4)."
                echo "  --dir                Search for directories instead of files."
                echo "  -h, --help           Show this help message."
                return 0
                ;;
            *) echo "Unknown parameter: $1" >&2; return 1 ;;
        esac
        shift
    done

    if [[ ! $count =~ ^[1-9][0-9]*$ ||
        ( -n $min_size && ! $min_size =~ ^[0-9]+[bcwkMG]?$ ) ]]; then
        printf \
            'find_large: expected a positive count and a size such as 10M.\n' \
            >&2
        return 2
    fi
    if [[ "$search_mode" == "dir" ]]; then
        if [[ -n $min_size || -n $type_filter ]]; then
            echo "find_large: --dir cannot be combined with --min-size or --type." >&2
            return 2
        fi
        echo "Searching for top ${count} largest directories..."
        # du is best for finding directory sizes. -d 1 limits to current level.
        du -h -d 1 --null . | sort -zhr | sed -zn "1,${count}p" | tr '\0' '\n'
    else
        echo "Searching for files..."
        local -a find_cmd=()
        find_cmd=(find . -type f)
        [[ -n "$type_filter" ]] && find_cmd+=(-name "*.${type_filter}")
        [[ -n "$min_size" ]] && find_cmd+=(-size "+${min_size}")

        "${find_cmd[@]}" -printf '%s\t%p\0' | sort -zrn |
            sed -zn "1,${count}p" |
            numfmt -z --field=1 --delimiter=$'\t' --to=iec-i --suffix=B |
            tr '\0' '\n'
    fi
)

# Count lines (and optionally words / chars / bytes) of one or more *specific*
# files passed via -f/--file or as positional arguments. Unlike find_large
# (which searches), this operates only on the files you hand it.
file_size() {
    local ascending no_sort top_n show_words show_chars show_bytes no_blanks \
        no_total quiet
    local -a files=() _split=()
    ascending=0
    no_sort=0
    top_n=0
    show_words=0
    show_chars=0
    show_bytes=0
    no_blanks=0
    no_total=0
    quiet=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -f|--file)
                if [[ -z "${2:-}" ]]; then
                    echo "file_size: $1 requires a value" >&2
                    return 1
                fi
                IFS=',' read -r -a _split <<< "$2"
                # Shell-expands the first ~ in $2 but not the ones after each
                # comma. Expand those here so `-f ~/a,~/b` works as expected.
                local _i
                for ((_i=0; _i<${#_split[@]}; _i++)); do
                    case "${_split[_i]}" in
                        '~')   _split[_i]="$HOME" ;;
                        \~/*) _split[_i]="$HOME/${_split[_i]:2}" ;;
                    esac
                done
                files+=("${_split[@]}")
                shift 2
                ;;
            -a|--ascending) ascending=1; shift ;;
            -n|--no-sort)   no_sort=1; shift ;;
            -t|--top)
                if ! [[ "${2:-}" =~ ^[0-9]+$ ]]; then
                    echo "file_size: --top requires a positive integer" >&2
                    return 1
                fi
                top_n="$2"; shift 2 ;;
            -w|--words)     show_words=1; shift ;;
            -c|--chars)     show_chars=1; shift ;;
            -b|--bytes)     show_bytes=1; shift ;;
            -B|--no-blanks) no_blanks=1; shift ;;
            -T|--no-total)  no_total=1; shift ;;
            -q|--quiet)     quiet=1; shift ;;
            -h|--help)
                cat <<'EOF'
Usage: file_size -f FILES [options]
       file_size [options] FILE [FILE...]

Count lines (and optionally words / chars / bytes) of one or more target files.

File specification (at least one required):
  -f, --file FILES   Single file or comma-separated list of files. May be
                     repeated. Positional file args are also accepted and are
                     combined with any -f values (so globs like *.sh work).

Sorting:
  -a, --ascending    Sort smallest to largest (default: largest to smallest).
  -n, --no-sort      Preserve input order (no sort).
  -t, --top N        After sorting, keep only the top N rows.

Extra columns:
  -w, --words        Also show word count.
  -c, --chars        Also show character count (multibyte aware, wc -m).
  -b, --bytes        Also show byte count (file size on disk, wc -c).

Counting:
  -B, --no-blanks    Exclude blank/whitespace-only lines from the line count.

Output:
  -T, --no-total     Suppress the grand-total row when listing 2+ files.
  -q, --quiet        Print only line counts, one per line (script-friendly).
  -h, --help         Show this help message.

Examples:
  file_size -f script.sh
  file_size -f a.py,b.py,c.py --ascending
  file_size *.sh -w -b --top 5
  file_size --no-blanks -f main.go
  file_size *.md -q | paste -sd+ - | bc       # sum line counts across files
EOF
                return 0
                ;;
            --) shift; files+=("$@"); break ;;
            -*)
                echo "file_size: unknown option: $1 (try --help)" >&2
                return 1 ;;
            *)  files+=("$1"); shift ;;
        esac
    done

    if [[ ${#files[@]} -eq 0 ]]; then
        echo "file_size: no files specified (try --help)" >&2
        return 1
    fi

    # Validate input: skip non-existent / unreadable / directory entries.
    local f
    local -a valid=()
    for f in "${files[@]}"; do
        if [[ ! -e "$f" ]]; then
            echo "file_size: skipping (not found): $f" >&2
        elif [[ -d "$f" ]]; then
            echo "file_size: skipping (is a directory): $f" >&2
        elif [[ ! -f "$f" ]]; then
            echo "file_size: skipping (not a regular file): $f" >&2
        elif [[ ! -r "$f" ]]; then
            echo "file_size: skipping (not readable): $f" >&2
        else
            valid+=("$f")
        fi
    done

    if [[ ${#valid[@]} -eq 0 ]]; then
        echo "file_size: no valid files to process" >&2
        return 1
    fi

    # Collect metrics into TSV rows:
    # lines<TAB>words<TAB>chars<TAB>bytes<TAB>path
    local lines words chars bytes total_lines total_words total_chars \
        total_bytes
    local -a rows=()
    total_lines=0
    total_words=0
    total_chars=0
    total_bytes=0
    for f in "${valid[@]}"; do
        if (( no_blanks )); then
            # grep -c always prints a count; exit 1 when zero matches is fine.
            lines=$(grep -cvE '^[[:space:]]*$' -- "$f" 2>/dev/null || true)
        else
            lines=$(wc -l < "$f" 2>/dev/null)
        fi
        words=$(wc -w < "$f" 2>/dev/null)
        chars=$(wc -m < "$f" 2>/dev/null)
        bytes=$(wc -c < "$f" 2>/dev/null)
        # Strip whitespace that wc/grep may leave on the numbers.
        lines=${lines//[[:space:]]/}
        words=${words//[[:space:]]/}
        chars=${chars//[[:space:]]/}
        bytes=${bytes//[[:space:]]/}
        : "${lines:=0}" "${words:=0}" "${chars:=0}" "${bytes:=0}"
        rows+=("${lines}"$'\t'"${words}"$'\t'"${chars}"$'\t'"${bytes}"$'\t'"${f}")
        total_lines=$((total_lines + lines))
        total_words=$((total_words + words))
        total_chars=$((total_chars + chars))
        total_bytes=$((total_bytes + bytes))
    done

    # Sort by line count (column 1) unless suppressed.
    local sorted
    if (( no_sort )); then
        sorted=$(printf '%s\n' "${rows[@]}")
    else
        local sort_flag
        sort_flag="-rn"
        (( ascending )) && sort_flag="-n"
        sorted=$(printf '%s\n' "${rows[@]}" | sort -t$'\t' -k1,1 "$sort_flag")
    fi

    # Limit to top N.
    if (( top_n > 0 )); then
        sorted=$(printf '%s\n' "$sorted" | head -n "$top_n")
    fi

    # Quiet mode: just the line counts, one per row, in current order.
    if (( quiet )); then
        printf '%s\n' "$sorted" | awk -F'\t' '{print $1}'
        return 0
    fi

    # Pretty table. Columns: LINES [WORDS] [CHARS] [BYTES] FILE
    {
        local hdr
        hdr="LINES"
        (( show_words )) && hdr+=$'\t'"WORDS"
        (( show_chars )) && hdr+=$'\t'"CHARS"
        (( show_bytes )) && hdr+=$'\t'"BYTES"
        hdr+=$'\t'"FILE"
        printf '%s\n' "$hdr"

        printf '%s\n' "$sorted" | awk -F'\t' -v OFS='\t' \
            -v sw="$show_words" -v sc="$show_chars" -v sb="$show_bytes" '
            {
                out = $1
                if (sw) out = out OFS $2
                if (sc) out = out OFS $3
                if (sb) out = out OFS $4
                print out OFS $5
            }'

        if (( ! no_total )) && (( ${#valid[@]} > 1 )); then
            local trow
            trow="$total_lines"
            (( show_words )) && trow+=$'\t'"$total_words"
            (( show_chars )) && trow+=$'\t'"$total_chars"
            (( show_bytes )) && trow+=$'\t'"$total_bytes"
            trow+=$'\t'"TOTAL (${#valid[@]} files)"
            printf '%s\n' "$trow"
        fi
    } | column -t -s $'\t'
}

# Sizes are disk usage, matching du: each hard-linked file counts once toward a
# total.
# When stderr is a terminal, a progress bar shows percent done, elapsed time and
# time left.
# A first pass counts entries without reading their metadata so that the bar has
# an end.
dsize() (
    local recurse show cols path abs status errors skipped entries began opt \
        value kib min_kib
    local max_kib usage
    local -a paths=()
    recurse=0
    show=0
    cols=${COLUMNS:-80}
    status=0
    min_kib=''
    max_kib=''
    usage='Usage: dsize [-r] [-min SIZE] [-max SIZE] [PATH...]
  Show the total size of each PATH (default: current directory) with its full path.
  -r         List every file beneath PATH, recursively, with full paths, largest first.
  -min SIZE  List only files of at least SIZE (implies -r).
  -max SIZE  List only files of at most SIZE (implies -r).
  SIZE is a number with an optional unit, case-insensitive: B, K/KB/KiB, M/MB/MiB, G, T, P
  or E, all 1024-based like the sizes shown (e.g. 500K, 1.5GB, 2g). No unit means bytes.'

    # Prints SIZE in KiB, the unit find reports disk usage in.
    size_kib() {
        local re power
        re='^([0-9]+([.][0-9]*)?|[.][0-9]+)[[:space:]]*([kmgtpe]?)(i?b)?$'
        [[ ${1,,} =~ $re ]] || return 1
        [[ -z ${BASH_REMATCH[3]} && ${BASH_REMATCH[4]} == ib ]] && return 1
        case ${BASH_REMATCH[3]} in
            '') power=0 ;; k) power=1 ;; m) power=2 ;; g) power=3 ;;
            t) power=4 ;; p) power=5 ;; e) power=6 ;;
        esac
        gawk -v n="${BASH_REMATCH[1]}" -v p="$power" \
            'BEGIN { printf "%.6f\n", n * 1024 ^ (p - 1) }'
    }

    local awk_lib count_awk
    awk_lib='@load "time"
function clock(s) {
    s = int(s)
    return s >= 3600 ? sprintf("%d:%02d:%02d", s / 3600, s % 3600 / 60, s % 60) : sprintf("%d:%02d", s / 60, s % 60)
}
# A line wider than the terminal would wrap, and \r could no longer redraw it in place.
function show_line(text) { printf "\r\033[K%s", substr(text, 1, cols - 1) > "/dev/stderr"; fflush("/dev/stderr") }
function due(  now) { now = gettimeofday(); if (now - last < 0.1) return 0; last = now; return 1 }
BEGIN { start = gettimeofday() }
'
    count_awk='
show && NR % 1024 == 0 && due() { show_line(sprintf("Counting entries... %\047d  %s", NR, clock(gettimeofday() - start))) }
END { printf "%d %.6f\n", NR, start }
'
    # Input: type, link count, device:inode, KiB used, path. Output records sort
    # with the total (kind 0) first, then files (kind 1) largest first.
    local scan_awk
    scan_awk='
function repeat(c, n,  s) { s = ""; while (n-- > 0) s = s c; return s }
function bar(  width, fill, elapsed, left) {
    if (NR > entries) entries = NR
    width = 30
    fill = int(NR / entries * width)
    elapsed = gettimeofday() - start
    left = NR < entries && elapsed >= 1 ? "~" clock(elapsed * (entries - NR) / NR) " left" : ""
    show_line(sprintf("[%s%s] %3d%%  %\047d/%\047d  %s elapsed  %s", repeat("#", fill), repeat("-", width - fill), NR * 100 / entries, NR, entries, clock(elapsed), left))
}
BEGIN {
    RS = "\0"; ORS = "\0"
    while ((getline rec) > 0) {
        match(rec, /^([^\t]*)\t([^\t]*)\t([^\t]*)\t([^\t]*)\t/, f)
        kb = f[4] + 0
        counted = f[1] == "d" || f[2] < 2 || !(f[3] in seen)
        if (counted) total += kb
        if (f[1] != "d" && f[2] > 1) seen[f[3]]
        if (recurse && f[1] == "f" && (min_kib == "" || kb >= min_kib + 0) && (max_kib == "" || kb <= max_kib + 0)) {
            print "1\t" kb "\t" substr(rec, RLENGTH + 1)
            matched++
            if (counted) matched_kb += kb
        }
        if (show && (NR == 1 || due())) bar()
    }
    print "0\t" total "\t" NR "\t" matched_kb + 0 "\t" matched + 0
    if (show) { bar(); show_line(recurse ? "Sorting..." : "") }
}
'
    # Rounds like du -h: up, with one decimal below 10.
    local format_awk
    format_awk='
function ceil(x) { return x == int(x) ? x : int(x) + 1 }
function human(kb,  v, i) {
    if (kb == 0) return "0"
    i = 0
    for (v = kb + 0; v >= 1024 && i < 5; i++) v /= 1024
    if (v < 10 && (v = ceil(v * 10) / 10) < 10) return sprintf("%.1f%s", v, U[i])
    if ((v = ceil(v)) >= 1024 && i < 5) return sprintf("1.0%s", U[i + 1])
    return v U[i]
}
BEGIN {
    RS = "\0"
    split("K M G T P E", U, " ")
    for (i = 1; i <= 6; i++) U[i - 1] = U[i]
    while ((getline rec) > 0) {
        if (NR == 1 && show) show_line("")
        sep = index(rec, "\t"); kind = substr(rec, 1, sep - 1); rest = substr(rec, sep + 1)
        sep = index(rest, "\t"); kb = substr(rest, 1, sep - 1); rest = substr(rest, sep + 1)
        if (kind == 0) {
            split(rest, t, "\t")
            scanned = t[1]
            print (recurse ? "Total: " : "") human(kb) "\t" ENVIRON["DSIZE_PATH"]
            if (filtered) printf "Matching: %s in %\047d file(s)\n", human(t[2]), t[3]
        } else {
            print human(kb) "\t" rest
        }
    }
    if (recurse) print ""
    if (show) printf "dsize: scanned %\047d entries in %s\n", scanned, clock(gettimeofday() - began) > "/dev/stderr"
}
'

    command -v gawk > /dev/null || {
        printf 'dsize: gawk is required.\n' >&2
        return 1
    }
    while (($#)); do
        case "$1" in
            -r) recurse=1 ;;
            -min|--min|-max|--max|-min=*|--min=*|-max=*|--max=*)
                opt=${1%%=*} opt=${opt##*-}
                if [[ $1 == *=* ]]; then
                    value=${1#*=}
                elif (($# >= 2)); then
                    value=$2
                    shift
                else
                    printf 'dsize: -%s needs a size.\n%s\n' "$opt" "$usage" >&2
                    return 2
                fi
                kib=$(size_kib "$value") || {
                    printf 'dsize: invalid size for -%s: %s\n%s\n' \
                        "$opt" "$value" "$usage" >&2
                    return 2
                }
                if [[ $opt == min ]]; then min_kib=$kib; else max_kib=$kib; fi
                recurse=1
                ;;
            -h|--help) printf '%s\n' "$usage"; return 0 ;;
            --) shift; paths+=("$@"); break ;;
            -*)
                printf 'dsize: unknown option: %s\n%s\n' "$1" "$usage" >&2
                return 2 ;;
            *) paths+=("$1") ;;
        esac
        shift
    done
    ((${#paths[@]})) || paths=(.)
    if [[ -n $min_kib && -n $max_kib ]] &&
        gawk -v a="$min_kib" -v b="$max_kib" \
            'BEGIN { exit !(a + 0 > b + 0) }'; then
        printf 'dsize: -min is larger than -max.\n' >&2
        return 2
    fi
    [[ -t 2 ]] && show=1

    errors=$(mktemp) || return
    trap 'rm -f -- "$errors"; ((show)) && printf "\r\033[K" >&2' EXIT
    trap 'exit 130' INT
    set -o pipefail

    for path in "${paths[@]}"; do
        abs=$(realpath -e -- "$path") || { status=1; continue; }
        entries=0 began=0
        if ((show)); then
            read -r entries began \
                < <(command find "$abs" -printf '\n' 2> /dev/null |
                gawk -v show=1 -v cols="$cols" "$awk_lib$count_awk")
        fi
        command find "$abs" -printf '%y\t%n\t%D:%i\t%k\t%p\0' 2>> "$errors" |
            gawk -v show="$show" -v cols="$cols" -v recurse="$recurse" \
                -v entries="$entries" -v min_kib="$min_kib" \
                -v max_kib="$max_kib" "$awk_lib$scan_awk" |
            LC_ALL=C sort -z -t $'\t' -k1,1n -k2,2nr |
            DSIZE_PATH=$abs gawk -v show="$show" -v cols="$cols" \
                -v recurse="$recurse" -v began="$began" \
                -v filtered="$([[ -n $min_kib$max_kib ]] && echo 1)" \
                "$awk_lib$format_awk" ||
            status=1
    done

    skipped=$(wc -l < "$errors")
    if ((skipped > 0)); then
        printf 'dsize: %d path(s) could not be read and were skipped.\n' \
            "$skipped" >&2
        status=1
    fi
    return "$status"
)


# ==============================================================================
# IMAGES AND VIDEOS
# ==============================================================================

_jpg_files_over_size() {
    local size
    size="$1"
    [[ "$size" =~ ^[0-9]+$ ]] || {
        printf 'Image size must be a nonnegative whole number of MiB.\n' >&2
        return 1
    }
    find "$PWD" -type f \( -iname '*.jpg' -o -iname '*.jpeg' \) \
        -size "+${size}M"
}

big_img() {
    _jpg_files_over_size "${1:-10}"
}

jpgsize() {
    local size
    size="${1-}"
    if [[ -z "$size" ]]; then
        read -r -p 'Minimum image size (MiB): ' size || return 1
    fi
    _jpg_files_over_size "$size"
}

big_vids() {
    local count
    count="${1-}"
    if [[ -z "$count" ]]; then
        read -r -p "Enter the max number of results: " count || return 1
        echo
    fi
    if [[ ! "$count" =~ ^[1-9][0-9]*$ ]]; then
        printf 'Usage: big_vids [POSITIVE_COUNT]\n' >&2
        return 1
    fi
    echo "Listing the $count largest videos"
    echo
    find "$PWD" -type f \( -iname '*.mkv' -o -iname '*.mp4' \) \
        -exec du -h -- {} + | grep -Ev '\(x265\)' | sort -hr |
        head -n "$count"
}
