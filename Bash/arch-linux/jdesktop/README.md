# Workstation Bash modules for Arch Linux

`user-scripts/.bash_functions.d/` contains the Arch modules updated in the
desktop and server sync. These files belong in `~/.bash_functions.d/` on an
existing Arch setup whose interactive `~/.bashrc` sources that directory.
Keep the other modules and `~/.bash_aliases.d/` from that setup.

These modules use pacman for Arch package operations. The Ubuntu 26.04
configuration lives in `Bash/ubuntu-scripts/resolute-raccoon/`.

Download helpers read `USER_AGENT` from the environment. The provider
switcher and Claude progress display use Miniconda under `~/miniconda3`.
The Hugging Face cache commands require the `hf` CLI on PATH.
