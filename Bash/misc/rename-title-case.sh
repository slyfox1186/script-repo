#!/usr/bin/env bash
# Title-case files and folders whose names are written in all capitals.

set -euo pipefail

set_colors() {
    bold='' cyan='' dim='' green='' red='' reset='' yellow=''
    if [[ -t 1 && -z ${NO_COLOR:-} && ${TERM:-dumb} != dumb ]]; then
        bold=$'\e[1m' cyan=$'\e[36m' dim=$'\e[2m' green=$'\e[32m'
        red=$'\e[31m' reset=$'\e[0m' yellow=$'\e[33m'
    fi
}

show_help() {
    local script
    script=${0##*/}
    cat <<EOF

${bold}${cyan}  TITLE CASE RENAMER${reset}
  Renames files and folders written in ALL CAPITALS to Title Case, in the
  chosen folder and every folder below it.

${bold}  USAGE${reset}
    ${script} [OPTIONS] [DIRECTORY]

${bold}  ARGUMENTS${reset}
    ${green}DIRECTORY${reset}        Folder to work in (default: the current folder)

${bold}  OPTIONS${reset}
    ${green}-n, --dry-run${reset}    Show what would be renamed and change nothing
    ${green}-h, --help${reset}       Show this help

${bold}  EXAMPLES${reset}
    ${cyan}${script}${reset}                       Rename in the current folder
    ${cyan}${script} --dry-run ~/Videos${reset}    Preview another folder
    ${cyan}${script} "/mnt/usb/MY FILES"${reset}   Rename in another folder

${bold}  WHAT CHANGES${reset}
    MY VIDEO.MP4           My Video.mp4
    MY VIDEO.mp4           My Video.mp4
    SPIDER-MAN_PART II     Spider-Man_Part II
    2ND FLOOR (LIVE)       2nd Floor (Live)

${bold}  WHAT STAYS${reset}
    My VIDEO.mp4           The name already mixes capitals and lowercase
    README.md              Lowercase extension and no space in the name
    .CACHE                 Hidden files and folders are not searched
    Git repositories       Nothing inside one is renamed

${bold}  SAFETY${reset}
    Existing files are never overwritten. If the new name is taken, that entry
    is skipped and the rest are still renamed. The root folder, your home
    folder and the folders above it are refused.

${bold}  EXIT STATUS${reset}
    0  Everything was renamed, or there was nothing to rename
    1  An entry was skipped or failed, or the folder could not be used
    2  The command line was wrong

EOF
}

usage_error() {
    printf 'Error: %s\nRun %s --help for usage.\n' "$1" "${0##*/}" >&2
}

# Raw control characters in a name could split a report line or drive the terminal.
printable() {
    if [[ $1 == *[[:cntrl:]]* ]]; then
        printf -v "$2" '%q' "$1"
    else
        printf -v "$2" '%s' "$1"
    fi
}

title_case() {
    local after_digit gap lead letters roman suffix text titled word
    text=${1,,}
    titled=''
    after_digit="[0-9]['’]?\$"
    suffix='^(st|nd|rd|th|s)$'
    roman='^x{0,3}(ix|iv|v?i{0,3})$'

    # Split with globs, because a regex cannot match a name holding invalid UTF-8.
    while [[ -n $text ]]; do
        word=${text%%[[:space:]_-]*}
        text=${text#"$word"}
        gap=${text%%[![:space:]_-]*}
        text=${text#"$gap"}

        lead=${word%%[[:lower:]]*}
        word=${word#"$lead"}
        letters=${word%%[![:lower:]]*}
        word=${word#"$letters"}

        if [[ $lead =~ $after_digit && $letters =~ $suffix ]]; then
            titled+=$lead$letters$word$gap
        elif [[ ${#letters} -gt 1 && $letters =~ $roman ]]; then
            titled+=$lead${letters^^}$word$gap
        else
            titled+=$lead${letters^}$word$gap
        fi
    done

    printf -v "$2" '%s' "$titled"
}

is_all_capitals() {
    [[ $1 == "${1^^}" && $1 != "${1,,}" ]]
}

# Stores the new name for a path in the variable named by $2; fails if the name should stay.
new_name() {
    local converted extension name stem
    name=${1##*/}
    stem=$name
    extension=''
    if [[ ! -d $1 && ${name##*.} =~ ^[[:alnum:]]{1,10}$ && ${name%.*} != "$name" ]]; then
        stem=${name%.*}
        extension=.${name##*.}
    fi

    # The space keeps names such as README.md, which are capitals by convention, as they are.
    is_all_capitals "$name" || { is_all_capitals "$stem" && [[ $stem == *[[:space:]]* ]]; } || return 1

    title_case "$stem" converted
    converted+=${extension,,}
    [[ $converted != "$name" ]] || return 1
    printf -v "$2" '%s' "$converted"
}

in_git_repository() {
    local folder
    folder=$1
    while [[ -n $folder ]]; do
        if [[ -e $folder/.git || (-f $folder/HEAD && -d $folder/objects && -d $folder/refs) ]]; then
            return 0
        fi
        folder=${folder%/*}
    done
    return 1
}

# On a case-insensitive drive both spellings reach the one entry. Two hard links to a file
# also match -ef, so a file must have a single link to count.
is_same_entry() {
    local links
    [[ ! -L $2 && $1 -ef $2 ]] || return 1
    [[ ! -d $1 ]] || return 0
    links=$(stat -c %h -- "$1") || return 1
    ((links == 1))
}

move() {
    mv --update=none-fail -T -- "$1" "$2"
}

# mv refuses a rename that only changes case on a case-insensitive drive, so go through a
# temporary name. Signals are held off so an interruption cannot leave the entry there.
rename_through_temporary() {
    local status temporary
    temporary=${2%/*}/.rename-title-case.$$
    status=0
    trap '' HUP INT TERM
    if ! move "$1" "$temporary"; then
        status=1
    elif ! move "$temporary" "$2"; then
        status=1
        move "$temporary" "$1" || printf 'Error: the entry was left at %s\n' "$temporary" >&2
    fi
    trap - HUP INT TERM
    return "$status"
}

rename_all() {
    local dry_run folder home name old parent path rename root shown_new shown_old summary title
    local failed hidden in_git renamed taken
    local -a paths=()
    folder=$1
    dry_run=$2
    failed=0 hidden=0 in_git=0 renamed=0 taken=0

    # Without a leading ./ or /, cd would search CDPATH and treat "-" as the previous folder.
    [[ $folder == /* ]] || folder=./$folder
    if ! cd -P -- "$folder" 2>/dev/null; then
        printf 'Error: cannot open the folder: %s\n' "$1" >&2
        return 1
    fi
    root=$PWD

    home=$(realpath -m -- "${HOME:-/}")
    if [[ $home/ == "${root%/}"/* ]]; then
        printf 'Error: refusing to rename everything under %s. Choose a folder inside it.\n' \
            "$root" >&2
        return 1
    fi

    # Reverse order puts everything inside a folder ahead of the folder itself, so renaming
    # a folder never invalidates a path still to come.
    mapfile -d '' -t paths < <(
        find "$root" -mindepth 1 \( -name '.*' -prune -o -type f -o -type d \) -print0 |
            LC_ALL=C sort -rz
    )
    if ! wait "$!"; then
        printf 'Error: could not search all of %s. Nothing was renamed.\n' "$root" >&2
        return 1
    fi

    for path in "${paths[@]}"; do
        name=${path##*/}
        if [[ $name == .* ]]; then
            ((hidden += 1))
            continue
        fi
        new_name "$path" title || continue
        if in_git_repository "$path"; then
            ((in_git += 1))
            continue
        fi

        parent=${path%/*}
        old=${path#"$root"/}
        printable "$old" shown_old
        printable "$title" shown_new

        rename=move
        if [[ -e $parent/$title || -L $parent/$title ]]; then
            if ! is_same_entry "$path" "$parent/$title"; then
                printf 'Skipped: %s -> %s (that name is taken)\n' "$shown_old" "$shown_new" >&2
                ((taken += 1))
                continue
            fi
            rename=rename_through_temporary
        fi

        if ((dry_run)); then
            printf '%sWould rename:%s %s %s->%s %s\n' \
                "$yellow" "$reset" "$shown_old" "$dim" "$reset" "$shown_new"
            ((renamed += 1))
            continue
        fi

        if ! "$rename" "$path" "$parent/$title"; then
            printf 'Failed: %s -> %s\n' "$shown_old" "$shown_new" >&2
            ((failed += 1))
            continue
        fi
        printf '%sRenamed:%s %s %s->%s %s\n' \
            "$green" "$reset" "$shown_old" "$dim" "$reset" "$shown_new"
        ((renamed += 1))
    done

    if ((dry_run)); then
        summary="$bold$renamed to rename$reset"
    else
        summary="$bold$renamed renamed$reset"
    fi
    if ((taken)); then summary+=", $yellow$taken skipped (name taken)$reset"; fi
    if ((failed)); then summary+=", $red$failed failed$reset"; fi
    if ((in_git)); then summary+=", $in_git left alone in Git repositories"; fi
    if ((hidden)); then summary+=", $hidden hidden not searched"; fi
    printf '%s\n' "$summary"
    if ((dry_run)); then printf 'Dry run: nothing was changed.\n'; fi

    ((taken == 0 && failed == 0))
}

main() {
    local dry_run
    local -a folders=()
    dry_run=0
    set_colors

    while (($#)); do
        case $1 in
            -n|--dry-run) dry_run=1 ;;
            -h|--help)
                show_help
                return 0
                ;;
            --)
                shift
                folders+=("$@")
                break
                ;;
            -*)
                usage_error "unknown option: $1"
                return 2
                ;;
            *) folders+=("$1") ;;
        esac
        shift
    done

    if ((${#folders[@]} > 1)); then
        usage_error 'only one folder can be given (quote a name that contains spaces)'
        return 2
    fi
    if [[ ${#folders[@]} -eq 1 && -z ${folders[0]} ]]; then
        usage_error 'the folder name is empty'
        return 2
    fi

    rename_all "${folders[0]-.}" "$dry_run"
}

main "$@"
