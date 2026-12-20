# shellcheck shell=bash

# Live, color-coded view of filesystem events under a directory tree.
# Function version of monitor.sh, with the same options and version number: carry a change in one to the other.
# Version: 3.3

# The body is a subshell: exit, the traps, the variables and the helper functions all end with it
# and never reach the shell that called it.
startmon() (
    # A script starts clean; a function inherits whatever the calling shell has set.
    mapfile -t inherited < <(compgen -A function)
    (( ${#inherited[@]} )) && unset -f -- "${inherited[@]}"
    unset -v inherited log_fd iw_fd iw_pid beat_pid state_dir helpers EV_COLOR EV_COUNT
    set +efuCx +o pipefail
    shopt -u nullglob failglob dotglob nocasematch nocaseglob
    IFS=$' \t\n'
    SECONDS=0

    # In a subshell $$ is still the calling shell, which must never be signaled.
    monitor_pid=$BASHPID

    VERSION="3.3"
    PROG=startmon
    readonly VERSION PROG

    monitor_dir="$PWD"
    events="create,delete,modify,move"
    include_access=false
    log_file=""
    exclude_res=()
    include_res=()
    types=""
    type_re=""
    full_paths=false
    show_date=false
    collapse=true
    use_color=true

    KNOWN_EVENTS=(access modify attrib close_write close_nowrite close open
                  moved_to moved_from move move_self create delete delete_self unmount)
    readonly KNOWN_EVENTS

    # Display order for the help legend and the exit summary.
    EVENT_ORDER=(CREATE DELETE MODIFY CLOSE_WRITE ATTRIB MOVED_FROM MOVED_TO
                 ACCESS OPEN CLOSE_NOWRITE DELETE_SELF MOVE_SELF UNMOUNT)
    readonly EVENT_ORDER

    init_colors() {
        if [[ $use_color == true ]]; then
            R=$'\e[0m' B=$'\e[1m'
            C_HEAD=$'\e[1;93m' C_FLAG=$'\e[92m' C_ARG=$'\e[96m' C_DEF=$'\e[38;5;245m'
            C_TIME=$'\e[38;5;242m' C_PATH=$'\e[38;5;246m' C_FILE=$'\e[1;97m' C_DIR=$'\e[1;94m'
            C_OBJ=$'\e[38;5;180m' C_TMP=$'\e[38;5;243m' C_COUNT=$'\e[1;33m'
            C_ERR=$'\e[1;91m' C_OK=$'\e[92m' C_NOTE=$'\e[38;5;244m'
        else
            R='' B='' C_HEAD='' C_FLAG='' C_ARG='' C_DEF='' C_TIME='' C_PATH=''
            C_FILE='' C_DIR='' C_OBJ='' C_TMP='' C_COUNT='' C_ERR='' C_OK='' C_NOTE=''
        fi

        # Messages on stderr stay plain when stderr goes to a file or pipe.
        E_NOTE=$C_NOTE
        E_R=$R
        if [[ ! -t 2 ]]; then
            C_ERR='' C_OK='' E_NOTE='' E_R=''
        fi

        MARK=x
        [[ ${LC_ALL:-${LC_CTYPE:-${LANG:-}}} =~ [Uu][Tt][Ff]-?8 ]] && MARK=$'\u00d7'

        declare -gA EV_COLOR=()
        [[ $use_color == true ]] || return 0
        EV_COLOR=(
            [CREATE]=$'\e[1;92m'        [DELETE]=$'\e[1;91m'
            [MODIFY]=$'\e[93m'          [CLOSE_WRITE]=$'\e[32m'
            [ATTRIB]=$'\e[33m'          [MOVED_FROM]=$'\e[95m'
            [MOVED_TO]=$'\e[1;95m'      [ACCESS]=$'\e[36m'
            [OPEN]=$'\e[34m'            [CLOSE_NOWRITE]=$'\e[38;5;67m'
            [DELETE_SELF]=$'\e[1;97;41m' [MOVE_SELF]=$'\e[1;97;45m'
            [UNMOUNT]=$'\e[1;97;41m'
        )
    }

    die() {
        # A message may quote a path or an argument, which must not reach the terminal as an escape.
        printf '%s%s:%s %s\n' "$C_ERR" "error" "$E_R" "${1//[[:cntrl:]]/?}" >&2
        [[ -n ${2:-} ]] && printf '%s%s%s\n' "$E_NOTE" "${2//[[:cntrl:]]/?}" "$E_R" >&2
        exit 1
    }

    # Prints one aligned option row; widths are measured on the uncolored text.
    help_opt() {
        local short long arg desc note plain colored
        short=$1
        long=$2
        arg=$3
        desc=$4
        note=${5:-}

        if [[ -n $short ]]; then
            plain="$short, $long"
            colored="$C_FLAG$short$R, $C_FLAG$long$R"
        else
            plain="    $long"
            colored="    $C_FLAG$long$R"
        fi

        if [[ -n $arg ]]; then
            plain+=" $arg"
            colored+=" $C_ARG$arg$R"
        fi

        printf '  %s%*s%s' "$colored" $((24 - ${#plain})) '' "$desc"
        [[ -n $note ]] && printf '  %s%s%s' "$C_DEF" "$note" "$R"
        printf '\n'
    }

    display_help() {
        local f a d h ev
        f=$C_FLAG
        a=$C_ARG
        d=$C_DEF
        h=$C_HEAD

        printf '%s%s%s %sv%s%s\n' "$B" "$PROG" "$R" "$d" "$VERSION" "$R"
        printf 'Watch a directory tree and print each file event as one colored line.\n\n'

        printf '%sUSAGE%s\n' "$h" "$R"
        printf '  %s %s[options]%s %s[directory]%s\n\n' "$PROG" "$f" "$R" "$a" "$R"

        printf '%sWHAT TO WATCH%s\n' "$h" "$R"
        help_opt -d --directory PATH  "Directory to watch" "(or --dir; default: current directory)"
        help_opt -a --access    ""    "Also show ACCESS (file reads)" "(very noisy during builds)"
        help_opt -e --events    LIST  "Comma list of events, or all" "(default: $events)"
        help_opt -t --type      LIST  "Only show files with these extensions" "(such as py,sh; py is not PY)"
        help_opt -x --exclude   REGEX "Ignore paths matching REGEX" "(repeat -x for each pattern)"
        help_opt -i --include   REGEX "Only show paths matching REGEX" "(repeat -i for each pattern)"
        printf '  %sREGEX is an extended regular expression, matched below the watched directory.%s\n' "$d" "$R"
        printf '  %sStart it with ^ for the top of that directory, or ^/ for an absolute path.%s\n' "$d" "$R"
        printf '  %sEnd it with / to match a directory and everything in it.%s\n' "$d" "$R"
        printf "  %sUse -x './' to hide the watched directory's own lines, shown as ./%s\n" "$d" "$R"
        printf '  %sWith -t, directories and the notices about them are not shown.%s\n' "$d" "$R"

        printf '\n%sOUTPUT%s\n' "$h" "$R"
        help_opt -l --log         FILE "Append every event shown to FILE as plain text"
        help_opt -f --full-paths  ""   "Show absolute paths" "(default: relative to the watched dir)"
        help_opt -D --date        ""   "Add the date to each timestamp"
        help_opt -C --no-collapse ""   "Print repeats on separate lines" "(default: fold them into ${MARK}N)"
        help_opt "" --no-color    ""   "Plain output" "(also off with NO_COLOR or when piped)"
        help_opt -h --help        ""   "Show this help"
        help_opt -V --version     ""   "Show the version"

        printf '\n%sEVENT COLORS%s\n' "$h" "$R"
        for ev in "${EVENT_ORDER[@]}"; do
            printf '  %s%-13s%s  %s\n' "${EV_COLOR[$ev]:-}" "$ev" "$R" "$(event_help "$ev")"
        done

        printf '\n%sFILE NAME COLORS%s\n' "$h" "$R"
        printf '  %s%-13s%s  %s\n' "$C_DIR" "src/" "$R" "directory" \
                                  "$C_OBJ" "main.o" "$R" "object file or library (.o .a .so .pyc ...)" \
                                  "$C_TMP" "notes.swp" "$R" "temp, swap, lock or partial download" \
                                  "$C_FILE" "main.c" "$R" "any other file"

        printf '\n%sLINE FORMAT%s\n' "$h" "$R"
        printf '  %s05:15:51 AM%s  %s%-13s%s  %sbuild/prev-gcc/%s%sspecs%s  %s%s3%s\n' \
            "$C_TIME" "$R" "${EV_COLOR[MODIFY]:-}" MODIFY "$R" "$C_PATH" "$R" "$C_FILE" "$R" "$C_COUNT" "$MARK" "$R"
        printf '  %s%-11s  %-13s  %-20s  %s%s\n' "$d" time event "directory + file" repeats "$R"

        printf '\n%sEXAMPLES%s\n' "$h" "$R"
        printf '  %s# Watch the current directory%s\n' "$d" "$R"
        printf '  %s\n\n' "$PROG"
        printf '  %s# Watch a build tree with reads, skipping object files%s\n' "$d" "$R"
        printf '  %s %s-a -x%s %s%s%s %s~/src/project/build%s\n\n' "$PROG" "$f" "$R" "$a" "'\.o\$'" "$R" "$a" "$R"
        printf '  %s# Skip several things: one -x each%s\n' "$d" "$R"
        printf '  %s %s-x%s %s%s%s %s-x%s %s%s%s\n\n' "$PROG" "$f" "$R" "$a" "'^\.ruff_cache'" "$R" "$f" "$R" "$a" "'tests'" "$R"
        printf '  %s# Only Python and shell scripts%s\n' "$d" "$R"
        printf '  %s %s-t%s %spy,sh%s\n\n' "$PROG" "$f" "$R" "$a" "$R"
        printf '  %s# Only finished writes, creates and deletes, logged to disk%s\n' "$d" "$R"
        printf '  %s %s-e%s %sclose_write,create,delete%s %s-l%s %s~/monitor.log%s %s/srv/uploads%s\n\n' \
            "$PROG" "$f" "$R" "$a" "$R" "$f" "$R" "$a" "$R" "$a" "$R"
        printf '  %s# Everything that happens%s\n' "$d" "$R"
        printf '  %s %s-e%s %sall%s %s/tmp%s\n\n' "$PROG" "$f" "$R" "$a" "$R" "$a" "$R"
        printf '%sIf inotify-tools is missing, it is installed with pacman or apt on first run.%s\n' "$d" "$R"
        printf '%sWhat inotifywait misses in a directory that has just appeared is picked up about a second later.%s\n' "$d" "$R"
        printf '%sCtrl-C stops watching and prints a count of each event type.%s\n' "$d" "$R"
    }

    event_help() {
        case $1 in
            CREATE)        echo "file or directory created" ;;
            DELETE)        echo "file or directory deleted" ;;
            MODIFY)        echo "contents written" ;;
            CLOSE_WRITE)   echo "closed after writing (file is complete)" ;;
            ATTRIB)        echo "permissions, owner or timestamps changed" ;;
            MOVED_FROM)    echo "renamed or moved away from here" ;;
            MOVED_TO)      echo "renamed or moved into here" ;;
            ACCESS)        echo "contents read" ;;
            OPEN)          echo "opened" ;;
            CLOSE_NOWRITE) echo "closed after reading only" ;;
            DELETE_SELF)   echo "the watched directory itself was deleted" ;;
            MOVE_SELF)     echo "the watched directory itself was moved" ;;
            UNMOUNT)       echo "the filesystem was unmounted" ;;
        esac
    }

    need_arg() {
        [[ -n ${2:-} ]] || die "option $1 needs a value" "Run '$PROG --help' for usage."
    }

    parse_arguments() {
        local want_help dir_set chosen_events chosen_types
        want_help=false
        dir_set=false
        chosen_events=""
        chosen_types=""

        [[ -n ${NO_COLOR:-} || ! -t 1 ]] && use_color=false
        [[ -t 1 ]] || collapse=false
        init_colors

        while (( $# )); do
            # Accept --opt=value as well as --opt value.
            case $1 in
                --directory=*|--dir=*|--events=*|--type=*|--exclude=*|--include=*|--log=*)
                    set -- "${1%%=*}" "${1#*=}" "${@:2}" ;;
                --access=*|--full-paths=*|--date=*|--no-collapse=*|--no-color=*|--help=*|--version=*)
                    die "option ${1%%=*} does not take a value" "Run '$PROG --help' for usage." ;;
            esac

            case $1 in
                -a|--access)      include_access=true; shift ;;
                -d|--directory|--dir)
                                  need_arg "$1" "${2:-}"
                                  [[ $dir_set == true ]] && die "more than one directory given: $2"
                                  monitor_dir=$2; dir_set=true; shift 2 ;;
                -e|--events)      need_arg "$1" "${2:-}"; chosen_events+=",${2,,}"; shift 2 ;;
                -t|--type)        need_arg "$1" "${2:-}"; chosen_types+=",$2"; shift 2 ;;
                -x|--exclude)     need_arg "$1" "${2:-}"; exclude_res+=("$2"); shift 2 ;;
                -i|--include)     need_arg "$1" "${2:-}"; include_res+=("$2"); shift 2 ;;
                -l|--log)         need_arg "$1" "${2:-}"; log_file=$2; shift 2 ;;
                -f|--full-paths)  full_paths=true; shift ;;
                -D|--date)        show_date=true; shift ;;
                -C|--no-collapse) collapse=false; shift ;;
                --no-color)       use_color=false; init_colors; shift ;;
                -h|--help)        want_help=true; shift ;;
                -V|--version)     echo "$PROG $VERSION"; exit 0 ;;
                --)               shift; break ;;
                -*)               die "unknown option: $1" "Run '$PROG --help' for usage." ;;
                *)
                    [[ $dir_set == true ]] && die "more than one directory given: $1"
                    monitor_dir=$1; dir_set=true; shift ;;
            esac
        done

        if (( $# )); then
            [[ $dir_set == true || $# -gt 1 ]] && die "more than one directory given"
            monitor_dir=$1
        fi

        if [[ $want_help == true ]]; then
            display_help
            exit 0
        fi

        [[ -z $chosen_events ]] || events=$chosen_events
        types=$chosen_types
    }

    validate() {
        # Event times come from EPOCHSECONDS, which older versions do not have.
        (( BASH_VERSINFO[0] >= 5 )) || die "bash 5.0 or newer is needed; this is $BASH_VERSION"

        [[ -d $monitor_dir ]] || die "not a directory: $monitor_dir"
        [[ -r $monitor_dir && -x $monitor_dir ]] || die "no permission to read: $monitor_dir"
        monitor_dir=$(CDPATH='' cd -- "$monitor_dir" && pwd) || die "cannot open: $monitor_dir"

        local ev re status type
        local -a list=() bad=() wanted=() kept=()

        IFS=, read -ra list <<< "${events//[[:space:]]/}"
        for ev in "${list[@]}"; do
            [[ -z $ev ]] && continue
            if [[ " ${KNOWN_EVENTS[*]} all " == *" $ev "* ]]; then wanted+=("$ev"); else bad+=("$ev"); fi
        done

        (( ${#bad[@]} )) && die "unknown event(s): ${bad[*]}" "Valid: ${KNOWN_EVENTS[*]} all"
        (( ${#wanted[@]} )) || die "no events given" "Valid: ${KNOWN_EVENTS[*]} all"
        [[ $include_access == true && " ${wanted[*]} " != *" access "* ]] && wanted+=(access)

        if [[ " ${wanted[*]} " == *" all "* ]]; then
            events=all
        else
            events=$(IFS=,; printf '%s' "${wanted[*]}")
        fi

        if [[ -n $types ]]; then
            # A space or a new line splits the list as a comma does, so a forgotten comma cannot join
            # two types into one.
            IFS=, read -ra list <<< "${types//[[:space:]]/,}"
            for type in "${list[@]}"; do
                [[ -z $type ]] && continue
                # A value that starts with a hyphen is the option that came after -t, not a type.
                [[ ${type#.} =~ ^[[:alnum:]_+][[:alnum:]._+-]*$ ]] || die "not a file type: $type" "Give extensions, such as: -t py,sh"
                kept+=("${type#.}")
            done
            (( ${#kept[@]} )) || die "no file types given" "Give extensions, such as: -t py,sh"

            # The check above leaves the dot and the plus as the only characters a regex reads specially.
            types=$(IFS=,; printf '%s' "${kept[*]}")
            type_re=${types//./\\.}
            type_re=${type_re//+/\\+}
            type_re="\\.(${type_re//,/|})\$"
        fi

        for re in "${exclude_res[@]}" "${include_res[@]}"; do
            status=0
            [[ '' =~ $re ]] 2>/dev/null || status=$?
            (( status == 2 )) && die "not a valid regular expression: $re"
        done

        if [[ -n $log_file ]]; then
            { exec {log_fd}>>"$log_file"; } 2>/dev/null || die "cannot write to log file: $log_file"
        fi
    }

    # Installs inotify-tools with the distribution's package manager when inotifywait is missing.
    ensure_inotifywait() {
        local distro
        local -a as_root=()

        command -v inotifywait &>/dev/null && return 0

        # Debian also packages a game called pacman, so the distribution decides, not the command name.
        distro=$(sed -nE 's/^ID(_LIKE)?=//p' /etc/os-release 2>/dev/null | tr "\"'\n" ' ')

        if (( EUID != 0 )); then
            command -v sudo &>/dev/null || die "inotify-tools is not installed, and installing it needs root." "Install inotify-tools as root, then run $PROG again."
            as_root=(sudo)
        fi

        # Package manager output goes to stderr so that piped event output stays clean.
        case " $distro " in
            *" arch "*)
                printf '%sinotify-tools is not installed; installing it with pacman%s\n' "$E_NOTE" "$E_R" >&2
                "${as_root[@]}" pacman -S --needed --noconfirm inotify-tools >&2 ||
                    die "pacman could not install inotify-tools." "If the package lists are out of date, run: sudo pacman -Syu" ;;
            *" debian "*|*" ubuntu "*)
                printf '%sinotify-tools is not installed; installing it with apt%s\n' "$E_NOTE" "$E_R" >&2
                # A broken third-party repository fails the update without blocking this install.
                "${as_root[@]}" apt update >&2
                "${as_root[@]}" apt install -y inotify-tools >&2 ||
                    die "apt could not install inotify-tools." ;;
            *)
                die "inotify-tools is not installed." "This system is not Arch or Debian based; install the package that provides inotifywait." ;;
        esac

        command -v inotifywait &>/dev/null || die "inotify-tools was installed, but inotifywait is not on PATH."

        # The exit summary reports watching time, which excludes the install.
        SECONDS=0
    }

    # Tints inotifywait's own status and error lines so they stand apart from events. $1, when given,
    # is a link to make once the watches are in place.
    relay_stderr() {
        local line limit

        while IFS= read -r line; do
            # A path quoted in a message may hold terminal escapes.
            line=${line//[[:cntrl:]]/?}

            case $line in
                # -t hides directory events, so it hides the notice for each new directory as well; a
                # build makes thousands. A directory that could not be watched is reported on its own line.
                "Watching new directory "*)
                    [[ -n $type_re ]] || printf '%s%s%s\n' "$E_NOTE" "$line" "$E_R" ;;
                *"upper limit"*)
                    printf '%s%s%s\n' "$C_ERR" "$line" "$E_R"
                    limit=$(cat /proc/sys/fs/inotify/max_user_watches 2>/dev/null)
                    [[ $limit =~ ^[0-9]+$ ]] &&
                        printf '%sRaise the limit with: sudo sysctl fs.inotify.max_user_watches=%d%s\n' "$E_NOTE" $((limit * 2)) "$E_R" ;;
                *max_user_watches*|*[Ff]ailed*|*[Ee]rror*|*"Couldn't"*|*"No such"*)
                    printf '%s%s%s\n' "$C_ERR" "$line" "$E_R" ;;
                "Watches established.")
                    printf '%s%s%s\n' "$C_OK" "$line" "$E_R"
                    # inotifywait reports the link itself, which tells the event loop that it is ready.
                    [[ -n ${1:-} ]] && ln -s marker "$1" ;;
                *)
                    printf '%s%s%s\n' "$E_NOTE" "$line" "$E_R" ;;
            esac
        done >&2
    }

    # Prints each pattern quoted, wrapping between patterns so that none is split across lines.
    print_patterns() {
        local label re width used sep
        label=$1
        shift
        width=$(tput cols 2>/dev/null) || width=80

        printf '%s%-9s%s' "$C_NOTE" "$label" "$R"
        used=9
        sep=""

        for re in "$@"; do
            re=${re//[[:cntrl:]]/?}
            if [[ -n $sep ]] && (( used + ${#sep} + ${#re} + 2 > width )); then
                printf '\n%9s' ''
                used=9
                sep=""
            fi

            printf "%s%s'%s%s%s'%s" "$sep" "$C_NOTE" "$C_ARG" "$re" "$C_NOTE" "$R"
            (( used += ${#sep} + ${#re} + 2 ))
            sep="  "
        done

        printf '\n'
    }

    print_header() {
        local -a type_list=()

        printf '%s%s%s %sv%s%s  watching %s%s%s\n' "$B" "$PROG" "$R" "$C_DEF" "$VERSION" "$R" "$C_DIR" "${monitor_dir//[[:cntrl:]]/?}" "$R"
        printf '%s%-9s%s%s\n' "$C_NOTE" events: "$R" "$events"
        (( ${#exclude_res[@]} )) && print_patterns exclude: "${exclude_res[@]}"
        (( ${#include_res[@]} )) && print_patterns include: "${include_res[@]}"

        if [[ -n $types ]]; then
            IFS=, read -ra type_list <<< "$types"
            print_patterns types: "${type_list[@]}"
        fi

        [[ -n $log_file ]] && printf '%s%-9s%s%s\n' "$C_NOTE" log: "$R" "${log_file//[[:cntrl:]]/?}"
        printf '%sCtrl-C to stop%s\n' "$C_NOTE" "$R"
    }

    print_summary() {
        local total ev n elapsed
        total=0
        elapsed=$SECONDS
        for n in "${EV_COUNT[@]}"; do (( total += n )); done

        printf '\n%sStopped after %dm %02ds, %d event(s)%s\n' "$B" $((elapsed / 60)) $((elapsed % 60)) "$total" "$R"
        (( total )) || return 0

        local -A shown=()
        for ev in "${EVENT_ORDER[@]}" "${!EV_COUNT[@]}"; do
            [[ -n ${EV_COUNT[$ev]:-} && -z ${shown[$ev]:-} ]] || continue
            shown[$ev]=1
            printf '  %s%-13s%s %8d\n' "${EV_COLOR[$ev]:-}" "$ev" "$R" "${EV_COUNT[$ev]}"
        done

        if (( ${repaired_dirs:-0} || ${repaired_entries:-0} )); then
            printf '%sPicked up %d creation(s) and %d new director(ies) that inotifywait missed%s\n' \
                "$C_NOTE" "$repaired_entries" "$repaired_dirs" "$R"
        fi
    }

    cleanup() {
        trap - EXIT INT TERM
        [[ -n ${iw_pid:-} ]] && kill "$iw_pid" 2>/dev/null
        (( ${#helpers[@]} )) && kill "${helpers[@]}" 2>/dev/null
        [[ -n ${beat_pid:-} ]] && kill "$beat_pid" 2>/dev/null
        [[ -n ${state_dir:-} ]] && rm -rf -- "${state_dir:?}"
        [[ $use_color == true ]] && printf '%s' "$R"
        print_summary
    }

    # Joins patterns into one regex for paths as inotifywait reports and matches them: under the root
    # it was given, which is $1. Each applies only below the watched directory, so a word in that
    # directory's own path cannot match everything. A leading ^ means the top of the watched
    # directory; ^/ is an absolute path.
    # inotifywait reports a directory's own events without a trailing slash, so a pattern ending in
    # / or /$ is widened to match the directory itself as well as everything in it.
    join_patterns() {
        local pattern re root joined
        local -a branches=()
        root=$(printf '%s' "${1%/}" | sed 's/[][\.*^$+?(){}|]/\\&/g')
        shift
        joined=""

        for pattern in "$@"; do
            split_alternatives "$pattern"

            for re in "${branches[@]}"; do
                if [[ $re == */ || $re == */\$ ]]; then
                    re=${re%\$}
                    re=${re%/}
                    re="${re%\\}(/|\$)"
                fi

                case $re in
                    ^/*) ;;
                    ^*)  re="^$root/${re#^}" ;;
                    *)   re="^$root.*($re)" ;;
                esac

                joined+="${joined:+|}$re"
            done
        done

        printf '%s' "$joined"
    }

    # Splits a regex at each | outside parentheses and brackets into the caller's array "branches".
    # The rewriting in join_patterns is right for one alternative at a time: applied to 'a/|b/' as a
    # whole it would anchor and widen only one side.
    split_alternatives() {
        local re char part close inner
        local -i i j depth
        re=$1
        part=""
        depth=0
        branches=()

        for (( i = 0; i < ${#re}; i++ )); do
            char=${re:i:1}

            case $char in
                \\)
                    part+=${re:i:2}
                    (( i++ ))
                    continue ;;
                '[')
                    # A bracket expression is copied whole. In it a ] placed first, after an optional ^,
                    # is a literal, and so is one that closes a class such as [:alpha:].
                    (( j = i + 1 ))
                    [[ ${re:j:1} == '^' ]] && (( j++ ))
                    [[ ${re:j:1} == ']' ]] && (( j++ ))

                    while (( j < ${#re} )) && [[ ${re:j:1} != ']' ]]; do
                        if [[ ${re:j:2} == '[:' || ${re:j:2} == '[=' || ${re:j:2} == '[.' ]]; then
                            close="${re:j+1:1}]"
                            inner=${re:j+2}
                            if [[ $inner == *"$close"* ]]; then
                                inner=${inner%%"$close"*}
                                (( j += ${#inner} + 4 ))
                                continue
                            fi
                        fi
                        (( j++ ))
                    done

                    part+=${re:i:j-i+1}
                    (( i = j ))
                    continue ;;
                '(')
                    (( depth++ )) ;;
                ')')
                    (( depth > 0 )) && (( depth-- )) ;;
                '|')
                    if (( depth == 0 )); then
                        branches+=("$part")
                        part=""
                        continue
                    fi ;;
            esac

            part+=$char
        done

        branches+=("$part")
    }

    # ---------------------------------------------------------------------------------------------
    # Repair of what inotifywait misses in new directories.
    #
    # inotifywait adds its watch to a new directory only after it has read that directory, so a
    # subdirectory made in between gets no watch and no event, then or ever after, and a file made
    # before the watch lands is never reported. Its manual lists this under BUGS as probably not
    # fixable. Measured: unpacking an archive leaves a tenth to a third of the new directories
    # unwatched for good and nine in ten of the new files unreported.
    #
    # So each new directory is swept once, about a second after it appears: its entries are listed,
    # those never announced are fed into the event pipe as CREATE records, and the directories that
    # no watcher holds are handed to one more inotifywait, a helper, that writes into the same pipe.
    # A record is one write of far less than a pipe's atomic size, so records from several writers
    # cannot run into each other.
    #
    # A listing is only acted on behind a marker. The kernel queues the events of one inotifywait in
    # the order they happened (inotify(7)), and inotifywait deals with one event, reading a new
    # directory included, before the next. So once a link made in the marker directory after the
    # listing has come back from every watcher, every event from before the listing has been read
    # and every directory in it is as watched as it is going to be.
    #
    # What this cannot bring back: a change or a removal inside a directory before a helper holds it,
    # a file made and removed again before its directory is swept, and a file made in a directory
    # straight after that directory was moved into the tree. What is made while the first
    # inotifywait is still setting up is not announced either, as before; the directories among it
    # that were left unwatched are taken by a helper, so that what happens in them later is seen.
    # A helper that is killed from outside leaves its directories unwatched for up to a heartbeat.
    #
    # The functions below run inside monitor_directory and share its variables.
    # ---------------------------------------------------------------------------------------------

    # Makes the private directory that holds the marker directory and the listing files. Leaves
    # state_dir empty, and the repair off, when no place is found whose marker events the user's
    # exclude patterns would let through.
    make_state_dir() {
        local base made shown name usable probe
        local -i want inside

        for want in 0 1; do
            for base in "${XDG_RUNTIME_DIR:-}" /tmp /dev/shm; do
                [[ -n $base && -d $base && -w $base ]] || continue
                made=$(mktemp -d "$base/startmon.XXXXXX" 2>/dev/null) || continue

                # Whether it lies inside the watched tree is asked of the filesystem, since the
                # watched directory may have been reached through a link. One outside is taken
                # first: inside, a rename above it would take it away from under the script.
                inside=0
                probe=$made
                while [[ -n $probe ]]; do
                    if [[ $probe -ef $monitor_dir ]]; then
                        inside=1
                        break
                    fi
                    probe=${probe%/*}
                done
                [[ / -ef $monitor_dir ]] && inside=1

                # A place inside the watched tree is reported below it, and may then match an exclude.
                shown=$made
                if [[ $watch_root == . && $made/ == "$abs_prefix"* ]]; then
                    shown=./${made:${#abs_prefix}}
                fi

                usable=true
                (( inside == want )) || usable=false
                for name in marker/ready marker/1 marker/27 marker/beat1 wake/1 wake/27; do
                    [[ -n $exclude_re && $shown/$name =~ $exclude_re ]] && usable=false
                done
                if [[ $usable == false ]]; then
                    rmdir "$made"
                    continue
                fi

                if ! { mkdir "$made/marker" "$made/wake" && : > "$made/start"; } 2>/dev/null; then
                    rm -rf -- "${made:?}"
                    continue
                fi

                state_dir=$made
                marker_dir=$made/marker
                wake_dir=$made/wake
                state_tag=${made##*/}

                # Its own files would otherwise show up as events.
                state_inside=$inside
                return 0
            done
        done

        return 1
    }

    # Starts one more inotifywait on the directories given, writing into the pipe the loop reads, and
    # returns once its watches are in place. $1 is -r to take each directory with all below it, or ""
    # for the directories alone. Sets helper_pid.
    start_helper() {
        local line helper_fd
        local -i status
        local -a depth=()
        [[ $1 == -r ]] && depth=(-r)
        shift

        # The helper keeps no read end of the pipe, so that it ends with the script as the first
        # inotifywait does.
        exec {helper_fd}< <(
            if [[ $watch_root == . ]]; then CDPATH='' cd -- "$monitor_dir" 2>/dev/null || exit 1; fi
            exec inotifywait "${depth[@]}" "${iw_args[@]}" -- "$@" "$marker_dir" 2>&1 > "/proc/self/fd/$iw_fd" {iw_fd}<&-
        )
        helper_pid=$!

        status=1
        while IFS= read -r -u "$helper_fd" line; do
            case $line in
                "Watches established.")
                    status=0
                    break ;;
                "Setting up watches."*) ;;
                *)
                    relay_stderr <<< "$line" ;;
            esac
        done

        if (( status == 0 )); then
            relay_stderr <&"$helper_fd" {iw_fd}<&- &
        else
            kill "$helper_pid" 2>/dev/null
            wait "$helper_pid" 2>/dev/null
        fi
        exec {helper_fd}<&-
        return "$status"
    }

    # An unwatched directory is told by its inode number not being among the watches the kernel
    # lists. On a filesystem where those numbers are not the ones a listing gives, every directory
    # would look unwatched and be watched a second time. So helpers are only used if the watched
    # directory itself is found by its number; without them what was never announced is still shown.
    check_inodes() {
        local key
        printf -v key 'ino:%x ' "$(find -H "$monitor_dir" -maxdepth 0 -printf '%i' 2>/dev/null)"
        grep -qF -- "$key" /proc/"$iw_pid"/fdinfo/* 2>/dev/null || adopting=0
    }

    # Queues a new directory for a sweep. $2 is c for one that was created, whose entries are all
    # new, or m for one that was moved in, whose entries are not.
    add_fresh() {
        (( repair )) || return 0
        if (( ! ${#fresh[@]} )); then
            swept_at=$EPOCHSECONDS
            schedule_wake
            # From here on, a record that only repeats the last one shown has been through note_record.
            (( awaiting )) || last_rec=""
        fi
        [[ ${fresh[$1]:-} == c ]] || fresh[$1]=$2
        busy=1
    }

    # A sweep waits for the turn of the second, so that it takes a burst in one go, and the loop only
    # looks at the clock when a record arrives. A link made a second from now brings one; a burst
    # that ends at once would otherwise leave its directories unswept until the next event. The link
    # goes where only the first inotifywait watches, so that it comes back once.
    schedule_wake() {
        (( wake++ ))
        (( wakes++ ))
        ( sleep 1; ln -s marker "$wake_dir/$wake"; sleep 2; rm -f -- "${wake_dir:?}/$wake" ) < /dev/null > /dev/null 2>&1 &
    }

    # With a helper holding the pipe open, the loop would not see the first inotifywait end, and a
    # helper that ends is only noticed when a record arrives. A link made every three seconds while
    # helpers exist brings one, through whichever watchers are left; the last link is removed first,
    # so they do not pile up. If the link cannot be made and the first inotifywait is gone, no record
    # will ever come, and the script is told to stop.
    start_heartbeat() {
        (
            beat=0
            while sleep 3; do
                rm -f -- "${marker_dir:?}/beat$beat"
                (( beat++ ))
                if ! ln -s marker "$marker_dir/beat$beat" && ! kill -0 "$iw_pid" 2>/dev/null; then
                    kill -TERM "$monitor_pid"
                    break
                fi
            done
        ) < /dev/null > /dev/null 2>&1 &
        beat_pid=$!
    }

    # Recomputes whether the loop has anything to do beyond showing events.
    settle() {
        (( ${#fresh[@]} || awaiting )) || seen=()

        # Directories still queued once a sweep is over need a record to arrive, or they wait for the next event.
        (( ready && ${#fresh[@]} && ! awaiting && ! wakes )) && schedule_wake

        busy=$(( ${#fresh[@]} > 0 || awaiting > 0 || wakes > 0 || ! ready || state_inside ))
    }

    # Gives up a sweep whose marker can no longer come back from every watcher.
    cancel_sweep() {
        local root

        (( awaiting )) || return 0
        awaiting=0
        for root in "${!sweep_roots[@]}"; do
            add_fresh "$root" "${sweep_roots[$root]}"
        done
        sweep_roots=()
        snap=()
    }

    # A helper holds its directories by inode and keeps the path it was started with. After one of
    # them, or a directory above or below it, is renamed, it would report the old path, and the
    # first inotifywait may come to watch the same directories again. So the helpers are stopped
    # and their directories swept again from the paths they now have.
    regroup() {
        local root hit
        hit=false

        for root in "${!adopted[@]}"; do
            [[ $root == "$path" || $root == "$path"/* || $path == "$root"/* ]] && hit=true
        done
        [[ $hit == true ]] || return 0

        # A helper still on its way out could send back the marker of the next sweep.
        kill "${helpers[@]}" 2>/dev/null
        wait "${helpers[@]}" 2>/dev/null
        helpers=()
        cancel_sweep
        for root in "${!adopted[@]}"; do
            add_fresh "$root" m
        done
        adopted=()
        owner=()
        depth_of=()
    }

    # A build unpacks into a temporary directory and renames it into place within the second, before
    # its sweep. What is queued and what was announced under the old path $1 is carried over to
    # the new path $2, or the creations inside would never be shown.
    follow_rename() {
        local old new key parent mode
        old=$1
        new=$2

        cancel_sweep

        # A directory below a created one is itself all new, whether or not it was announced.
        mode=""
        parent=$old
        while [[ -n $parent ]]; do
            if [[ ${fresh[$parent]:-} == c ]]; then
                mode=c
                break
            fi
            [[ $parent == */* ]] || break
            parent=${parent%/*}
        done

        for key in "${!fresh[@]}"; do
            if [[ $key == "$old" || $key == "$old"/* ]]; then
                fresh[$new${key:${#old}}]=${fresh[$key]}
                unset 'fresh[$key]'
            fi
        done
        [[ -n $mode ]] && add_fresh "$new" c

        for key in "${!seen[@]}"; do
            if [[ $key == "$old" || $key == "$old"/* ]]; then
                seen[$new${key:${#old}}]=1
                unset 'seen[$key]'
            fi
        done
    }

    # inotifywait 4.23 goes on reporting part of a renamed directory under its old name: of the
    # directories below one that was renamed, about a third keep the old path for good. Each rename
    # of a directory is remembered here, old path to new, so that the loop can put such a path right.
    note_rename() {
        local key value

        for key in "${!renamed[@]}"; do
            value=${renamed[$key]}
            if [[ $value == "$1" || $value == "$1"/* ]]; then
                renamed[$key]=$2${value:${#1}}
            fi
        done

        renamed[$1]=$2
        unset 'renamed[$2]'
        renames=${#renamed[@]}

        # Both hold answers worked out before this rename.
        resolved=()
        last_rec=""
    }

    # Works out, once per directory, what the directory part of a path should read after the
    # renames so far, and keeps the answer in "resolved". A rename below a renamed directory takes
    # a second pass. An old name that is a directory again is in use, and a path under it is left
    # as it is: nothing tells its events from late ones of the directory that had the name before.
    resolve_dir() {
        local probe current
        local -i pass
        current=$dir

        for (( pass = 0; pass < 16; pass++ )); do
            probe=$current
            while true; do
                if [[ -n ${renamed[$probe]+set} && ! -d $abs_prefix${probe:skip} ]]; then
                    current=${renamed[$probe]}${current:${#probe}}
                    continue 2
                fi
                [[ $probe == */* ]] || break
                probe=${probe%/*}
            done
            break
        done

        # Only a cache: emptied now and then, it cannot grow with every directory ever seen.
        (( ${#resolved[@]} > 5000 )) && resolved=()
        resolved[$dir]=$current
    }

    # A long session must not pile up processes. Past eight helpers they are replaced by one or two
    # that hold the same directories, and the old ones are stopped once the new are up. An event in
    # the instant between would be shown twice, so this waits for a heartbeat that finds nothing
    # shown since the one before.
    merge_helpers() {
        local root count
        local -i total
        local -a whole=() alone=() started=()

        total=0
        for count in "${EV_COUNT[@]}"; do
            (( total += count ))
        done
        if (( ${#helpers[@]} < 8 || awaiting || ${#fresh[@]} || total != beat_total )); then
            beat_total=$total
            return 0
        fi

        for root in "${!adopted[@]}"; do
            if [[ ! -d $abs_prefix${root:skip} ]]; then
                unset 'adopted[$root]' 'owner[$root]' 'depth_of[$root]'
            elif [[ ${depth_of[$root]} == -r ]]; then
                whole+=("$root")
            else
                alone+=("$root")
            fi
        done

        # Nothing changes hands unless every new helper is up.
        if (( ${#whole[@]} )); then
            start_helper -r "${whole[@]}" || return 0
            started+=("$helper_pid")
        fi
        if (( ${#alone[@]} )); then
            if ! start_helper "" "${alone[@]}"; then
                (( ${#started[@]} )) && kill "${started[@]}" 2>/dev/null
                (( ${#started[@]} )) && wait "${started[@]}" 2>/dev/null
                return 0
            fi
            started+=("$helper_pid")
        fi

        # A helper still on its way out could send back the marker of the next sweep.
        kill "${helpers[@]}" 2>/dev/null
        wait "${helpers[@]}" 2>/dev/null
        helpers=("${started[@]}")

        for root in "${whole[@]}"; do
            owner[$root]=${started[0]}
        done
        for root in "${alone[@]}"; do
            owner[$root]=${started[-1]}
        done
    }

    # Drops the helpers that have ended and gives up a sweep that cannot finish.
    check_watchers() {
        local pid root
        local -a alive=()

        # With the first inotifywait gone, stopping the helpers closes the pipe and ends the loop.
        if ! kill -0 "$iw_pid" 2>/dev/null; then
            (( ${#helpers[@]} )) && kill "${helpers[@]}" 2>/dev/null
            helpers=()
            repair=0
            awaiting=0
            fresh=()
            return
        fi

        for pid in "${helpers[@]}"; do
            kill -0 "$pid" 2>/dev/null && alive+=("$pid")
        done

        # A marker cannot come back from a helper that is gone, and its directories are unwatched again.
        if (( ${#alive[@]} != ${#helpers[@]} )); then
            helpers=("${alive[@]}")
            cancel_sweep
            for root in "${!owner[@]}"; do
                [[ " ${alive[*]} " == *" ${owner[$root]} "* ]] && continue
                unset 'adopted[$root]' 'owner[$root]' 'depth_of[$root]'
                add_fresh "$root" m
            done
            settle
        fi

        # Nor from a marker directory that has lost its watch; after three such sweeps the repair stops.
        if (( awaiting && EPOCHSECONDS - swept_at > 20 )); then
            cancel_sweep
            if (( ++stalls >= 3 )); then
                repair=0
                fresh=()
            fi
            settle
        fi
    }

    # Bookkeeping for one record, before any of the user's filters. Returns 1 for a record that is
    # not an event to show.
    note_record() {
        if (( ! state_on )); then
            [[ -n $exclude_re && $ev == *ISDIR && $path =~ $exclude_re ]] && return 1
            return 0
        fi

        # The loop has no clock of its own: this is where a sweep that has waited out its second
        # starts, on the wake-up record if nothing else arrives.
        # A listing must not come between the two halves of a rename, which are a second apart at most.
        if (( ready && ! awaiting && ${#fresh[@]} && EPOCHSECONDS != swept_at )) &&
           (( ! moving || EPOCHSECONDS - moved_at > 1 )); then
            start_sweep
        fi
        if (( (awaiting || ${#helpers[@]}) && EPOCHSECONDS != checked_at )); then
            checked_at=$EPOCHSECONDS
            check_watchers
        fi

        if [[ $path == */"$state_tag"/* ]]; then
            if [[ $ev == CREATE ]]; then
                case $path in
                    */marker/beat*)
                        if [[ ${path##*/} != "$last_beat" ]]; then
                            last_beat=${path##*/}
                            merge_helpers
                        fi ;;
                    */wake/*)
                        (( wakes > 0 )) && (( wakes-- ))
                        settle ;;
                    */marker/ready)
                        ready=1
                        check_inodes
                        start_sweep ;;
                    */marker/"$serial")
                        (( awaiting > 0 )) && (( --awaiting == 0 )) && finish_sweep ;;
                esac
            fi
            return 1
        fi

        # inotifywait applies an exclude to what happens inside a directory, not to the events of
        # the directory itself.
        [[ -n $exclude_re && $ev == *ISDIR && $path =~ $exclude_re ]] && return 1

        # A directory made twice with nothing shown in between is two directories: its record is
        # cleared so that the second cannot pass as a repeat of the first.
        if [[ $ev == *ISDIR ]]; then
            case $ev in
                CREATE,*)
                    rec=""
                    # A name that an earlier rename left free may be a directory again.
                    if (( renames )); then
                        resolved=()
                        last_rec=""
                    fi
                    # A directory this script announced itself comes back through the pipe once and
                    # has been swept already. Any other is new: what was known of a directory that
                    # had this path before, a helper holding it included, is about that one.
                    if [[ -n ${echoed[$path]:-} ]]; then
                        unset 'echoed[$path]'
                    else
                        unset 'tries[$path]' 'adopted[$path]' 'owner[$path]' 'depth_of[$path]'
                        add_fresh "$path" c
                    fi ;;
                MOVED_FROM,*)
                    rec=""
                    (( ${#helpers[@]} )) && regroup
                    moved_from=$path
                    moved_at=$EPOCHSECONDS
                    moving=1 ;;
                MOVED_TO,*)
                    (( ${#helpers[@]} )) && regroup
                    unset 'tries[$path]' 'adopted[$path]' 'owner[$path]' 'depth_of[$path]'
                    if (( renames )); then
                        resolved=()
                        last_rec=""
                    fi
                    # The two halves of a rename inside the tree arrive one after the other.
                    if [[ -n $moved_from ]] && (( EPOCHSECONDS - moved_at <= 1 )); then
                        follow_rename "$moved_from" "$path"
                        note_rename "$moved_from" "$path"
                    fi
                    moved_from=""
                    moving=0
                    rec=""
                    add_fresh "$path" m ;;
            esac
        fi

        # Only an announced arrival counts: a file made before its directory was watched and
        # written to afterwards has events, yet its creation was never shown.
        if (( ${#fresh[@]} || awaiting )) && [[ $ev == CREATE* || $ev == MOVED_TO* ]]; then
            seen[$path]=1
        fi

        return 0
    }

    # Lists the queued directories and sends the marker after the listing.
    start_sweep() {
        local root parent nested
        local -a tops=() only=()

        (( ${#fresh[@]} )) || return 0
        swept_at=$EPOCHSECONDS

        if [[ ${fresh[$watch_root]:-} == s ]]; then
            # Once, after the first inotifywait is up: the directories made while it was reading the
            # tree, some of which it will have missed in the same way.
            tops=("$watch_root")
            only=(-type d -cnewer "$state_dir/start")
            sweep_roots[$watch_root]=s
            unset 'fresh[$watch_root]'
        else
            for root in "${!fresh[@]}"; do
                sweep_roots[$root]=${fresh[$root]}

                # A directory queued below another queued one is listed with it.
                nested=false
                parent=$root
                while [[ $parent == */* ]]; do
                    parent=${parent%/*}
                    [[ -n $parent ]] || break
                    if [[ -n ${fresh[$parent]:-} ]]; then
                        nested=true
                        break
                    fi
                done
                [[ $nested == true ]] || tops+=("$root")
            done
            fresh=()
        fi

        (
            CDPATH='' cd -- "$monitor_dir" 2>/dev/null || exit 1
            # -H: the watched directory itself may be a link.
            exec find -H "${tops[@]}" "${only[@]}" -printf '%y %i %p\0'
        ) > "$state_dir/listing" 2>/dev/null
        mapfile -d '' -t snap < "$state_dir/listing"

        # A link that points nowhere makes one CREATE and nothing else, whatever events were asked for.
        # The link of the sweep before is removed, so they do not pile up.
        rm -f -- "${marker_dir:?}/$serial"
        (( serial++ ))
        if ln -s marker "$marker_dir/$serial" 2>/dev/null; then
            awaiting=$(( 1 + ${#helpers[@]} ))
        else
            for root in "${!sweep_roots[@]}"; do
                fresh[$root]=${sweep_roots[$root]}
            done
            sweep_roots=()
            snap=()
            if (( ++stalls >= 3 )); then
                repair=0
                fresh=()
            fi
        fi
        settle
    }

    # Runs when the marker has come back from every watcher: shows what was never announced and
    # hands the unwatched directories to a helper.
    finish_sweep() {
        local entry type inode key rule hole pruned parent real pid mode merged queue_fd
        local -a whole=() alone=() files=() started=() taken_whole=() taken_alone=() queue=()
        local -A watched=() above_watched=() hole_mode=() hole_key=() rule_of=()
        local path
        local -i found
        found=0

        # Which of the listed directories does some watcher hold? The kernel lists each watch of a
        # process with its inode.
        for entry in "${snap[@]}"; do
            [[ $entry == d* ]] || continue
            entry=${entry:2}
            printf 'ino:%x \n' "${entry%% *}"
        done > "$state_dir/inodes"

        if [[ -s $state_dir/inodes ]]; then
            files=(/proc/"$iw_pid"/fdinfo/*)
            for pid in "${helpers[@]}"; do
                files+=(/proc/"$pid"/fdinfo/*)
            done

            while read -r key; do
                watched[$key]=1
            done < <(grep -ohF -f "$state_dir/inodes" "${files[@]}" 2>/dev/null)
        fi

        # An unwatched directory with a watched one below it cannot be taken whole, or that one
        # would be watched twice and its events shown twice.
        for entry in "${snap[@]}"; do
            [[ $entry == d* ]] || continue
            entry=${entry:2}
            printf -v key 'ino:%x' "${entry%% *}"
            [[ -n ${watched[$key]:-} ]] || continue

            parent=${entry#* }
            while [[ $parent == */* ]]; do
                parent=${parent%/*}
                [[ -z $parent || -n ${above_watched[$parent]:-} ]] && break
                above_watched[$parent]=1
            done
        done

        pruned=""
        hole=""
        for entry in "${snap[@]}"; do
            type=${entry:0:1}
            entry=${entry:2}
            inode=${entry%% *}
            path=${entry#* }

            # What the user excluded is unwatched on purpose, with everything below it.
            [[ -n $pruned && $path == "$pruned"/* ]] && continue
            if [[ $path == */"$state_tag" || ( -n $exclude_re && $path =~ $exclude_re ) ]]; then
                [[ $type == d ]] && pruned=$path
                continue
            fi

            # Whether an entry is new is decided by the nearest queued directory above it: all that
            # lies in a created one is, while what a moved-in one brought with it is not. A directory
            # is listed before its entries, so the answer for the parent is already there.
            rule=${sweep_roots[$path]:-}
            [[ -n $rule ]] || rule=${rule_of[${path%/*}]:-}
            [[ $type == d ]] && rule_of[$path]=$rule

            if [[ $type == d ]] && [[ -z $hole || $path != "$hole"/* ]]; then
                hole=""
                printf -v key 'ino:%x' "$inode"
                real=$abs_prefix${path:skip}

                if (( adopting )) && [[ -z ${watched[$key]:-} && ${adopted[$path]:-} != "$key" ]] &&
                   (( ${tries[$path]:-0} < 5 )) && [[ -r $real && -x $real ]]; then
                    hole_key[$path]=$key
                    mode=m
                    [[ $rule == c ]] && mode=c
                    hole_mode[$path]=$mode

                    (( found++ ))

                    if [[ -n ${above_watched[$path]:-} ]]; then
                        alone+=("$path")
                    else
                        whole+=("$path")
                        hole=$path
                    fi
                fi
            elif [[ $type == d ]]; then
                (( found++ ))
            fi

            if [[ $rule == c && -z ${seen[$path]:-} && -z ${dropped[CREATE]:-} ]]; then
                seen[$path]=1
                (( repaired_entries++ ))
                if [[ $type == d ]]; then
                    queue+=("CREATE,ISDIR$path")
                    echoed[$path]=1
                else
                    queue+=("CREATE$path")
                fi
            fi
        done

        snap=()
        sweep_roots=()

        if (( ${#queue[@]} )); then
            (
                exec {queue_fd}> "/proc/self/fd/$iw_fd" {iw_fd}<&-
                for entry in "${queue[@]}"; do
                    printf '%s\0' "$entry" >&"$queue_fd"
                done
            ) < /dev/null 2> /dev/null &
        fi

        # A directory removed since the listing would make its helper refuse all the others.
        for path in "${whole[@]}"; do
            [[ -d $abs_prefix${path:skip} ]] && taken_whole+=("$path")
        done
        for path in "${alone[@]}"; do
            [[ -d $abs_prefix${path:skip} ]] && taken_alone+=("$path")
        done

        # Nothing is recorded until every helper of this round is up.
        merged=true
        if (( ${#taken_whole[@]} )); then
            if start_helper -r "${taken_whole[@]}"; then started+=("$helper_pid"); else merged=false; fi
        fi
        if [[ $merged == true ]] && (( ${#taken_alone[@]} )); then
            if start_helper "" "${taken_alone[@]}"; then started+=("$helper_pid"); else merged=false; fi
        fi

        if [[ $merged == true ]]; then
            (( repaired_dirs += found ))
            helpers+=("${started[@]}")
            for path in "${taken_whole[@]}"; do
                adopted[$path]=${hole_key[$path]}
                owner[$path]=${started[0]}
                depth_of[$path]=-r
                unset 'tries[$path]'
            done
            for path in "${taken_alone[@]}"; do
                adopted[$path]=${hole_key[$path]}
                owner[$path]=${started[-1]}
                depth_of[$path]=""
                unset 'tries[$path]'
            done

            if (( ${#helpers[@]} && ! beating )); then
                beating=1
                start_heartbeat
            fi
        else
            (( ${#started[@]} )) && kill "${started[@]}" 2>/dev/null
            (( ${#started[@]} )) && wait "${started[@]}" 2>/dev/null
            for path in "${taken_whole[@]}" "${taken_alone[@]}"; do
                tries[$path]=$(( ${tries[$path]:-0} + 1 ))
            done
        fi

        # Each taken directory is swept once more, for what was made in it while its helper started
        # and for what the helper's own reading of it missed.
        for path in "${taken_whole[@]}" "${taken_alone[@]}"; do
            add_fresh "$path" "${hole_mode[$path]}"
        done

        stalls=0
        settle
    }

    monitor_directory() {
        local re bare hide_root watch_root
        local -a iw_args=() path_excludes=() roots=()

        # inotifywait would stop watching the whole tree if its root were excluded, so ./ is
        # applied to its output instead.
        hide_root=false
        for re in "${exclude_res[@]}"; do
            bare=${re#^}
            bare=${bare%\$}
            if [[ ${bare//\\/} == ./ ]]; then hide_root=true; else path_excludes+=("$re"); fi
        done

        # bash reads a pipe one byte per system call, which costs more than everything else done for
        # an event. So inotifywait watches "." from inside the directory and reports short relative
        # paths, sends no timestamp, and writes each event as one record: the event names, which
        # never hold a dot or a slash, then the path, which always starts with one.
        # A pattern anchored to an absolute path, at its start or in a later alternative, can only
        # match absolute paths. The ^ of a negated set such as [^/] is not an anchor.
        watch_root=.
        for re in "${path_excludes[@]}" "${include_res[@]}"; do
            [[ $re == ^/* || $re == *[!\[]^/* ]] && watch_root=$monitor_dir
        done

        # The own-file test needs the real path, while a printed or logged path must hold no control
        # characters, so the watched directory is kept in both forms.
        local abs_prefix shown_prefix skip
        abs_prefix="$monitor_dir/"
        [[ $monitor_dir == / ]] && abs_prefix=/
        shown_prefix=${abs_prefix//[[:cntrl:]]/?}
        skip=2
        [[ $watch_root == . ]] || skip=${#abs_prefix}

        # inotifywait refuses --include together with --exclude, so -i is applied to its output.
        local exclude_re include_re own_fd
        exclude_re=""
        include_re=""
        (( ${#path_excludes[@]} )) && exclude_re=$(join_patterns "$watch_root" "${path_excludes[@]}")
        (( ${#include_res[@]} )) && include_re=$(join_patterns "$watch_root" "${include_res[@]}")

        # Reporting writes to our own log or redirected output would trigger more writes without end.
        local -a own_fds=()
        [[ -n ${log_fd:-} ]] && own_fds+=("$log_fd")
        [[ -f /dev/stdout ]] && own_fds+=(1)

        local marker_dir wake_dir state_tag state_prefix helper_pid iw_events
        local -i state_inside state_on
        state_dir=""
        beat_pid=""
        declare -ga helpers=()
        state_inside=0
        state_on=0
        # No path starts with two slashes, so without a state directory nothing matches.
        state_prefix=//
        if make_state_dir; then
            state_on=1
            state_prefix=$state_dir/
        fi

        # The repair learns of new directories from their own events and of its marker from a
        # CREATE, so inotifywait is asked for those whatever the user chose; the ones not chosen
        # are dropped again below.
        local -A dropped=()
        iw_events=$events
        if [[ -n $state_dir && $events != all ]]; then
            [[ ,$events, == *,create,* ]] || { iw_events+=,create; dropped[CREATE]=1; }
            [[ ,$events, == *,move,* || ,$events, == *,moved_to,* ]] || { iw_events+=,moved_to; dropped[MOVED_TO]=1; }
            [[ ,$events, == *,move,* || ,$events, == *,moved_from,* ]] || { iw_events+=,moved_from; dropped[MOVED_FROM]=1; }
        fi

        iw_args=(-m --format '%e%w%f%0' --no-newline)
        [[ $iw_events != all ]] && iw_args+=(-e "$iw_events")
        [[ -n $exclude_re ]] && iw_args+=(--exclude "$exclude_re")

        roots=("$watch_root")
        [[ -n $state_dir ]] && roots+=("$marker_dir" "$wake_dir")

        declare -gA EV_COUNT=()
        declare -gi repaired_dirs repaired_entries
        repaired_dirs=0
        repaired_entries=0
        print_header

        exec {iw_fd}< <(
            if [[ $watch_root == . ]]; then
                CDPATH='' cd -- "$monitor_dir" 2>/dev/null || die "cannot enter: $monitor_dir"
            fi
            exec inotifywait -r "${iw_args[@]}" -- "${roots[@]}" 2> >(relay_stderr "${state_dir:+$marker_dir/ready}")
        )
        iw_pid=$!

        trap cleanup EXIT
        trap 'exit 130' INT
        trap 'exit 143' TERM

        local cols
        cols=80
        if [[ $collapse == true ]]; then
            cols=$(tput cols 2>/dev/null) || cols=80
            trap 'cols=$(tput cols 2>/dev/null) || cols=80' WINCH
        fi

        local -A fresh=() seen=() echoed=() adopted=() owner=() depth_of=() tries=() sweep_roots=() renamed=() resolved=()
        local -a snap=()
        local -i busy awaiting serial ready repair adopting stalls swept_at checked_at wake wakes beating moving drops renames beat_total
        busy=0
        awaiting=0
        serial=0
        ready=1
        repair=0
        adopting=1
        stalls=0
        swept_at=0
        checked_at=0
        wake=0
        wakes=0
        beating=0
        moving=0
        renames=0
        beat_total=-1
        drops=${#dropped[@]}

        if [[ -n $state_dir ]]; then
            repair=1
            ready=0
            fresh[$watch_root]=s
            busy=1
        fi

        local rec last_rec last_beat moved_from ev path dir stale rel name kind shown_dir name_color tail log_tail now ts time repeat
        local -i moved_at
        last_rec=""
        last_beat=""
        moved_from=""
        moved_at=0
        now=0
        repeat=1

        while IFS= read -r -d '' -u "$iw_fd" rec; do
            # A burst of the same event on the same path reuses everything worked out for the first.
            if [[ $rec != "$last_rec" ]]; then
                ev=${rec%%[./]*}
                path=${rec:${#ev}}

                # After a rename, part of what lies below the directory is still reported under its old name.
                if (( renames )); then
                    dir=${path%/*}
                    [[ -n ${resolved[$dir]+set} ]] || resolve_dir
                    if [[ ${resolved[$dir]} != "$dir" ]]; then
                        stale=$path
                        path=${resolved[$dir]}/${path##*/}
                        # A directory the script announced under the old path is this one; without
                        # its note it would pass for a new directory and be announced all over again.
                        if [[ $ev == CREATE,ISDIR && -n ${echoed[$stale]+set} ]]; then
                            unset 'echoed[$stale]'
                            echoed[$path]=1
                        fi
                    fi
                fi

                # While nothing is pending, only a directory's own event concerns the repair.
                if (( busy )) || [[ $ev == *ISDIR || $path == "$state_prefix"* ]]; then
                    note_record || continue
                fi

                (( drops )) && [[ -n ${dropped[${ev%%,*}]:-} ]] && continue
                rel=${path:skip}

                [[ $hide_root == true && -z $rel ]] && continue
                [[ -n $include_re && ! $path =~ $include_re ]] && continue
                [[ -n $type_re && ( ! $path =~ $type_re || ,$ev, == *,ISDIR,* ) ]] && continue
                for own_fd in "${own_fds[@]}"; do
                    [[ $abs_prefix$rel -ef /dev/fd/$own_fd ]] && continue 2
                done

                # A file name may hold newlines or terminal escapes, which would corrupt the display and log.
                [[ $rel == *[[:cntrl:]]* ]] && rel=${rel//[[:cntrl:]]/?}

                kind=${ev%%,*}
                [[ $kind == ISDIR ]] && { kind=${ev#*,}; kind=${kind%%,*}; }

                [[ -n ${log_fd:-} ]] && printf -v log_tail '%-13s %s%s' "$ev" "$shown_prefix" "$rel"

                name=${rel##*/}
                shown_dir=${rel:0:${#rel}-${#name}}
                [[ $full_paths == true ]] && shown_dir=$shown_prefix$shown_dir

                if [[ -z $name ]]; then
                    # Event on a watched directory itself: show it as parent/ + dir/.
                    name=${shown_dir%/}
                    name=${name##*/}
                    shown_dir=${shown_dir%"$name"/}
                    name=${name:-.}/
                    name_color=$C_DIR
                elif [[ ,$ev, == *,ISDIR,* ]]; then
                    name+=/
                    name_color=$C_DIR
                else
                    case $name in
                        *.o|*.a|*.so|*.so.*|*.lo|*.la|*.gch|*.pyc|*.obj|*.dll) name_color=$C_OBJ ;;
                        *.tmp|*.temp|*.swp|*.swx|*~|*.part|.#*|*.lock|*.crdownload) name_color=$C_TMP ;;
                        *) name_color=$C_FILE ;;
                    esac
                fi

                printf -v tail '%s%-13s%s  %s%s%s%s%s%s' \
                    "${EV_COLOR[$kind]:-$B}" "$kind" "$R" \
                    "$C_PATH" "$shown_dir" "$R" "$name_color" "$name" "$R"

                last_rec=$rec
                repeat=0
            fi

            # The clock is read here, at most one pipe buffer of events after inotifywait saw them.
            # inotifywait wrote AM and PM in English whatever the locale, so this does too.
            if (( EPOCHSECONDS != now )); then
                now=$EPOCHSECONDS
                LC_ALL=C printf -v ts '%(%m-%d-%Y %I:%M:%S %p)T' "$now"
                if [[ $show_date == true ]]; then time=$ts; else time=${ts#* }; fi
            fi

            (( EV_COUNT[$kind]++ ))
            [[ -n ${log_fd:-} ]] && printf '[%s] %s\n' "$ts" "$log_tail" >&"$log_fd"

            # 17 is the event column, 13 wide, and the two gaps beside it; 2 is the gap before the mark.
            if (( ++repeat > 1 )) && [[ $collapse == true ]] &&
               (( ${#time} + 17 + ${#shown_dir} + ${#name} + 2 + ${#MARK} + ${#repeat} < cols )); then
                printf '\e[1A\r\e[2K%s%s%s  %s  %s%s%d%s\n' "$C_TIME" "$time" "$R" "$tail" "$C_COUNT" "$MARK" "$repeat" "$R"
                continue
            fi

            repeat=1
            printf '%s%s%s  %s\n' "$C_TIME" "$time" "$R" "$tail"
        done

        local -i ended
        ended=0
        wait "$iw_pid" 2>/dev/null || ended=$?
        iw_pid=""
        (( ended == 0 )) || printf '%sinotifywait exited with status %d%s\n' "$C_ERR" "$ended" "$E_R" >&2
        return "$ended"
    }

    parse_arguments "$@"
    validate
    ensure_inotifywait
    monitor_directory
)
