#!/usr/bin/env bash
set -euo pipefail
umask 077

UA=$(curl -qfsS -m 2 'https://raw.githubusercontent.com/slyfox1186/script-repo/refs/heads/main/Bash/misc/user-agent-lookup.sh' | bash)

if [[ "$EUID" -eq 0 ]]; then
    echo "Error: Do not run this script as root or with sudo."
    exit 1
fi

if [[ -n "$UA" ]]; then
    user_agent="$UA"
else
    echo "The script failed to acquire the required browser user-agent."
fi

DIR="${HOME:?}/.aria2"
file="$DIR/aria2.conf"

echo "Setting up aria2 configuration..."

mkdir -p -- "$DIR"
for path in "$file" "$DIR/dht.dat" "$DIR/cookies.txt"; do
    if [[ -L $path || ( -e $path && ! -f $path ) ]]; then
        printf 'Refusing to replace %s\n' "$path" >&2
        exit 1
    fi
done
for path in "$DIR/dht.dat" "$DIR/cookies.txt"; do
    [[ -e $path ]] || touch -- "$path"
done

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
tmp=$(mktemp -- "$DIR/.aria2.conf.XXXXXX")
trap 'rm -f -- "$tmp"' EXIT
cat > "$tmp" <<EOF
allow-overwrite=true
allow-piece-length-change=true
always-resume=true
auto-file-renaming=true
auto-save-interval=0
bt-tracker=${tracker_list%,}
console-log-level=warn
content-disposition-default-utf8=true
continue=true
dht-entry-point=dht.transmissionbt.com:6881
dht-file-path=$DIR/dht.dat
dht-listen-port=50101-50109
dir=.
disk-cache=256M
enable-dht6=false
enable-dht=true
enable-peer-exchange=true
enable-rpc=false
file-allocation=falloc
listen-port=50101-50109
load-cookies=$DIR/cookies.txt
max-concurrent-downloads=10
max-connection-per-server=16
max-download-limit=0
max-overall-download-limit=0
min-split-size=64M
quiet=false
save-cookies=$DIR/cookies.txt
seed-ratio=0
seed-time=0
split=32
user-agent=$user_agent
EOF

if ! cmp -s -- "$tmp" "$file"; then
    mv -T --backup=numbered -- "$tmp" "$file"
fi

echo "Done! Configuration saved to '$file'"
