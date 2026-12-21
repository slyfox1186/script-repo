#!/usr/bin/env bash
set -eu

if (( $# != 2 )); then
    printf 'Expected a run directory and a name.\n' >&2
    exit 1
fi
run_dir=$(realpath -e -- "${1:?Supply the private run directory}")
name=${2:?Supply a short run name}
[[ -d $run_dir && $name =~ ^[a-zA-Z0-9_-]+$ ]] || {
    printf 'Expected a directory and a name containing only letters, digits, underscores or hyphens.\n' >&2
    exit 1
}

rm -f -- "$run_dir/call.pid"
watch_script=$(mktemp "/tmp/watch-$name-XXXXXXXX.sh")
{
    printf '#!/usr/bin/env bash\npid_file=%q\nlog=%q\n' "$run_dir/call.pid" "$run_dir/diagnostics.log"
    cat <<'WATCH'
until [[ -s $pid_file ]]; do sleep 1; done
exec tail -n +1 -F --pid="$(<"$pid_file")" -- "$log"
WATCH
} > "$watch_script"
chmod 700 "$watch_script"

# Never write to the clipboard: on GNOME, wl-copy waits for window focus and
# can land minutes later, overwriting whatever Jeff copied himself.
printf 'bash %s\n' "$watch_script"
