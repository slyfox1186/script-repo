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


gedit() { "$(type -P gedit)" "${@}" &>/dev/null; }
geds() { sudo -Hu root "$(type -P gedit)" "${@}" &>/dev/null; }

gted() { "$(type -P gted)" "${@}" &>/dev/null; }
gteds() { sudo -Hu root "$(type -P gted)" "${@}" &>/dev/null; }


mypc() {
    local OS VER
    
    . '/etc/os-release'
    OS="$NAME"
    VER="$VERSION_ID"

    clear
    printf "%s\n%s\n\n"           \
        "Operating System: $OS" \
        "Specific Version: $VER"
}


ffind() {
    local fname fpath ftype
    clear

    read -p 'Enter the name to search for: ' fname
    echo
    read -p 'Enter a type of file (d|f|blank): ' ftype
    echo
    read -p 'Enter the starting path: ' fpath
    clear

    if [ -n "$fname" ] && [ -z "$ftype" ] && [ -z "$fpath" ]; then
        sudo find . -iname "$fname" | while read line; do echo "$line"; done
    elif [ -n "$fname" ] && [ -z "$ftype" ] && [ -n "$fpath" ]; then
        sudo find "$fpath" -iname "$fname" | while read line; do echo "$line"; done
    elif [ -n "$fname" ] && [ -n "$ftype" ] && [ -n "$fpath" ]; then
        sudo find "$fpath" -type "$ftype" -iname "$fname" | while read line; do echo "$line"; done
    elif [ -n "$fname" ] && [ -z "$ftype" ] && [ "$fpath" ]; then
        sudo find . -iname "$fname" | while read line; do echo "$line"; done
    elif [ -n "$fname" ] && [ -n "$ftype" ] && [ "$fpath" = '.' ]; then
        sudo find . -type "$ftype" -iname "$fname" | while read line; do echo "$line"; done
     fi
}


