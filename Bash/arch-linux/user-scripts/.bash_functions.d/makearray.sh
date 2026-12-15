#!/usr/bin/env bash
# makearray v1.0.3

makearray() {
    local opt value item min max recursive output title reset i root name
    local -a paths=() kinds=() limits=() matches=() clipboard=()
    min=0
    max=
    recursive=0
    output=lines

    while (( $# )); do
        opt=$1
        shift
        # Keep option names case-sensitive even with nocasematch enabled.
        name=${opt%%=*}
        if [ "$name" != -F ] && [ "$name" != "${name,,}" ]; then
            printf 'makearray: invalid option %q\n' "$name" >&2
            return 2
        fi
        case $opt in
            -h|--help)
                title='' reset=''
                if [[ -t 1 && ! -v NO_COLOR ]]; then
                    title=$'\e[1;36m'
                    reset=$'\e[0m'
                fi
                cat <<HELP
${title}makearray v1.0.3${reset}   Collect regular files in the Bash array MAKEARRAY

${title}Usage${reset}
  makearray [options] -f FILE,... [-F DIR,...]
  makearray [options] -F DIR,...
  ma                    Print the last result in this shell without searching again

${title}Select files${reset}
  -f, --file LIST       File paths or quoted basename patterns such as 'src/*.py'
  -F, --folder LIST     All files directly in each folder, including hidden files
  -r, --recursive       Search subfolders too, without following nested symlinks
      --min-depth N     First directory level to include (default 0)
      --max-depth N     Last level to include (unlimited with -r, otherwise 0)

  Repeat options or separate paths with commas. Selections are combined.
  Depth limits enable recursion. Level 0 is each folder or each file's parent
  (the working directory for a bare name). Use -r -f NAME to match at any level.

${title}Results${reset}
  Paths are absolute, sorted and unique. Default output is one path per line.
  Matches also go to the desktop clipboard, one path per line, even with -q
  or -0. On JSERVERPC the clipboard is on JDESKTOP. No matches leave it alone.
  -q, --quiet           Fill MAKEARRAY and copy without printing the paths
  -0, --null            Use NUL separators to preserve embedded newlines
  -h, --help            Show this guide

${title}Examples${reset}
  makearray -f '*.py'
  makearray --file party-planning.txt,check_weather.py --folder=tmp/,~/.local
  makearray -r -f 'src/*.py' --min-depth 1 --max-depth=3
  ma -q -F . && ma
HELP
                return
                ;;
            -r|--recursive) recursive=1; continue ;;
            -q|--quiet) output=quiet; continue ;;
            -0|--null) output=null; continue ;;
            --file=*|--folder=*|--min-depth=*|--max-depth=*)
                value=${opt#*=}
                opt=${opt%%=*}
                ;;
            -f|--file|-F|--folder|--min-depth|--max-depth)
                if (( $# == 0 )) || [[ $1 == -* ]]; then
                    printf 'makearray: %s needs a value (use ./ for leading dashes)\n' "$opt" >&2
                    return 2
                fi
                value=$1
                shift
                ;;
            *)
                printf 'makearray: invalid argument %q. Try makearray --help\n' "$opt" >&2
                return 2
                ;;
        esac
        case $opt in
            --min-depth|--max-depth)
                if [[ ! $value =~ ^[0-9]{1,9}$ ]]; then
                    printf 'makearray: %s requires an integer from 0 to 999999999\n' "$opt" >&2
                    return 2
                fi
                recursive=1
                if [[ $opt == --min-depth ]]; then
                    min=$((10#$value))
                else
                    max=$((10#$value))
                fi
                ;;
            *)
                while :; do
                    item=${value%%,*}
                    if [[ -z $item ]]; then
                        printf 'makearray: empty path in %s\n' "$opt" >&2
                        return 2
                    fi
                    [[ $item == \~ ]] && item=$HOME
                    [[ $item == \~/* ]] && item=$HOME/${item:2}
                    paths+=("$item")
                    if [ "$opt" = -F ] || [ "$opt" = --folder ]; then
                        kinds+=(folder)
                    else
                        kinds+=(file)
                    fi
                    [[ $value == *,* ]] || break
                    value=${value#*,}
                done
                ;;
        esac
    done
    if (( ${#paths[@]} == 0 )); then
        printf 'makearray: specify --file or --folder. Try makearray --help\n' >&2
        return 2
    fi
    (( recursive )) || max=0
    if [[ -n $max ]] && (( min > max )); then
        printf 'makearray: --min-depth exceeds --max-depth\n' >&2
        return 2
    fi

    # GNU find counts a file directly under the search root as depth 1.
    limits=(-mindepth "$((min + 1))")
    [[ -z $max ]] || limits+=(-maxdepth "$((max + 1))")
    mapfile -d '' -t matches < <(
        set -o pipefail
        {
            for i in "${!paths[@]}"; do
                item=${paths[i]}
                name='*'
                case ${kinds[i]} in
                    folder) root=$item ;;
                    *)
                        name=${item##*/}
                        root=.
                        [[ $item != */* ]] || root=${item%/*}/
                        if [[ -z $name || -d $item ]]; then
                            printf 'makearray: expected a file, got %q\n' "$item" >&2
                            exit 1
                        fi
                        if [[ -f $item && ! -L $item ]]; then
                            if (( ! recursive )); then
                                command realpath -ez -- "$item" || exit 1
                                continue
                            fi
                            # An existing file takes precedence over glob syntax in its name.
                            name=${name//\\/\\\\}
                            name=${name//\*/\\*}
                            name=${name//\?/\\?}
                            name=${name//\[/\\[}
                        elif [[ -e $item || -L $item ]] || { (( ! recursive )) && [[ $name != *[\*\?\[]* ]]; }; then
                            printf 'makearray: expected a regular file at %q\n' "$item" >&2
                            exit 1
                        fi
                        ;;
                esac
                if [[ ! -d $root ]]; then
                    printf 'makearray: no such folder %q\n' "$root" >&2
                    exit 1
                fi
                IFS= read -r -d '' root < <(command realpath -ez -- "$root") || exit 1
                command find "$root" "${limits[@]}" -type f -name "$name" -print0 || exit 1
            done
        } | LC_ALL=C command sort -zu
    ) || return 1
    # A failed traversal must never publish a partial result.
    wait "$!" || return 1
    MAKEARRAY=("${matches[@]}")
    (( ${#MAKEARRAY[@]} )) || return 0
    if [[ $HOSTNAME == JSERVERPC ]]; then
        # The clipboard owner stays alive. Release both SSH streams on the desktop.
        clipboard=("$HOME/tmp/transfer_to_jdesktop.py" run --plain --timeout 5 --
            'wl-copy --type text/plain --trim-newline >/dev/null 2>&1')
    else
        clipboard=(wl-copy --type text/plain --trim-newline)
    fi
    if ! printf '%s\n' "${MAKEARRAY[@]}" | "${clipboard[@]}" >/dev/null 2>&1; then
        printf 'makearray: clipboard copy failed. Paths are still in MAKEARRAY.\n' >&2
    fi
    case $output in
        lines) printf '%s\n' "${MAKEARRAY[@]}" ;;
        null) printf '%s\0' "${MAKEARRAY[@]}" ;;
    esac
}

ma() {
    if (( $# )); then
        makearray "$@"
    elif [[ -v MAKEARRAY[0] ]]; then
        printf '%s\n' "${MAKEARRAY[@]}"
    fi
}
