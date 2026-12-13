#!/usr/bin/env bash

# Frees disk space in a Miniconda install by storing each identical file once.
# Byte-identical files of 64K or more across base, pkgs and every environment
# become hard links to one copy. Package upgrades install fresh unshared copies,
# so run it again after a round of upgrades.
# Script version: 1.0
# Last update: 12-13-26

VERSION="1.0"
PROG="${0##*/}"
readonly VERSION PROG

usage() {
    cat <<EOF
$PROG $VERSION

Usage: $PROG [-n] [miniconda_dir]

Stores each identical file of 64K or more under a Miniconda install once and
replaces the other copies with hard links. Without a directory it uses
~/miniconda3.

  -n  report what would be saved without changing anything
  -h  show this help
EOF
}

dry_run=false
while getopts ":nh" option; do
    case $option in
        n) dry_run=true ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND - 1))

root=${1:-$HOME/miniconda3}
if [[ ! -d $root/conda-meta ]]; then
    printf '%s is not a Conda install (it has no conda-meta folder).\n' "$root" >&2
    exit 2
fi
if ! command -v hardlink >/dev/null; then
    printf 'The hardlink command (util-linux) is not installed.\n' >&2
    exit 2
fi

# conda rewrites conda-meta records and its index cache in place, so a shared
# copy of one would change in every environment at once.
options=(-t -s 64K -x '/conda-meta/' -x '/pkgs/cache/')

if [[ $dry_run == true ]]; then
    hardlink -n "${options[@]}" "$root"
    exit
fi

# hardlink needs the tree to stay unchanged while it runs.
busy=$(pgrep -af 'conda_env_updater|pip3? (install|uninstall)|(conda|mamba) (create|install|update|upgrade|remove)|uv pip')
if [[ -n $busy ]]; then
    printf 'Not running: these are installing into the environments right now:\n%s\n' "$busy" >&2
    exit 1
fi
changing=$(find "$root" -newermt '-2 minutes' -type f -print -quit 2>/dev/null)
if [[ -n $changing ]]; then
    printf 'Not running: files under %s changed in the last two minutes (%s).\n' "$root" "$changing" >&2
    exit 1
fi

echo "Free space before:"
df -h "$root" | tail -n 1
hardlink "${options[@]}" "$root"
status=$?
echo "Free space after:"
df -h "$root" | tail -n 1
exit "$status"
