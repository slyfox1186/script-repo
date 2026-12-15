#!/usr/bin/env bash

usage() {
    local heading reset
    heading=''
    reset=''
    if [[ -t 1 && ! -v NO_COLOR ]]; then
        heading=$'\e[1;36m'
        reset=$'\e[0m'
    fi
    cat <<HELP
${heading}Usage${reset}
  ${0##*/} LIST DIRECTORY

${heading}Arguments${reset}
  LIST       Text file with one file or directory path per line.
             Relative paths start in the current working directory.
  DIRECTORY  Existing destination. Each item keeps its original name.

${heading}Examples${reset}
  ${0##*/} photos.txt ~/Pictures
  ${0##*/} "project files.txt" "/mnt/Backup Drive"

Requires GNU mv with --update=none-fail. Existing entries are never
replaced. Other moves continue after a failure. Any failure exits 1.
HELP
}

if [[ $# == 1 && ( $1 == -h || $1 == --help ) ]]; then
    usage
    exit 0
fi
if [[ $# != 2 || $1 == -* ]]; then
    usage >&2
    exit 2
fi

list=$1
destination=$2
if [[ ! -f $list || ! -r $list ]]; then
    printf 'Cannot read list: %q\n' "$list" >&2
    exit 1
fi
if [[ ! -d $destination ]]; then
    printf 'Expected a destination directory: %q\n' "$destination" >&2
    exit 1
fi

# Bash silently joins names across NUL bytes when reading by line.
if IFS= read -r -d '' paths < "$list"; then
    printf 'Expected newline-separated paths, found a NUL byte in %q\n' "$list" >&2
    exit 1
fi

moved=0
failed=0
while IFS= read -r source; do
    source=${source%$'\r'}
    [[ -n $source ]] || continue
    while [[ $source == */ && $source != / ]]; do
        source=${source%/}
    done
    name=${source##*/}
    if [[ -z $name || $name == . || $name == .. || $source -ef $list ]]; then
        printf 'Refusing source: %q\n' "$source" >&2
    elif mv -T --update=none-fail -- "$source" "$destination/$name"; then
        printf 'Moved %q to %q\n' "$source" "$destination/$name"
        ((moved += 1))
        continue
    fi
    ((failed += 1))
done <<< "$paths" || exit 1

if (( moved + failed == 0 )); then
    printf 'No paths in %q\n' "$list" >&2
    exit 1
fi
printf 'Moved %d, failed %d\n' "$moved" "$failed"
(( failed == 0 ))
