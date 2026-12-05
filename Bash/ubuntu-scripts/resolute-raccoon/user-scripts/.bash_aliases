# shellcheck shell=bash
for alias_module in "$HOME"/.bash_aliases.d/*.sh; do
    if [[ -f "$alias_module" && -r "$alias_module" ]]; then
        # shellcheck source=/dev/null
        source "$alias_module"
    fi
done
unset alias_module
