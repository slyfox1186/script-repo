#!/usr/bin/env bash
#
# 08_dev_tools.sh
#
# Tests compilers, manages Python packages, lints scripts, and helps with Git and local projects.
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
    "$compiler" "$@" -v "$work_dir/hello.c" -o "$work_dir/hello" && "$work_dir/hello"
    status=$?
    rm -rf -- "$work_dir"
    return "$status"
}

test_gcc() {
    local choice
    choice="${1-}"
    if [[ -z "$choice" ]]; then
        read -r -p "Enter the GCC binary you wish to test (example: gcc-11): " choice || return 1
        echo
    fi
    _test_c_compiler "$choice" -Q
}

test_clang() {
    local choice
    choice="${1-}"
    if [[ -z "$choice" ]]; then
        read -r -p "Enter the Clang binary you wish to test (example: clang-11): " choice || return 1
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

c_cmake() {
    local dir
    dir="${1-}"
    if [[ $(dpkg-query -W -f='${Status}' cmake-curses-gui 2>/dev/null) != "install ok installed" ]]; then
        sudo apt -y install cmake-curses-gui || return
        echo
    fi

    if [[ -z "$dir" ]]; then
        read -r -p "Enter the relative source directory: " dir || return 1
    fi

    cmake -S "$dir" -B build -G Ninja -Wno-dev || return
    ccmake -S "$dir" -B build
}

show_rpath() {
    local binary find_rpath
    find_rpath="${1-}"
    clear

    if [[ -z "$find_rpath" ]]; then
        read -r -p "Enter the command name or path to the binary: " find_rpath || return 1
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
    local -a packages

    # pip upgrades in the conda base environment replace conda's own dependencies.
    pip_location=$(type -P pip)
    if [[ "${CONDA_DEFAULT_ENV-}" == base || "$pip_location" == "$HOME/miniconda3/bin/pip" ]]; then
        printf 'pipua: refusing to pip-upgrade the conda base environment; use "conda update --all" there.\n' >&2
        return 1
    fi

    if ! outdated_json=$(pip list --outdated --exclude-editable --format=json); then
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
    local -a files

    if (($# == 0)); then
        read -r -a files -p "Input the file path(s) to check: "
        echo
    else
        files=("$@")
    fi

    for file in "${files[@]}"; do
        box_out_banner "Parsing: $file"
        echo
        shellcheck --color=always -x --severity=warning --source-path="$PATH:$HOME/tmp:/etc:/usr/local/lib64:/usr/local/lib:/usr/local64:/usr/lib:/lib64:/lib:/lib32" "$file"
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
    local message
    message="$1"

    if [[ -z "$message" ]]; then
        # Generate automatic commit message based on changes
        local added modified
        added=$(git diff --cached --name-only | wc -l)
        modified=$(git diff --name-only | wc -l)
        message="Quick update: $added added, $modified modified files"
    fi

    echo "Quick Git Commit"
    echo "==================="
    echo "Message: $message"
    echo

    git add -A
    git commit -m "$message"

    echo "Commit completed"
    echo "Repository status:"
    git status --short
}

# Git status for all repositories in current directory
git_status_all() {
    echo "Git Status for All Repositories"
    echo "=================================="
    echo

    local found_repos dir unpushed _nullglob_state
    found_repos=0
    _nullglob_state=$(shopt -p nullglob)
    shopt -s nullglob

    for dir in */; do
        if [[ -d "$dir/.git" ]]; then
            ((found_repos++))
            echo "Repository: $dir"
            echo "$(printf '─%.0s' {1..40})"

            (
                cd "$dir" || exit 1

                if git diff-index --quiet HEAD --; then
                    echo "Clean working directory"
                else
                    echo "Uncommitted changes:"
                    git status --porcelain | head -5
                fi

                unpushed=$(git log --oneline @{u}.. 2>/dev/null | wc -l)
                if [[ $unpushed -gt 0 ]]; then
                    echo "Unpushed commits: $unpushed"
                fi
            )
            echo
        fi
    done

    eval "$_nullglob_state"

    if [[ $found_repos -eq 0 ]]; then
        echo "No Git repositories found in current directory"
    else
        echo "Checked $found_repos repositories"
    fi
}

# Enhanced Git utilities
git_utils() {
    local command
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
            git branch --merged | grep -Ev '^\s*\*|^\s*(main|master)$' | xargs -n 1 git branch -d
            echo "Cleaned merged branches"
            ;;
        create-branch)
            local branch_name base_branch
            read -rp "Branch name: " branch_name
            read -rp "Base branch (default: main): " base_branch
            base_branch="${base_branch:-main}"

            git checkout "$base_branch"
            git pull origin "$base_branch"
            git checkout -b "$branch_name"
            echo "Created and switched to branch: $branch_name"
            ;;
        quick-commit)
            git_quick_commit "$2"
            ;;
        *)
            echo "Invalid command"
            ;;
    esac
}

