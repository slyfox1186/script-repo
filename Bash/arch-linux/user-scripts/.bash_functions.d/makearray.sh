#!/usr/bin/env bash
# makearray v1.0.6

makearray() {
    local opt value item min max recursive output prefix title cmd_color flag arg reset i root name
    local -a paths=() kinds=() limits=() matches=() clipboard=() relative=() action=()
    min=0
    max=
    recursive=0
    output=lines
    prefix=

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
                title='' cmd_color='' flag='' arg='' reset=''
                if [[ -t 1 && ! -v NO_COLOR ]]; then
                    title=$'\e[1;36m'
                    cmd_color=$'\e[1;92m'
                    flag=$'\e[1;93m'
                    arg=$'\e[95m'
                    reset=$'\e[0m'
                fi
                cat <<HELP
${title}makearray v1.0.6${reset}   Collect regular files in the Bash array ${arg}MAKEARRAY${reset}

${title}Usage${reset}
  ${cmd_color}makearray${reset} [options] ${flag}-f${reset} ${arg}FILE${reset},... [${flag}-F${reset} ${arg}DIR${reset},...]
  ${cmd_color}makearray${reset} [options] ${flag}-F${reset} ${arg}DIR${reset},...
  ${cmd_color}ma${reset}                    Print the last result in this shell without searching again

${title}Select files${reset}
  ${flag}-f${reset}, ${flag}--file${reset} ${arg}LIST${reset}       File paths or quoted basename patterns such as ${arg}'src/*.py'${reset}
  ${flag}-F${reset}, ${flag}--folder${reset} ${arg}LIST${reset}     All files directly in each folder, including hidden files
  ${flag}-r${reset}, ${flag}--recursive${reset}       Search subfolders too, without following nested symlinks
      ${flag}--min-depth${reset} ${arg}N${reset}     First directory level to include (default 0)
      ${flag}--max-depth${reset} ${arg}N${reset}     Last level to include (unlimited with ${flag}-r${reset}, otherwise 0)

  Repeat options or separate paths with commas. Selections are combined.
  Depth limits enable recursion. Level 0 is each folder or each file's parent
  (the working directory for a bare name). Use ${flag}-r${reset} ${flag}-f${reset} ${arg}NAME${reset} to match at any level.

${title}Results${reset}
  Paths are sorted and unique. By default, print one absolute path per line.
  Matches also go to the desktop clipboard, one path per line, even with ${flag}-q${reset}
  or ${flag}-0${reset}. On JSERVERPC the clipboard is on JDESKTOP. No matches leave it alone.
  ${flag}-s${reset}, ${flag}--relative-paths${reset}  Use paths relative to the current working directory
  ${flag}-a${reset}, ${flag}--add-text${reset} ${arg}TEXT${reset}   Prefix each match exactly as given, including spaces
  ${flag}-q${reset}, ${flag}--quiet${reset}           Fill ${arg}MAKEARRAY${reset} and copy without printing the paths
  ${flag}-0${reset}, ${flag}--null${reset}            Use NUL separators to preserve embedded newlines
  ${flag}-h${reset}, ${flag}--help${reset}            Show this guide

${title}Examples${reset}
  ${cmd_color}makearray${reset} ${flag}-f${reset} ${arg}'*.py'${reset}
  ${cmd_color}makearray${reset} ${flag}-s${reset} ${flag}-F${reset} ${arg}src${reset}
  ${cmd_color}makearray${reset} ${flag}-s${reset} ${flag}-F${reset} ${arg}./.bash_functions.d${reset} ${flag}-a${reset} ${arg}'-f '${reset}
  ${cmd_color}makearray${reset} ${flag}--file${reset} ${arg}party-planning.txt,check_weather.py${reset} ${flag}--folder${reset}=${arg}tmp/,~/.local${reset}
  ${cmd_color}makearray${reset} ${flag}-r${reset} ${flag}-f${reset} ${arg}'src/*.py'${reset} ${flag}--min-depth${reset} ${arg}1${reset} ${flag}--max-depth${reset}=${arg}3${reset}
  ${cmd_color}ma${reset} ${flag}-q${reset} ${flag}-F${reset} ${arg}.${reset} && ${cmd_color}ma${reset}
HELP
                return
                ;;
            -r|--recursive) recursive=1; continue ;;
            -s|--relative-paths) relative=(--relative-to=.); continue ;;
            -q|--quiet) output=quiet; continue ;;
            -0|--null) output=null; continue ;;
            --add-text=*) prefix=${opt#*=}; continue ;;
            -a|--add-text)
                if (( $# == 0 )); then
                    printf 'makearray: %s needs text\n' "$opt" >&2
                    return 2
                fi
                prefix=$1
                shift
                continue
                ;;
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
    action=(-print0)
    if (( ${#relative[@]} )); then
        action=(-exec realpath -ez "${relative[@]}" -- {} +)
    fi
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
                                command realpath -ez "${relative[@]}" -- "$item" || exit 1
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
                command find "$root" "${limits[@]}" -type f -name "$name" "${action[@]}" || exit 1
            done
        } | LC_ALL=C command sort -zu
    ) || return 1
    # A failed traversal must never publish a partial result.
    wait "$!" || return 1
    if [[ -n $prefix ]]; then
        for i in "${!matches[@]}"; do
            matches[i]="$prefix${matches[i]}"
        done
    fi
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
