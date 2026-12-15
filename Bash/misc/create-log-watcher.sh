#!/usr/bin/env bash
set -eu

if (( $# > 3 )) || { (( $# == 3 )) && [[ $3 != --no-clipboard ]]; }; then
    printf 'Expected a run directory, a name and optionally --no-clipboard.\n' >&2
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

# A headless session needs the clipboard on the desktop running the terminal.
command_line="bash $watch_script"
if [[ ${3-} == --no-clipboard ]]; then
    printf '%s\n' "$command_line"
    exit 0
fi
desktop=()
if [[ $(hostname) == JSERVERPC ]]; then
    desktop=("$HOME/miniconda3/bin/python" "$HOME/tmp/transfer_to_jdesktop.py" run --)
fi
# Close stderr on the desktop so the clipboard owner cannot hold SSH open.
printf -v copy_command "exec wl-copy %q 2>/dev/null" "$command_line"
if ! "${desktop[@]}" bash -c "$copy_command" >/dev/null; then
    printf 'Clipboard copy failed. Copy the printed command manually.\n' >&2
fi
printf '%s\n' "$command_line"
