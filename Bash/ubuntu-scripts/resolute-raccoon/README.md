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
| `.local/bin/pip-aria2` | Lets pip select packages, downloads them in parallel with aria2c and checks each file against the SHA-256 hash in pip’s report. Only the files selected for that install are offered from the shared cache. The explicit `--dry-run` flag goes straight to pip. Falls back to regular pip if acceleration fails. |
| `.bash_functions.d/claudecmd_progress.py` | Live progress display used by `claudecmd` |
| `.bash_profile`, `.profile`, `.bash_logout` | Login shell files |
| `.inputrc`, `.nanorc` | Readline and nano settings |

`.bash_functions.d/README.md` describes the function files, including `codexcmd` and `claudecmd`.

## Installation

Review the paths in this personal snapshot and run the following block from this folder. It saves the previous files in a private backup directory and replaces the two module directories as units. Copying each entry separately preserves the permissions of your home directory, `~/.local` and `~/.local/bin`.

```bash
(
    set -e
    files=(.bash_aliases .bash_aliases.d .bash_functions.d .bash_profile .profile
           .bash_logout .inputrc .nanorc .local/bin/pip-aria2 .bashrc)
    for name in "${files[@]}"; do
        [[ -r "user-scripts/$name" ]] || { printf 'Missing user-scripts/%s\n' "$name" >&2; exit 1; }
    done
    backup=$(mktemp -d "$HOME/dotfiles-backup.XXXXXXXX")
    printf 'Backup directory: %s\n' "$backup"
    command mkdir -p "$backup/.local/bin" "$HOME/.local/bin"
    for name in "${files[@]}"; do
        if [[ -e "$HOME/$name" || -L "$HOME/$name" ]]; then
            command mv -T -- "$HOME/$name" "$backup/$name"
        fi
        command cp -aT -- "user-scripts/$name" "$HOME/$name"
    done
    printf 'Installed. Open a new Bash session.\n'
)
```

## Requirements

- Miniconda at `~/miniconda3`: `.bashrc` runs its conda hook, and `claudecmd` runs `claudecmd_progress.py` with `~/miniconda3/bin/python` (standard library only).
- Rust's `~/.cargo/env`, which `.bash_profile` and `.profile` source.
- The `claude` CLI for `claudecmd` and the `codex` CLI for `codexcmd`. `switch_provider` also needs `~/.codex/switch_provider_codex.py` and `~/.claude/switch_provider_claude.py`, which are not in this repository.
- For the optional `jdesk` shortcut, set `WORKSTATION_TRANSFER_SCRIPT` to your local transfer script.
- `.bashrc` sources `~/.claude/secrets.env` when it exists. That file holds API keys and is not part of this repository.
