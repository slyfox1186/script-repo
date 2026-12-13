# Jammy Bash Configuration

A modular and organized bash configuration for Ubuntu Jammy (and potentially other distributions). This configuration splits the traditional monolithic bash files into smaller, more manageable modules organized by function.

Source: [slyfox1186/script-repo](https://github.com/slyfox1186/script-repo/tree/main/Bash/ubuntu-scripts/jammy)

## Installation

The easiest way to install is using the curl command:

```bash
bash <(curl -fsSL https://jammy-scripts.optimizethis.net)
```

This will:
1. Create a backup of your existing bash configuration
2. Install the modular bash configuration to your home directory

## Features

This configuration provides:

- Organized directory structure for better maintainability
- Separate modules for different functionality areas
- Two-line colored prompt showing the conda or virtualenv name, directory and last exit code
- Enhanced history settings
- Numerous utility functions and aliases
- Performance optimizations

## Directory Structure

After installation, your home directory will contain:

```
~/
├── .bashrc                # Main bashrc file
├── .bashrc.d/             # Modular bashrc scripts
│   ├── 01-history.sh      # History settings
│   ├── 02-shell-options.sh # Shell behavior settings
│   ├── 03-prompt.sh       # Command prompt configuration
│   ├── 04-dircolors.sh    # Color settings
│   ├── 05-environment.sh  # Environment variables
│   ├── 06-path.sh         # PATH configuration
│   └── 07-external-tools.sh # External tool integration
├── .bash_aliases          # Main aliases file
├── .bash_aliases.d/       # Modular alias scripts
│   ├── 01-sudo-aliases.sh # Sudo-related aliases
│   ├── 02-system-control.sh # System control aliases
│   ├── 03-network.sh      # Network-related aliases
│   └── ...
├── .bash_functions        # Main functions file  
└── .bash_functions.d/     # Modular function scripts
    ├── 01-gui-apps.sh     # GUI application functions
    ├── 02-filesystem.sh   # File system functions
    ├── 03-text-processing.sh # Text processing functions
    └── ...
```

## Customization

Each functional area has its own module file, making it easy to modify specific parts without affecting the rest of the configuration.

## Uninstallation

If you want to revert to your previous configuration, you can find backups in your home directory with names like `.bash_backup_YYYYMMDD_HHMMSS/`.

To restore:
```bash
cp ~/.bash_backup_YYYYMMDD_HHMMSS/.bashrc ~/
cp ~/.bash_backup_YYYYMMDD_HHMMSS/.bash_aliases ~/
cp ~/.bash_backup_YYYYMMDD_HHMMSS/.bash_functions ~/
```