untar() {
    local archive output
    for archive in ./*.*; do
        [[ -f $archive ]] || continue
        case $archive in
            *.tar.bz2|*.tar.gz|*.tar.xz|*.tar.lz) output=${archive%.tar.*} ;;
            *.tar|*.tgz|*.7z|*.zip) output=${archive%.*} ;;
            *) continue ;;
        esac
        mkdir -- "$output" || return 1
        case $archive in
            *.7z|*.zip) 7z x "-o$output" "$archive" || return 1 ;;
            *) tar -xf "$archive" -C "$output" --strip-components 1 || return 1 ;;
        esac
    done
}
            

mf() {
    local i
    clear

    if [ -z "$1" ]; then
        read -p 'Enter file name: ' i
        clear
        if [ ! -f "$i" ]; then touch "$i"; fi
        chmod 744 "$i"
    else
        if [ ! -f "$1" ]; then touch "$1"; fi
        chmod 744 "$1"
    fi

    clear; ls -1AvhFhFv --color --group-directories-first
}

mdir() {
    local dir
    clear

    if [[ -z "$1" ]]; then
        read -p 'Enter directory name: ' dir
        clear
        mkdir -p  "$PWD/$dir"
        cd "$PWD/$dir" || exit 1
    else
        mkdir -p "$1"
        cd "$PWD/$1" || exit 1
    fi

    clear; ls -1AvhFhFv --color --group-directories-first
}


rmdc() { clear; awk 'f!=$0&&f=$0' "$1"; }

rmdf() {
    clear
    perl -i -lne 's/\s*$//; print if ! $x{$_}++' "$1"
    gted "$1"
}


cpf() {
    mkdir -p -- "$HOME/tmp" && cp -a -- "$@" "$HOME/tmp/"
}

mvf() {
    mkdir -p -- "$HOME/tmp" && mv -- "$@" "$HOME/tmp/"
}

aptdl() {
    local uris user_agent
    local -a urls=()
    uris=$(apt --print-uris -qq --reinstall install -- "$@") || return 1
    mapfile -t urls < <(awk -F"'" '$2 ~ /^https?:\/\// {print $2}' <<< "$uris")
    (( ${#urls[@]} )) || { echo 'No package URLs found.' >&2; return 1; }
    user_agent=$(chrome_user_agent) || return 1
    wget --user-agent="$user_agent" -c -- "${urls[@]}"
}

clean() {
    clear
    sudo apt -y autoremove
    sudo apt clean
    sudo apt autoclean
}

update() {
    clear
    sudo apt update
    sudo apt -y full-upgrade
    sudo apt -y autoremove
    sudo apt clean
    sudo apt autoclean
}

fix() {
    clear
    if [ -f /tmp/apt.lock ]; then
        sudo rm /tmp/apt.lock
    fi
    sudo dpkg --configure -a
    sudo apt --fix-broken install
    sudo apt -f -y install
    sudo apt -y autoremove
    sudo apt clean
    sudo apt autoclean
    sudo apt update
}

list() {
    local search
    search=${1:-}
    [[ -n $search ]] || read -r -p 'Enter the string to search: ' search || return 1
    apt list -- "*$search*" 2>/dev/null | cut -d/ -f1
}

listd() {
    local search
    search=${1:-}
    [[ -n $search ]] || read -r -p 'Enter the string to search: ' search || return 1
    apt list -- "*$search*-dev" 2>/dev/null | cut -d/ -f1
}

apts() {
    local search
    clear

    if [ -n "$1" ]; then
        sudo apt search "$1 ~i" -F "%p"
    else
        read -p 'Enter the string to search: ' search
        clear
        sudo apt search "$search ~i" -F "%p"
    fi
}

csearch() {
    clear
    local cache

    if [ -n "$1" ]; then
        apt-cache search --names-only "$1.*" | awk '{print $1}'
    else
        read -p 'Enter the string to search: ' cache
        clear
        apt-cache search --names-only "$cache.*" | awk '{print $1}'
    fi
}

fix_key() {
    clear

    # pipefail so a failed download or dearmor is not reported as success.
    local - file url
    set -o pipefail

    if [[ -z "$1" ]] && [[ -z "$2" ]]; then
        read -p 'Enter the file name to store in /etc/apt/trusted.gpg.d: ' file
        echo
        read -p 'Enter the gpg key url: ' url
        clear
    else
        file="$1"
        url="$2"
    fi

    if curl -fsS "$url" | gpg --dearmor | sudo tee "/etc/apt/trusted.gpg.d/$file" >/dev/null; then
        echo 'The key was successfully added!'
    else
        echo 'The key FAILED to add!'
    fi
}

toa() {
    clear
    chown -R "$USER":"$USER" "$PWD"
    chmod -R 744 "$PWD"
    clear; ls -1AvhFhFv --color --group-directories-first
}


showpkgs() {
    mkdir -p -- "$HOME/tmp" || return 1
    dpkg --get-selections |
    grep -v deinstall > "$HOME"/tmp/packages.list
    gted "$HOME"/tmp/packages.list
}

getdev() {
    apt-cache search dev |
    grep "\-dev" |
    cut -d ' ' -f1 |
    sort > 'dev-packages.list'
    gted 'dev-packages.list'
}


new_key() {
    local bits comment name type
    local -a options=()
    read -r -p 'Key type (rsa, ecdsa, ed25519): ' type || return 1
    if [[ $type != ed25519 ]]; then
        read -r -p 'Key size in bits (Enter for default): ' bits || return 1
        [[ -z $bits ]] || options+=(-b "$bits")
    fi
    read -r -p 'Comment: ' comment || return 1
    read -r -p 'Key file: ' name || return 1
    [[ -n $name ]] || return 1
    # Let ssh-keygen prompt so the passphrase never enters shell history or argv.
    ssh-keygen -q -t "$type" "${options[@]}" -C "$comment" -f "$name" || return 1
    cat -- "$name.pub"
}

keytopub() {
    local opub okey public_key authorized
    read -r -p 'Private key: ' okey || return 1
    read -r -p 'Public key: ' opub || return 1
    [[ -f $okey && -n $opub && ! -e $opub && ! -L $opub ]] ||
        { printf 'Choose an existing private key and a new public key path.\n' >&2; return 1; }
    chmod 600 -- "$okey" || return 1
    public_key=$(ssh-keygen -y -f "$okey") || return 1
    [[ -n $public_key ]] || return 1
    printf '%s\n' "$public_key" > "$opub" || return 1
    (umask 077; mkdir -p -- "$HOME/.ssh") || return 1
    authorized=$HOME/.ssh/authorized_keys
    [[ ! -L $authorized ]] || return 1
    if [[ ! -f $authorized ]] || ! grep -Fxq -- "$public_key" "$authorized"; then
        (umask 077; printf '\n%s\n' "$public_key" >> "$authorized") || return 1
    fi
    chmod 600 -- "$authorized"
}

cdiff() { clear; colordiff "$1" "$2"; }

gettime() { clear; date +%r | cut -d " " -f1-2 | grep -E '^.*$'; }


sbrc() {
    clear

    source "$HOME/.bashrc" && echo -e "The command was a success!\\n" || echo -e "The command failed!\\n"
    sleep 1

    clear; ls -1AvhFhFv --color --group-directories-first
}

spro() {
    clear

    source "$HOME/.profile" && echo -e "The command was a success!\\n" || echo -e "The command failed!\\n"
    sleep 1

    clear; ls -1AvhFhFv --color --group-directories-first
}


aria2_on() {
    clear

    if aria2c --conf-path="$HOME"/.aria2/aria2.conf; then
        echo -e "\\nCommand Executed Successfully\\n"
    else
        echo -e "\\nCommand Failed\\n"
    fi
}

aria2_off() { clear; killall aria2c; }

aria2() {
    clear

    local file link

    if [[ -z "$1" ]] && [[ -z "$2" ]]; then
        read -p 'Enter the output file name: ' file
        echo
        read -p 'Enter the download url: ' link
        clear
    else
        file="$1"
        link="$2"
    fi

    aria2c --out="$file" "$link"
}

myip() {
    clear
    printf "%s\n%s\n\n"                                   \
        "LAN: $(ip route get 1.2.3.4 | awk '{print $7}')" \
        "WAN: $(curl -s 'https://checkip.amazonaws.com')"
}

mywget() {
    local outfile url user_agent
    outfile=${1:-}
    url=${2:-}
    [[ -n $outfile ]] || read -r -p 'Output file name: ' outfile || return 1
    [[ -n $url ]] || read -r -p 'URL: ' url || return 1
    user_agent=$(chrome_user_agent) || return 1
    wget --user-agent="$user_agent" --output-document="$outfile" -- "$url"
}

imow() (
    local file output dimensions temp
    local -a files=()
    shopt -s nullglob
    files=(./*.jpg)
    (( ${#files[@]} )) || { echo 'No JPG files found.' >&2; return 1; }
    temp=$(mktemp -d -- /tmp/imow.XXXXXXXX) || return 1
    trap 'rm -rf -- "$temp"' EXIT
    for file in "${files[@]}"; do
        [[ $file != *-IM.jpg ]] || continue
        output="${file%.jpg}-IM.jpg"
        printf 'Converting %s to %s\n' "$file" "$output"
        dimensions=$(identify -format '%wx%h' "$file") || return 1
        if ! convert "$file" -filter Triangle -define filter:support=2 -thumbnail "$dimensions" -strip \
            -unsharp '0.25x0.08+8.3+0.045' -dither None -posterize 136 -quality 82 \
            -define jpeg:fancy-upsampling=off -auto-level -enhance -interlace none \
            -colorspace sRGB "$temp/result.jpg" || ! mv -fT -- "$temp/result.jpg" "$output"; then
            printf 'Image conversion failed for %s\n' "$file" >&2
            if command -v google_speech >/dev/null; then google_speech 'Image conversion failed.'; fi
            return 1
        fi
    done
    if command -v google_speech >/dev/null; then google_speech 'Image conversion completed.'; fi
)

im50() {
    clear
    local i

    for i in ./*.jpg
    do
        convert "$i" -monitor -colorspace sRGB -filter LanczosRadius -distort Resize 50% -colorspace sRGB "$i"
    done
}

imdl() {
    local cwd tmp_dir user_agent
    clear
    cwd="$PWD"
    user_agent=$(chrome_user_agent) || return 1
    tmp_dir="$(mktemp -d)"
    cd "$tmp_dir" || exit 1
    curl -A "$user_agent" -Lso 'imow' 'https://raw.githubusercontent.com/slyfox1186/script-repo/main/Bash/installer-scripts/imagemagick/optimize-jpg.sh'
    sudo mv imow "$cwd"
    sudo rm -fr "$tmp_dir"
    cd "$cwd" || exit 1
    sudo chown "$USER":"$USER" imow
    sudo chmod +rwx imow
}


nvme_temp() {
    clear

    local n0 n1 n2

    n0="$(sudo nvme smart-log /dev/nvme0n1)"
    n1="$(sudo nvme smart-log /dev/nvme1n1)"
    n2="$(sudo nvme smart-log /dev/nvme2n1)"

    printf "nvme0n1:\n\n%s\n\nnvme1n1:\n\n%s\n\nnvme2n1:\n\n%s\n\n" "$n0" "$n1" "$n2"
}


rftn() {
    clear
    sudo rm -fr "$HOME"/.cache/thumbnails/*
    ls -al "$HOME"/.cache/thumbnails
}


cuda_purge() {
    clear

    local answer

    echo 'Do you want to completely remove the cuda-sdk-toolkit?'
    echo
    echo 'WARNING: Do not reboot your PC without reinstalling the nvidia-driver first!'
    echo
    echo '[1] Yes'
    echo '[2] Exit'
    echo
    read -p 'Your choices are (1 or 2): ' answer
    clear

    if [[ "$answer" -eq '1' ]]; then
        echo 'Purging the cuda-sdk-toolkit from your computer.'
        echo '================================================'
        echo
        sudo apt -y --purge remove "*cublas*" "cuda*" "nsight*"
        sudo sudo apt -y autoremove
        sudo sudo apt update
    elif [[ "$answer" -eq '2' ]]; then
        return 0
    fi
}

ffdl() {
    local user_agent
    user_agent=$(chrome_user_agent) || return 1
    clear
    curl -A "$user_agent" -m 10 -Lso 'ff.sh' 'https://ffdl.optimizethis.net'
    bash 'ff.sh'
    sudo rm 'ff.sh'
    clear; ls -1AvhFhFv --color --group-directories-first
}

ffs() { [[ -d ffmpeg-build-script/.git ]] || git clone 'https://github.com/slyfox1186/ffmpeg-build-script.git' || return 1; clear; (cd ffmpeg-build-script && git pull --ff-only && python3 build-ffmpeg.py --build --enable-gpl-and-non-free --latest); }

large_files() {
    clear

    local answer

    if [ -z "$1" ]; then
        printf "%s\n\n" 'Input the file extension to search for without a dot: '
        read -p 'Enter your choice: ' answer
        clear
    else
        answer="$1"
    fi

    sudo find "$PWD" -type f -name "*.$answer" -printf '%s %h\n' | sort -ru -o 'large-files.txt'

    if [ -f 'large-files.txt' ]; then

        gted 'large-files.txt'
        sudo rm 'large-files.txt'
    fi
}


mi() {
    clear

    local i

    if [ -z "$1" ]; then
        ls -1AvhFhFv --color --group-directories-first
        echo
        read -p 'Please enter the relative file path: ' i
        clear
        mediainfo "$i"
    else
        mediainfo "$1"
    fi
}


cdff() { clear; cd "$HOME/tmp/ffmpeg-build" || exit 1; cl; }
ffm() { [[ -d ffmpeg-build-script/.git ]] || git clone 'https://github.com/slyfox1186/ffmpeg-build-script.git' || return 1; clear; (cd ffmpeg-build-script && git pull --ff-only && python3 build-ffmpeg.py --build --enable-gpl-and-non-free --latest); }


listppas() {
    clear

    local apt host user ppa entry

    while IFS= read -r -d '' apt; do
        grep -Po "(?<=^deb\s).*?(?=#|$)" "$apt" | while read -r entry
        do
            host="$(echo "$entry" | cut -d/ -f3)"
            user="$(echo "$entry" | cut -d/ -f4)"
            ppa="$(echo "$entry" | cut -d/ -f5)"
            if [ "ppa.launchpad.net" = "$host" ]; then
                echo sudo apt-add-repository ppa:"$user/$ppa"
            else
                echo sudo apt-add-repository \'deb "$entry"\'
            fi
        done
    done < <(find /etc/apt/ -type f -name '*.list' -print0)
}


gpu_mon() {
    clear
    nvidia-smi dmon
}


my_os() {
    local name version
    clear

    name="$(eval lsb_release -si 2>/dev/null)"
    version="$(eval lsb_release -sr 2>/dev/null)"

    clear

    printf "%s\n\n" "Linux OS: $name $version"
}


hw_mon() {
    clear

    local found

    if ! type -P lm-sensors &>/dev/null; then
        sudo apt -y install lm-sensors
    fi

    found="$(grep -o 'drivetemp' '/etc/modules')"
    if [ -z "$found" ]; then
        echo 'drivetemp' | sudo tee -a '/etc/modules'
    else
        sudo modprobe drivetemp
    fi

    sudo watch -n1 sensors
}


7z_gz() {
    local source output
    clear

    if [ -n "$1" ]; then
        if [ -f "$1".tar.gz ]; then
            sudo rm "$1".tar.gz
        fi
        7z a -ttar -so -an "$1" | 7z a -tgz -mx9 -mpass1 -si "$1".tar.gz
    else
        read -p 'Please enter the source folder path: ' source
        echo
        read -p 'Please enter the destination archive path (w/o extension): ' output
        clear
        if [ -f "$output".tar.gz ]; then
            sudo rm "$output".tar.gz
        fi
        7z a -ttar -so -an "$source" | 7z a -tgz -mx9 -mpass1 -si "$output".tar.gz
    fi
}

7z_xz() {
    local source output
    clear

    if [ -n "$1" ]; then
        if [ -f "$1".tar.xz ]; then
            sudo rm "$1".tar.xz
        fi
        7z a -ttar -so -an "$1" | 7z a -txz -mx9 -si "$1".tar.xz
    else
        read -p 'Please enter the source folder path: ' source
        echo
        read -p 'Please enter the destination archive path (w/o extension): ' output
        clear
        if [ -f "$output".tar.xz ]; then
            sudo rm "$output".tar.xz
        fi
        7z a -ttar -so -an "$source" | 7z a -txz -mx9 -si "$output".tar.xz
    fi
}


# Print a listing that changes whenever an entry under the directory is added,
# removed, resized, or modified.
_7z_dir_snapshot() {
    (set -o pipefail; find "$1" -printf '%P\t%y\t%s\t%T@\n' | LC_ALL=C sort)
}

# Archive the contents of a directory, hidden entries included, into
# <source_dir><extension> beside it, then offer to delete the directory.
# Deletion is offered only when 7-Zip reports complete success, the new archive
# passes `7z t`, the archive lies outside the directory, and the directory has
# not changed since it was read.
# Usage: _7z_archive_then_offer_delete <source_dir> <extension> <7z switches...>
_7z_archive_then_offer_delete() {
    local source_dir extension archive archive_parent source_real snapshot status answer
    source_dir=$1
    extension=$2
    shift 2

    while [[ "$source_dir" == */ && "$source_dir" != "/" ]]; do
        source_dir="${source_dir%/}"
    done

    if [[ ! -d "$source_dir" ]]; then
        printf "\n%s\n\n" "Invalid directory path: $source_dir"
        return 1
    fi

    source_real=$(realpath -- "$source_dir") || return 1
    if [[ -z "$(find "$source_real" -mindepth 1 -print -quit)" ]]; then
        printf "\n%s\n\n" "Source directory is empty: $source_dir"
        return 1
    fi

    archive="$source_dir$extension"
    archive_parent=$(cd -- "$(dirname -- "$archive")" && pwd -P) || return 1
    if [[ "$archive_parent/" == "${source_real%/}/"* ]]; then
        printf "\n%s\n\n" "Refusing to write $archive inside the directory being archived." >&2
        return 1
    fi
    if [[ -e "$archive" || -L "$archive" ]]; then
        printf "\n%s\n\n" "$archive already exists and 7-Zip would merge into it; move or delete it first." >&2
        return 1
    fi

    if ! snapshot=$(_7z_dir_snapshot "$source_real"); then
        printf "\n%s\n\n" "Could not read every entry in $source_dir; nothing was archived." >&2
        return 1
    fi

    7z a -y "$@" -- "$archive" "$source_dir/."
    status=$?
    if (( status != 0 )); then
        rm -f -- "$archive"
        printf "\n%s\n\n" "7-Zip failed (exit $status); the original directory was kept: $source_dir" >&2
        return 1
    fi

    if ! 7z t -- "$archive" >/dev/null; then
        rm -f -- "$archive"
        printf "\n%s\n\n" "The new archive failed its integrity test and was removed; the original directory was kept: $source_dir" >&2
        return 1
    fi

    if [[ "$(_7z_dir_snapshot "$source_real")" != "$snapshot" ]]; then
        printf "\n%s\n\n" "$source_dir changed while it was being archived, so $archive may not match it; the original directory was kept." >&2
        return 1
    fi

    printf "\n%s\n\n%s\n%s\n\n"                    \
        'Do you want to delete the original file?' \
        '[1] Yes'                                  \
        '[2] No'
    read -rp 'Your choices are (1 or 2): ' answer
    clear

    case "$answer" in
        1)
            if [[ "$(_7z_dir_snapshot "$source_real")" != "$snapshot" ]]; then
                printf "\n%s\n\n" "$source_dir changed after it was archived; original directory not deleted." >&2
                return 1
            fi
            sudo rm -fr -- "$source_dir"
            ;;
        2)      clear;;
        '')     clear;;
        *)      printf "\n%s\n\n" 'Bad user input...';;
    esac
}

