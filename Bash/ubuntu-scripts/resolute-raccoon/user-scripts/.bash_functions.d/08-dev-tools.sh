#!/usr/bin/env bash
#
# 08-dev-tools.sh
#
# Tests compilers, manages Python packages, lints scripts, and helps with Git
# and local projects.
#

# ==============================================================================
# COMPILERS AND LINKING
# ==============================================================================

# Usage: _test_c_compiler COMPILER [EXTRA_FLAGS...]
# Compiles and runs a hello-world program in a private temporary directory.
_test_c_compiler() {
    local compiler status work_dir
    compiler="$1"
    shift
    if [[ -z "$compiler" ]] || ! command -v -- "$compiler" > /dev/null; then
        printf 'Compiler not found: %s\n' "$compiler" >&2
        return 1
    fi
    work_dir=$(mktemp -d) || return
    printf '#include <stdio.h>\nint main(void)\n{\n    printf("Hello World!\\n");\n    return 0;\n}\n' > "$work_dir/hello.c"
    "$compiler" "$@" -v "$work_dir/hello.c" -o "$work_dir/hello" &&
        "$work_dir/hello"
    status=$?
    rm -rf -- "$work_dir"
    return "$status"
}

test_gcc() {
    local choice
    choice="${1-}"
    if [[ -z "$choice" ]]; then
        read -r -p "Enter the GCC binary you wish to test (example: gcc-11): " \
            choice || return 1
        echo
    fi
    _test_c_compiler "$choice" -Q
}

test_clang() {
    local choice
    choice="${1-}"
    if [[ -z "$choice" ]]; then
        read -r -p \
            "Enter the Clang binary you wish to test (example: clang-11): " \
            choice || return 1
        echo
    fi
    _test_c_compiler "$choice"
}

gcc_native() {
    echo "Checking GCC default target..."
    gcc -dumpmachine

    echo "Checking GCC version..."
    gcc --version

    echo "Resolving -march=native..."
    gcc -march=native -Q --help=target | grep -E '^[[:space:]]+-march='
}

# Arch's cmake package ships ccmake; Ubuntu splits it into cmake-curses-gui.
if [[ -f /etc/arch-release ]]; then
c_cmake() {
    local dir
    dir=${1-}
    if ! pacman -Qi cmake &>/dev/null; then
        sudo pacman -S --needed cmake || return
        echo
    fi

    if [[ -z $dir ]]; then
        read -r -p "Enter the relative source directory: " dir || return 1
    fi

    cmake -S "$dir" -B build -G Ninja -Wno-dev || return
    ccmake build
}
else
c_cmake() {
    local dir
    dir=${1-}
    if [[ $(dpkg-query -W -f='${Status}' cmake-curses-gui 2>/dev/null) \
        != "install ok installed" ]]; then
        sudo apt -y install cmake-curses-gui || return
        echo
    fi

    if [[ -z $dir ]]; then
        read -r -p "Enter the relative source directory: " dir || return 1
    fi

    cmake -S "$dir" -B build -G Ninja -Wno-dev || return
    ccmake build
}
fi

show_rpath() {
    local binary find_rpath
    find_rpath="${1-}"
    clear

    if [[ -z "$find_rpath" ]]; then
        read -r -p "Enter the command name or path to the binary: " \
            find_rpath || return 1
    fi

    clear
    if ! binary=$(command -v -- "$find_rpath"); then
        printf 'Command not found: %s\n' "$find_rpath" >&2
        return 1
    fi
    if ! readelf -d -- "$binary" | grep -E '\((RPATH|RUNPATH)\)'; then
        printf 'No RPATH or RUNPATH in %s\n' "$binary"
    fi
}

pkg-config-path() {
    clear
    pkg-config --variable pc_path pkg-config | tr ":" "\n"
}


# ==============================================================================
# PYTHON
# ==============================================================================

