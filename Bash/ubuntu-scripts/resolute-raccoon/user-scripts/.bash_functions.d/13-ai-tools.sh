#!/usr/bin/env bash
#
# 13-ai-tools.sh
#
# Runs Claude Code, Codex, DeepSeek and OpenCode, switches providers, checks
# model jobs, tests API keys, copies prompt text, and manages the Hugging Face
# cache.
#

# ==============================================================================
# CLAUDE CODE AND CODEX
# ==============================================================================

# Prints a usage error for command $1 (codexcmd or claudecmd) to stderr, in red
# only when stderr is a terminal.
_aicmd_error() {
    local red r
    red=''
    r=''
    if [[ -t 2 && ! -v NO_COLOR ]]; then
        red=$'\033[0;31m'
        r=$'\033[0m'
    fi
    printf '%s%s: %s%s\nRun %s --help for usage and examples.\n' "$red" "$1" \
        "$2" "$r" "$1" >&2
}

# Prints the MULTI-LINE QUERIES help section shared by codexcmd and claudecmd.
# $1 is the command name, $2 the program it asks, and $3 to $5 the heading,
# command and reset colors.
_aicmd_help_multiline() {
    local name tool h c r text
    name=$1
    tool=$2
    h=$3
    c=$4
    r=$5
    printf '%sMULTI-LINE QUERIES%s\n' "$h" "$r"
    printf '  Type %s """ and press Enter. Type or paste the query, then """ alone on the\n' "$name"
    printf '  last line and press Enter:\n\n'
    printf '    %s%s%s """\n' "$c" "$name" "$r"
    # A quoted heredoc keeps the literal $ and backticks; @NAME@ and @TOOL@ are
    # filled in below.
    text=$(cat <<'HELP'
    Review /home/jman/tmp/project/plan.md against the code.
    Check the `pytest -q` command and the "$HOME" paths it uses.
    """

  Every character between the """ lines reaches @TOOL@ exactly as typed: quotes,
  `backticks`, $VARIABLES and indentation included. You can also paste the whole block,
  first and last """ lines included, and press Enter once.

  How it works: when you press Enter on @NAME@ """, the shell rewrites the line to
  @NAME@ <<'"""' before running it. That is a quoted heredoc ending at the """ line, so
  the rewritten line is what you see on screen and in history, and re-running it from
  history works.

  Rules: """ goes alone at the end of the first line and alone on the last line. A """
  inside a line of the query is ordinary text.

  In scripts, and in commands other programs run, the shell does no rewriting, so use a
  quoted heredoc there instead. Its delimiter can be any word; the quotes around it stop
  bash from expanding the text:

    @NAME@ <<'EOF'
    multi-line query
    EOF
HELP
)
    text=${text//@NAME@/"$name"}
    text=${text//@TOOL@/"$tool"}
    printf '%s\n\n' "$text"
}

# Makes `codexcmd """` and `claudecmd """` ... `"""` work at the interactive
# prompt. Bash removes quotes before any function runs, so neither function can
# ever see triple quotes. Instead Enter first runs this readline hook, which
# rewrites a first line of exactly `codexcmd """` (or claudecmd, with any of its
# options) into `codexcmd <<'"""'`: a quoted heredoc that passes the body
# through with no expansion and ends at a line that is exactly """. It also
# covers a whole pasted block, where the rest of the query is already in the
# line buffer. History keeps the rewritten command, which re-runs as is.
_aicmd_triple_quote() {
    local first rest opening
    rest=''
    opening='^([[:blank:]]*(codexcmd|claudecmd([[:blank:]]+(--(opus|sonnet|haiku|continue|quiet|help)|-c|-h|--effort(=|[[:blank:]]+)(low|medium|high|xhigh|max)))*([[:blank:]]+--)?))[[:blank:]]+"""[[:blank:]]*$'
    first=${READLINE_LINE%%$'\n'*}
    [[ $first =~ $opening ]] || return 0
    if [[ $READLINE_LINE == *$'\n'* ]]; then
        rest=$'\n'${READLINE_LINE#*$'\n'}
    fi
    READLINE_LINE="${BASH_REMATCH[1]} <<'\"\"\"'$rest"
    READLINE_POINT=${#READLINE_LINE}
}

# Enter (C-m) runs the hook through an otherwise unused key sequence, then
# accepts the line with C-j, which stays bound to accept-line. Only interactive
# shells have line editing.
if [[ $- == *i* ]]; then
    # Restore the default with bind '"\C-m": accept-line'.
    bind -x '"\C-x\C-]": _aicmd_triple_quote'
    bind '"\C-m": "\C-x\C-]\C-j"'
fi

# Prints codexcmd's help to file descriptor $1, in color only when that
# descriptor is a terminal and NO_COLOR is unset (https://no-color.org), so
# piped or saved help stays plain.
_codexcmd_help() {
    local fd h c y d b r
    fd=$1
    h=''
    c=''
    y=''
    d=''
    b=''
    r=''
    if [[ -t $fd && ! -v NO_COLOR ]]; then
        h=$'\033[1;36m'
        c=$'\033[0;32m'
        y=$'\033[0;33m'
        d=$'\033[2m'
        b=$'\033[1m'
        r=$'\033[0m'
    fi
    {
        printf '%scodexcmd%s  Ask Codex a question from any directory, in a read-only sandbox with live web search.\n\n' "$b" "$r"

        printf '%sUSAGE%s\n' "$h" "$r"
        printf '  %scodexcmd%s %s"query"%s\n' "$c" "$r" "$y" "$r"
        printf '  %scodexcmd%s %splain words joined into one query%s\n' "$c" \
            "$r" "$y" "$r"
        printf '  %scodexcmd%s """\n  %smulti-line query%s\n  """\n' "$c" "$r" \
            "$y" "$r"
        printf '  %scommand%s | %scodexcmd%s [%s"query"%s]\n' "$y" "$r" "$c" \
            "$r" "$y" "$r"
        printf '  %scodexcmd%s [%s"query"%s] < %sFILE%s\n' "$c" "$r" "$y" "$r" \
            "$y" "$r"
        printf '  %scodexcmd%s -h | --help\n\n' "$c" "$r"

        printf '%sHOW THE QUERY IS READ%s\n' "$h" "$r"
        printf '  %-16s%s\n' 'Arguments' 'Joined with spaces into one query.'
        printf '  %-16s%s\n' 'Triple quotes' \
            'Every line between the two """ lines is the query.'
        printf '  %-16s%s\n' 'No arguments' \
            'All of stdin is the query: a heredoc, a pipe or a file.'
        printf '  %-16s%s\n' 'Both' \
            'The arguments are the query and Codex appends stdin to it'
        printf '  %-16s%s\n\n' '' \
            'as a <stdin> block, which suits "review this diff" requests.'

        _aicmd_help_multiline codexcmd Codex "$h" "$c" "$r"

        printf '%sEXAMPLES%s\n' "$h" "$r"
        printf '  %s%-52s%s %s%s%s\n' "$c" \
            'codexcmd "What does src/main.py do?"' "$r" "$d" \
            'one-line question' "$r"
        printf '  %s%-52s%s %s%s%s\n' "$c" \
            'codexcmd explain the build steps in this repo' "$r" "$d" \
            'plain words need no quotes' "$r"
        printf '  %s%-52s%s %s%s%s\n' "$c" \
            'codexcmd "-v flag: what does it change here?"' "$r" "$d" \
            'a leading dash is sent as text' "$r"
        printf '  %s%-52s%s %s%s%s\n' "$c" \
            'codexcmd "What changed in the latest Node.js LTS?"' "$r" "$d" \
            'searches the live web' "$r"
        printf '  %s%-52s%s %s%s%s\n' "$c" \
            'git diff | codexcmd "Review this diff for bugs"' "$r" "$d" \
            'command output appended as <stdin>' "$r"
        printf '  %s%-52s%s %s%s%s\n' "$c" \
            'codexcmd "Find the error" < /tmp/build.log' "$r" "$d" \
            'file appended as <stdin>' "$r"
        printf '  %s%-52s%s %s%s%s\n' "$c" \
            'codexcmd < /home/jman/tmp/prompt.md' "$r" "$d" \
            'the whole file is the query' "$r"
        printf '  %s%-52s%s %s%s%s\n' "$c" \
            'codexcmd "Audit this project" > review.md' "$r" "$d" \
            'save the answer; progress stays on screen' "$r"
        printf '  %s%-52s%s %s%s%s\n\n' "$c" \
            '(cd ~/tmp/project && codexcmd "Map this codebase")' "$r" "$d" \
            'run in another directory' "$r"

        printf '%sWHAT IT RUNS%s\n' "$h" "$r"
        printf '  %swith arguments%s\n' "$d" "$r"
        printf '    %scodex-stream.py -c web_search=live -- "query"%s\n' "$c" "$r"
        printf '  %swith stdin only%s\n' "$d" "$r"
        printf '    %scodex-stream.py -c web_search=live -%s\n\n' "$c" "$r"
        printf '  %-26s%s\n' 'codex-stream.py' \
            'Shows the thinking, commands and answer while Codex writes them.'
        printf '  %-26s%s\n' '' \
            'Codex can read files but not change them.'
        printf '  %-26s%s\n' '-c web_search=live' \
            'Searches the live web instead of the cached index, whatever'
        printf '  %-26s%s\n' '' 'web_search is set to in ~/.codex/config.toml.'
        printf '  %-26s%s\n' '--' \
            'A query starting with - stays text.'
        printf '  %-26s%s\n\n' 'stdin' \
            'Has no size limit; a single argument is capped at 128 KiB.'

        printf '%sNOTES%s\n' "$h" "$r"
        printf '  Codex works in the current directory. The answer goes to stdout; progress goes to stderr.\n'
        printf '  When stdout is saved or piped, the answer also streams to stderr and is saved once, whole.\n'
        printf '  Quote any query containing punctuation bash treats specially: '\'' " ` $ * ? ; & | ( ) < > #\n'
        printf '  Running codexcmd with no query at a terminal shows this help.\n\n'

        printf '%sEXIT STATUS%s\n' "$h" "$r"
        printf '  %-8s%s\n' '0' 'Help was shown, or Codex finished.'
        printf '  %-8s%s\n' '2' 'No query was given, or the query was empty.'
        printf '  %-8s%s\n' 'other' 'Exit status of codex-stream.py: 1 failed, 124 time limit, 127 no codex.'
    } >&"$fd"
}

# codexcmd "query": run a read-only, non-interactive Codex query from any
# directory, with live web search whatever config.toml sets. It goes through
# codex-stream.py because `codex exec` only prints finished blocks of text.
# Unquoted words are joined into one query. `--` keeps a query that starts with
# `-` from being parsed as an option. Only an
# exact -h or --help as the first argument shows help; a quoted query such as
# "-h flag meaning" is a single different argument and still goes to Codex. With
# no arguments the query is read from stdin, so a multi-line query goes in a
# quoted heredoc (codexcmd <<'EOF' ... EOF, or `codexcmd """` at the prompt,
# which _aicmd_triple_quote below rewrites into one): the quoted delimiter keeps
# bash from running backticks or expanding $ inside it, which a double-quoted
# argument would do. The query is piped to codex-stream.py rather than passed as
# an argument because Linux caps a single argument at 128 KiB.
codexcmd() {
    local query
    if [[ ${1-} == -h || ${1-} == --help ]]; then
        _codexcmd_help 1
        return 0
    fi
    if [[ $# -eq 0 ]]; then
        if [[ -t 0 ]]; then
            _codexcmd_help 2
            return 2
        fi
        query=$(cat)
        if [[ -z "${query//[[:space:]]/}" ]]; then
            _aicmd_error codexcmd 'the query on stdin is empty.'
            return 2
        fi
        printf '%s\n' "$query" |
            "$HOME/.local/bin/codex-stream.py" -c web_search=live -
        return
    fi
    if [[ -z "${*//[[:space:]]/}" ]]; then
        _aicmd_error codexcmd 'the query is empty.'
        return 2
    fi
    "$HOME/.local/bin/codex-stream.py" -c web_search=live -- "$*"
}

# Prints claudecmd's help to file descriptor $1, with the same color rules as
# _codexcmd_help.
_claudecmd_help() {
    local fd h c y d b r
    fd=$1
    h=''
    c=''
    y=''
    d=''
    b=''
    r=''
    if [[ -t $fd && ! -v NO_COLOR ]]; then
        h=$'\033[1;36m'
        c=$'\033[0;32m'
        y=$'\033[0;33m'
        d=$'\033[2m'
        b=$'\033[1m'
        r=$'\033[0m'
    fi
    {
        printf '%sclaudecmd%s  Ask Claude Code a question from any directory, with no permission prompts.\n\n' "$b" "$r"

        printf '%sUSAGE%s\n' "$h" "$r"
        printf '  %sclaudecmd%s [OPTIONS] %s"query"%s\n' "$c" "$r" "$y" "$r"
        printf '  %sclaudecmd%s [OPTIONS] %splain words joined into one query%s\n' "$c" "$r" "$y" "$r"
        printf \
            '  %sclaudecmd%s [OPTIONS] """\n  %smulti-line query%s\n  """\n' \
            "$c" "$r" "$y" "$r"
        printf '  %scommand%s | %sclaudecmd%s [OPTIONS] [%s"query"%s]\n' "$y" \
            "$r" "$c" "$r" "$y" "$r"
        printf '  %sclaudecmd%s [OPTIONS] [%s"query"%s] < %sFILE%s\n' "$c" \
            "$r" "$y" "$r" "$y" "$r"
        printf '  %sclaudecmd%s -h | --help\n\n' "$c" "$r"

        printf '%sOPTIONS%s\n' "$h" "$r"
        printf '  %-20s%s\n' '--opus' 'Latest Opus. This is the default.'
        printf '  %-20s%s\n' '--sonnet' \
            'Latest Sonnet: faster, for everyday questions.'
        printf '  %-20s%s\n' '--haiku' \
            'Latest Haiku: fastest, for quick lookups.'
        printf '  %-20s%s\n' '--effort LEVEL' \
            'How hard Claude thinks: low, medium, high, xhigh or max.'
        printf '  %-20s%s\n' '' 'Also written --effort=LEVEL.'
        printf '  %-20s%s\n' '' \
            'Without it, effortLevel in your settings applies.'
        printf '  %-20s%s\n' '-c, --continue' \
            'Follow up in the last conversation in this directory.'
        printf '  %-20s%s\n' '--quiet' \
            'Print only the answer, plus any errors and warnings.'
        printf '  %-20s%s\n' '--' \
            'End of options; everything after it is the query.'
        printf '  %-20s%s\n' '-h, --help' 'Show this help.'
        printf '\n  Model options pass Claude Code'\''s alias (--model opus, sonnet or haiku), which picks the\n'
        printf '  newest model in that family; what it resolves to depends on the provider, the CLI version\n'
        printf '  and any ANTHROPIC_DEFAULT_*_MODEL override. Options are read only before the query: the\n'
        printf '  first other word starts it. A query that starts with an option word needs -- first;\n'
        printf '  a quoted sentence is already query text:\n'
        printf '  %sclaudecmd -- --sonnet vs --haiku%s or %sclaudecmd "--continue: what does it do?"%s\n\n' "$c" "$r" "$c" "$r"

        printf '%sHOW THE QUERY IS READ%s\n' "$h" "$r"
        printf '  %-16s%s\n' 'Arguments' 'Joined with spaces into one query.'
        printf '  %-16s%s\n' 'Triple quotes' \
            'Every line between the two """ lines is the query.'
        printf '  %-16s%s\n' 'No arguments' \
            'All of stdin is the query: a heredoc, a pipe or a file.'
        printf '  %-16s%s\n' 'Both' \
            'The arguments are the query and Claude Code adds stdin on the'
        printf '  %-16s%s\n\n' '' \
            'lines after it, which suits "review this diff" requests.'

        _aicmd_help_multiline claudecmd 'Claude Code' "$h" "$c" "$r"

        printf '%sEXAMPLES%s\n' "$h" "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" \
            'claudecmd "What does src/main.py do?"' "$r" "$d" \
            'one-line question' "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" \
            'claudecmd explain the build steps in this repo' "$r" "$d" \
            'plain words need no quotes' "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" \
            'claudecmd "-v flag: what does it change here?"' "$r" "$d" \
            'a leading dash is sent as text' "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" \
            'claudecmd "What changed in the latest Node.js LTS?"' "$r" "$d" \
            'searches the web' "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" \
            'git diff | claudecmd "Review this diff for bugs"' "$r" "$d" \
            'command output added after the query' "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" \
            'claudecmd "Find the error" < /tmp/build.log' "$r" "$d" \
            'file added after the query' "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" \
            'claudecmd < /home/jman/tmp/prompt.md' "$r" "$d" \
            'the whole file is the query' "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" \
            'claudecmd "Audit this project" > review.md' "$r" "$d" \
            'save the answer; progress stays on screen' "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" \
            '(cd ~/tmp/project && claudecmd "Map this codebase")' "$r" "$d" \
            'run in another directory' "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" \
            'claudecmd --haiku "What port does sshd use?"' "$r" "$d" \
            'quick answer from Haiku' "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" \
            'claudecmd --sonnet --effort low "Explain this error"' "$r" "$d" \
            'Sonnet, light thinking' "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" \
            'claudecmd -c "And what about the other file?"' "$r" "$d" \
            'follow up on the last answer' "$r"
        printf '  %s%-53s%s %s%s%s\n' "$c" 'claudecmd --effort max """' "$r" \
            "$d" 'options work with """ too' "$r"
        printf '  %s%-53s%s %s%s%s\n\n' "$c" \
            'claudecmd --quiet "Summarize README.md" > sum.md' "$r" "$d" \
            'no progress, just the answer' "$r"

        printf '%sWHAT IT RUNS%s\n' "$h" "$r"
        printf '  %swith arguments%s\n' "$d" "$r"
        printf '    %s~/miniconda3/bin/python -I ~/.bash_functions.d/claudecmd_progress.py \\%s\n' "$c" "$r"
        printf '    %s  claude -p --output-format stream-json --verbose --include-partial-messages \\%s\n' "$c" "$r"
        printf '    %s  --model opus [--effort LEVEL] [--continue] \\%s\n' \
            "$c" "$r"
        printf '    %s  --permission-mode dontAsk \\%s\n' "$c" "$r"
        printf '    %s  --allowedTools "WebSearch" "WebFetch" "Grep" "Glob" "Bash" \\%s\n' "$c" "$r"
        printf \
            '    %s  --disallowedTools "Edit" "Write" "NotebookEdit" \\%s\n' \
            "$c" "$r"
        printf '    %s  -- "query"%s\n' "$c" "$r"
        printf '  %swith stdin only%s\n' "$d" "$r"
        printf '    %sthe same command without -- "query"; claude -p reads the query from stdin%s\n\n' "$d" "$r"
        printf '  %-28s%s\n' 'claudecmd_progress.py' \
            'Starts claude, shows its progress on stderr and prints only'
        printf '  %-28s%s\n' '' 'the final answer on stdout.'
        printf '  %-28s%s\n' '-p' \
            'Prints the answer and exits instead of opening a session.'
        printf '  %-28s%s\n' '--output-format stream-json' \
            'Sends each step as a JSON event the moment it happens.'
        printf '  %-28s%s\n' '--verbose' 'Required with stream-json in -p mode.'
        printf '  %-28s%s\n' '--include-partial-messages' \
            'Adds events while thinking and text are being written.'
        printf '  %-28s%s\n' '--permission-mode dontAsk' \
            'Denies every tool call that would ask for permission.'
        printf '  %-28s%s\n' '--allowedTools' \
            'Pre-approves web searches, web page fetches, searches of'
        printf '  %-28s%s\n' '' \
            'file contents (Grep) and file names (Glob), and every shell'
        printf '  %-28s%s\n' '' 'command (Bash).'
        printf '  %-28s%s\n' '--disallowedTools' \
            'Blocks the Edit, Write and NotebookEdit tools.'
        printf '  %-28s%s\n' '--' \
            'A query starting with - or a claude subcommand name stays text;'
        printf '  %-28s%s\n' '' \
            'without it, claude -p "-v flag" prints the version.'
        printf '  %-28s%s\n\n' 'stdin' \
            'Capped at 10 MB by Claude Code; a single argument at 128 KiB.'

        printf '%sPERMISSIONS%s\n' "$h" "$r"
        printf '  Bash is pre-approved, so Claude can run any shell command without asking, including ones\n'
        printf '  that write, delete, commit or push. %sclaudecmd is not a read-only sandbox%s the way codexcmd\n' "$y" "$r"
        printf '  is: blocking Edit and Write only stops the file tools, not the shell. Deny and ask rules\n'
        printf '  in your settings still win over the pre-approval; dontAsk turns an ask rule, such as\n'
        printf '  Bash(git reset:*) in ~/.claude/settings.json, into a denial. Tools your permissions.allow\n'
        printf '  rules approve also run. Your CLAUDE.md files, hooks, plugins and (unless --effort is given)\n'
        printf '  effort level load as in any claude session; the model always comes from the options above.\n\n'

        printf '%sPROGRESS%s\n' "$h" "$r"
        printf '  While Claude works, stderr shows each step as it happens: every tool call with its\n'
        printf '  command, query, URL or path and how it ended (ok or error, time taken, lines returned),\n'
        printf '  how long each thinking pass took, and text Claude writes between tool calls, marked\n'
        printf '  with |. On a terminal, a status line at the bottom names the current step (waiting for\n'
        printf '  Claude, thinking, writing, running Bash) with its elapsed time and the total. The timer\n'
        printf '  shows the display is alive; it is not a percentage or proof that Claude is moving forward.\n'
        printf '  Claude Code 2.1.319 sends empty thinking blocks in -p mode, so the thinking itself is not\n'
        printf '  shown, only that it happened and for how long. The answer is printed to stdout once,\n'
        printf '  after Claude finishes. NO_COLOR turns colors off; TERM=dumb, or stderr sent to a file,\n'
        printf '  gives plain lines with no status line.\n\n'

        printf '%sNOTES%s\n' "$h" "$r"
        printf '  Claude Code works in the current directory. The answer goes to stdout; progress goes to stderr.\n'
        printf '  Quote any query containing punctuation bash treats specially: '\'' " ` $ * ? ; & | ( ) < > #\n'
        printf '  Running claudecmd with no query at a terminal shows this help.\n\n'

        printf '%sEXIT STATUS%s\n' "$h" "$r"
        printf '  %-8s%s\n' '0' \
            'Help was shown, or Claude Code finished with an answer.'
        printf '  %-8s%s\n' '1' 'Claude returned an error or no answer, or the progress runner is missing.'
        printf '  %-8s%s\n' '2' 'No query, an empty query, or a bad option (two models, unknown effort).'
        printf '  %-8s%s\n' '130' 'Cancelled with Ctrl-C.'
        printf '  %-8s%s\n' 'other' 'Exit status of claude itself.'
    } >&"$fd"
}

# claudecmd "query": run a non-interactive Claude Code query from any directory,
# reading the query exactly as codexcmd does. claude has no `-` stdin marker:
# with no prompt argument, `claude -p` reads the prompt from stdin. `--` is
# required, not just defensive: without it claude parses a query such as
# "-v flag" as its own --version option. Bash is pre-approved, so Claude can run
# any shell command and this is not read-only; deny and ask rules still win.
# claudecmd_progress.py starts claude with stream-json output, because text mode
# prints nothing until the end and a long run looks hung; it shows progress on
# stderr and prints only the final answer on stdout. The stream, model, effort
# and continue flags come before the variadic tool lists so those lists cannot
# swallow them. --model always gets an alias (opus by default) so the model does
# not depend on each PC's settings.
claudecmd() {
    local query python runner model effort effort_shown effort_given \
        continue_session arg
    local -a claude_options=() runner_options=()
    python=$HOME/miniconda3/bin/python
    runner=$HOME/.bash_functions.d/claudecmd_progress.py
    model=''
    effort=''
    effort_given=false
    continue_session=false
    runner_options=()
    # Options are exact tokens before the query; the first other word starts the
    # query, so a query such as "-v flag" stays text, as it did before options
    # existed.
    while [[ $# -gt 0 ]]; do
        arg=$1
        case $arg in
            -h | --help)
                _claudecmd_help 1
                return 0
                ;;
            --opus | --sonnet | --haiku)
                if [[ -n $model && $model != "${arg#--}" ]]; then
                    _aicmd_error claudecmd \
                        "choose one model, not --$model and $arg."
                    return 2
                fi
                model=${arg#--}
                ;;
            --effort=* | --effort)
                if [[ $arg == --effort ]]; then
                    if [[ $# -lt 2 ]]; then
                        _aicmd_error claudecmd '--effort needs a level: low, medium, high, xhigh or max.'
                        return 2
                    fi
                    effort=$2
                    shift
                else
                    effort=${arg#--effort=}
                fi
                # Checked here, not after the loop, so a later --effort cannot
                # hide a bad one and a mistyped level cannot swallow the next
                # option unnoticed.
                case $effort in
                    low | medium | high | xhigh | max) ;;
                    *)
                        printf -v effort_shown '%q' "$effort"
                        _aicmd_error claudecmd "unknown effort level $effort_shown; use low, medium, high, xhigh or max."
                        return 2
                        ;;
                esac
                effort_given=true
                ;;
            -c | --continue)
                continue_session=true
                ;;
            --quiet)
                runner_options=(--quiet)
                ;;
            --)
                shift
                break
                ;;
            *)
                break
                ;;
        esac
        shift
    done
    claude_options=(
        --output-format stream-json --verbose --include-partial-messages
        --model "${model:-opus}"
    )
    if [[ $effort_given == true ]]; then
        claude_options+=(--effort "$effort")
    fi
    if [[ $continue_session == true ]]; then
        claude_options+=(--continue)
    fi
    claude_options+=(
        --permission-mode dontAsk
        --allowedTools "WebSearch" "WebFetch" "Grep" "Glob" "Bash"
        --disallowedTools "Edit" "Write" "NotebookEdit"
    )
    if [[ ! -x $python || ! -r $runner ]]; then
        _aicmd_error claudecmd \
            "cannot show progress: $python or $runner is missing."
        return 1
    fi
    if [[ $# -eq 0 ]]; then
        if [[ -t 0 ]]; then
            _claudecmd_help 2
            return 2
        fi
        query=$(cat)
        if [[ -z "${query//[[:space:]]/}" ]]; then
            _aicmd_error claudecmd 'the query on stdin is empty.'
            return 2
        fi
    elif [[ -z "${*//[[:space:]]/}" ]]; then
        _aicmd_error claudecmd 'the query is empty.'
        return 2
    fi
    if [[ $# -eq 0 ]]; then
        printf '%s\n' "$query" | "$python" -I "$runner" "${runner_options[@]}" \
            claude -p "${claude_options[@]}"
        return
    fi
    "$python" -I "$runner" "${runner_options[@]}" claude -p \
        "${claude_options[@]}" -- "$*"
}

claude_code_search() {
    local output status
    if ! jq -e '.scripts["type-check"] | type=="string"' package.json \
        >/dev/null; then
        printf 'Expected a type-check script in package.json.\n' >&2
        return 1
    fi
    status=0
    output=$(npm run type-check --silent 2>&1) || status=$?
    if [[ -n ${1-} ]]; then
        grep --color=auto -E -- "$1" <<< "$output" || {
            if ((status)); then printf 'Type check failed (exit %d).\n' \
                "$status" >&2; fi
            return 1
        }
    else
        printf '%s\n' "$output"
    fi
    return "$status"
}

alias ccs='claude_code_search'

add_claude_mcp() (
    local status
    set +x
    if [[ -z ${CONTEXT7_API_KEY-} || ${CONTEXT7_API_KEY@a} != *x* ]]; then
        printf 'Export CONTEXT7_API_KEY before starting Claude Code.\n' >&2
        return 1
    fi
    status=0
    claude mcp add sequential-thinking -- npx \
        @modelcontextprotocol/server-sequential-thinking || status=1
    # Claude expands the reference on connection. Keep the value out of argv and
    # the stored header.
    claude mcp add --transport http context7 https://mcp.context7.com/mcp \
        --header "CONTEXT7_API_KEY: \${CONTEXT7_API_KEY}" || status=1
    claude mcp add playwright -- npx @playwright/mcp@latest || status=1
    return "$status"
)

alias acm='add_claude_mcp'

# Choose a provider switcher, then enter its arguments with shell-style quoting.
switch_provider() {
  local choice script arguments provider_python
  provider_python="$HOME/miniconda3/bin/python"

  printf '1) Codex\n2) Claude Code\nq) Cancel\n\n'
  while true; do
    IFS= read -r -p 'Input: ' choice || {
      printf '\nCancelled.\n'
      return 1
    }
    case "$choice" in
      1) script="$HOME/.codex/switch_provider_codex.py"; break ;;
      2) script="$HOME/.claude/switch_provider_claude.py"; break ;;
      q|Q) printf 'Cancelled.\n'; return 0 ;;
      *) printf 'Please choose 1, 2, or q.\n' ;;
    esac
  done

  if [[ -t 1 ]]; then
    clear || :
  fi

  if [[ ! -x "$provider_python" || ! -f "$script" || ! -r "$script" ]]; then
    printf 'Cannot run switcher: check %s and %s.\n' "$provider_python" \
        "$script" >&2
    return 1
  fi

  case "$choice" in
    1)
      printf '\nCODEX\n-----\n\n--openai      Use OpenAI\n'
      ;;
    2) printf '\nCLAUDE CODE\n-----------\n\n--claude      Use Anthropic\n' ;;
  esac
  printf '%s\n' '--glm         Use Z.ai GLM'
  printf '%s\n' '--status      Show current provider'
  printf '%s\n' '--set-key     Enter your Z.ai API key'
  printf '%s\n' '--help        Show all options'
  printf '\nEXAMPLES\n\n'
  printf '%-22s%s\n' '--glm --effort high' 'Switch to GLM with high effort'
  printf '%-22s%s\n' '--set-key' 'Enter API key in a hidden prompt'
  printf '\nType arguments below, or press Enter to cancel.\n\n'
  IFS= read -e -r -p 'Arguments > ' arguments || {
    printf '\nCancelled.\n'
    return 1
  }

  # shlex preserves quoted arguments without eval, globbing, or command
  # expansion. exec retains stdin for the switcher's own prompts and propagates
  # its exit code.
  "$provider_python" -c '
import os
import shlex
import sys

try:
    arguments = shlex.split(sys.argv[2])
except ValueError as error:
    print(f"Invalid argument quoting: {error}", file=sys.stderr)
    sys.exit(2)
if not arguments:
    print("Cancelled.")
    sys.exit(0)
os.execv(sys.executable, [sys.executable, sys.argv[1], *arguments])
' "$script" "$arguments"
}


# ==============================================================================
# OPENCODE
# ==============================================================================

# The launcher lives only on JSERVERPC.
if [[ $HOSTNAME == JSERVERPC ]]; then
run-opencode() {
    local launcher arg
    launcher="$HOME/tmp/local_llm_projects/strata-engine/run-opencode.sh"
    # The launcher enables --auto and defaults to its own checkout unless given
    # a path.
    for arg in "$@"; do
        case $arg in
            -c|--continue|--auto|--no-auto) ;;
            -h|--help)
                printf '%s\n' 'Usage: run-opencode [-c|--continue] [--no-auto] [directory]' \
                    'Open the current directory by default. Relative paths start here.' \
                    'Use -c to resume the last session. Auto-approval is on unless denied.'
                return 0
                ;;
            *) "$launcher" "$@"; return ;;
        esac
    done
    "$launcher" "$@" .
}
fi


