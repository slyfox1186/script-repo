#!/usr/bin/env bash
# 04_compression.sh
# Extracts archives and creates 7-Zip and ZIP archives at selectable compression levels.

## UNCOMPRESS FILES ##
untar() {
    local archive dirname ext temp_dir item_dirname
    local -a items
    local user_owner="${USER:-$(whoami)}"
    local supported_ext="7z bz2 gz lz tgz xz zip"

    local _nullglob_state
    _nullglob_state=$(shopt -p nullglob)
    shopt -s nullglob

    for archive in *; do
        ext="${archive##*.}"
        [[ ! " $supported_ext " =~ \ $ext\  ]] && continue

        dirname="${archive%.*}"
        [[ "$archive" =~ \.tar\.(gz|bz2|lz|xz)$ ]] && dirname="${dirname%.*}"
        mkdir -p "$dirname"

        case "$ext" in
            7z) sudo 7z x -y -spe "$archive" -o"$dirname" ;;
            zip) temp_dir=$(mktemp -d)
                 sudo unzip "$archive" -d "$temp_dir"
                 items=("$temp_dir"/*)
                 item_dirname="${items[0]##*/}"
                 if [[ "${#items[@]}" -eq 1 && -d "${items[0]}" && "$item_dirname" == "$dirname" ]]; then
                     sudo mv "${items[0]}"/* "$dirname"
                 else
                     sudo mv "$temp_dir"/* "$dirname"
                 fi
                 sudo rm -fr "$temp_dir"
                 ;;
            gz|tgz|bz2|xz|lz)
                sudo tar -xf "$archive" -C "$dirname" --strip-components 1 ;;
        esac

        if [[ -d "$dirname" ]]; then
            sudo chown -R "$user_owner":"$user_owner" "$dirname"
            sudo chmod -R 755 "$dirname"
        fi
    done

    eval "$_nullglob_state"
}


# Create a tar.gz file with max compression settings
7z_gz() { _7z_tarball gzip gz "$@"; }

# Create a tar.xz file with max compression settings using 7zip
7z_xz() { _7z_tarball xz xz "$@"; }

# Print a listing that changes whenever an entry under the directory is added,
# removed, resized, or modified.
_7z_dir_snapshot() (
    set -o pipefail
    find "$1" -printf '%P\t%y\t%s\t%T@\t%C@\t%l\0' | LC_ALL=C sort -z | sha256sum
)

# Archive the contents of a directory, hidden entries included, into
# ./<directory name><extension>, then offer to delete the directory. Deletion is
# offered only when 7-Zip reports complete success, the new archive passes
# `7z t`, the archive lies outside the directory, and the directory has not
# changed since it was read.
# Usage: _7z_archive_then_offer_delete <source_dir> <extension> <7z switches...>
_7z_archive_then_offer_delete() {
    local source_dir="$1" extension="$2" archive_name archive_parent source_real snapshot status choice
    shift 2

    while [[ "$source_dir" == */ && "$source_dir" != "/" ]]; do
        source_dir="${source_dir%/}"
    done

    if [[ ! -d "$source_dir" ]]; then
        echo "Invalid directory path: $source_dir"
        return 1
    fi

    source_real=$(realpath -- "$source_dir") || return 1
    if [[ -z "$(find "$source_real" -mindepth 1 -print -quit)" ]]; then
        echo "Source directory is empty: $source_dir"
        return 1
    fi

    archive_name="${source_dir##*/}$extension"
    archive_parent=$(pwd -P)
    if [[ "$archive_parent/" == "${source_real%/}/"* ]]; then
        echo "Refusing to write $archive_name inside the directory being archived; run this from outside $source_dir." >&2
        return 1
    fi
    if [[ -e "$archive_name" || -L "$archive_name" ]]; then
        echo "$archive_parent/$archive_name already exists and 7-Zip would merge into it; move or delete it first." >&2
        return 1
    fi

    if ! snapshot=$(_7z_dir_snapshot "$source_real"); then
        echo "Could not read every entry in $source_dir; nothing was archived." >&2
        return 1
    fi

    7z a -y "$@" -- "$archive_name" "$source_dir/."
    status=$?
    if (( status != 0 )); then
        rm -f -- "$archive_name"
        echo "7-Zip failed (exit $status); the original directory was kept: $source_dir" >&2
        return 1
    fi

    if ! 7z t -- "$archive_name" >/dev/null; then
        rm -f -- "$archive_name"
        echo "The new archive failed its integrity test and was removed; the original directory was kept: $source_dir" >&2
        return 1
    fi

    if [[ "$(_7z_dir_snapshot "$source_real")" != "$snapshot" ]]; then
        echo "$source_dir changed while it was being archived, so $archive_name may not match it; the original directory was kept." >&2
        return 1
    fi

    echo
    echo "Do you want to delete the original directory?"
    echo "[1] Yes"
    echo "[2] No"
    echo
    read -rp "Your choice is (1 or 2): " choice
    echo

    case $choice in
        1)
            if [[ "$(_7z_dir_snapshot "$source_real")" != "$snapshot" ]]; then
                echo "$source_dir changed after it was archived; original directory not deleted." >&2
                return 1
            fi
            rm -fr -- "$source_dir" && echo "Original directory deleted."
            ;;
        2|"") echo "Original directory not deleted." ;;
        *) echo "Bad user input. Original directory not deleted." ;;
    esac
}

