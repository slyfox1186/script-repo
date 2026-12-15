#!/usr/bin/env bash
#
# 04-compression.sh
#
# Extracts archives and creates 7-Zip and zip archives at preset compression
# levels.
#

# ==============================================================================
# EXTRACT
# ==============================================================================

# Extracts every supported archive in the current folder. Multi-file archives go
# into a folder named after the archive; when an archive holds a single
# top-level folder, its contents are placed there directly. Single-file .gz,
# .bz2, .xz and .lz files are decompressed beside the original, which is kept.
# Returns 1 if any archive failed.
untar() (
    local archive dirname lower source_dir staging status
    local -a items=()
    status=0

    shopt -s nullglob dotglob
    for archive in *; do
        [[ -f "$archive" ]] || continue
        lower=${archive,,}
        case "$lower" in
            *.tar.gz|*.tar.bz2|*.tar.xz|*.tar.lz|*.tar.zst)
                dirname=${archive%.*}; dirname=${dirname%.*} ;;
            *.tgz|*.tbz2|*.txz|*.tar|*.zip|*.7z) dirname=${archive%.*} ;;
            *.gz) gzip -dk -- "$archive" || status=1; continue ;;
            *.bz2) bzip2 -dk -- "$archive" || status=1; continue ;;
            *.xz) xz -dk -- "$archive" || status=1; continue ;;
            *.lz) lzip -dk -- "$archive" || status=1; continue ;;
            *) continue ;;
        esac

        staging=$(mktemp -d "./.untar.XXXXXX") || { status=1; continue; }
        case "$lower" in
            *.zip) unzip -q -o -- "$archive" -d "$staging" ;;
            *.7z) 7z x -y -bd -o"$staging" -- "$archive" > /dev/null ;;
            *) tar -xf "$archive" -C "$staging" ;;
        esac || {
            printf 'Extraction failed: %s\n' "$archive" >&2
            rm -rf -- "$staging"
            status=1
            continue
        }

        items=("$staging"/*)
        source_dir=$staging
        if ((${#items[@]} == 1)) &&
            [[ -d "${items[0]}" && ! -L "${items[0]}" ]]; then
            source_dir=${items[0]}
        fi
        if mkdir -p -- "$dirname" && cp -a -- "$source_dir/." "$dirname/"; then
            printf 'Extracted: %s -> %s/\n' "$archive" "$dirname"
        else
            status=1
        fi
        rm -rf -- "$staging"
    done
    return "$status"
)

zipr() {
    clear
    find . -type f -iname '*.zip' \
        -exec sh -c 'status=0
            for archive do
                if ! unzip -o -d "${archive%.*}" "$archive" || ! trash-put "$archive"; then
                    printf "zipr: failed to extract or trash %s\n" "$archive" >&2
                    status=1
                fi
            done
            exit "$status"' sh {} +
}


# ==============================================================================
# 7-ZIP
# ==============================================================================

# Shared implementation; the public names remain compression-level presets.
_7z_dir_snapshot() (
    set -o pipefail
    local mount
    # Do not offer deletion across mounted filesystems, including bind mounts.
    [[ -r /proc/self/mountinfo ]] || return 1
    while read -r _ _ _ _ mount _; do
        printf -v mount '%b' "$mount"
        if [[ $mount == "$1" || $mount == "$1/"* ]]; then
            printf 'Refusing to archive and offer deletion of mount %s.\n' \
                "$mount" >&2
            return 1
        fi
    done < /proc/self/mountinfo
    find "$1" -printf '%P\t%y\t%s\t%T@\t%C@\t%l\0' | LC_ALL=C sort -z |
        sha256sum
)

_7z_archive() (
    local format level source_dir archive_name choice snapshot \
        current_snapshot staging_dir archive
    local -a options=()
    format=$1
    level=${2-9}
    source_dir=${3-}
    if (($# > 3)) || [[ ! $level =~ ^[1-9]$ ]]; then
        printf 'Usage: %s_compress [LEVEL (1 to 9) [DIRECTORY]]\n' "$format" >&2
        return 2
    fi
    case $format in
        7z) options=(-t7z -m0=lzma2) ;;
        zip) options=(-tzip -mm=Deflate) ;;
        *) return 2 ;;
    esac
    if [[ -z "$source_dir" ]]; then
        read -r -p 'Source directory: ' source_dir || return 1
    fi
    while [[ "$source_dir" != / && "$source_dir" == */ ]]; do
        source_dir=${source_dir%/}
    done
    if [[ -L "$source_dir" ]]; then
        printf 'Use the real directory path instead of a symbolic link.\n' >&2
        return 1
    fi
    if [[ ! -d "$source_dir" ]]; then
        printf 'Invalid directory: %s\n' "$source_dir" >&2
        return 1
    fi
    source_dir=$(realpath -e -- "$source_dir") || return
    if ! declare -F _is_protected_path >/dev/null ||
        _is_protected_path "$source_dir"; then
        printf 'Refusing to archive and offer deletion of %s.\n' \
            "$source_dir" >&2
        return 1
    fi
    if [[ -z $(find "$source_dir" -mindepth 1 -print -quit) ]]; then
        printf 'Source directory is empty: %s\n' "$source_dir" >&2
        return 1
    fi
    archive_name="$(pwd -P)/${source_dir##*/}.$format"
    case "$archive_name" in
        "$source_dir"/*)
            printf 'Run this command outside the source directory.\n' >&2
            return 1 ;;
    esac
    if [[ -e "$archive_name" || -L "$archive_name" ]]; then
        printf 'Archive already exists; refusing to overwrite: %s\n' \
            "$archive_name" >&2
        return 1
    fi
    snapshot=$(_7z_dir_snapshot "$source_dir") || return
    staging_dir=$(mktemp -d -- "${archive_name%/*}/.7z-archive.XXXXXX") ||
        return
    trap 'rm -r -- "$staging_dir"' EXIT

    # Archive from inside the folder to include hidden files without a shell
    # glob.
    builtin cd -- "$source_dir" || return
    archive="$staging_dir/archive.$format"
    if ! 7z a -snl "${options[@]}" "-mx$level" -- "$archive" .; then
        printf 'Compression failed. Source directory retained.\n' >&2
        return 1
    fi
    if ! 7z t -- "$archive"; then
        printf 'Archive verification failed. Source directory retained.\n' >&2
        return 1
    fi
    current_snapshot=$(_7z_dir_snapshot "$source_dir") || return
    if [[ "$current_snapshot" != "$snapshot" ]]; then
        printf \
            'Source changed during compression. Source directory retained.\n' \
            >&2
        return 1
    fi
    # A hard link publishes on the same filesystem without replacing an existing
    # file.
    ln -T -- "$archive" "$archive_name" || return
    printf '\nArchive verified: %s\n' "$archive_name"
    read -r -p "Delete $source_dir? [1] Yes [2] No (default): " choice ||
        choice=2
    case "$choice" in
        1)
            if [[ -L $archive_name || ! $archive_name -ef $archive ]] ||
                ! 7z t -- "$archive" >/dev/null; then
                printf 'Archive changed or missing. Source retained.\n' >&2
                return 1
            fi
            current_snapshot=$(_7z_dir_snapshot "$source_dir") || return
            if [[ "$current_snapshot" != "$snapshot" ]]; then
                printf \
                    'Source changed after compression. Source directory retained.\n' \
                    >&2
                return 1
            fi
            builtin cd -- / || return
            rm -rf --one-file-system -- "$source_dir" || return
            printf 'Original directory deleted.\n' ;;
        *) printf 'Original directory retained.\n' ;;
    esac
)

7z_compress() { _7z_archive 7z "$@"; }
7z_1() { 7z_compress 1 "$@"; }
7z_2() { 7z_compress 2 "$@"; }
7z_3() { 7z_compress 3 "$@"; }
7z_4() { 7z_compress 4 "$@"; }
7z_5() { 7z_compress 5 "$@"; }
7z_6() { 7z_compress 6 "$@"; }
7z_7() { 7z_compress 7 "$@"; }
7z_8() { 7z_compress 8 "$@"; }
7z_9() { 7z_compress 9 "$@"; }

# Usage: _7z_tarball FORMAT EXTENSION [SOURCE [DESTINATION_BASE]]
# Streams SOURCE through 7-Zip's tar writer into SOURCE.tar.EXTENSION at maximum
# compression.
_7z_tarball() (
    local format extension source output source_real output_real staging
    format="$1"
    extension="$2"
    source="${3-}"
    output=${4-}
    (($# <= 4)) || return 2

    set -o pipefail
    if [[ -z "$source" ]]; then
        read -r -p "Please enter the source folder path: " source || return 1
        read -r -p "Please enter the destination archive path (w/o extension, blank to use the source path): " output || return 1
        echo
    fi
    while [[ "$source" != / && "$source" == */ ]]; do
        source=${source%/}
    done
    if [[ "$source" == / || -L $source || ! -e "$source" ]]; then
        printf 'Invalid source: %s\n' "$source" >&2
        return 1
    fi
    while [[ "$output" == */ ]]; do
        output=${output%/}
    done
    output="${output:-$source}.tar.$extension"
    if [[ -e "$output" || -L "$output" ]]; then
        printf 'Archive already exists; refusing to overwrite: %s\n' \
            "$output" >&2
        return 1
    fi

    source_real=$(realpath -e -- "$source") || return
    output_real=$(realpath -m -- "$output") || return
    if [[ $source_real == / || $output_real == "$source_real/"* ]]; then
        printf 'Choose a destination outside the source.\n' >&2
        return 1
    fi
    staging=$(mktemp -d -- "${output_real%/*}/.tar-archive.XXXXXX") || return
    trap 'rm -r -- "$staging"' EXIT
    if ! 7z a -snl -ttar -so -an -- "$source" |
        7z a "-t$format" -mx9 -si -- "$staging/archive.$extension" > /dev/null
    then
        printf 'Compression failed: %s\n' "$source" >&2
        return 1
    fi
    7z t -- "$staging/archive.$extension" >/dev/null || return
    ln -T -- "$staging/archive.$extension" "$output" || return
    printf 'Created: %s\n' "$output"
)

# Create a tar.gz file with max compression settings using 7zip
7z_gz() { _7z_tarball gzip gz "$@"; }

# Create a tar.xz file with max compression settings using 7zip
7z_xz() { _7z_tarball xz xz "$@"; }


# ==============================================================================
# ZIP
# ==============================================================================

zip_c() { _7z_archive zip "$@"; }
zip_compress() { zip_c "$@"; }
zip_1() { zip_compress 1 "$@"; }
zip_2() { zip_compress 2 "$@"; }
zip_3() { zip_compress 3 "$@"; }
zip_4() { zip_compress 4 "$@"; }
zip_5() { zip_compress 5 "$@"; }
zip_6() { zip_compress 6 "$@"; }
zip_7() { zip_compress 7 "$@"; }
zip_8() { zip_compress 8 "$@"; }
zip_9() { zip_compress 9 "$@"; }
