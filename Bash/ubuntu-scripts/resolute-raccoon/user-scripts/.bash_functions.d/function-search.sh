# shellcheck shell=bash

# Browse definitions on disk without running shell startup code.
funcs() (
    if ! command -v gawk >/dev/null; then
        echo "funcs requires GNU awk. Install the gawk package." >&2
        return 1
    fi
    local dir body names terminal heading example option dim reset summaries
    local -a files=()
    dir="$HOME/.bash_functions.d"
    body=0
    names=0
    terminal=0
    heading='' example='' option='' dim='' reset=''
    if [[ -t 1 ]]; then
        terminal=1
        if [[ ${TERM:-dumb} != dumb && ! -v NO_COLOR ]]; then
            heading=$'\e[1;36m'
            example=$'\e[1;32m'
            option=$'\e[1;33m'
            dim=$'\e[2m'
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
  ${example}funcs${reset}                 List every function by file
  ${example}funcs clipboard${reset}       Find functions by name or purpose
  ${example}funcs network ip${reset}      Match both words
  ${example}funcs -n temp${reset}         Match function names only
  ${example}funcs -b git commit${reset}   Search inside functions too

${heading}Options${reset}
  ${option}-n, --names${reset}   Match the words against function names only
  ${option}-b, --body${reset}    Also match code and comments
  ${option}-h, --help${reset}    Show this guide
  ${option}--${reset}            Treat the rest as search words

Every word must match. Searches ignore case and a plural ending.
The best match comes first: an exact name, then a word of a
name, part of a name, the summary, the parent, the file name
and last the code.

${heading}Reading results${reset}
  The number after each file is the source line.
  ${option}(in parent)${reset} marks a helper inside another function.
  For display_help, run ${example}port_manager --help${reset}.
HELP
                return ;;
            --) shift; break ;;
            -*) printf 'Unknown option %s. Try funcs --help\n' \
                "$1" >&2; return 2 ;;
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

    summaries=$dir/function_summaries.txt
    [[ -r $summaries ]] || summaries=/dev/null

    # Consume search terms before awk treats them as files or assignments.
    gawk -v count="$#" -v body="$body" -v names="$names" \
        -v terminal="$terminal" -v heading="$heading" -v green="$example" \
        -v yellow="$option" -v dim="$dim" \
        -v reset="$reset" \
        -v width="${COLUMNS:-80}" -- '
        BEGIN {
            for (i = 1; i <= count; i++) {
                term[i] = tolower(ARGV[i])
                delete ARGV[i]
            }
        }
        ARGIND == count + 1 {
            defined[$1] = $2
            where[$1] = substr($0, length($1 " " $2 " ") + 1)
            if (where[$1] !~ /^\//) where[$1] = "/" where[$1]
            next
        }
        ARGIND == count + 2 {
            description[$1] = substr($0, length($1) + 2)
            next
        }
        BEGINFILE {
            file = substr(FILENAME, length(ENVIRON["HOME"] "/.bash_functions.d/") + 1)
            parent = nested = 0
        }
        # Top-level declarations sit at column one, or indented inside a load-time guard; helpers are indented within them.
        match($0, /^([ \t]*)(function[ \t]+)?([[:alnum:]_.-]+)[ \t]*\([ \t]*\)[ \t]*([({])/, m) {
            name[++total] = m[3]
            start = NR
            loc[total] = file ":" FNR
            path[total] = file
            line[total] = FNR
            if (m[1] != "" && parent) {
                nested = total
                owner[total] = name[parent]
                top[total] = parent
                indent = m[1]
            } else {
                parent = total
                top[total] = total
                closer = m[1] (m[4] == "(" ? ")" : "}")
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
        # How well one search word fits one definition; 0 means no match.
        function fit(word, row,    lowName, parts, words) {
            lowName = tolower(name[row])
            if (lowName == word) return 100
            parts = lowName
            gsub(/[^[:alnum:]]+/, "_", parts)
            if (index("_" parts "_", "_" word "_")) return 80
            if (index(lowName, word) == 1) return 70
            if (index(lowName, word)) return 50
            if (names) return 0
            words = " " tolower(description[name[row]]) " "
            gsub(/[^[:alnum:]]+/, " ", words)
            if (index(words, " " word " ")) return 30
            if (index(words, " " word)) return 25
            if (index(words, word)) return 15
            if (index(tolower(owner[row]), word)) return 10
            if (index(tolower(path[row]), word)) return 5
            if (body && index(tolower(code[row]), word)) return 2
            return 0
        }
        # Wraps each search word found in text with the match color, then returns to base.
        function mark(text, base,    out, low, i, at, first, size) {
            if (!terminal || !count) return base text reset
            low = tolower(text)
            while (length(text)) {
                first = 0
                for (i = 1; i <= count; i++) {
                    at = index(low, term[i])
                    if (at && (!first || at < first)) {
                        first = at
                        size = length(term[i])
                    }
                }
                if (!first) break
                out = out base substr(text, 1, first - 1) reset yellow substr(text, first, size) reset
                text = substr(text, first + size)
                low = substr(low, first + size)
            }
            return length(text) ? out base text reset : out
        }
        END {
            for (row = 1; row <= total; row++) {
                # Skip definitions this shell did not load, such as the other side of a host guard.
                loaded = name[top[row]]
                if (defined[loaded] != line[top[row]] || substr(where[loaded], length(where[loaded]) - length(path[top[row]])) != "/" path[top[row]]) continue
                shown++
                score = 0
                for (i = 1; i <= count; i++) {
                    points = fit(term[i], row)
                    # "temps" and "drives" still find temp and drive.
                    if (!points && length(term[i]) > 3 && term[i] ~ /s$/)
                        points = fit(substr(term[i], 1, length(term[i]) - 1), row)
                    if (!points) break
                    score += points
                }
                if (i <= count) continue
                order[++found] = sprintf("%05d %05d", 99999 - score, row)
            }
            if (!found) {
                if (names) print "No function name matches. Drop -n to search summaries too." > "/dev/stderr"
                else print "No matches. Try fewer words or funcs -b to search code." > "/dev/stderr"
                exit 1
            }
            if (count) asort(order)
            for (rank = 1; rank <= found; rank++) {
                row = substr(order[rank], 7) + 0
                desc = description[name[row]]
                if (!length(desc)) desc = "No summary yet"
                parentLabel = owner[row] ? " (in " owner[row] ")" : ""
                if (!terminal) {
                    printf "%-26s %s%s  %s\n", name[row], loc[row], parentLabel, desc
                    continue
                }
                if (count) {
                    printf "  %s%*s  %s\n", mark(name[row], green), length(name[row]) < 24 ? 24 - length(name[row]) : 0, "", mark(desc, "")
                    printf "  %24s  %s%s%s%s\n", "", dim, loc[row], parentLabel, reset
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
            if (!terminal) exit
            if (count) printf "\n%d of %d definitions match, best first\n", found, shown
            else printf "\n%d definitions\n", shown
        }
    ' "$@" <(shopt -s extdebug; compgen -A function |
        while read -r loaded; do declare -F "$loaded"; done) \
        "$summaries" "${files[@]}"
)