pipua() {
    local outdated_json package_names pip_location
    local -a packages=()

    # pip upgrades in the conda base environment replace conda's own
    # dependencies.
    pip_location=$(type -P pip)
    if [[ "${CONDA_DEFAULT_ENV-}" == base ||
        "$pip_location" == "$HOME/miniconda3/bin/pip" ]]; then
        printf 'pipua: refusing to pip-upgrade the conda base environment; use "conda update --all" there.\n' >&2
        return 1
    fi

    if ! outdated_json=$(pip list --outdated --exclude-editable \
        --format=json); then
        return 1
    fi

    if ! package_names=$("$HOME/miniconda3/bin/python" -c '
import json
import sys

for package in json.load(sys.stdin):
    print(package["name"])
' <<< "$outdated_json"); then
        printf '%s\n' 'pipua: failed to parse the list of outdated packages' >&2
        return 1
    fi

    if [[ -z "$package_names" ]]; then
        printf '%s\n' 'All non-editable packages are up to date.'
        return 0
    fi

    # Resolve all upgrades together, then verify the installed dependency set.
    mapfile -t packages <<< "$package_names"
    pip install --upgrade -- "${packages[@]}" || return
    pip check
}

pipu() {
    pipua "$@"
}


# ==============================================================================
# LINTING
# ==============================================================================

sc() {
    local file
    local -a files=()

    if (($# == 0)); then
        read -r -a files -p "Input the file path(s) to check: "
        echo
    else
        files=("$@")
    fi

    for file in "${files[@]}"; do
        box_out_banner "Parsing: $file"
        echo
        shellcheck --color=always -x --severity=warning \
            --source-path="$PATH:$HOME/tmp:/etc:/usr/local/lib64:/usr/local/lib:/usr/local64:/usr/lib:/lib64:/lib:/lib32" \
            "$file"
        echo
    done
}

run_linter() {
    clear
    npx eslint "client/src/**/*.{ts,tsx}" --format json
}


# ==============================================================================
# GIT
# ==============================================================================

# Quick git commit with automatic message
git_quick_commit() {
    local message added modified
    message="$1"

    if [[ -z "$message" ]]; then
        added=$(git diff --cached --name-only | wc -l)
        modified=$(git diff --name-only | wc -l)
        message="Quick update: $added added, $modified modified files"
    fi

    echo "Quick Git Commit"
    echo "==================="
    echo "Message: $message"
    echo

    git add -A || return
    git commit -m "$message" || return

    echo "Commit completed"
    echo "Repository status:"
    git status --short
}

# Git status for all repositories in current directory
git_status_all() (
    local found_repos dir unpushed changes status
    printf 'Git Status for All Repositories\n==================================\n\n'
    found_repos=0
    status=0
    shopt -s nullglob

    for dir in */; do
        [[ -d $dir/.git || -f $dir/.git ]] || continue
        ((++found_repos))
        printf 'Repository: %s\n========================================\n' "$dir"
        if ! changes=$(git -C "$dir" status --porcelain); then
            status=1
            continue
        fi
        if [[ -z $changes ]]; then
            echo "Clean working directory"
        else
            echo "Uncommitted changes:"
            head -n 5 <<< "$changes"
        fi
        if unpushed=$(git -C "$dir" rev-list --count '@{u}..HEAD' 2>/dev/null) &&
            (( unpushed > 0 )); then
            printf 'Unpushed commits: %d\n' "$unpushed"
        fi
        echo
    done

    if (( found_repos == 0 )); then
        echo "No Git repositories found in current directory"
    else
        echo "Checked $found_repos repositories"
    fi
    return "$status"
)

# Enhanced Git utilities
git_utils() {
    local command branches branch branch_name base_branch
    command="$1"

    if [[ -z "$command" ]]; then
        echo "Git Utilities"
        echo "==============="
        echo "Commands: status-all, clean-branches, create-branch, quick-commit"
        read -rp "Choose command: " command
    fi

    case "$command" in
        status-all)
            git_status_all
            ;;
        clean-branches)
            echo "Cleaning merged branches..."
            branches=$(git branch --merged --format='%(refname:short)') ||
                return
            while IFS= read -r branch; do
                case $branch in
                    ''|main|master) continue ;;
                esac
                [[ $branch == "$(git branch --show-current)" ]] && continue
                git branch -d -- "$branch" || return
            done <<< "$branches"
            echo "Cleaned merged branches"
            ;;
        create-branch)
            read -rp "Branch name: " branch_name
            read -rp "Base branch (default: main): " base_branch
            base_branch="${base_branch:-main}"

            [[ -n $branch_name ]] ||
                { echo "A branch name is required." >&2; return 1; }
            git checkout "$base_branch" || return
            git pull origin "$base_branch" || return
            git checkout -b "$branch_name" || return
            echo "Created and switched to branch: $branch_name"
            ;;
        quick-commit)
            git_quick_commit "$2"
            ;;
        *)
            echo "Invalid command" >&2
            return 2
            ;;
    esac
}

alias gitutils='git_utils'


# ==============================================================================
# PROJECTS
# ==============================================================================

