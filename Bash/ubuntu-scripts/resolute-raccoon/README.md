# Resolute Raccoon Bash Configuration

Bash configuration for Ubuntu 26.04 LTS (Resolute Raccoon), copied from a working 26.04 machine.

Source: [slyfox1186/script-repo](https://github.com/slyfox1186/script-repo/tree/main/Bash/ubuntu-scripts/resolute-raccoon)

## Files

Everything is in `user-scripts/` and belongs in your home directory:

| File | Purpose |
| --- | --- |
| `.bashrc` | Loads the top-level `.bash_functions.d/*.sh` files directly and sets up the interactive shell |
| `.bash_aliases` | Loads the alias modules in filename order |
| `.bash_aliases.d/` | Aliases grouped by topic, including APT, Docker, navigation, and editors |
| `.bash_functions.d/` | Functions grouped by topic, `01-gui-apps.sh` to `14-utilities.sh` |
| `.bash_functions.d/startup/` | `pip.sh` uses `~/.local/bin/pip-aria2` for installs when executable. `reminders.sh` displays due entries from `~/.config/reminders.tsv`. |
| `.local/bin/pip-aria2` | Lets pip select packages, downloads them in parallel with aria2c and checks cached files against the SHA-256 hashes in pip’s report. Falls back to regular pip if acceleration fails. |
| `.bash_functions.d/claudecmd_progress.py` | Live progress display used by `claudecmd` |
| `.bash_profile`, `.profile`, `.bash_logout` | Login shell files |
| `.inputrc`, `.nanorc` | Readline and nano settings |

`.bash_functions.d/README.md` describes the function files, including `codexcmd` and `claudecmd`.

## Installation

This is a personal snapshot, so review the paths in each file before installing. Run these commands from this folder. The first block backs up every file the copy replaces and stops if anything fails:

```bash
(
    set -e
    backup=~/dotfiles-backup-$(date +%Y%m%d-%H%M%S)
    mkdir -m 700 "$backup"
    for name in .bashrc .bash_aliases .bash_aliases.d .bash_functions.d \
                .bash_profile .profile .bash_logout .inputrc .nanorc; do
        if [[ -e ~/$name ]]; then
            cp -a ~/"$name" "$backup"/
        fi
    done
    if [[ -e ~/.local/bin/pip-aria2 || -L ~/.local/bin/pip-aria2 ]]; then
        mkdir -p "$backup/.local/bin"
        cp -a ~/.local/bin/pip-aria2 "$backup/.local/bin/"
    fi
    echo "Backup saved in $backup"
)
```

Continue only if it printed `Backup saved in ...`. The parentheses run it in a subshell, so a failure stops the backup without closing your terminal.

Then install. Replace both module directories so older files cannot override the new definitions:

```bash
rm -rf ~/.bash_aliases.d ~/.bash_functions.d
cp -a user-scripts/. ~/
exec bash -l
```

`exec bash -l` starts a fresh shell, so functions from the old files do not stay defined.

## Requirements

- Miniconda at `~/miniconda3`: `.bashrc` runs its conda hook, and `claudecmd` runs `claudecmd_progress.py` with `~/miniconda3/bin/python` (standard library only).
- Rust's `~/.cargo/env`, which `.bash_profile` and `.profile` source.
- The `claude` CLI for `claudecmd` and the `codex` CLI for `codexcmd`. `switch_provider` also needs `~/.codex/switch_provider_codex.py` and `~/.claude/switch_provider_claude.py`, which are not in this repository.
- For the optional `jdesk` shortcut, set `WORKSTATION_TRANSFER_SCRIPT` to your local transfer script.
- `.bashrc` sources `~/.claude/secrets.env` when it exists. That file holds API keys and is not part of this repository.