# Create a .7z file with configurable compression level
7z_compress() {
    local source_dir compression_level="$1"

    # Default to level 9 if not specified
    [[ -z "$compression_level" ]] && compression_level=9

    # Validate compression level
    if [[ ! "$compression_level" =~ ^[1-9]$ ]]; then
        echo "Invalid compression level. Using default level 9."
        compression_level=9
    fi

    clear

    if [[ -d "$2" ]]; then
        source_dir="$2"
    else
        read -rp "Please enter the source folder path: " source_dir
    fi

    _7z_archive_then_offer_delete "$source_dir" .7z -t7z -m0=lzma2 -mx"$compression_level"
}

# Maintain backward compatibility
7z_1() {
    7z_compress 1 "$1"
}

7z_2() {
    7z_compress 2 "$1"
}

7z_3() {
    7z_compress 3 "$1"
}

7z_4() {
    7z_compress 4 "$1"
}

7z_5() {
    7z_compress 5 "$1"
}

7z_6() {
    7z_compress 6 "$1"
}

7z_7() {
    7z_compress 7 "$1"
}

7z_8() {
    7z_compress 8 "$1"
}

7z_9() {
    7z_compress 9 "$1"
}


# Create a .zip file with configurable compression level using 7-Zip
zip_compress() {
    local source_dir compression_level="$1"

    # Default to level 9 if not specified
    [[ -z "$compression_level" ]] && compression_level=9

    # Validate compression level
    if [[ ! "$compression_level" =~ ^[1-9]$ ]]; then
        echo "Invalid compression level. Using default level 9."
        compression_level=9
    fi

    clear

    if [[ -d "$2" ]]; then
        source_dir="$2"
    else
        read -rp "Please enter the source folder path: " source_dir
    fi

    _7z_archive_then_offer_delete "$source_dir" .zip -tzip -mm=Deflate -mx"$compression_level"
}

# ZIP compression-level shortcuts
zip_1() {
    zip_compress 1 "$1"
}

zip_2() {
    zip_compress 2 "$1"
}

zip_3() {
    zip_compress 3 "$1"
}

zip_4() {
    zip_compress 4 "$1"
}

zip_5() {
    zip_compress 5 "$1"
}

zip_6() {
    zip_compress 6 "$1"
}

zip_7() {
    zip_compress 7 "$1"
}

zip_8() {
    zip_compress 8 "$1"
}

zip_9() {
    zip_compress 9 "$1"
}


## RECURSIVELY UNZIP ZIP FILES AND NAME THE OUTPUT FOLDER THE SAME NAME AS THE ZIP FILE
zipr() {
    clear
    sudo find . -type f -iname "*.zip" \
        -exec sh -c 'unzip -o -d "${1%.*}" "$1"' _ {} \;
    sudo find . -type f -iname "*.zip" -exec trash-put {} +
}

_7z_tarball() (
    local format="$1" extension="$2" source="${3-}" output=""

    set -o pipefail
    if [[ -z "$source" ]]; then
        read -r -p "Please enter the source folder path: " source || return 1
        read -r -p "Please enter the destination archive path (w/o extension, blank to use the source path): " output || return 1
        echo
    fi
    while [[ "$source" != / && "$source" == */ ]]; do
        source=${source%/}
    done
    if [[ "$source" == / || ! -e "$source" ]]; then
        printf 'Invalid source: %s\n' "$source" >&2
        return 1
    fi
    while [[ "$output" == */ ]]; do
        output=${output%/}
    done
    output="${output:-$source}.tar.$extension"
    if [[ -e "$output" || -L "$output" ]]; then
        printf 'Archive already exists; refusing to overwrite: %s\n' "$output" >&2
        return 1
    fi

    if ! 7z a -ttar -so -an -- "$source" | 7z a "-t$format" -mx9 -si -- "$output" > /dev/null; then
        rm -f -- "$output"
        printf 'Compression failed: %s\n' "$source" >&2
        return 1
    fi
    printf 'Created: %s\n' "$output"
)
