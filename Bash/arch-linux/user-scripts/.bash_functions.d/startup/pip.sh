#!/usr/bin/env bash

# This is what connects an ordinary pip install to ~/.local/bin/pip-aria2.
# Without it, pip bypasses parallel downloads and the shared, hash-checked cache.
# Other pip commands and hosts without the helper use the active environment's pip.
pip() {
    if [[ "${1-}" == "install" && -x "$HOME/.local/bin/pip-aria2" ]]; then
        "$HOME/.local/bin/pip-aria2" "$@"
    else
        command pip "$@"
    fi
}
