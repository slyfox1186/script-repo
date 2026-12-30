#!/usr/bin/env bash
set -euo pipefail
umask 077

if [[ "$EUID" -eq 0 ]]; then
    echo "Error: Do not run this script as root or with sudo." >&2
    exit 1
fi

# On Linux, prealloc uses fallocate where the filesystem supports it and fills the
# file normally where it does not; falloc aborts the download instead. On macOS,
# prealloc always writes the whole file with zeros, while falloc reserves the space
# at once. On Windows, falloc blocks all of aria2 unless it runs as administrator.
lookup_args=()
case "$(uname -s)" in
    Linux)
        os_name="Linux"
        file_allocation="prealloc"
        lookup_args=(--linux)
        ;;
    Darwin)
        os_name="macOS"
        file_allocation="falloc"
        ;;
    MINGW*|MSYS*|CYGWIN*)
        os_name="Windows"
        file_allocation="prealloc"
        ;;
    *)
        os_name="unrecognized, using aria2's default file allocation"
        file_allocation="prealloc"
        ;;
esac

# The ${array[@]+...} form is needed because Bash 3.2, which macOS ships, treats an
# empty array as unset under "set -u".
lookup_user_agent() {
    local script_text
    script_text=$(curl -qfsS -m 5 "$lookup_url") || return 1
    [[ $script_text == '#!/usr/bin/env bash'* ]] || return 1
    bash -c "$script_text" user-agent-lookup.sh ${lookup_args[@]+"${lookup_args[@]}"}
}

lookup_url="https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user-agent-lookup.sh"
user_agent="${USER_AGENT:-}"
if [[ -z $user_agent ]]; then
    user_agent=$(lookup_user_agent) || user_agent=""
fi
user_agent_line=""
if [[ -n $user_agent ]]; then
    user_agent_line="user-agent=$user_agent"
else
    echo "Warning: No browser user-agent found; aria2 will send its own." >&2
fi

DIR="${HOME:?}/.aria2"
file="$DIR/aria2.conf"

echo "Setting up aria2 configuration..."
echo "Operating system: $os_name"
echo "File allocation:  $file_allocation"

mkdir -p -- "$DIR"
for path in "$file" "$DIR/cookies.txt"; do
    if [[ -L $path || ( -e $path && ! -f $path ) ]]; then
        printf 'Refusing to replace %s\n' "$path" >&2
        exit 1
    fi
done
# aria2 logs an error on every start when the load-cookies file is missing.
[[ -e $DIR/cookies.txt ]] || touch -- "$DIR/cookies.txt"

trackers=(
    "udp://tracker.opentrackr.org:1337/announce"
    "udp://open.stealth.si:80/announce"
    "udp://tracker.torrent.eu.org:451/announce"
    "udp://open.demonii.com:1337/announce"
    "udp://open.tracker.cl:1337/announce"
    "udp://exodus.desync.com:6969/announce"
    "udp://tracker.qu.ax:6969/announce"
    "udp://tracker.theoks.net:6969/announce"
    "udp://tracker.startwork.cv:1337/announce"
    "udp://tracker.corpscorp.online:80/announce"
    "udp://tracker.bittor.pw:1337/announce"
    "http://tracker2.dler.org:80/announce"
    "http://tracker.dler.com:6969/announce"
    "http://tracker.dler.org:6969/announce"
    "udp://tracker-udp.gbitt.info:80/announce"
    "udp://explodie.org:6969/announce"
    "udp://tracker.t-rb.org:6969/announce"
    "udp://tracker.ixuexi.click:6969/announce"
    "udp://tracker.edkj.club:6969/announce"
    "https://tracker.aburaya.live:443/announce"
)

printf -v tracker_list '%s,' "${trackers[@]}"
tmp=$(mktemp "$DIR/.aria2.conf.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT
# \${HOME} stays literal because aria2 expands it itself, to a native path on Windows.
# There is no dir line because "." would mean "/" under --daemon.
cat > "$tmp" <<EOF
allow-overwrite=false
allow-piece-length-change=true
always-resume=true
auto-file-renaming=true
auto-save-interval=60
bt-tracker=${tracker_list%,}
console-log-level=warn
content-disposition-default-utf8=true
continue=true
dht-entry-point=dht.transmissionbt.com:6881
dht-file-path=\${HOME}/.aria2/dht.dat
dht-listen-port=50101-50109
disk-cache=256M
enable-dht6=false
enable-dht=true
enable-peer-exchange=true
enable-rpc=false
file-allocation=$file_allocation
listen-port=50101-50109
load-cookies=\${HOME}/.aria2/cookies.txt
max-concurrent-downloads=10
max-connection-per-server=16
max-download-limit=0
max-overall-download-limit=0
min-split-size=64M
quiet=false
save-cookies=\${HOME}/.aria2/cookies.txt
seed-ratio=0
seed-time=0
split=32
$user_agent_line
EOF

if ! cmp -s -- "$tmp" "$file"; then
    if [[ -e $file ]]; then
        backup="$file.$(date +%Y-%m-%d_%H%M%S).bak"
        cp -- "$file" "$backup"
        chmod 600 "$backup"
        echo "Previous configuration saved to '$backup'"
    fi
    mv -f -- "$tmp" "$file"
fi
# The aria2 manual recommends mode 600 because the file can hold passwords.
chmod 600 "$file"

echo "Done! Configuration saved to '$file'"