7z_1() {
    local source_dir
    clear

    if [ -d "$1" ]; then
        source_dir="$1"
    else
        read -p 'Please enter the source folder path: ' source_dir
    fi

    _7z_archive_then_offer_delete "$source_dir" .7z -t7z -m0=lzma2 -mx1
}

7z_5() {
    local source_dir
    clear

    if [ -d "$1" ]; then
        source_dir="$1"
    else
        read -p 'Please enter the source folder path: ' source_dir
    fi

    _7z_archive_then_offer_delete "$source_dir" .7z -t7z -m0=lzma2 -mx5
}

7z_9() {
    local source_dir
    clear

    if [ -d "$1" ]; then
        source_dir="$1"
    else
        read -p 'Please enter the source folder path: ' source_dir
    fi

    _7z_archive_then_offer_delete "$source_dir" .7z -t7z -m0=lzma2 -mx9
}


_tar_archive() (
    local suffix compressor source output temp
    suffix=$1
    compressor=$2
    source=${3:-}
    if [[ -z $source ]]; then
        read -r -p 'Source path: ' source || return 1
        read -r -p 'Destination without extension: ' output || return 1
    else
        output=${source%/}
    fi
    [[ -n $source && -e $source && -n $output ]] || return 1
    output+=$suffix
    temp=$(mktemp -- "$output.XXXXXXXX") || return 1
    trap 'rm -f -- "$temp"' EXIT
    tar -c -I "$compressor" -f "$temp" -- "$source" && mv -fT -- "$temp" "$output"
)

