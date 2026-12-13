#!/usr/bin/env bash
set -euo pipefail

show_help() {
    cat <<HELP

${bold}${cyan}  SHELL SCRIPT RENAMER${reset}
${cyan}  ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${reset}
  Replace underscores with hyphens in .sh filenames.

${bold}  USAGE${reset}
    ${0##*/} [OPTIONS]

${bold}  OPTIONS${reset}
    ${green}-d, --directory PATH${reset}   Working directory (default: .)
    ${green}-r, --recursive${reset}        Include subdirectories
    ${green}-n, --dry-run${reset}          Preview changes without writing
    ${green}-h, --help${reset}             Show this help

${bold}  EXAMPLES${reset}
    ${cyan}${0##*/} -n${reset}
    ${cyan}${0##*/} -d ~/scripts -rn${reset}
    ${cyan}${0##*/} -d /opt/scripts -r${reset}

  Existing files are never overwritten. Use NO_COLOR=1 to disable color.

HELP
}

main() {
    local directory recursive dry_run file name dest parent prefix
    local bold cyan green red yellow dim reset old new status color
    local renamed pending skipped failed start search_pid
    local -a depth=() files=()
    local -A claimed=()

    directory=. recursive=false dry_run=false
    renamed=0 pending=0 skipped=0 failed=0 start=$SECONDS
    bold='' cyan='' green='' red='' yellow='' dim='' reset=''
    depth=(-maxdepth 1)

    if [[ -t 1 && -z ${NO_COLOR:-} && ${TERM:-dumb} != dumb ]]; then
        bold=$'\e[1m' cyan=$'\e[36m' green=$'\e[32m' red=$'\e[31m'
        yellow=$'\e[33m' dim=$'\e[2m' reset=$'\e[0m'
    fi

    while (( $# )); do
        case "$1" in
            -d|--directory)
                if [[ $# -lt 2 || -z $2 ]]; then
                    printf '%sERROR: Directory path required.%s\n' "$red" "$reset" >&2
                    return 2
                fi
                directory=$2; shift ;;
            --directory=*) directory=${1#*=} ;;
            -r|--recursive) recursive=true; depth=() ;;
            -n|--dry-run) dry_run=true ;;
            -rn|-nr) recursive=true; dry_run=true; depth=() ;;
            -h|--help) show_help; return 0 ;;
            *) printf 'Unknown argument: %s (use --help)\n' "$1" >&2; return 2 ;;
        esac
        shift
    done

    [[ -n $directory ]] || { printf 'Empty directory path.\n' >&2; return 2; }
    [[ $directory == /* ]] || directory=./$directory
    cd -- "$directory" || return 1

    # Complete and validate the search before changing anything.
    mapfile -d '' -t files < <(find . "${depth[@]}" -type f -name '*_*.sh' -print0 | LC_ALL=C sort -z)
    search_pid=$!
    if ! wait "$search_pid"; then
        printf '%sERROR: Search failed; no files renamed.%s\n' "$red" "$reset" >&2
        return 1
    fi

    status=LIVE color=$green
    if $dry_run; then status='DRY RUN' color=$yellow; fi
    printf '\n%s%s  SHELL SCRIPT RENAMER%s  %s[%s]%s\n' "$bold" "$cyan" "$reset" "$color" "$status" "$reset"
    printf '  %sDirectory:%s %q  |  Recursive: %s  |  Matches: %d\n' "$dim" "$reset" "$PWD" "$recursive" "${#files[@]}"
    printf '  %s━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%s\n' "$cyan" "$reset"

    for file in "${files[@]}"; do
        parent=${file%/*} name=${file##*/}
        dest=$parent/${name//_/-}
        prefix=''
        if [[ $parent != . ]]; then
            printf -v prefix '%q/' "${parent#./}"
        fi

        if [[ -e $dest || -L $dest || ${claimed["$dest"]+yes} ]]; then
            printf '    %s%-8s%s %s%s%s%q (destination exists or is reserved)\n' "$yellow" SKIPPED "$reset" "$dim" "$prefix" "$reset" "$name"
            ((skipped+=1)); continue
        fi

        if $dry_run; then
            claimed["$dest"]=1
            status=PREVIEW color=$yellow
            ((pending+=1))
        elif ! mv -nT -- "$file" "$dest"; then
            printf '    %s%-8s%s %s%s%s%q\n' "$red" FAILED "$reset" "$dim" "$prefix" "$reset" "$name"
            ((failed+=1)); continue
        elif [[ -e $file || -L $file ]]; then
            printf '    %s%-8s%s %s%s%s%q (destination appeared)\n' "$yellow" SKIPPED "$reset" "$dim" "$prefix" "$reset" "$name"
            ((skipped+=1)); continue
        else
            status=RENAMED color=$green
            ((renamed+=1))
        fi

        printf -v old '%q' "$name"
        new=${old//_/${bold}-${reset}${green}}
        printf '    %s%-8s%s %s%s%s%s → %s%s%s\n' "$color" "$status" "$reset" \
            "$dim" "$prefix" "$reset" "${old//_/${red}${bold}_${reset}}" "$green" "$new" "$reset"
    done

    printf '\n  %s━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━%s\n' "$cyan" "$reset"
    printf '  %s%d renamed%s  |  %s%d pending%s  |  %s%d skipped%s  |  %s%d failed%s  |  %ds\n' \
        "$green" "$renamed" "$reset" "$yellow" "$pending" "$reset" "$dim" "$skipped" "$reset" "$red" "$failed" "$reset" "$((SECONDS-start))"
    if $dry_run; then printf '  %sDry run complete. No files modified.%s\n' "$yellow" "$reset"; fi
    printf '\n'
    (( failed == 0 ))
}

main "$@"
