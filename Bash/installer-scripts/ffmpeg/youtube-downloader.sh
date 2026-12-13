#!/usr/bin/env bash

chrome_user_agent() {
    local source_path lookup_path script_text
    source_path=$(realpath -- "${BASH_SOURCE[0]:-$0}" 2>/dev/null) || source_path=""
    lookup_path="${source_path%/Bash/*}/Bash/misc/user_agent_lookup.sh"
    if [[ $source_path == */Bash/* && -f $lookup_path ]]; then
        bash "$lookup_path"
    else
        script_text=$(curl -qfsS -m 2 'https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user_agent_lookup.sh') || return 1
        [[ $script_text == '#!/usr/bin/env bash'* ]] || { echo 'Invalid User-Agent helper.' >&2; return 1; }
        bash -c "$script_text" user_agent_lookup.sh
    fi
}

set -euo pipefail

output_dir="${YTDL_OUTPUT_DIR:-.}"
filename="$output_dir/%(title)s.%(ext)s"
format='bv*[ext=mp4]+ba[ext=m4a]/b[ext=mp4] / bv*+ba/b'
logfile='yt-dlp.log'

if [[ $# -eq 0 ]]; then
    echo "Usage: $0 <URL|batch_file.txt> [URL...]"
    echo "  Set YTDL_OUTPUT_DIR to change the download directory (default: current dir)"
    echo "  Set YTDL_FFMPEG to override the ffmpeg path"
    exit 1
fi

# Find ffmpeg
ff="${YTDL_FFMPEG:-}"
if [[ -z "$ff" ]]; then
    ff="$(command -v ffmpeg)" || { echo "Error: ffmpeg not found. Set YTDL_FFMPEG or install ffmpeg."; exit 1; }
fi

for cmd in aria2c yt-dlp; do
    if ! command -v "$cmd" &>/dev/null; then
        echo "Error: $cmd is not installed."
        exit 1
    fi
done

user_agent=$(chrome_user_agent) || exit 1
mkdir -p "$output_dir"
rm -f "$logfile"

common_args=(
    --ffmpeg-location "$ff"
    --audio-quality 3
    -f "$format"
    --embed-thumbnail
    --windows-filenames
    --user-agent "$user_agent"
    --progress
    --abort-on-error
    --force-ipv4
    --no-cookies-from-browser
    --no-write-comments
    --continue
    --retry-sleep fragment:exp=1:20
    --downloader aria2c
)

if [[ "$1" =~ \.txt$ ]]; then
    if [[ ! -f "$1" ]]; then
        echo "Error: Batch file not found: $1"
        exit 1
    fi
    yt-dlp "${common_args[@]}" \
        --paths "$output_dir" \
        --print-traffic \
        --batch-file "$1" >> "$logfile"
else
    yt-dlp "${common_args[@]}" \
        --verbose \
        --print-traffic \
        -o "$filename" \
        "$@" >> "$logfile"
fi