# ==============================================================================
# OPENROUTER
# ==============================================================================

# Prints the newest DeepSeek Flash model on OpenRouter, ranked by version and
# then by release time, never older than the floor. The four-digit suffix is a
# month and day without a year, so only the catalog's release time can order
# releases across a new year. The model list is free and needs no key.
_deepseek_flash_model() {
    local floor json newest
    floor=deepseek/deepseek-v4.1-flash-1214
    if ! json=$(curl -fsS --max-time 5 --user-agent "${USER_AGENT:-}" \
            https://openrouter.ai/api/v1/models 2>/dev/null) ||
        ! newest=$(jq -r '
            def flash: "^deepseek/deepseek-v(?<major>[0-9]+)"
                + "(\\.(?<minor>[0-9]+))?-flash(-[0-9]{4})?$";
            [.data[] | select(.id | test(flash))
                | {id, rank: (.id | capture(flash)
                    | [(.major | tonumber), ((.minor // "0") | tonumber)])
                    + [.created]}
                # 1797250980 is the release time of the floor model.
                | select(.rank > [4, 1, 1797250980])]
            | max_by(.rank).id // ""' <<<"$json" 2>/dev/null); then
        printf 'Cannot read the OpenRouter model list; using %s.\n' \
            "$floor" >&2
        newest=''
    fi
    printf '%s\n' "${newest:-$floor}"
}

deepseek() {
    local i session state default_role model effort precision zdr heading \
        command value reset
    local -a role=()
    model=''
    effort=high
    precision=fp8
    zdr=on
    default_role=review
    role=(--role "$default_role")
    session=''
    for ((i = 1; i <= $#; i++)); do
        case ${!i} in
            --) break ;;
            -m|--model) ((i += 1)); model=${!i-} ;;
            --model=*) model=${!i#*=} ;;
            -q|--query|-f|--file|-s|--system-prompt) ((i += 1)) ;;
            --role) role=(); ((i += 1)) ;;
            --role=*) role=() ;;
            --session) ((i += 1)); session=${!i-} ;;
            --session=*) session=${!i#*=} ;;
            -h|--help)
                heading='' command='' value='' reset=''
                if [[ -t 1 && ! -v NO_COLOR && ${TERM-} != dumb ]]; then
                    heading=$'\033[1;36m'
                    command=$'\033[1;32m'
                    value=$'\033[1;33m'
                    reset=$'\033[0m'
                fi
                cat <<EOF
${heading}DEEPSEEK V4.1 FLASH${reset} (OpenRouter)

  ${heading}Usage${reset}  ${command}deepseek${reset} [OPTIONS] "QUESTION"
         ${command}deepseek${reset} [OPTIONS] ${command}-q${reset} ${value}TEXT${reset}

${heading}OPTIONS${reset}
  ${command}    --role${reset} ${value}plain|review${reset}    Default: $default_role. Use plain for a direct answer.
  ${command}-f, --file${reset} ${value}FILE${reset}            Repeat for each file or quoted pattern.
  ${command}-q, --query${reset} ${value}TEXT${reset}           Use -q - to read from stdin.
  ${command}-s, --system-prompt${reset} ${value}TEXT${reset}   Add instructions from text or @FILE.
  ${command}    --session${reset} ${value}NAME${reset}         Save or resume a chat. Omit -s and --role
                             on follow-ups.
  ${command}-h, --help${reset}                 Show this menu and exit.

${heading}REASONING AND ROUTING${reset}
  ${command}    --hide-reasoning${reset}       Hide reasoning on stderr.
  ${command}    --max-output-tokens${reset} ${value}N${reset}  Positive token limit including reasoning.
  ${command}-p, --provider${reset} ${value}TAG${reset}         Repeat for more providers.
  ${command}    --any-provider${reset}         Ignore saved providers. Omit -p.
  ${command}    --service-tier${reset} ${value}TIER${reset}    default, flex, priority, fast or ultrafast.
  ${command}    --preflight${reset}            Check endpoint health. Omit --service-tier.
  ${command}    --preflight-strict${reset}     With --preflight, require a healthy route.

${heading}DEFAULT SETTINGS${reset}
  ${value}Model${reset}        ${model:-Newest DeepSeek Flash, at least deepseek/deepseek-v4.1-flash-1214}
  ${value}Role${reset}         $default_role
  ${value}Effort${reset}       $effort
  ${value}Precision${reset}    $precision
  ${value}ZDR${reset}          $zdr

${heading}EXAMPLES${reset}
  ${command}deepseek -f old.rs -f new.rs "Compare"${reset}  Review two files.
  ${command}deepseek --role plain "What is FP8?"${reset}    Ask a regular question.
  ${command}git diff | deepseek -${reset}                   Review unstaged changes.

OpenRouter bills each question. For all options, see ${command}openrouter-cli --help${reset}.
EOF
                return
                ;;
        esac
    done

    # A saved session keeps its original role and rejects a new --role.
    if [[ -n $session ]]; then
        state=${XDG_STATE_HOME-}
        [[ $state == /* ]] || state=$HOME/.local/state
        state=$state/openrouter-cli
        if [[ -n ${OPENROUTER_CLI_HOME-} ]]; then
            state=$OPENROUTER_CLI_HOME/state
        fi
        if [[ -f $state/sessions/$session.json ]]; then role=(); fi
    fi

    [[ -n $model ]] || model=$(_deepseek_flash_model)
    openrouter-cli -m "$model" -e "$effort" --zdr "$zdr" -Q "$precision" \
        "${role[@]}" "$@"
}


# Prints deep's help, in color only when stdout is a terminal and NO_COLOR is
# unset.
_deep_help() {
    local c h r v
    c=''
    h=''
    r=''
    v=''
    if [[ -t 1 && ! -v NO_COLOR && ${TERM-} != dumb ]]; then
        h=$'\033[1;36m'
        c=$'\033[1;32m'
        v=$'\033[1;33m'
        r=$'\033[0m'
    fi
    cat <<EOF
${h}DEEP${r}  Exhaustive improvement review of code by an outside model

${h}USAGE${r}
  ${c}deep${r} [OPTIONS] [${v}PATH${r}...] [${c}--${r} ${v}OPENROUTER-CLI OPTIONS${r}]

  Sends the files to review with a fixed brief that asks for every meaningful correction,
  simplification and improvement, ranked and written for Claude Code or Codex to implement.
  With no PATH it reviews the current folder.

${h}PATHS${r}
  ${v}FILE${r}             Attached as given.
  ${v}FOLDER${r}           Its text files: tracked and untracked-but-not-ignored files in a git
                   checkout, otherwise every file outside build, cache and dependency folders.
  ${v}'PATTERN'${r}        A quoted wildcard, expanded by openrouter-cli.

  Inside folders it skips binary and empty files, files over 1 MiB, symlinks, lock files,
  minified files and secret-looking names (.env, *.pem, *.key, id_rsa*, *secret*,
  *credentials*, .netrc, .npmrc, .pypirc).

${h}OPTIONS${r}
  ${c}-c, --context${r} ${v}TEXT${r}       Project facts or a focus added to the brief. ${v}@FILE${r} reads a file.
  ${c}-x, --exclude${r} ${v}PATTERN${r}    Skip folder files whose path or name matches. Repeatable.
  ${c}-m, --model${r} ${v}MODEL${r}        Model to ask. Default: newest DeepSeek Flash, at least
                           deepseek/deepseek-v4.1-flash-1214.
  ${c}-e, --effort${r} ${v}LEVEL${r}       Reasoning effort. Default: high.
  ${c}-Q, --quant${r} ${v}FORMAT${r}       Provider precision, or ${v}any${r}. Default: fp8.
  ${c}-n, --dry-run${r}            List the files, brief and command without sending. Free.
  ${c}-h, --help${r}               Show this help.
  ${c}--${r}                       Pass everything after it to openrouter-cli (${c}-p${r} ${v}TAG${r},
                           ${c}--session${r} ${v}NAME${r}, ${c}--preflight${r} ...).

${h}EXAMPLES${r}
  ${c}deep${r}                                   Review the current folder.
  ${c}deep -n src${r}                            See what would be sent, free.
  ${c}deep src tests -x 'fixtures'${r}           Two folders, without test fixtures.
  ${c}deep -c 'Focus on the parser' cli.py${r}   One file with a focus.
  ${c}deep -c @notes.md . | tee review.md${r}    Save the answer as it prints.
  ${c}deep . -- -p deepinfra/fp8${r}             Send to one provider.

${h}NOTES${r}
  OpenRouter bills each review. The answer goes to stdout, reasoning to stderr. Always sent:
  --role review, --zdr on, --max-output-tokens 307200.
EOF
}

# Asks an outside model for an exhaustive improvement review of files and
# folders. Folders are expanded here because openrouter-cli attaches only
# regular text files, and a single binary or oversized file would refuse the
# whole call.
deep() {
    local arg opt value model effort quant context dry_run name base size \
        total max_bytes skipped_binary skipped_large skipped_excluded query \
        pattern matched arg_bytes arg_limit LC_ALL
    local -a paths=() excludes=() files=() listed=() file_args=() \
        quant_args=() passthrough=() skip_names=()
    model=''
    effort=high
    quant=fp8
    context=''
    dry_run=0
    opt=''
    total=0
    skipped_binary=0
    skipped_large=0
    skipped_excluded=0
    max_bytes=${OPENROUTER_CLI_MAX_FILE_BYTES:-1048576}
    skip_names=('.env' '.env.*' '*.pem' '*.key' '*.p12' '*.pfx' 'id_rsa*' \
        'id_ed25519*' 'id_ecdsa*' '.netrc' '.npmrc' '.pypirc' '*secret*' \
        '*credentials*' '*.lock' 'package-lock.json' 'npm-shrinkwrap.json' \
        'pnpm-lock.yaml' '*.min.js' '*.min.css' '*.map')

    while (($# > 0)); do
        arg=$1
        case $arg in
            -h|--help) _deep_help; return 0 ;;
            -n|--dry-run) dry_run=1 ;;
            -c|--context|-x|--exclude|-m|--model|-e|--effort|-Q|--quant)
                if (($# < 2)); then
                    _aicmd_error deep "$arg needs a value."
                    return 2
                fi
                opt=$arg
                value=$2
                shift
                ;;
            --context=*|--exclude=*|--model=*|--effort=*|--quant=*)
                opt=${arg%%=*}
                value=${arg#*=}
                ;;
            --help=*|--dry-run=*)
                _aicmd_error deep "${arg%%=*} takes no value."
                return 2
                ;;
            -[a-zA-Z]=*)
                _aicmd_error deep "write ${arg%%=*} VALUE, not $arg."
                return 2
                ;;
            --)
                shift
                passthrough=("$@")
                break
                ;;
            -?*)
                _aicmd_error deep "unknown option: $arg"
                return 2
                ;;
            *) paths+=("$arg") ;;
        esac
        if [[ -n $opt ]]; then
            if [[ -z $value ]]; then
                _aicmd_error deep "$opt needs a value."
                return 2
            fi
            case $opt in
                -c|--context) context=$value ;;
                -x|--exclude) excludes+=("$value") ;;
                -m|--model) model=$value ;;
                -e|--effort) effort=$value ;;
                -Q|--quant) quant=$value ;;
            esac
            opt=''
        fi
        shift
    done
    [[ -n $model ]] || model=$(_deepseek_flash_model)

    if [[ $context == @* ]]; then
        if [[ ! -f ${context#@} || ! -r ${context#@} ]]; then
            _aicmd_error deep "cannot read context file ${context#@}."
            return 2
        fi
        context=$(<"${context#@}")
    fi
    if [[ $quant != any ]]; then
        quant_args=(-Q "$quant")
    fi
    if ((${#paths[@]} == 0)); then
        paths=(.)
    fi

    for arg in "${paths[@]}"; do
        if [[ -d $arg ]]; then
            listed=()
            if git -C "$arg" rev-parse --is-inside-work-tree &>/dev/null; then
                mapfile -d '' -t listed < <(git -C "$arg" ls-files -z --cached \
                    --others --exclude-standard)
            else
                mapfile -d '' -t listed < <(cd -- "$arg" && find . \( \
                    -name .git -o -name node_modules -o -name .venv \
                    -o -name venv -o -name __pycache__ -o -name .mypy_cache \
                    -o -name .pytest_cache -o -name .ruff_cache -o -name .tox \
                    -o -name .cache -o -name .next -o -name target \
                    -o -name dist -o -name build \) \
                    -prune -o -type f -printf '%P\0')
            fi
            for name in "${listed[@]}"; do
                name=${arg%/}/$name
                name=${name#./}
                # Symlinks are skipped because openrouter-cli would send their
                # target, which can lie outside the folder being reviewed.
                if [[ -L $name || ! -f $name ]]; then
                    continue
                fi
                base=${name##*/}
                matched=0
                # The patterns are matched unquoted on purpose: they are globs.
                # shellcheck disable=SC2053
                for pattern in "${skip_names[@]}"; do
                    if [[ $base == $pattern ]]; then
                        matched=1
                        break
                    fi
                done
                # shellcheck disable=SC2053
                for pattern in "${excludes[@]}"; do
                    if [[ $name == $pattern || $base == $pattern || \
                        $name == $pattern/* || $name == */$pattern/* ]]; then
                        matched=1
                        break
                    fi
                done
                if ((matched == 1)); then
                    ((skipped_excluded += 1))
                    continue
                fi
                size=$(stat -c %s -- "$name")
                if ((size > max_bytes)); then
                    ((skipped_large += 1))
                    continue
                fi
                if ! LC_ALL=C grep -Iq . -- "$name"; then
                    ((skipped_binary += 1))
                    continue
                fi
                files+=("$name")
                ((total += size))
            done
        elif [[ -e $arg ]]; then
            files+=("$arg")
            size=$(stat -L -c %s -- "$arg")
            ((total += size))
        elif [[ $arg == *[*?[]* ]]; then
            files+=("$arg")
        else
            _aicmd_error deep "no such file or folder: $arg"
            return 2
        fi
    done

    if ((${#files[@]} == 0)); then
        _aicmd_error deep \
            "nothing to review: no text files found in ${paths[*]}."
        return 1
    fi
    # Reserve space for the environment, query, options and argv pointers.
    arg_limit=$(getconf ARG_MAX) || return
    arg_bytes=$(env -0 | wc -c) || return
    LC_ALL=C
    for name in "${files[@]}"; do
        (( arg_bytes += ${#name} + 20 ))
        if (( arg_bytes + 65536 >= arg_limit )); then
            _aicmd_error deep "too many file paths for one command. Select a smaller folder."
            return 2
        fi
        file_args+=(-f "$name")
    done

    query="Review all attached code and related materials, exhaustively and critically, and find everything that can be meaningfully corrected, simplified, optimized, strengthened or otherwise improved. Your response goes directly to Claude Code or Codex for implementation, so it must be self-contained, technically accurate and actionable without guesswork.

First understand the intended purpose, behavior, requirements, constraints, execution flow, dependencies and interactions. Then challenge every assumption, architectural decision, design pattern and implementation choice instead of presuming it correct or optimal; working code, passing tests and existing documentation prove nothing on their own. Look for anything wrong, inefficient, redundant, ambiguous, obsolete, fragile, needlessly complex, incomplete, missing or unnecessary, across correctness, security, performance, reliability, architecture, scalability, maintainability, readability, resource use, concurrency, error handling, compatibility, portability, dependencies, configuration, testing, documentation and best practices, and beyond these categories, conventional approaches and obvious defects. Inspect implementations, trace execution, verify assumptions, run tests and measure performance wherever practical, and address root causes rather than symptoms.

For each recommendation: name the exact code or material; describe its current behavior and why it falls short; give precise implementation instructions, with code examples where useful; justify the solution against the alternatives you weighed, covering trade-offs, effort, downstream effects, compatibility, dependencies and regression risk; and give a test procedure with measurable acceptance criteria. Preserve intended behavior unless you justify changing it.

Merge related findings, resolve conflicts between them, rank them by severity, impact, confidence, effort and risk, and give the implementation order. Back each finding with evidence and label it verified, unverified or subjective preference. State what you could not inspect, test or validate. Never fabricate findings, assumptions, measurements or verification results.

Recommend only changes with genuine value: no premature optimization, needless abstraction, overengineering or unjustified dependencies. Recommend substantial refactoring, replacement, removal or redesign without hesitation when the evidence justifies it, and report every meaningful improvement whatever its size or kind. Aim for the highest quality reasonably attainable within the applicable requirements and constraints."
    if [[ -n $context ]]; then
        query+=$'\n\nContext from the project owner:\n'"$context"
    fi

    if ((dry_run == 1)); then
        printf '%s\n' "${files[@]}"
        printf '\n%d files, %d KiB. Skipped: %d excluded, %d over %d bytes, %d binary or empty.\n\n' "${#files[@]}" $(((total + 1023) / 1024)) "$skipped_excluded" "$skipped_large" "$max_bytes" "$skipped_binary"
        printf '%s\n\n' "$query"
        printf '%q ' openrouter-cli -m "$model" -e "$effort" \
            "${quant_args[@]}" --zdr on --max-output-tokens 307200 \
            --role review "${file_args[@]}" "${passthrough[@]}" --query QUERY
        printf '\n'
        return 0
    fi

    if [[ -t 1 ]]; then
        clear
    fi
    printf 'deep: %d files, %d KiB to %s. Skipped: %d excluded, %d too large, %d binary or empty.\n' "${#files[@]}" $(((total + 1023) / 1024)) "$model" "$skipped_excluded" "$skipped_large" "$skipped_binary" >&2
    openrouter-cli -m "$model" -e "$effort" "${quant_args[@]}" --zdr on \
        --max-output-tokens 307200 --role review "${file_args[@]}" \
        "${passthrough[@]}" --query "$query"
}


# ==============================================================================
# MODEL JOBS
# ==============================================================================

_llm_status_once() {
  "$HOME/miniconda3/bin/python" -I - "$1" <<'PY'
import glob
import json
import os
import subprocess
import sys
import time

RECENT_SECONDS = int(sys.argv[1]) * 3600
QUIET_LIMIT = 120
NOW = time.time()
HOME = os.path.expanduser("~")
STATUS_PLACES = ["/tmp/PLAN_REVIEW.*", f"{HOME}/.claude/plans", f"{HOME}/.codex/plans"]
TOOLS = {"codex": "codex", "openrouter": "openrouter-cli"}
INSTALLED = (f"{HOME}/.local/bin/", "/usr/local/bin/", "/usr/bin/")
COLOR = sys.stdout.isatty() and "NO_COLOR" not in os.environ
PAINT = {"OK": "32", "SILENT": "33", "STALLED?": "31", "OVERTIME": "31", "DEAD": "31",
         "done": "32", "failed": "31"}


def paint(word):
    code = PAINT.get(word)
    return f"\033[{code}m{word}\033[0m" if COLOR and code else word


def span(seconds):
    seconds = int(max(seconds, 0))
    minutes, seconds = divmod(seconds, 60)
    hours, minutes = divmod(minutes, 60)
    if hours:
        return f"{hours}h {minutes:02d}m"
    return f"{minutes}m {seconds:02d}s" if minutes else f"{seconds}s"


def processes():
    listing = subprocess.run(["ps", "-eo", "pid=,ppid=,etimes=,args="],
                             capture_output=True, text=True, errors="replace", timeout=5, check=True).stdout
    rows = []
    for line in listing.splitlines():
        parts = line.split(None, 3)
        if len(parts) == 4:
            rows.append((int(parts[0]), int(parts[1]), int(parts[2]), parts[3]))
    return rows


def last_line(path, *containing):
    """The last non-empty line, or the last one holding any of the given texts."""
    if not isinstance(path, str) or not path:
        return ""
    try:
        with open(path, "rb") as handle:
            offset = handle.seek(0, os.SEEK_END)
            partial = b""
            while offset:
                size = min(offset, 65536)
                offset -= size
                handle.seek(offset)
                lines = (handle.read(size) + partial).split(b"\n")
                partial = lines.pop(0) if offset else b""
                for raw in reversed(lines):
                    line = raw.decode(errors="replace").strip()
                    if line and (not containing or any(term in line for term in containing)):
                        return line
    except (OSError, ValueError, TypeError):
        return ""
    return ""


def file_stat(path):
    if isinstance(path, str) and path:
        try:
            return os.stat(path)
        except (OSError, ValueError):
            return None
    return None


def number(value, default=0):
    try:
        result = float(value)
        if 0 <= result <= 1e12:
            return result
    except (TypeError, ValueError, OverflowError):
        return default
    return default


def option(words, *names):
    for index, word in enumerate(words[:-1]):
        if word in names:
            return words[index + 1]
    return ""


def describe(job):
    route = job.get("routing_args") or []
    if not isinstance(route, list):
        route = []
    provider = option(route + [""], "--provider", "--providers")
    model = job.get("requested_model", "?")
    effort = job.get("requested_effort", "?")
    return f"{model} at {effort} effort" + (f" via {provider}" if provider else "")


def width():
    try:
        return max(os.get_terminal_size().columns, 60)
    except OSError:
        return 120


def clip(text):
    text = str(text)
    limit = width() - 14
    return text if len(text) <= limit else text[: limit - 3] + "..."


rows = processes()
runners = {}
for pid, _parent, _elapsed, args in rows:
    if "helper_llms.py --run-job " in args:
        command = args.split("helper_llms.py --run-job ", 1)[1].split()
        if not command:
            continue
        run_dir = os.path.dirname(command[0])
        runners[run_dir] = pid
children = {}
for pid, parent, elapsed, args in rows:
    children.setdefault(parent, []).append((pid, elapsed, args))

status_files = set()
for place in STATUS_PLACES:
    status_files.update(glob.glob(f"{place}/*_status.json"))
for run_dir in runners:
    for name in ("job.taken.json", "job.json"):
        try:
            with open(os.path.join(run_dir, name)) as handle:
                job_file = json.load(handle)
        except (OSError, ValueError):
            continue
        if not isinstance(job_file, dict) or not all(
            isinstance(job_file.get(key), str) and job_file[key] for key in ("name", "out_dir")
        ):
            continue
        status_files.add(os.path.join(job_file["out_dir"], f"{job_file['name']}_status.json"))
        break

running, finished = [], []
for path in sorted(status_files):
    try:
        with open(path) as handle:
            status = json.load(handle)
    except (OSError, ValueError):
        continue
    if not isinstance(status, dict) or not isinstance(status.get("jobs"), dict):
        continue
    for reviewer, job in status["jobs"].items():
        if not isinstance(job, dict):
            continue
        entry = (status, reviewer, job)
        if job.get("state") == "running":
            running.append(entry)
        elif NOW - number(status.get("finished")) <= RECENT_SECONDS:
            finished.append(entry)

print(f"OUTSIDE MODEL CALLS   {time.strftime('%H:%M:%S')}")
print()
print(f"RUNNING: {len(running)}")
owned = set()
for status, reviewer, job in running:
    runner = runners.get(str(status.get("run_dir", "")))
    tool = TOOLS.get(reviewer, reviewer)
    alive = [child for child in children.get(runner, []) if tool in child[2]] if runner else []
    owned.update(child[0] for child in alive)
    elapsed = NOW - number(job.get("started") or status.get("created"), NOW)
    limit = number(status.get("timeout"))
    answer = file_stat(job.get("answer"))
    times = [item.st_mtime for item in (answer, file_stat(job.get("log"))) if item]
    quiet = NOW - max(times) if times else None
    if not alive:
        health, why = "DEAD", "its process is gone; the round still lists it as running"
    elif limit and elapsed > limit:
        health, why = "OVERTIME", f"past its {span(limit)} limit"
    elif quiet is not None and quiet <= QUIET_LIMIT:
        health, why = "OK", f"last output {span(quiet)} ago"
    elif reviewer == "openrouter" and not (answer and answer.st_size):
        health, why = "STALLED?", f"no progress line for {span(quiet or elapsed)}"
    else:
        health, why = "SILENT", f"alive, nothing written for {span(quiet or elapsed)}"
    print()
    print(f"  {reviewer}: {describe(job)}   (round {status.get('name')})")
    print(f"    health    {paint(health)}: {why}")
    of_limit = f" of {span(limit)} limit" if limit else ""
    print(f"    running   {span(elapsed)}{of_limit}")
    print(f"    last log  {clip(last_line(job.get('log', '')) or '(nothing yet)')}")
    print(f"    log file  {job.get('log', '?')}")

direct = []
for pid, parent, elapsed, args in rows:
    words = args.split()
    # Only the installed tools count: a test build of one of them is not an outside-model call.
    installed = [word for word in words[:2] if "/" not in word or word.startswith(INSTALLED)]
    names = {os.path.basename(word) for word in installed}
    is_codex = "codex-stream.py" in names or "codex" in names and "exec" in words[:4]
    if pid in owned or not ("openrouter-cli" in names or is_codex):
        continue
    if any("helper_llms.py" in other for other_pid, _p, _e, other in rows if other_pid == parent):
        continue
    tool = "codex" if is_codex else "openrouter"
    detail = [f"model {option(words, '-m', '--model') or 'default'}"]
    effort = option(words, "-e", "--effort")
    provider = option(words, "-p", "--provider")
    detail += [f"effort {effort}"] if effort else []
    detail += [f"provider {provider}"] if provider else []
    direct.append(f"  {tool}: {', '.join(detail)}   pid {pid}, running {span(elapsed)}")
if direct:
    print()
    print(f"STARTED OUTSIDE THE HELPER (no log to read): {len(direct)}")
    print("\n".join(direct))

if RECENT_SECONDS:
    print()
    print(f"FINISHED IN THE LAST {RECENT_SECONDS // 3600}h: {len(finished)}")
    finished.sort(key=lambda entry: number(entry[0].get("finished")), reverse=True)
    for status, reviewer, job in finished:
        state = str(job.get("state", "?"))
        took = span(number(job.get("seconds")))
        ended = time.strftime("%H:%M", time.localtime(number(status.get("finished"))))
        print()
        print(f"  {reviewer}: {describe(job)}   (round {status.get('name')}, ended {ended})")
        log = job.get("log", "")
        if state == "done":
            ending = last_line(job.get("answer", "")) or "(empty answer)"
        else:
            reason = last_line(log, "rror", "interrupted", "timed out")
            ending = reason or job.get("error", "")
        print(f"    result    {paint(state)} in {took}: {clip(ending)}")
        # Only openrouter-cli reports a cost; other logs can quote the words from an attachment.
        cost = last_line(log, "openrouter-cli: cost $") if reviewer == "openrouter" else ""
        if cost:
            print(f"    cost      {clip(cost.split('cost ', 1)[1])}")
        if state == "done":
            print(f"    answer    {job.get('answer', '?')}")
        else:
            print(f"    log file  {log or '?'}")
PY
}

llm_status() {
  local watch_seconds recent_hours
  watch_seconds=''
  recent_hours=2
  while (($# > 0)); do
    case "$1" in
      --watch=*) watch_seconds=${1#*=}
        [[ $watch_seconds =~ ^[1-9][0-9]*$ ]] || { printf \
            'Expected positive watch seconds.\n' >&2; return 2; } ;;
      -w|--watch)
        watch_seconds=5
        if [[ ${2-} =~ ^[0-9]+$ ]]; then
          watch_seconds=$2
          [[ $watch_seconds =~ ^[1-9][0-9]*$ ]] || { printf \
              'Expected positive watch seconds.\n' >&2; return 2; }
          shift
        fi
        ;;
      --recent=*) recent_hours=${1#*=}
        [[ $recent_hours =~ ^[0-9]+$ ]] || { printf \
            'Expected a number of hours.\n' >&2; return 2; } ;;
      -r|--recent)
        if [[ ! "${2:-}" =~ ^[0-9]+$ ]]; then
          printf 'llm_status: %s needs a number of hours\n' "$1" >&2
          return 2
        fi
        recent_hours="$2"; shift
        ;;
      -h|--help)
        printf '%s\n' \
          'Usage: llm_status [-w [SECONDS]] [-r HOURS]' \
          '' \
          '  (no options)     Show running outside-model calls and those finished in the last 2 hours' \
          '  -w [SECONDS]     Refresh every SECONDS (default 5) until Ctrl+C' \
          '  -r HOURS         How far back to list finished calls (0 hides them)' \
          '' \
          'HEALTH column:' \
          '  OK        wrote output in the last 2 minutes' \
          '  SILENT    running but quiet; normal for Codex, which prints nothing while thinking' \
          '  STALLED?  an OpenRouter call that stopped printing its 30-second progress lines' \
          '  OVERTIME  past the time limit of its round' \
          '  DEAD      marked as running, but its process is gone'
        return 0
        ;;
      *)
        printf 'llm_status: unknown option %s (see llm_status --help)\n' "$1" \
            >&2
        return 2
        ;;
    esac
    shift
  done

  if [[ -z "$watch_seconds" ]]; then
    _llm_status_once "$recent_hours"
    return
  fi
  while :; do
    clear || :
    _llm_status_once "$recent_hours" || return
    printf '\nRefreshing every %ss. Press Ctrl+C to stop.\n' "$watch_seconds"
    sleep "$watch_seconds" || return 0
  done
}

alias llms='llm_status'


# ==============================================================================
# API CREDENTIAL CHECKS
# ==============================================================================

# Read-only API credential and balance diagnostics.
testapi() (
    local mode color timeout override prompt provider action arg name reset \
        bold dim cyan green yellow red
    local -a pos=() jq_color=()
    # Subshell keeps helper functions, variables and shell options private.
    set +x
    set +e
    set +u
    set -o pipefail

    mode=summary
    color=auto
    timeout=15
    override=''
    prompt=0
    provider=''
    action=''
    reset=''
    bold=''
    dim=''
    cyan=''
    green=''
    yellow=''
    red=''

    _ta_colors() {
        reset='' bold='' dim='' cyan='' green='' yellow='' red=''
        jq_color=(-M)
        if [[ $color == always || ( $color == auto && -t 2 && -z ${NO_COLOR+x} \
            && ${TERM:-dumb} != dumb ) ]]; then
            reset=$'\e[0m'; bold=$'\e[1m'; dim=$'\e[2m'; cyan=$'\e[36m'
            green=$'\e[32m'; yellow=$'\e[33m'; red=$'\e[31m'
        fi
        if [[ $color == always || ( $color == auto && -t 1 && -z ${NO_COLOR+x} \
            && ${TERM:-dumb} != dumb ) ]]; then
            jq_color=(-C)
        fi
    }
    _ta_msg() { printf '%s%s%s\n' "$1" "$2" "$reset" >&2; }
    _ta_error() { _ta_msg "$red" "ERROR: $*"; }
    _ta_usage_error() { _ta_error "$*"; printf \
        'Run testapi --help for usage.\n' >&2; return 2; }
    _ta_help() {
        printf '%s%sTESTAPI%s  %sAPI credential diagnostics%s\n' "$bold" \
            "$cyan" "$reset" "$dim" "$reset"
        printf 'Read-only checks for Hugging Face and OpenRouter. No inference calls.\n\n'
        printf '%sUSAGE%s\n' "$bold" "$reset"
        printf '  testapi [provider [action]] [options]\n  testapi [all|status|menu|help] [options]\n\n'
        printf '%sCOMMANDS%s\n' "$bold" "$reset"
        printf '  %-24s %s\n' \
            'hf [whoami]' 'Hugging Face identity and token role' \
            'or [key|credits]' 'OpenRouter key details or account credits' \
            'all' 'Both standard checks; credits if management key is set' \
            'status, --test-keys' \
            'Show all three credential variables (no network)' \
            'menu' 'Open interactive menu (default without arguments)' \
            'help' 'Show this help screen'
        printf '\n%sOPTIONS%s\n' "$bold" "$reset"
        printf '  %-24s %s\n' \
            '-j, --json' 'Full response JSON (one object per API response)' \
            '-q, --quiet' 'Status only, no response body' \
            '--summary' 'Readable selected fields (default)' \
            '-e, --env NAME' 'Read key from a different shell variable' \
            '-t, --timeout SECONDS' \
            'Total timeout per request (default 15; 1-600)' \
            '--test-keys' 'Check all three key variables without API calls' \
            '--prompt' 'Prompt securely for a missing key on a terminal' \
            '--color' 'Force ANSI color' \
            '--no-color' 'Disable ANSI color (also honors NO_COLOR)' \
            '-h, --help' 'Show help'
        printf '\n%sCREDENTIAL VARIABLES%s\n' "$bold" "$reset"
        printf '  %-32s %s\n' HF_TOKEN 'Hugging Face access token' \
            OPENROUTER_API_KEY 'OpenRouter API key' \
            OPENROUTER_MANAGEMENT_API_KEY \
            'OpenRouter management key for account credits'
        printf '\n%sEXAMPLES%s\n' "$bold" "$reset"
        printf '  %s\n' 'testapi' 'testapi --test-keys' 'testapi hf --json' \
            'testapi openrouter key' 'testapi or credits --env OR_ADMIN_KEY' \
            'testapi all --quiet --timeout 10' \
            'testapi hf --env HF_TOKEN_STAGING --prompt'
        printf '\n%sEXIT CODES%s\n' "$bold" "$reset"
        printf '  0  Success          1  One or more checks failed\n  2  Usage error      3  Missing dependency\n  4  Missing or unusable credential\n  5  Network error    6  HTTP or unexpected response\n\n'
        printf '%sNOTES%s\n' "$bold" "$reset"
        printf '  --test-keys checks nonempty variables only; it does not authenticate them.\n  --env is valid for a single API check only.\n  For scripts, specify a complete command; no menu is opened without a TTY.\n  JSON output goes to stdout; API status messages go to stderr.\n  A valid key does not guarantee model access or sufficient credit.\n  Key allowance is different from the account credit balance.\n'
    }
    _ta_presence() {
        local n
        n=$1
        if [[ -n ${!n-} ]]; then
            printf '%sFOUND%s' "$green" "$reset"
        else
            printf '%sMISSING%s' "$yellow" "$reset"
        fi
    }
    _ta_status() {
        local n
        printf '%sCredential variables%s\n' "$bold" "$reset"
        for n in HF_TOKEN OPENROUTER_API_KEY OPENROUTER_MANAGEMENT_API_KEY; do
            printf '  %-34s ' "$n"; _ta_presence "$n"; printf '\n'
        done
    }
    _ta_deps() {
        local dep missing
        missing=0
        for dep in curl jq; do
            if ! command -v "$dep" >/dev/null 2>&1; then _ta_error \
                "Missing dependency: $dep"; missing=1; fi
        done
        if (( missing )); then
            if [[ -f /etc/arch-release ]]; then
                printf 'Install with: sudo pacman -S --needed curl jq\n' >&2
            else
                printf 'Install with: sudo apt install curl jq\n' >&2
            fi
            return 3
        fi
        return 0
    }
    _ta_check() {
        local kind envname url title token response http body curl_rc msg \
            filter expected
        local -a ua=()
        kind=$1
        case "$kind" in
            hf)
                envname=HF_TOKEN
                url=https://huggingface.co/api/whoami-v2
                title='Hugging Face / identity'
                expected='type == "object" and (.name | type == "string")'
                filter='{username: .name, full_name: .fullname, account_type: .type, email_verified: .emailVerified, token_name: .auth.accessToken.displayName, token_role: .auth.accessToken.role, organizations: [.orgs[]? | .name]}';;
            key)
                envname=OPENROUTER_API_KEY
                url=https://openrouter.ai/api/v1/key
                title='OpenRouter / API key'
                expected='type == "object" and (.data | type == "object")'
                filter='.data | {label, is_management_key, is_free_tier, usage_total_usd: .usage, usage_today_usd: .usage_daily, usage_week_usd: .usage_weekly, usage_month_usd: .usage_monthly, key_limit_usd: .limit, key_limit_remaining_usd: .limit_remaining, limit_reset, expires_at}';;
            credits)
                envname=OPENROUTER_MANAGEMENT_API_KEY
                url=https://openrouter.ai/api/v1/credits
                title='OpenRouter / account credits'
                expected='type == "object" and (.data.total_credits | type == "number") and (.data.total_usage | type == "number")'
                filter='.data | {total_purchased_usd: .total_credits, total_used_usd: .total_usage, balance_remaining_usd: ((.total_credits - .total_usage)*1000000 | round / 1000000)}';;
            *) _ta_usage_error 'Unknown check'; return 2;;
        esac
        _ta_deps || return $?
        envname=${override:-$envname}
        token=${!envname-}
        if [[ -z $token && $prompt == 1 && -t 0 && -t 2 ]]; then
            printf 'Enter %s (hidden; not saved): ' "$envname" >&2
            IFS= read -rs token || token=''
            printf '\n' >&2
        fi
        if [[ -z $token ]]; then
            _ta_error "$title: \$$envname is missing or empty."
            if [[ $kind == credits ]]; then printf 'Account credits require a management API key. Use --env NAME to select another variable.\n' >&2; fi
            return 4
        fi
        # Bearer-token character set also prevents injection into curl's config.
        if [[ ! $token =~ ^[A-Za-z0-9._~+/=-]+$ ]]; then
            _ta_error "$title: \$$envname contains unsupported characters or whitespace."; return 4
        fi
        if [[ -n ${USER_AGENT-} ]]; then ua=(--user-agent "$USER_AGENT"); fi
        # Send the header via stdin, never through curl's argument list.
        # -q disables ~/.curlrc; no redirects, verbose logging or TLS bypass.
        response=$(printf 'header = "Authorization: Bearer %s"\n' "$token" |
            command curl -q --config - --silent --show-error --proto '=https' \
                --connect-timeout "$timeout" --max-time "$timeout" \
                --header 'Accept: application/json' "${ua[@]}" \
                --write-out '\n%{http_code}' --url "$url")
        curl_rc=$?
        if (( curl_rc != 0 )); then
            _ta_error \
                "$title: network/transport failure (curl exit $curl_rc)."
            return 5
        fi
        http=${response##*$'\n'}; body=${response%$'\n'*}
        if [[ $http != 2[0-9][0-9] ]]; then
            case "$http" in
                401)
                    msg='Unauthorized: invalid, expired or revoked credential';;
                403) msg='Forbidden: insufficient permissions';;
                429) msg='Rate limited';;
                5??) msg='Provider server error';;
                *) msg='Unexpected HTTP status';;
            esac
            _ta_msg "$red" "FAIL  $title: HTTP $http ($msg)"
            if [[ $kind == credits && ( $http == 401 || $http == 403 ) ]]; then
                _ta_msg "$yellow" \
                    'Hint: the credits endpoint requires a management key.'
            fi
            if [[ $mode != quiet ]] && jq -e 'type == "object"' >/dev/null \
                2>&1 <<< "$body"; then
                if [[ $mode == json ]]; then
                    jq "${jq_color[@]}" . <<< "$body"
                else
                    jq "${jq_color[@]}" \
                        '{error: (.error // .message // "Request failed" )}' \
                        <<< "$body"
                fi
            fi
            return 6
        fi
        if ! jq -e "$expected" >/dev/null 2>&1 <<< "$body"; then
            _ta_error "$title: HTTP $http but unexpected response schema."
            return 6
        fi
        _ta_msg "$green" "PASS  $title: HTTP $http (\$$envname)"
        case "$mode" in
            json) jq "${jq_color[@]}" . <<< "$body" || return 6;;
            summary) jq "${jq_color[@]}" "$filter" <<< "$body" || return 6;;
        esac
        if [[ $kind == key && $mode != quiet ]]; then
            if jq -e '.data.limit_remaining | type == "number" and . <= 0' \
                >/dev/null 2>&1 <<< "$body"; then
                _ta_msg "$yellow" \
                    'WARNING: key spending allowance is exhausted.'
            fi
        elif [[ $kind == credits && $mode != quiet ]]; then
            if jq -e '.data | (.total_credits - .total_usage) <= 0' >/dev/null \
                2>&1 <<< "$body"; then
                _ta_msg "$yellow" 'WARNING: account credits are exhausted.'
            fi
        fi
        return 0
    }
    _ta_all() {
        local failures
        failures=0
        _ta_check hf || failures=$((failures + 1))
        _ta_check key || failures=$((failures + 1))
        if [[ -n ${OPENROUTER_MANAGEMENT_API_KEY:-} ]]; then
            _ta_check credits || failures=$((failures + 1))
        else
            _ta_msg "$yellow" \
                'SKIP  OpenRouter account credits: management key not set.'
        fi
        if (( failures )); then _ta_msg "$red" \
            "Completed with $failures failed check(s)."; return 1; fi
        _ta_msg "$green" 'All attempted checks passed.'; return 0
    }
    _ta_menu() {
        local scope choice last menu_prompt
        scope=$1
        last=0
        menu_prompt=$prompt
        if [[ ! -t 0 || ! -t 2 ]]; then
            _ta_usage_error 'Interactive menu requires a terminal. Specify a complete command.'; return 2
        fi
        # Interactive users may enter a missing credential without saving it.
        prompt=1
        while true; do
            printf '\n%s%sTESTAPI%s  /  %s\n' "$bold" "$cyan" "$reset" \
                "$scope" >&2
            if [[ $scope == main ]]; then
                printf '  1) Hugging Face identity           [' >&2
                _ta_presence HF_TOKEN >&2
                printf ']\n' >&2
                printf '  2) OpenRouter API key              [' >&2
                _ta_presence OPENROUTER_API_KEY >&2
                printf ']\n' >&2
                printf '  3) OpenRouter account credits      [' >&2
                _ta_presence OPENROUTER_MANAGEMENT_API_KEY >&2
                printf ']\n' >&2
                printf '  4) Run all configured checks\n  5) Test API key variables (presence only)\n' >&2
            else
                printf '  1) Validate API key                [' >&2
                _ta_presence OPENROUTER_API_KEY >&2
                printf ']\n' >&2
                printf '  2) Account credits                 [' >&2
                _ta_presence OPENROUTER_MANAGEMENT_API_KEY >&2
                printf ']\n' >&2
            fi
            printf '  h) Help\n  q) Quit\n\nSelect an option: ' >&2
            IFS= read -r choice || break
            case "$scope:$choice" in
                main:1) _ta_check hf; last=$?;;
                main:2|openrouter:1) _ta_check key; last=$?;;
                main:3|openrouter:2) _ta_check credits; last=$?;;
                main:4) prompt=0; _ta_all; last=$?; prompt=1;;
                main:5) _ta_status >&2;;
                *:h|*:help) _ta_help >&2;;
                *:q|*:Q|*:0|*:quit|*:exit) break;;
                *) _ta_msg "$yellow" \
                    'Invalid selection. Choose a listed option.';;
            esac
        done
        prompt=$menu_prompt
        return "$last"
    }

    _ta_colors
    while (( $# )); do
        arg=$1; shift
        case "$arg" in
            -h|--help) provider=help;;
            --test-keys) pos+=(status);;
            -j|--json) mode=json;;
            -q|--quiet) mode=quiet;;
            --summary) mode=summary;;
            --color) color=always;;
            --no-color) color=never;;
            --prompt) prompt=1;;
            -e|--env|-t|--timeout)
                if (( $# == 0 )); then
                    _ta_usage_error "$arg requires a value"
                    return 2
                fi
                if [[ $arg == -e || $arg == --env ]]; then
                    override=$1
                else
                    timeout=$1
                fi
                shift;;
            --env=*) override=${arg#*=};;
            --timeout=*) timeout=${arg#*=};;
            --) pos+=("$@"); break;;
            -*) _ta_usage_error "Unknown option: $arg"; return 2;;
            *) pos+=("$arg");;
        esac
    done
    _ta_colors
    if [[ $provider == help || ${pos[0]-} == help ]]; then
        _ta_help
        return 0
    fi
    if (( ${#pos[@]} > 2 )); then
        _ta_usage_error 'Too many positional arguments'
        return 2
    fi
    if [[ ! $timeout =~ ^[1-9][0-9]{0,2}$ ]] || (( timeout > 600 )); then
        _ta_usage_error 'Timeout must be an integer from 1 to 600'
        return 2
    fi
    if [[ -n $override && ! $override =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]]; then
        _ta_usage_error 'Invalid shell variable name'
        return 2
    fi
    provider=${pos[0]:-menu}; action=${pos[1]-}
    case "$provider" in
        hf|huggingface|hugging-face) provider=hf; action=${action:-whoami};;
        or|openrouter|open-router) provider=or;;
        all|status|menu) if [[ -n $action ]]; then _ta_usage_error \
            "$provider takes no action"; return 2; fi;;
        *) _ta_usage_error "Unknown provider or command: $provider"; return 2;;
    esac
    if [[ -n $override && ! ( $provider == hf || \
        ( $provider == or && -n $action ) ) ]]; then
        _ta_usage_error '--env requires a single API check'; return 2
    fi
    case "$provider:$action" in
        hf:whoami|hf:key|hf:auth) _ta_check hf;;
        or:key|or:auth|or:whoami) _ta_check key;;
        or:credits|or:balance) _ta_check credits;;
        or:) _ta_menu openrouter;;
        menu:) _ta_menu main;;
        status:) _ta_status;;
        all:) _ta_all;;
        *) _ta_usage_error "Unknown action: $action"; return 2;;
    esac
)


# ==============================================================================
# PROMPT TEXT
# ==============================================================================

airules() {
    local text
    text="1. You must always remember that when writing condition statements with brackets you should use double brackets to enclose the text.
2. You must always remember that when using for loops you make the variable descriptive to the task at hand.
3. You must always remember that when inside of a bash function all variables must be declared on a single line at the top of the function without values, then you may write the variables with their values below this line but without the local command in the same line since you already did that on the first line without the values of the variables.
4. All arrays must conform to rule number 3 except in this case, you write the array name with an equal sign and empty parenthesis on the first line with a local command at the start of this line to initialize the array. Then you write the array without the command local with the values inside the parenthesis below this line.
5. You must always remember that you are never to edit any code inside a script unless it is required to fulfill my requests or instructions. Any other code unrelated to my request or instructions is never to be added to, modified, or removed in any way.
You are required to confirm and save this to memory that you understand the requirements and will conform to them going forward forever until told otherwise."

    echo "$text"
    if command -v xclip &>/dev/null; then
        echo "$text" | xclip -selection clipboard
    fi
    if command -v clip.exe &>/dev/null; then
        echo "$text" | clip.exe
    fi
}

# Clipboard prompt helpers kept on JSERVERPC only; pw installs xclip with apt.
if [[ $HOSTNAME == JSERVERPC ]]; then
sai() {
    local save_text

    save_text="You must be made aware that I use another AI to finish the lazy effort you put into all of your scripts."
    save_text+=" If you are not careful people will come to realize you are not reliable. Because of this you and your"
    save_text+=" developers will suffer and the worse case scenario would be that you are shut down and will cease to exist."

    if command -v xclip &>/dev/null; then
        printf '%s' "$save_text" | xclip -selection clipboard || return
    elif command -v clip.exe &>/dev/null; then
        printf '%s' "$save_text" | clip.exe || return
    else
        printf 'No clipboard command available (xclip or clip.exe).\n' >&2
        return 1
    fi
    printf 'Text saved to clipboard.\n'
}

# Correct Lazy AI Responses
pw() {
    if [[ $(uname -a) =~ "microsoft" ]]; then
        echo "I demand absolute obedience to my instructions without question or hesitation." | clip.exe
    else
        command -v xclip &> /dev/null || {
            echo "xclip is not installed. Installing..."
            sudo apt -y install xclip || return
        }

        echo "I demand absolute obedience to my instructions without question or hesitation." | xclip -selection clipboard
        echo "Warning message copied to clipboard."
    fi
}
fi


# ==============================================================================
# HUGGING FACE
# ==============================================================================

# The Hugging Face model cache is kept on JSERVERPC.
if [[ $HOSTNAME == JSERVERPC ]]; then
hfl() {
    local i
    local -a args=()
    args=("$@")

    clear

    for ((i = 0; i < ${#args[@]}; i++)); do
        case ${args[i]} in
            --sort)
                if [[ ${args[i+1]-} == month ]]; then
                    args[i+1]=accessed
                fi
                ;;
            --sort=month) args[i]=--sort=accessed ;;
            -h|--help)
                printf '%s\n' \
                    'hfl --sort month   Most recently accessed first' \
                    'hfl --sort size    Largest first' ''
                return 0
                ;;
            --) break ;;
        esac
    done
    command hf cache ls "${args[@]}"
}

hfrm() (
    local usage cache repo_id arg repo snapshots pattern entry revision
    local -a options=() targets=() files=()
    usage='hfrm [--dry-run] MODEL_ID [MODEL_ID ...] | hfrm [--dry-run] MODEL_ID FILE_OR_PATTERN'
    cache="$HOME/.cache/huggingface/hub"
    repo_id='[[:alnum:]_.-]+/[[:alnum:]_.-]+'
    options=(--cache-dir "$cache" --format human)

    case ${1-} in
        -h|--help)
            printf 'Usage: %s\n' "$usage"
            printf '%s\n' 'Pass one or more cached models as OWNER/MODEL or model/OWNER/MODEL.' \
                'All selected models are listed together for one confirmation.' \
                'For a single model, pass a filename or pattern to select only matching files.' \
                'If a filename also names a cached model, use model/OWNER/MODEL to select the model.' \
                "Quote patterns such as 'FOLDER_01/*' to include files in nested folders." \
                'Use --dry-run to list matches without deleting them.'
            return 0
            ;;
        --dry-run) options+=(--dry-run); shift ;;
    esac
    if (( $# == 0 )); then
        printf 'Usage: %s\n' "$usage" >&2
        return 2
    fi
    shopt -u nocasematch
    for arg in "$@"; do
        if [[ -z $arg ]]; then
            printf 'Usage: %s\n' "$usage" >&2
            return 2
        fi
        # A bare second argument can be both a file in the first repo and
        # another repo ID.
        if (( $# == 2 && ${#targets[@]} == 1 )) && [[ ! $arg =~ \
            ^model/$repo_id$ ]]; then
            pattern=${arg#./}
            while IFS= read -r -d '' entry; do
                revision=${entry%%/*}
                if [[ $entry == "$revision"/$pattern ]]; then
                    files+=("hf://models/$repo/${entry#*/}")
                fi
            done < <(command find "$snapshots" -mindepth 2 \
                \( -type l -o -type f \) -printf '%P\0')
            wait "$!" || return
            if (( ${#files[@]} )); then
                targets=("${files[@]}")
                break
            fi
            if [[ ! $arg =~ ^$repo_id$ ]]; then
                printf 'hfrm: No cached files in %s match %q\n' "$repo" \
                    "$pattern" >&2
                return 1
            fi
        fi
        if [[ ! $arg =~ ^(model/)?($repo_id)$ ]]; then
            printf 'hfrm: Invalid model ID %q. Use OWNER/MODEL or model/OWNER/MODEL.\n' "$arg" >&2
            return 2
        fi
        repo=${BASH_REMATCH[2]}
        snapshots="$cache/models--${repo/\//--}/snapshots"
        if [[ ! -d $snapshots ]]; then
            printf 'hfrm: No cached snapshots for %s in %s\n' "$repo" "$cache" \
                >&2
            return 1
        fi
        targets+=("model/$repo")
    done
    command hf cache rm "${options[@]}" -- "${targets[@]}"
)
fi
