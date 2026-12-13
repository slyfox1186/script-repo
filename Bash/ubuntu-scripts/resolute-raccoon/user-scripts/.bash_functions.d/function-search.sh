# shellcheck shell=bash

# Browse definitions on disk without running shell startup code.
funcs() (
    local dir body names terminal heading example option reset
    local -a files=()
    dir="$HOME/.bash_functions.d"
    body=0
    names=0
    terminal=0
    heading='' example='' option='' reset=''
    if [[ -t 1 ]]; then
        terminal=1
        if [[ ${TERM:-dumb} != dumb && -z ${NO_COLOR:-} ]]; then
            heading=$'\e[1;36m'
            example=$'\e[1;32m'
            option=$'\e[1;33m'
            reset=$'\e[0m'
        fi
    fi
    while (( $# )); do
        case $1 in
            -b|--body) body=1 ;;
            -n|--names) names=1 ;;
            -h|--help)
                cat <<HELP
${heading}funcs  |  Find a Bash function${reset}
  ${example}funcs${reset} [-b] [-n] [--] [word ...]

${heading}Examples${reset}
  ${example}funcs${reset}                 List functions with summaries
  ${example}funcs clipboard${reset}       Find functions by purpose
  ${example}funcs network ip${reset}      Match both words
  ${example}funcs -b git commit${reset}   Search inside functions
  ${example}funcs -n backup${reset}       Show matching names only

${heading}Options${reset}
  ${option}-b, --body${reset}    Include code and comments
  ${option}-n, --names${reset}   Print one name per line
  ${option}-h, --help${reset}    Show this guide
  ${option}--${reset}            Treat the rest as search words

Each word can match the name, summary, path or parent.
Searches ignore case. Use ${option}-b${reset} to include code.

${heading}Reading results${reset}
  The number beside each name is its source line.
  ${option}(in parent)${reset} marks a helper inside another function.
  For display_help, run ${example}port_manager --help${reset}.
HELP
                return ;;
            --) shift; break ;;
            -*) printf 'Unknown option %s. Try funcs --help\n' "$1" >&2; return 2 ;;
            *) break ;;
        esac
        shift
    done

    shopt -u failglob
    shopt -s globstar nullglob
    files=("$dir"/**/*.sh)
    if (( ! ${#files[@]} )); then
        printf 'No .sh files in %s\n' "$dir" >&2
        return 1
    fi

    # Consume search terms before awk treats them as files or assignments.
    gawk -v count="$#" -v body="$body" -v names="$names" -v terminal="$terminal" \
        -v heading="$heading" -v green="$example" -v yellow="$option" -v reset="$reset" \
        -v width="${COLUMNS:-80}" -- '
        BEGIN {
            for (i = 1; i <= count; i++) {
                term[i] = tolower(ARGV[i])
                delete ARGV[i]
            }
        }
        ARGIND == count + 1 {
            description[$1] = substr($0, length($1) + 2)
            next
        }
        BEGINFILE {
            file = substr(FILENAME, length(ENVIRON["HOME"] "/.bash_functions.d/") + 1)
            parent = nested = 0
        }
        # Category files put top-level declarations at column one and indent helpers.
        match($0, /^([ \t]*)(function[ \t]+)?([[:alnum:]_.-]+)[ \t]*\([ \t]*\)[ \t]*([({])/, m) {
            name[++total] = m[3]
            start = NR
            loc[total] = file ":" FNR
            path[total] = file
            line[total] = FNR
            if (m[1] != "" && parent) {
                nested = total
                owner[total] = name[parent]
                indent = m[1]
            } else {
                parent = total
                closer = m[4] == "(" ? ")" : "}"
                nested = 0
            }
        }
        body && parent {
            code[parent] = code[parent] "\n" $0
            if (nested) code[nested] = code[nested] "\n" $0
        }
        nested && index($0, indent "}") == 1 { nested = 0 }
        NR == start && /[})][ \t]*$/ {
            if (nested) nested = 0
            else parent = 0
        }
        $0 == closer { parent = nested = 0 }
        END {
            for (row = 1; row <= total; row++) {
                desc = description[name[row]]
                text = tolower(name[row] " " loc[row] " " owner[row] " " desc code[row])
                for (i = 1; i <= count; i++)
                    if (!index(text, term[i])) break
                if (i <= count) continue
                found++
                if (names) {
                    print name[row]
                    continue
                }
                if (!length(desc)) desc = "No summary yet"
                parentLabel = owner[row] ? " (in " owner[row] ")" : ""
                if (!terminal) {
                    printf "%-26s %s%s  %s\n", name[row], loc[row], parentLabel, desc
                    continue
                }
                if (path[row] != lastFile) {
                    printf "%s%s%s%s\n", lastFile ? "\n" : "", heading, path[row], reset
                    lastFile = path[row]
                }
                label = name[row] ":" line[row] parentLabel
                printf "  %s%s%s:%d%s%s%s", green, name[row], reset, line[row], yellow, parentLabel, reset
                if (length(label) > 26 || 30 + length(desc) > width)
                    printf "\n    %s\n", desc
                else
                    printf "%*s%s\n", 28 - length(label), "", desc
            }
            if (!found) {
                print "No matches. Try fewer words or funcs -b to search code." > "/dev/stderr"
                exit 1
            }
            if (terminal && !names) printf "\n%d of %d definitions\n", found, total
        }
    ' "$@" "$dir/function_summaries.txt" "${files[@]}"
)