# Project template creator
create_project() {
    local project_name project_type script_name
    local -A templates=()
    project_name="$1"
    project_type="$2"

    templates=(
        ["bash"]="Bash script project"
        ["python"]="Python project"
        ["node"]="Node.js project with package.json"
        ["html"]="Static HTML/CSS/JS project"
    )

    if [[ -z "$project_name" ]]; then
        read -rp "Project name: " project_name
        echo "Available templates: ${!templates[*]}"
        read -rp "Project type: " project_type
    fi

    if [[ ! $project_name =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]]; then
        echo "Use a project name starting with a letter or digit, followed by letters, digits, dots, underscores or hyphens." >&2
        return 2
    fi
    if [[ -d "$project_name" ]]; then
        echo "Directory already exists: $project_name"
        return 1
    fi

    echo "Creating $project_type project: $project_name"
    echo "=============================================="

    case $project_type in
        bash|python|node|html) ;;
        *) printf 'Unknown project type: %s\n' "$project_type" >&2; return 2 ;;
    esac
    mkdir -- "$project_name" || return
    CDPATH="" cd -- "$project_name" || return
    project_name=${PWD##*/}
    git init -b main || return

    case "$project_type" in
        bash)
            script_name=${project_name//_/-}.sh
            echo "#!/usr/bin/env bash" > "$script_name"
            echo "# $project_name - Bash script" >> "$script_name"
            echo >> "$script_name"
            chmod +x "$script_name"
            ;;
        python)
            echo "#!/usr/bin/env python3" > main.py
            echo '"""Main module for '"$project_name"'"""' >> main.py
            echo >> main.py
            echo "__pycache__/" > .gitignore
            echo "*.pyc" >> .gitignore
            ;;
        node)
            cat > package.json << EOF
{
  "name": "$project_name",
  "version": "1.0.0",
  "description": "",
  "main": "index.ts",
  "scripts": {
    "start": "node index.ts",
    "test": "echo \"Error: no test specified\" && exit 1"
  },
  "author": "$(whoami)",
  "license": "MIT"
}
EOF
            echo "console.log('Hello from $project_name');" > index.ts
            echo "node_modules/" > .gitignore
            echo "*.log" >> .gitignore
            ;;
        html)
            cat > index.html << EOF
<!DOCTYPE html>
<html lang="en">
<head>
    <meta charset="UTF-8">
    <meta name="viewport" content="width=device-width, initial-scale=1.0">
    <title>$project_name</title>
    <link rel="stylesheet" href="style.css">
</head>
<body>
    <h1>$project_name</h1>
</body>
</html>
EOF
            echo "/* Styles for $project_name */" > style.css
            echo "body { font-family: Arial, sans-serif; margin: 0; padding: 20px; }" >> style.css
            ;;
    esac

    echo "# $project_name" > README.md
    echo >> README.md
    echo "${templates[$project_type]}" >> README.md

    git add . || return
    git commit -m "Initial commit: $project_name project setup" || return

    echo "Project created successfully!"
    echo "Location: $(pwd)"
    ls -la
}

run_cursor() {
    local app
    if app=$(type -P cursor); then
        nhe "$app" "$@"
        return
    fi
    for app in "$HOME"/tmp/Cursor-*.AppImage; do
        if [[ -f $app && -x $app ]]; then
            nhe "$app" "$@"
            return
        fi
    done
    printf 'Cursor executable or AppImage not found.\n' >&2
    return 1
}

rbi() (
    local backend frontend python
    if [[ -f backend/app.py ]]; then
        python=${CONDA_PREFIX-}/bin/python
        if [[ $python != "$HOME"/miniconda3/envs/*/bin/python ||
            ! -x $python ]]; then
            printf 'Activate the backend Conda environment first.\n' >&2
            return 1
        fi
    fi
    if [[ -d frontend ]]; then
        (builtin cd ./frontend && npm install) || return
        if [[ ! -f backend/app.py ]]; then
            builtin cd ./frontend && npm run dev
            return
        fi
    elif [[ -f backend/app.py ]]; then
        builtin cd ./backend && "$python" app.py
        return
    else
        printf 'No frontend or backend/app.py found.\n' >&2
        return 1
    fi

    # Give each server its own process group so npm's children stop with it.
    set +m
    (builtin cd ./backend && exec setsid "$python" app.py) &
    backend=$!
    (builtin cd ./frontend && exec setsid npm run dev) <&0 &
    frontend=$!
    trap 'builtin kill -TERM -- "-$frontend" "-$backend" 2>/dev/null || :' EXIT
    trap 'exit 130' INT TERM HUP
    wait -n "$backend" "$frontend"
)

function rbl() {
    local status
    if [[ -d frontend ]]; then
        pushd frontend >/dev/null || return 1
        npm run lint
        status=$?
        popd >/dev/null || return 1
        return "$status"
    else
        npm run lint
    fi
}


# ==============================================================================
# DATABASES
# ==============================================================================

rsearch() {
    clear
    redis-cli KEYS "memory_b:*" |
    while read -r key; do redis-cli --raw JSON.GET "$key" |
    jq -r '.text + " (Importance: " + (.importance|tostring) + ")"'; done |
    sort -V
}

# Set SQL_MEM_USER before calling sql_mem to connect as a role other than $USER.
SQL_MEM_DB="phi4nix"

sql_mem() {
    local NUM
    if [[ -z "$1" ]]; then
        read -rp "How many memories do you want to list (default 5): " NUM
    else
        NUM="$1"
    fi
    NUM="${NUM:-5}"

    if [[ ! "$NUM" =~ ^[0-9]+$ ]]; then
        echo "Error: argument must be a positive integer (got: $NUM)" >&2
        return 1
    fi

    psql -U "${SQL_MEM_USER:-$USER}" -d "$SQL_MEM_DB" \
        -c "SELECT * FROM messages ORDER BY created_at DESC LIMIT $NUM;"
}
