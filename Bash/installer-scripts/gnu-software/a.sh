#!/usr/bin/env bash

if (( EUID == 0 )); then
    printf 'Run ./a.sh without sudo. Each installer requests sudo when needed.\n' >&2
    exit 1
fi

trap 'exit 130' INT
clear

scripts=(
        build-automake.sh build-autoconf-archive.sh build-bash.sh build-gawk.sh
        build-grep.sh build-gzip.sh build-libiconv.sh build-libtool.sh build-make.sh
        build-nano.sh build-parallel.sh build-sed.sh build-tar.sh build-texinfo.sh
        build-wget.sh build-which.sh
)

for script in "${scripts[@]}"; do
    "./$script" && continue
    status=$?
    if (( status == 130 )); then exit 130; fi
    printf "This script failed '%s'.\n" "$script" >&2
    read -r -p "Press Enter to continue." || exit "$status"
    echo
done