alias gitutils='git_utils'


# ==============================================================================
# PROJECTS
# ==============================================================================

# Project template creator
create_project() {
    local project_name project_type
    local -A templates
    project_name="$1"
    project_type="$2"

    # Define project templates
    templates=(
        ["bash"]="Bash script project"
        ["python"]="Python project with virtual environment"
        ["node"]="Node.js project with package.json"
        ["html"]="Static HTML/CSS/JS project"
    )

    if [[ -z "$project_name" ]]; then
        read -rp "Project name: " project_name
        echo "Available templates: ${!templates[*]}"
        read -rp "Project type: " project_type
    fi

    if [[ -d "$project_name" ]]; then
        echo "Directory already exists: $project_name"
        return 1
    fi

    echo "Creating $project_type project: $project_name"
    echo "=============================================="

    mkdir -p "$project_name"
    cd "$project_name" || return 1

    # Initialize git
    git init

    case "$project_type" in
        bash)
            echo "#!/usr/bin/env bash" > "$project_name.sh"
            echo "# $project_name - Bash script" >> "$project_name.sh"
            echo >> "$project_name.sh"
            chmod +x "$project_name.sh"
            ;;
        python)
            echo "# $project_name" > README.md
            echo "#!/usr/bin/env python3" > main.py
            echo '"""Main module for '"$project_name"'"""' >> main.py
            echo >> main.py
            python3 -m venv venv
            echo "venv/" > .gitignore
            echo "__pycache__/" >> .gitignore
            echo "*.pyc" >> .gitignore
            ;;
        node)
            cat > package.json << EOF
{
  "name": "$project_name",
  "version": "1.0.0",
  "description": "",
  "main": "index.js",
  "scripts": {
    "start": "node index.js",
    "test": "echo \"Error: no test specified\" && exit 1"
  },
  "author": "$(whoami)",
  "license": "MIT"
}
EOF
            echo "console.log('Hello from $project_name');" > index.js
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
    <script src="script.js"></script>
</body>
</html>
EOF
            echo "/* Styles for $project_name */" > style.css
            echo "body { font-family: Arial, sans-serif; margin: 0; padding: 20px; }" >> style.css
            echo "// JavaScript for $project_name" > script.js
            echo "console.log('$project_name loaded');" >> script.js
            ;;
    esac

    # Create common files
    echo "# $project_name" > README.md
    echo >> README.md
    echo "${templates[$project_type]}" >> README.md

    # Initial commit
    git add .
    git commit -m "Initial commit: $project_name project setup"

    echo "Project created successfully!"
    echo "Location: $(pwd)"
    ls -la
}

run_cursor() {
    nohup /home/jman/tmp/Cursor-0.46.11-ae.AppImage >/dev/null 2>&1 &
    disown
    exit
}

function rbi() {
    clear
    if [[ -d frontend ]]; then
        pushd frontend >/dev/null || return 1
        if [[ -d node_modules ]]; then
            rm -fr node_modules
        fi
        npm install
        if [[ -d build ]]; then
            rm -fr build
        fi
        npm run dev
        popd >/dev/null || return 1
    fi
    if [[ -d backend ]]; then
        pushd backend >/dev/null || return 1
        if [[ -f app.py ]]; then
            python3 app.py
        fi
        popd >/dev/null || return 1
    fi
}

function rbl() {
    if [[ -d frontend ]]; then
        pushd frontend >/dev/null || return 1
        npm run lint
        popd >/dev/null || return 1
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

    psql -U "${SQL_MEM_USER:-$USER}" -d "$SQL_MEM_DB" -c "SELECT * FROM messages ORDER BY created_at DESC LIMIT $NUM;"
}
