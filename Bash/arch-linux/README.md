# Personal Bash dotfiles

This directory stores an Ubuntu/APT dotfile snapshot under the historical `arch-linux` path. The other Arch utilities in this directory are separate scripts.

`.bashrc` loads `.bash_aliases`, then reads the top-level `.bash_functions.d/*.sh` files in filename order with alias expansion disabled. It loads the pip wrapper and reminders separately from `.bash_functions.d/startup/`. See [the function guide](user-scripts/.bash_functions.d/README.md) for commands.

`arch-scripts.sh` requires APT. It downloads and syntax-checks the shell files before installation, backs up existing dotfiles privately and replaces the function directory so old modules cannot override new definitions. It also backs up and removes a legacy modular alias directory and attempts restoration from the backup if installation fails.

These personal settings include paths for Miniconda, CUDA, Cargo, Node and local projects. Review those paths before installing on another machine. Credentials stay in local environment files outside this repository.