tar_gz()   { _tar_archive .tar.gz gzip "$@"; }
tar_bz2()  { _tar_archive .tar.bz2 bzip2 "$@"; }
tar_xz_1() { _tar_archive .tar.xz 'xz -1' "$@"; }
tar_xz_5() { _tar_archive .tar.xz 'xz -5' "$@"; }
tar_xz_9() { _tar_archive .tar.xz 'xz -9' "$@"; }

ffr() { clear; bash "$1" -b --latest --enable-gpl-and-non-free; }
ffrv() { clear; bash -v "$1" -b --latest --enable-gpl-and-non-free; }


wcache() {
    clear

    local choice

    lsblk
    echo
    read -p 'Enter the drive id to turn off write caching (/dev/sdX w/o /dev/): ' choice

    sudo hdparm -W 0 /dev/"$choice"
}

rmd() {
    local dir
    if (( $# == 0 )); then
        read -r -p 'Directory to remove: ' dir || return 1
        set -- "$dir"
    fi
    for dir in "$@"; do
        [[ -d $dir && ! -L $dir ]] || { printf 'Not a directory: %s\n' "$dir" >&2; return 1; }
    done
    sudo rm -r -- "$@"
}

rmf() {
    local file
    if (( $# == 0 )); then
        read -r -p 'File to remove: ' file || return 1
        set -- "$file"
    fi
    sudo rm -- "$@"
}

rmb() {
    sed -i '1s/^\xEF\xBB\xBF//' "$1"
}


list_pkgs() { clear; dpkg-query -Wf '$Package;-40$Priority\n' | sort -b -k2,2 -k1,1; }


fix_up() {
    find "$HOME"/.gnupg -type f -exec chmod 600 {} \;
    find "$HOME"/.gnupg -type d -exec chmod 700 {} \;
    find "$HOME"/.ssh -type d -exec chmod 700 {} \; 2>/dev/null
    find "$HOME"/.ssh/id_rsa.pub -type f -exec chmod 644 {} \; 2>/dev/null
    find "$HOME"/.ssh/id_rsa -type f -exec chmod 600 {} \; 2>/dev/null
}

set_default() {
    local choice target name link importance

    clear

    printf "%s\n\n%s\n%s\n\n" \
        'Set default programs' \
        'Example: sudo update-alternatives --install /usr/bin/python3 python3 /usr/bin/python3.11 50' \
        'Example: sudo update-alternatives --install <target> <program_name> <link> <importance>'

    read -p 'Enter the target: ' target
    read -p 'Enter the program_name: ' name
    read -p 'Enter the link: ' link
    read -p 'Enter the importance: ' importance
    clear

    printf "%s\n\n%s\n\n%s\n%s\n\n" \
        "You have chosen: sudo update-alternatives --install $target $name $link $importance" \
        'Would you like to continue?' \
        '[1] Yes' \
        '[2] No'

    read -p 'Your choices are (1 or 2): ' choice
    clear

    case "$choice" in
        1)      sudo update-alternatives --install "$target" "$name" "$link" "$importance";;
        2)      return 0;;
        *)      return 0;;
    esac
}

cnt_dir() {
    local keep_cnt
    clear
    keep_cnt="$(find . -maxdepth 1 -type f | wc -l)"
    printf "%s %'d\n\n" "The total directory file count is (non-recursive):" "$keep_cnt"
}

cnt_dirr() {
    local keep_cnt
    clear
    keep_cnt="$(find . -type f | wc -l)"
    printf "%s %'d\n\n" "The total directory file count is (recursive):" "$keep_cnt"
}


_test_compiler() (
    local compiler temp
    compiler=${2:-}
    [[ -n $compiler ]] || read -r -p "Enter the $1 binary to test: " compiler || return 1
    temp=$(mktemp -d -- /tmp/compiler-test.XXXXXXXX) || return 1
    trap 'rm -rf -- "$temp"' EXIT
    "$compiler" -v -x c -o "$temp/hello" - <<'EOF'
#include <stdio.h>
int main(void) { puts("Hello World!"); return 0; }
EOF
)

test_gcc() { _test_compiler GCC "$@"; }
test_clang() { _test_compiler Clang "$@"; }

rm_deb() {
    local fname
    clear

    if [ -n "$1" ]; then
        sudo dpkg -r "$(dpkg -f "$1" Package)"
    else
        read -p 'Please enter the Debian file name: ' fname
        clear
        sudo dpkg -r "$(dpkg -f "$fname" Package)"
    fi
}


tkapt() {
    local i
    local -a list=()
    clear

    list=(apt apt apt apt apt apt apt-get aptitude dpkg)

    for i in "${list[@]}"
    do
        sudo killall -9 "$i" 2>/dev/null
    done
}

gc() {
    local url
    clear

    if [ -n "$1" ]; then
        nohup google-chrome "$1" 2>/dev/null >/dev/null
    else
        read -p 'Enter a URL: ' url
        nohup google-chrome "$url" 2>/dev/null >/dev/null
    fi
}


nh() {
    clear
    nohup "$1" &>/dev/null &
    cl
}

nhs() {
    clear
    nohup sudo "$1" &>/dev/null &
    cl
}

nhe() {
    clear
    nohup "$1" &>/dev/null &
    exit
    exit
}

nhse() {
    clear
    nohup sudo "$1" &>/dev/null &
    exit
    exit
}


nopen() {
    clear
    nohup nautilus -w "$1" &>/dev/null &
    exit
}

tkan() {
    local parent_dir
    parent_dir="$PWD"
    killall -9 nautilus
    sleep 1
    nohup nautilus -w "$parent_dir" &>/dev/null &
    exit
}


up_icon() {
    local i
    local -a pkgs=()
    clear

    pkgs=(gtk-update-icon-cache hicolor-icon-theme)

    for i in "${pkgs[@]}"
    do
        if ! sudo dpkg -l "$i"; then
            sudo apt -y install "$i"
            clear
        fi
    done

    sudo gtk-update-icon-cache -f /usr/share/icons/hicolor
}


adl() {
    local isWSL name url user_agent
    clear

    isWSL="$(echo "$(uname -a)" | grep -o 'WSL2')"
    if [ -n "$isWSL" ]; then
        setalloc=prealloc
    else
        setalloc=falloc
    fi

    if [ -z "$1" ]; then
        read -p 'Enter the file name (w/o extension): ' name
        read -p 'Enter download URL: ' url
        clear
    else
        name="$1"
        url="$2"
    fi

    user_agent=$(chrome_user_agent) || return 1
    aria2c \
        --console-log-level=notice \
        --user-agent="$user_agent" \
        -x32 \
        -j5 \
        --split=32 \
        --allow-overwrite=true \
        --allow-piece-length-change=true \
        --always-resume=true \
        --async-dns=false \
        --auto-file-renaming=false \
        --min-split-size=8M \
        --disk-cache=64M \
        --file-allocation=$setalloc \
        --no-file-allocation-limit=8M \
        --continue=true \
        --out="$name" \
        "$url"

    if [ "$?" -eq '0' ]; then
        google_speech 'Download completed.' 2>/dev/null
    else
        google_speech 'Download failed.' 2>/dev/null
    fi

    find . -type f -iname "*:Zone.Identifier" -delete 2>/dev/null
    clear; ls -1AvhFhFv --color --group-directories-first
}

adlm() {
    local name url user_agent
    clear

    if [ -z "$1" ]; then
        read -p 'Enter the video name (w/o extension): ' name
        read -p 'Enter download URL: ' url
        clear
    else
        name="$1"
        url="$2"
    fi

    user_agent=$(chrome_user_agent) || return 1
    aria2c \
        --console-log-level=notice \
        --user-agent="$user_agent" \
        -x32 \
        -j5 \
        --split=32 \
        --allow-overwrite=true \
        --allow-piece-length-change=true \
        --always-resume=true \
        --async-dns=false \
        --auto-file-renaming=false \
        --min-split-size=8M \
        --disk-cache=64M \
        --file-allocation=prealloc \
        --no-file-allocation-limit=8M \
        --continue=true \
        --out="$name"'.mp4' \
        "$url"

    if [ "$?" -eq '0' ]; then
        google_speech 'Download completed.' 2>/dev/null
    else
        google_speech 'Download failed.' 2>/dev/null
    fi

    find . -type f -iname "*:Zone.Identifier" -delete 2>/dev/null
    clear; ls -1AvhFhFv --color --group-directories-first
}


big_files() {
    local cnt
    clear

    if [ -n "$1" ]; then
        cnt="$1"
    else
        read -p 'Enter how many files to list in the results: ' cnt
        clear
    fi

    printf "%s\n\n" "$cnt largest files"
    sudo find "$PWD" -type f -exec du -Sh {} + | sort -hr | head -"$cnt"
    echo
    printf "%s\n\n" "$cnt largest folders"
    sudo du -Bm "$PWD" 2>/dev/null | sort -hr | head -"$cnt"
}

big_vids() {
    local cnt
    clear

    if [ -n "$1" ]; then
        cnt="$1"
    else
        read -p 'Enter the max number of results: ' cnt
        clear
    fi

    printf "%s\n\n" "Listing the $cnt largest videos"
    sudo find "$PWD" -type f \( -iname '*.mkv' -o -iname '*.mp4' \) -exec du -Sh {} + | grep -Ev '\(x265\)' | sort -hr | head -n"$cnt"
}

big_img() { clear; sudo find . -size +10M -type f -name '*.jpg' 2>/dev/null; }

jpgsize() {
    local random_dir size
    clear

    random_dir="$(mktemp -d)"
    read -p 'Enter the image size (units in MB): ' size
    find . -size +"$size"M -type f -iname "*.jpg" > "$random_dir/img-sizes.txt"
    sed -i "s/^..//g" "$random_dir/img-sizes.txt"
    sed -i "s|^|$PWD\/|g" "$random_dir/img-sizes.txt"
    clear
    nohup gted "$random_dir/img-sizes.txt" &>/dev/null &
}


fsed() {
    local otext rtext
    clear

    printf "%s\n\n" 'This command is for sed to act ONLY on files'

    if [ -z "$1" ]; then
        read -p 'Enter the original text: ' otext
        read -p 'Enter the replacement text: ' rtext
        clear
    else
        otext="$1"
        rtext="$2"
    fi

    find . -maxdepth 1 -type f -exec sed -i "s/$otext/$rtext/g" -- {} +
}


cmf() {
    local rel_sdir
    if ! dpkg-query -W -f='${Status}' cmake-curses-gui 2>/dev/null | grep -q 'ok installed'; then
        sudo apt -y install cmake-curses-gui
    fi
    clear

    if [ -z "$1" ]; then
        read -p 'Enter the relative source directory: ' rel_sdir
    else
        rel_sdir="$1"
    fi

    cmake $rel_sdir -B build -G Ninja -Wno-dev
    ccmake $rel_sdir
}


jpgs() {
    find "$PWD" -type f -iname '*.jpg' -exec identify -format '%i: %wx%h\n' '{}' + | sort -h
}


cntf() {
    local folder_cnt
    clear
    folder_cnt="$(ls -1 | wc -l)"
    printf "%s\n" "There are $folder_cnt files in this folder"
}

zipr() {
    clear
    sudo find . -type f -iname '*.zip' -exec sh -c 'unzip -o -d "$0%.*" "$0"' '{}' \;
    sudo find . -type f -iname '*.zip' -exec trash-put '{}' \;
}


ffp() {
    find "$PWD" -type f -iname '*.jpg' -exec identify -format '%wx%h %i\n' '{}' + > 00-pic-sizes.txt
}


rsr() {
    local destination modified_source source 
    clear


    printf "%s\n%s\n%s\n%s\n\n"                                                                    \
        'This rsync command will recursively copy the source folder to the chosen destination.'    \
        'The original files will still be located in the source folder.'                           \
        'If you want to move the files (which deletes the originals then use the function "rsrd".' \
        'Please enter the full paths of the source and destination directories.'

    printf '\n\n'
    read -r -p 'Enter the source path: ' source
    read -p 'Enter the destination path: ' destination
    modified_source="$(echo "$source" | sed 's:/[^/]*$::')"'/./'"$(echo "$source" | sed 's:.*/::')"
    clear

    rsync -aqvR --acls --perms --mkpath --info=progress2 "$modified_source" "$destination"
}

rsrd() {
    local destination modified_source source 
    clear


    printf "%s\n%s\n%s\n%s\n\n"                                                                    \
        'This rsync command will recursively copy the source folder to the chosen destination.'    \
        'The original files will be DELETED after they have been copied to the destination.'       \
        'If you want to move the files (which deletes the originals then use the function "rsrd".' \
        'Please enter the full paths of the source and destination directories.'

    printf '\n\n'
    read -r -p 'Enter the source path: ' source
    read -p 'Enter the destination path: ' destination
    modified_source="$(echo "$source" | sed 's:/[^/]*$::')"'/./'"$(echo "$source" | sed 's:.*/::')"
    clear

    rsync -aqvR --acls --perms --mkpath --remove-source-files "$modified_source" "$destination"
}


sc() {
    local f fname input_char line space
    clear

    if (( $# == 0 )); then
        read -r -p 'Input the file path to check: ' fname || return 1
        set -- "$fname"
        clear
    fi

    for f in "$@"
    do
        box_out_banner()
        {
            input_char=$(echo "${@}" | wc -c)
            line=$(for i in $(seq 0 $input_char); do printf "-"; done)
            tput bold
            line="$(tput setaf 3)$line"
            space=$line//-/ 
            echo " $line"
            printf '|' ; echo -n "$space" ; printf "%s\n" '|';
            printf '| ' ;tput setaf 4; echo -n "${@}"; tput setaf 3 ; printf "%s\n" ' |';
            printf '|' ; echo -n "$space" ; printf "%s\n" '|';
            echo " $line"
            tput sgr 0
        }
        box_out_banner "Parsing: $f"
        shellcheck --color=always -x --severity=warning --source-path="$HOME:$HOME/tmp:/etc:/usr/local/lib64:/usr/local/lib:/usr/local64:/usr/lib:/lib64:/lib:/lib32" "$f"
        echo
    done
}



ct() {
    local pipe_this
    clear

    if (( $# == 0 )); then
        clear
        printf "%s\n\n%s\n%s\n\n"               \
            "The command syntax is shown below" \
            "cc INPUT"                          \
            'Example: cc $PWD'
        return 1
    else
        pipe_this="$*"
    fi

    printf '%s' "$pipe_this" | xclip -i -sel clip
    clear
}


cfp() {
    clear

    if (( $# == 0 )); then
        clear
        printf "%s\n\n%s\n%s\n\n"               \
            "The command syntax is shown below" \
            "cc INPUT"                          \
            'Example: cc $PWD'
        return 1
    fi

    realpath -- "$@" | xclip -i -rmlastnl -sel clip
    clear
}


cfc() {
    clear

    if [ -z "$1" ]; then
        clear
        printf "%s\n\n%s\n%s\n\n"               \
            "The command syntax is shown below" \
            "cc INPUT"                          \
            'Example: cc $PWD'
        return 1
    else
        cat "$1" | xclip -i -rmlastnl -sel clip
    fi
}


list_pc_path() {
    clear
    pkg-config --variable pc_path pkg-config | tr ':' '\n'
}


show_rpath() {
    local find_rpath
    clear

    if [ -z "$1" ]; then
        read -p 'Enter the full path to the binary/program: ' find_rpath
    else
        find_rpath="$1"
    fi

    clear
    sudo chrpath -l "$(type -p $find_rpath)"
}


pipup() {
    local pkg outdated
    outdated=$(pip list --user --outdated --format=columns) || return 1
    while read -r pkg _; do
        [[ -n $pkg ]] || continue
        pip install --upgrade --user "$pkg" || return 1
    done < <(sed '1,2d' <<< "$outdated")
}


add_brackets() {
    local choice fname
    clear

    if [ -z "$1" ]; then
        read -p 'Please enter the file path: ' fname
    else
        fname="$1"
    fi

    sed -e 's/\(\$\)\([A-Za-z0-9\_]*\)/\1{\2}/g' "$fname"

    printf "%s\n\n%s\n%s\n\n"                          \
        'Do you want to permanently change this file?' \
        '[1] Yes'                                      \
        '[2] Exit'
    read -p 'Your choices are ( 1 or 2): ' choice
    clear

    case "$choice" in
        1)
                sed -i 's/\(\$\)\([A-Za-z0-9\_]*\)/\1{\2}/g' "$fname"
                clear
                cat < "$fname"
                printf "%s\n\n" 'The new file is show above!'
                ;;
        2)      exit 0;;
        *)
                unset choice
                bvar "$fname"
                ;;
    esac
}


bvar() {
    local choice fname expression
    fname=${1:-}
    [[ -n $fname ]] || read -r -p 'File path: ' fname || return 1
    [[ -f $fname && ! -L $fname ]] || return 1
    expression='s/[$]([a-zA-Z_][a-zA-Z0-9_]*)/$\{\1\}/g'
    sed -E "$expression" -- "$fname" || return 1
    read -r -p 'Apply these changes? [1] Yes [2] Exit: ' choice || return 1
    if [[ $choice == 1 ]]; then
        sed -Ei "$expression" -- "$fname"
    fi
}

