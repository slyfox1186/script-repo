#!/usr/bin/env bash
#
# 05-package-management.sh
#
# Installs, updates, searches, repairs and lists system packages: pacman on
# Arch (JDESKTOP), apt on Ubuntu (JSERVERPC).
#

if [[ -f /etc/arch-release ]]; then

# ==============================================================================
# INSTALL AND UPDATE (pacman)
# ==============================================================================

# Helper: print the installed package whose Provides list contains $1, or
# nothing.
# $2 is a pre-fetched `pacman -Qi` snapshot (avoids reparsing per call).
_install_find_provider() {
    local target db
    target=$1
    db=$2
    awk -v t="$target" '
        /^Name[[:space:]]*:/ { name=$NF; next }
        /^Provides[[:space:]]*:/ {
            line = $0
            sub(/^Provides[[:space:]]*:[[:space:]]*/, "", line)
            if (line == "None") next
            n = split(line, a, /[[:space:]]+/)
            for (i = 1; i <= n; i++) {
                p = a[i]
                sub(/=.*/, "", p)   # strip =version constraint
                if (p == t) { print name; exit }
            }
        }
    ' <<< "$db"
}

# Smart package install.
# Behavior:
#   1. If pkg is installed under that exact name -> sudo pacman -S (updates if
#      newer is available)
#   2. If pkg is provided by another installed package -> skip with notice;
#      and if the provider ends in -git, rebuild it from upstream HEAD via yay
#   3. Otherwise -> sudo pacman -S to install fresh
# This avoids the conflict error when installing names already provided by an
# AUR variant (e.g. `install imagemagick` when imagemagick-essentials-git is
# installed).
# sudo runs the coreutils install binary, never this function.
# shellcheck disable=SC2032
install() {
    # Preserve the package shortcut for bare package names only.
    local arg
    for arg in "$@"; do
        if [[ $arg == -* || $arg == */* ]]; then
            command install "$@"
            return
        fi
    done
    clear
    if (( $# == 0 )); then
        printf 'Usage: install <package> [package...]\n' >&2
        return 1
    fi

    # Snapshot the installed-package DB once so we can scan it cheaply per
    # target
    local installed_db
    installed_db=$(LC_ALL=C pacman -Qi 2>/dev/null) || {
        printf 'install: could not read pacman database\n' >&2
        return 1
    }

    local pkg provider
    local -a pacman_pkgs=() rebuild_pkgs=() notes=()

    for pkg in "$@"; do
        # Exact-name match. `pacman -Qq foo` also succeeds when foo is only
        # provided (not installed under that name), so grep for an exact line.
        if pacman -Qq -- "$pkg" 2>/dev/null | grep -Fxq -- "$pkg"; then
            pacman_pkgs+=("$pkg")
            continue
        fi

        provider=$(_install_find_provider "$pkg" "$installed_db")
        if [[ -n $provider ]]; then
            notes+=("'$pkg' already provided by '$provider'")
            [[ $provider == *-git ]] && rebuild_pkgs+=("$provider")
            continue
        fi

        pacman_pkgs+=("$pkg")
    done

    (( ${#notes[@]} )) && printf '%s\n' "${notes[@]}"

    local rc
    rc=0
    if (( ${#pacman_pkgs[@]} )); then
        sudo pacman -S --noconfirm -- "${pacman_pkgs[@]}" || rc=$?
    fi
    if (( ${#rebuild_pkgs[@]} )); then
        if command -v yay &>/dev/null; then
            printf 'Rebuilding AUR -git providers from upstream HEAD: %s\n' \
                "${rebuild_pkgs[*]}"
            yay -S --rebuild --noconfirm -- "${rebuild_pkgs[@]}" || rc=$?
        else
            printf 'install: yay not found, skipping rebuild of: %s\n' \
                "${rebuild_pkgs[*]}" >&2
            rc=1
        fi
    fi
    return $rc
}

# Full system upgrade. The script repairs the usual reasons pacman stops
# (dropped packages in a conflict, stale lock, keyring, bad downloads, mirrors,
# stray files, full cache) and explains anything it cannot fix safely.
# Every run ends with the installed kernels, even when the upgrade fails.
update() {
    local status
    status=0

    clear
    sudo /usr/local/sbin/pacman-auto-upgrade.sh "$@" || status=$?

    printf '\nInstalled Linux kernels:\n'
    # Only a kernel package owns a vmlinuz, so headers and firmware stay out.
    LC_ALL=C pacman -Qo /usr/lib/modules/*/vmlinuz 2>/dev/null |
        awk '{ printf "  %-12s %s\n", $(NF-1), $NF }'
    return "$status"
}

# Guides the user in safely resolving a locked pacman process.
pacman_unlock_guide() {
    echo "Checking for processes holding pacman lock..."
    if [[ -f /var/lib/pacman/db.lck ]]; then
        echo -e "\nFound pacman lock file: /var/lib/pacman/db.lck"
        echo "Checking if pacman is running..."
        if pgrep -x pacman &>/dev/null; then
            echo "pacman is currently running (PID: $(pgrep -x pacman))."
            echo -e "\nRecommended Steps:"
            echo "1. Wait for the current pacman operation to finish."
            echo "2. If it's stuck, try: 'sudo kill \$(pgrep -x pacman)'"
            echo "3. As a LAST RESORT: 'sudo kill -9 \$(pgrep -x pacman)'"
        else
            echo "No running pacman process found. The lock file may be stale."
            echo "You can safely remove it: 'sudo rm /var/lib/pacman/db.lck'"
        fi
    else
        echo "No pacman lock file found. Package manager is not locked."
    fi
}


# ==============================================================================
# SEARCH
# ==============================================================================

list() {
    local param
    if [[ -z "$1" ]]; then
        read -rp "Enter the string to search: " param
    else
        param="$1"
    fi
    clear
    pacman -Ss "$param" 2>/dev/null | grep -v '^\s' | awk '{print $1}' |
        sort -fuV
}

listd() {
    local param
    if [[ -z "$1" ]]; then
        read -rp "Enter the string to search: " param
    else
        param="$1"
    fi
    clear
    pacman -Ss "(${param}-dev|${param}-devel)" 2>/dev/null | grep -v '^\s' |
        awk '{print $1}' | sort -fuV
}

else

# ==============================================================================
# INSTALL AND UPDATE (apt)
# ==============================================================================

# Update OS, then confirm the upgrade did not leave the box in a state that only
# breaks at the next boot. apt exits 0 for both failures that `health` guards.
update() {
    local status
    status=0

    clear

    if ! sudo apt update; then
        status=1
        echo
        echo -e "${YELLOW}Note: 'apt update' reported an error above (usually one unreachable repo).${NC}"
        echo -e "${YELLOW}Package lists may be stale, so a new version could be missed.${NC}"
        echo -e "${YELLOW}Upgrading anyway from the lists already on disk.${NC}"
        echo
    fi
    if sudo apt -y full-upgrade; then
        sudo apt -y autoremove
    else
        status=$?
    fi
    echo
    showlist || status=1
    echo
    health || status=1
    return "$status"
}


# ==============================================================================
# SEARCH
# ==============================================================================

list() {
    local param
    if [[ -z "$1" ]]; then
        read -r -p "Enter the string to search: " param
    else
        param="$1"
    fi
    clear
    apt list -- "*$param*" 2>/dev/null | awk -F'/' '{print $1}' |
        grep -Eiv '\-dev|Listing' | sort -fuV
}

listd() {
    local param
    if [[ -z "$1" ]]; then
        read -r -p "Enter the string to search: " param
    else
        param="$1"
    fi
    clear
    apt list -- "*$param*-dev*" 2>/dev/null | awk -F'/' '{print $1}' | sort -fuV
}


# ==============================================================================
# REPAIR
# ==============================================================================

# Fix broken APT packages
fix() {
    local retry_configuration
    retry_configuration=false

    # Missing dependencies can prevent configuration until APT repairs them.
    if ! sudo dpkg --configure -a; then
        retry_configuration=true
        printf 'Package configuration failed; attempting dependency repair.\n' \
            >&2
    fi
    sudo apt --fix-broken -y install || return
    if [[ "$retry_configuration" == true ]]; then
        sudo dpkg --configure -a || return
    fi
}

# Usage: fix_key NAME.gpg URL
# Installs a repository signing key as /etc/apt/keyrings/NAME.gpg. Reference it
# from that repository's entry with signed-by, so APT trusts the key for that
# repository only.
fix_key() {
    local file url downloaded key
    file="${1-}"
    url="${2-}"

    if (($# == 0)); then
        read -r -p "Enter the key file name (ending in .gpg): " file || return 1
        read -r -p "Enter the gpg key url: " url || return 1
        echo
    fi
    if [[ ! "$file" =~ ^[A-Za-z0-9._-]+\.gpg$ ]]; then
        printf 'The key file name must be a plain name ending in .gpg: %s\n' \
            "$file" >&2
        return 1
    fi
    if [[ ! "$url" =~ ^https:// ]]; then
        printf 'The key URL must start with https://: %s\n' \
            "$url" >&2
        return 1
    fi

    [[ -n ${USER_AGENT:-} ]] || { echo "USER_AGENT is unset." >&2; return 1; }
    downloaded=$(mktemp) || return
    key=$(mktemp) || { rm -f -- "$downloaded"; return 1; }
    if ! curl -qfsSL --proto "=https" --proto-redir "=https" --user-agent "$USER_AGENT" -o "$downloaded" -- "$url" || [[ ! -s "$downloaded" ]]; then
        printf 'The key download failed or was empty: %s\n' "$url" >&2
        rm -f -- "$downloaded" "$key"
        return 1
    fi
    if grep -q -- '-----BEGIN PGP PUBLIC KEY BLOCK-----' "$downloaded"; then
        gpg --dearmor < "$downloaded" > "$key"
    else
        cp -- "$downloaded" "$key"
    fi || { rm -f -- "$downloaded" "$key"; return 1; }
    if ! gpg --show-keys -- "$key" > /dev/null 2>&1; then
        printf 'The download is not a valid OpenPGP key: %s\n' "$url" >&2
        rm -f -- "$downloaded" "$key"
        return 1
    fi
    # shellcheck disable=SC2033 # sudo runs the coreutils install binary.
    if ! sudo install -D -m 644 -o root -g root -- "$key" \
        "/etc/apt/keyrings/$file"; then
        rm -f -- "$downloaded" "$key"
        return 1
    fi
    rm -f -- "$downloaded" "$key"
    printf 'Installed /etc/apt/keyrings/%s\n' "$file"
    printf 'Add signed-by=/etc/apt/keyrings/%s to the matching repository entry.\n' "$file"
}

# Shows which processes hold the APT and dpkg locks and offers to stop the APT
# front ends.
# dpkg itself is never signalled: interrupting it mid-write leaves packages
# half-installed.
tkapt() {
    local pid
    local -a dpkg_pids=() frontends=() holders=() others=() locks=()
    locks=(/var/lib/dpkg/lock-frontend /var/lib/dpkg/lock
        /var/lib/apt/lists/lock /var/cache/apt/archives/lock)

    mapfile -t holders < <(sudo fuser -- "${locks[@]}" 2>/dev/null |
        tr -s ' ' '\n' | grep -E '^[0-9]+$' | sort -un)
    if ((${#holders[@]} == 0)); then
        printf 'No process holds the APT or dpkg locks.\n'
        return 0
    fi

    for pid in "${holders[@]}"; do
        case "$(ps -o comm= -p "$pid")" in
            dpkg*) dpkg_pids+=("$pid") ;;
            apt|apt-get|aptitude|unattended-upgr*|packagekitd) \
                frontends+=("$pid") ;;
            *) others+=("$pid") ;;
        esac
    done

    if ((${#dpkg_pids[@]})); then
        printf 'dpkg is running and must be left to finish:\n'
        ps -o pid=,user=,args= -p "$(IFS=,; printf '%s' "${dpkg_pids[*]}")"
    fi
    if ((${#others[@]})); then
        printf 'Other lock holders, left untouched:\n'
        ps -o pid=,user=,args= -p "$(IFS=,; printf '%s' "${others[*]}")"
    fi
    if ((${#frontends[@]})); then
        printf 'APT front ends holding the locks:\n'
        _terminate_pids --sudo "${frontends[@]}" || return
        printf "Run 'fix' to finish any interrupted package configuration.\n"
    fi
    ((${#dpkg_pids[@]} == 0))
}


# ==============================================================================
# DOWNLOAD PACKAGES
# ==============================================================================

# Use dpkg to search for all apt packages by passing a name to the function
dl() {
    local input
    input="$1"

    if [[ -z "$input" ]]; then
        read -r -p "Enter the string to search: " input
    fi

    echo "Searching installed packages for: $input"
    dpkg -l | grep "$input"
}

dL() {
    local input
    input="$1"

    if [[ -z "$input" ]]; then
        read -r -p "Enter the string to search: " input
    fi

    echo "Searching installed packages for: $input"
    dpkg -L "$input"
}

# Usage: dl_apt PACKAGE
# Downloads PACKAGE and its complete dependency closure into ./PACKAGE-debs,
# for installing on a machine without network access. Resolving against an
# empty dpkg status makes APT include dependencies that are already installed
# here.
dl_apt() (
    local package work target
    local -a packages=()
    package=${1-}
    if [[ ! $package =~ ^[a-z0-9][a-z0-9+.-]*(:[a-z0-9-]+)?$ ]]; then
        printf 'Usage: dl_apt PACKAGE\n' >&2
        return 2
    fi
    [[ -n ${USER_AGENT:-} ]] || { echo "USER_AGENT is unset." >&2; return 1; }
    work=$(mktemp -d) || return
    trap 'rm -rf -- "$work"' EXIT
    mkdir -p "$work/archives/partial" || return
    : > "$work/status" || return
    apt -o Dir::State::status="$work/status" \
        -o Dir::Cache::archives="$work/archives/" \
        -o Dir::Cache::pkgcache="" -o Dir::Cache::srcpkgcache="" \
        -o Acquire::http::User-Agent="$USER_AGENT" \
        -o Acquire::https::User-Agent="$USER_AGENT" \
        --download-only -y install -- "$package" || return
    shopt -s nullglob
    packages=("$work"/archives/*.deb)
    if (( ${#packages[@]} == 0 )); then
        printf 'APT found nothing to download for: %s\n' "$package" >&2
        return 1
    fi
    target="$PWD/$package-debs"
    [[ ! -L $target ]] || return 1
    mkdir -p -- "$target" || return
    mv -t "$target" -- "${packages[@]}" || return
    printf '%d package files saved in %s\n' "${#packages[@]}" "$target"
)

rm_deb() {
    local fname package
    fname=${1-}
    if [[ -z $fname ]]; then
        read -r -p "Please enter the Debian FILE name: " fname || return 1
    fi
    package=$(dpkg -f -- "$fname" Package) || return
    [[ -n $package ]] || return 1
    sudo dpkg -r -- "$package"
}


# ==============================================================================
# INVENTORY
# ==============================================================================

# Post-upgrade sanity check. Safe to run on its own at any time. Catches:
#   - new kernels that get installed but never actually booted
#   - an NVIDIA userspace upgrade that leaves no matching kernel module behind,
#     which kills the GPU at the next boot without apt reporting anything
health() {
    local running newest rc
    local -a kernels=()
    rc=0
    running=$(uname -r)

    # A glob lists kernel directories without depending on `ls` formatting. It
    # matches version directories only: linux-modules-nvidia-* also installs
    # /lib/modules/kernel.
    kernels=(/lib/modules/[0-9]*/)
    kernels=("${kernels[@]%/}")
    kernels=("${kernels[@]##*/}")
    if [[ ${kernels[0]} == "[0-9]*" ]]; then
        newest=$running
    else
        newest=$(printf '%s\n' "${kernels[@]}" | sort -V | tail -n1)
    fi

    if ! command dpkg -s linux-generic &>/dev/null; then
        echo -e "${RED}Kernel: linux-generic is not installed - no new kernels will arrive.${NC}"
        echo "  Fix: sudo apt -y install linux-generic"
        rc=1
    elif [[ $running != "$newest" ]]; then
        echo -e "${YELLOW}Kernel: running $running but $newest is installed. Reboot to use it.${NC}"
        rc=1
    fi

    if command grep -qs 0x10de /sys/bus/pci/devices/*/vendor; then
        # DKMS builds land in updates/dkms; Ubuntu's prebuilt signed modules
        # live under kernel/.
        if [[ -z $(find "/lib/modules/$newest" -name 'nvidia.ko*' \
            -print -quit 2>/dev/null) ]]; then
            echo -e "${RED}GPU: no NVIDIA kernel module built for $newest.${NC}"
            echo "  Fix: sudo apt -y install nvidia-driver-620-open linux-modules-nvidia-620-open-generic && sudo reboot"
            rc=1
        elif ! nvidia-smi &> /dev/null; then
            echo -e "${YELLOW}GPU: NVIDIA module built but not loaded. Reboot to activate it.${NC}"
            rc=1
        fi
    fi

    ((rc)) || echo -e "${GREEN}OK: running newest kernel ($running); nothing needs attention.${NC}"
    return $rc
}

showlist() {
    sudo apt list --upgradable
}

showpkgs() {
    mkdir -p -- "$HOME/tmp" || return
    dpkg --get-selections | grep -v deinstall > "$HOME/tmp/packages.list"
    gnome-text-editor "$HOME/tmp/packages.list"
}

list_pkgs() {
    dpkg-query -Wf '${Package;-40}${Priority}\n' | sort -b -k2,2 -k1,1
}

# Prints an add-apt-repository command for every enabled binary repository,
# read from both one-line .list files and deb822 .sources files.
list_ppa() {
    local comps file host ppa suite uri user

    {
        for file in /etc/apt/sources.list /etc/apt/sources.list.d/*.list; do
            [[ -f "$file" ]] || continue
            sed -nE 's/^[[:space:]]*deb[[:space:]]+(\[[^]]*\][[:space:]]+)?([^#]*[^#[:space:]]).*/\2/p' -- "$file"
        done
        for file in /etc/apt/sources.list.d/*.sources; do
            [[ -f "$file" ]] || continue
            awk 'BEGIN { RS = "" }
            {
                types = uris = suites = comps = ""
                enabled = 1
                gsub(/\n#[^\n]*/, "")
                gsub(/\n[ \t]+/, " ")
                count = split($0, lines, "\n")
                for (i = 1; i <= count; i++) {
                    line = lines[i]
                    if (line ~ /^[ \t#]/ || index(line, ":") == 0) continue
                    key = tolower(substr(line, 1, index(line, ":") - 1))
                    value = substr(line, index(line, ":") + 1)
                    gsub(/^[ \t]+|[ \t]+$/, "", value)
                    if (key == "types") types = value
                    else if (key == "uris") uris = value
                    else if (key == "suites") suites = value
                    else if (key == "components") comps = value
                    else if (key == "enabled" && tolower(value) == "no") enabled = 0
                }
                if (!enabled || types !~ /(^|[ \t])deb([ \t]|$)/) next
                uri_count = split(uris, uri_list, /[ \t]+/)
                suite_count = split(suites, suite_list, /[ \t]+/)
                for (i = 1; i <= uri_count; i++)
                    for (j = 1; j <= suite_count; j++)
                        print uri_list[i] " " suite_list[j] (comps == "" ? "" : " " comps)
            }' "$file"
        done
    } | while read -r uri suite comps; do
        IFS=/ read -r _ _ host user ppa _ <<< "$uri"
        if [[ "$host" == ppa.launchpad.net ||
            "$host" == ppa.launchpadcontent.net ]]; then
            printf 'sudo add-apt-repository ppa:%s/%s\n' "$user" "$ppa"
        else
            printf 'sudo add-apt-repository "deb %s %s%s"\n' \
                "$uri" "$suite" "${comps:+ $comps}"
        fi
    done
}

# Pipe all development packages names to file
save_apt_dev() {
    apt-cache search dev | grep '\-dev' | cut -d " " -f1 |
        sort > dev-packages.list
    gnome-text-editor dev-packages.list
}


# ==============================================================================
# NVIDIA
# ==============================================================================

cuda_purge() {
    local choice

    echo "Do you want to completely remove the cuda-sdk-toolkit?"
    echo "WARNING: Do not reboot your PC without reinstalling the nvidia-driver first!"
    echo "[1] Yes"
    echo "[2] Exit"
    echo
    read -r -p "Your choices are (1 or 2): " choice
    clear

    if [[ $choice == 1 ]]; then
        echo "Purging the CUDA-SDK-Toolkit from your PC"
        echo "================================================"
        echo
        sudo apt -y --purge remove "*cublas*" "cuda*" "nsight*"
        sudo apt -y autoremove
        sudo apt update
    else
        return 0
    fi
}

fi
