#!/usr/bin/env bash
#
# 08_text_processing.sh
#
# Grep searches and line-ending conversion.
#

# ==============================================================================
# GREP - STANDARD SEARCH
# ==============================================================================

alias grep='grep --color=auto'            # Basic regular expressions
alias egrep='grep -E --color=auto'        # Extended regular expressions
alias fgrep='grep -F --color=auto'        # Fixed-string search


# ==============================================================================
# GREP - SEARCH BEHAVIOR
# ==============================================================================

alias grepr='grep -r'                     # Recursive search
alias grepdeep='grep -rIn'                # Recursive, text only, line numbers
alias grepignore='grep -i'                # Case-insensitive search
alias grepword='grep -w'                  # Match whole words
alias grepinvert='grep -v'                # Exclude matching lines


# ==============================================================================
# GREP - OUTPUT & FORMATTING
# ==============================================================================

alias greplines='grep -n'                 # Display line numbers
alias grepcount='grep -c'                 # Count matching lines
alias grepfiles='grep -l'                 # Display matching filenames
alias grepcontext='grep -C 5'             # Display five surrounding lines
alias grepcolor='grep --color=always'     # Preserve color through pipes


# ==============================================================================
# GREP - SPECIALIZED SEARCH
# ==============================================================================

# Search source code while excluding dependencies and generated files.
alias grepcode='grep -rIn --exclude-dir={.git,node_modules,.venv,venv,dist,build,__pycache__}'

# Search for common error and failure messages.
alias greperrors='grep -Ei "error|failed|fatal|critical|exception|panic"'

# Display configuration files without comments or blank lines.
alias grepconfig='grep -Ev "^[[:space:]]*(#|$)"'


# ==============================================================================
# LINE ENDINGS
# ==============================================================================

alias d2u='dos2unix'
