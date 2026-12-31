#!/usr/bin/env bash
#
# 06-system-admin.sh
#
# Reports system information, maintains the system, and manages systemd services
# and Docker.
#

# ==============================================================================
# SYSTEM INFORMATION
# ==============================================================================

this_pc() {
    # A subshell keeps os-release variables such as NAME and ID out of the
    # calling shell.
    (
        # shellcheck source=/etc/os-release
        source /etc/os-release
        printf 'Operating System: %s\n' "${NAME:-Unknown}"
        printf 'Specific Version: %s\n' "${VERSION_ID:-Unknown}"
    )
    printf 'Architecture:     %s\n' "$(uname -m)"
    echo
}

# Advanced system information
sys_info() {
    local cpu_model cpu_cores total_mem total_processes running_processes
    echo "System Information"
    echo "====================="
    echo

    echo "BASIC INFO:"
    echo "  Hostname: $(hostname)"
    echo "  OS: $(grep PRETTY_NAME /etc/os-release | cut -d= -f2- | tr -d '"')"
    echo "  Kernel: $(uname -r)"
    echo "  Architecture: $(uname -m)"
    echo "  Uptime: $(uptime -p)"
    echo

    echo "HARDWARE:"
    cpu_model=$(grep "model name" /proc/cpuinfo | head -n 1 | cut -d: -f2 |
        xargs)
    cpu_cores=$(nproc)
    total_mem=$(free -h | awk 'NR==2{print $2}')
    echo "  CPU: $cpu_model ($cpu_cores cores)"
    echo "  Memory: $total_mem"
    echo

    echo "STORAGE:"
    df -h --output=source,size,used,pcent,target | grep -E '^(/dev|tmpfs)' | \
    while read -r _ size used pcent target; do
        echo "  $target: $used/$size ($pcent)"
    done
    echo

    echo "NETWORK:"
    ip addr show | awk '/inet / && !/127.0.0.1/ {
        iface = $NF
        ip = $2
        printf "  %s: %s\n", iface, ip
    }'
    echo

    echo "PROCESSES:"
    total_processes=$(ps -e -o pid= | wc -l)
    running_processes=$(ps -eo stat= | awk '/^R/{n++} END{print n+0}')
    echo "  Total: $total_processes"
    echo "  Running: $running_processes"
}

alias sysinfo='sys_info'

# Real-time system monitoring dashboard
sys_monitor() {
    local refresh_rate
    refresh_rate=${1-2}
    _valid_interval "$refresh_rate" || return

    while true; do
        clear
        echo "SYSTEM MONITOR - Refresh: ${refresh_rate}s (Ctrl+C to exit)"
        echo "================================================================"
        echo

        echo "SYSTEM INFO:"
        echo "  Hostname: $(hostname)"
        echo "  Uptime: $(uptime -p)"
        echo "  Load: $(uptime | awk -F'load average:' '{print $2}')"
        echo

        echo "CPU USAGE:"
        LC_ALL=C top -bn1 | LC_ALL=C awk -F'[ ,]+' '/Cpu\(s\)/ {
            for (i=2; i<=NF; i++) if ($i == "id") {
                printf "  CPU: %.1f%%\n", 100 - $(i-1)
                found=1
            }
        } END { if (!found) print "  CPU usage unavailable" }'
        echo

        echo "MEMORY USAGE:"
        free -m | awk 'NR==2{printf "  Memory: %s/%s MiB (%.1f%%)\n", $3, $2, ($2 ? $3*100/$2 : 0)}'
        free -h | awk 'NR==3{printf "  Swap: %s/%s\n", $3, $2}'
        echo

        echo "DISK USAGE:"
        df -h / | awk 'NR==2{printf "  Root: %s/%s (%s)\n", $3, $2, $5}'
        echo

        echo "TOP PROCESSES (CPU):"
        ps aux --sort=-%cpu | head -n 6 | tail -n 5 |
            awk '{printf "  %-12s %5s%% %s\n", $1, $3, $11}'
        echo

        echo "NETWORK CONNECTIONS:"
        ss -tunH state established 2>/dev/null | wc -l |
            awk '{printf "  Active connections: %s\n", $1}'

        sleep "$refresh_rate" || return
    done
}

# Live temperature dashboard. The body is a subshell so its traps, helpers and
# terminal state never reach the calling shell.
wtemp() (
    local interval live key frame now hwmon chip input value label model block \
        path line
    local cpu gpu board board_other drives seen dimm index name fan power load \
        whole tenth extra bus sensors sensor chips chip_count tone
    local bold dim red yellow green cyan reset eol rule cell
    local cpu_whole cpu_id threads shared core group speed tty_state
    local logfile log_interval interval_us log_us micro stamp next_draw \
        next_log pause
    local body entry day code fault banner logged
    local -a filled=() hollow=() cpu_core=() core_group=() group_first=() \
        group_span=()
    local -a core_khz=() speeds=() placed=()
    local -a gpu_temps=()
    local -A peak=() core_of=() group_of=() lact_id=()

    live=0
    bold='' dim='' red='' yellow='' green='' cyan='' reset='' eol=''
    if [[ -t 1 ]]; then
        live=1
        eol=$'\e[K'
        if [[ ${TERM:-dumb} != dumb && ! -v NO_COLOR ]]; then
            bold=$'\e[1m' dim=$'\e[2m' red=$'\e[1;31m' yellow=$'\e[1;33m'
            green=$'\e[1;32m' cyan=$'\e[1;36m' reset=$'\e[0m'
        fi
    fi

    # micros SECONDS leaves that many microseconds in $micro, and fails unless
    # SECONDS is a whole or decimal number above zero.
    micros() {
        local whole part
        [[ $1 =~ ^([0-9]+\.?[0-9]*|\.[0-9]+)$ ]] || return 1
        whole=${1%%.*} part=''
        if [[ $1 == *.* ]]; then
            part=${1#*.}
        fi
        part=${part}000000
        micro=$(( 10#${whole:-0} * 1000000 + 10#${part:0:6} ))
        (( micro > 0 ))
    }

    # logfile and log_interval stay unset until their option is given, so -l
    # with no path, which means the default file, is told apart from no -l at
    # all.
    interval=2
    while (( $# )); do
        case $1 in
            -h|--help)
                cat <<HELP
${bold}wtemp${reset}  Live temperatures and CPU core speeds for this PC

${cyan}USAGE${reset}
  ${green}wtemp${reset} [${green}-u${reset} ${yellow}SECONDS${reset}] [${green}-l${reset} [${yellow}PATH${reset}] [${green}-L${reset} ${yellow}SECONDS${reset}]]

${cyan}OPTIONS${reset}
  ${green}-u${reset}, ${green}--update-interval${reset} ${yellow}SECONDS${reset}   Seconds between screen updates, as a whole
                                  or decimal number above zero. Default 2.
  ${green}-l${reset}, ${green}--logfile${reset} [${yellow}PATH${reset}]            Also save every update to a log file while
                                  the screen carries on as usual. With no
                                  PATH the file is wtemp_logs.md in the
                                  folder you are in. See LOG FILE below.
  ${green}-L${reset}, ${green}--log-interval${reset} ${yellow}SECONDS${reset}      Seconds between log entries, on a clock of
                                  their own. Needs -l. Without it the log
                                  gets one entry per screen update.
  ${green}-h${reset}, ${green}--help${reset}                      Show this help.

  ${dim}A long option is also written --name=VALUE.${reset}

${cyan}EXAMPLES${reset}
  ${green}wtemp${reset}                         Update every 2 seconds
  ${green}wtemp -u${reset} ${yellow}0.5${reset}                  Update twice a second
  ${green}wtemp -l${reset}                      Also log every update to ./wtemp_logs.md
  ${green}wtemp -l${reset} ${yellow}~/temps.md${reset}           Log to a file you choose
  ${green}wtemp -l -L${reset} ${yellow}60${reset}                Log to ./wtemp_logs.md once a minute
  ${green}wtemp -u${reset} ${yellow}1${reset} ${green}-l${reset} ${yellow}~/t.md${reset} ${green}-L${reset} ${yellow}60${reset}    Update each second, log once a minute
  ${green}wtemp${reset} | cat                   Print one snapshot as plain text, then exit

${cyan}KEYS${reset}
  ${bold}q${reset}  ${bold}Esc${reset}  ${bold}Ctrl+C${reset}   Quit and return to the prompt

${cyan}WHAT IT SHOWS${reset}
  ${bold}CPU${reset}           Every core's speed in MHz under the temperature sensor of
                its chiplet, then the whole CPU. A Ryzen has one sensor
                per chiplet and none per core.
  ${bold}GPU${reset}           Core temperature, plus fan, power draw and load on NVIDIA
                cards. With the LACT service running, also the hotspot
                (the hottest part of the core), the memory junction and
                every memory chip. No card has a sensor per GPU core.
  ${bold}MOTHERBOARD${reset}   Whatever the board reports, such as VRM, RAM, Ethernet
                and chipset sensors.
  ${bold}DRIVES${reset}        NVMe drives. A SATA drive shows "no sensor" until you run
                ${green}sudo modprobe drivetemp${reset}

${cyan}READING A ROW${reset}
  VRM                 ${green}62.0°C${reset}  ${green}████████${reset}${dim}░░░░░░░░${reset}  ${dim}peak  64.5${reset}
  ${dim}sensor              reading 20 to 100°C       highest this run${reset}

${cyan}COLORS${reset}
  ${green}█${reset} normal   ${yellow}█${reset} warm   ${red}█${reset} hot

  ${dim}                     warm from   hot from${reset}
  CPU                    ${yellow}75°C${reset}        ${red}90°C${reset}
  NVIDIA core            ${yellow}70°C${reset}        ${red}84°C${reset}
  NVIDIA hotspot         ${yellow}85°C${reset}       ${red}100°C${reset}
  NVIDIA memory          ${yellow}90°C${reset}       ${red}100°C${reset}
  Other GPUs             ${yellow}70°C${reset}        ${red}85°C${reset}
  Motherboard, RAM       ${yellow}65°C${reset}        ${red}85°C${reset}
  Drives                 ${yellow}55°C${reset}        ${red}70°C${reset}

  NO_COLOR=1 turns the colors off.

${cyan}LOG FILE${reset}
  ${bold}Where the log goes${reset}
  ${green}-l${reset} with nothing after it   wtemp_logs.md, in the folder you are in when
                             you start wtemp.
  ${green}-l${reset} ${yellow}PATH${reset}                    The file you name. PATH can be relative to
                             the folder you are in (${yellow}logs/cpu.md${reset}) or a
                             full path (${yellow}/var/tmp/cpu.md${reset}). Its folder must
                             already exist.

  ${bold}How -l reads what follows it${reset}
  The next word is taken as the PATH unless it starts with a dash, so
  ${green}wtemp -l -L${reset} ${yellow}60${reset} uses the default file and ${green}wtemp -l${reset} ${yellow}60${reset} logs to a
  file named 60. For a file name that starts with a dash, write
  ${green}--logfile=${reset}${yellow}NAME${reset}.

  ${bold}What gets written${reset}
  Each entry opens with a banner between two ruled lines. The banner
  gives the date, the time, the entry number and the PC name. The entry
  number starts again at 1 each time wtemp starts, which marks where one
  run ends and the next begins. Under the banner is the dashboard as
  plain text, indented so a Markdown viewer keeps its columns lined up.
  Two blank lines part one entry from the next. New entries go on the
  end of the file. A file that already exists is added to, never erased.

  ${bold}While it runs${reset}
  The last line of the screen shows the log interval and the full path
  of the log file.
HELP
                return ;;
            -u|--update-interval)
                interval=${2:-}
                shift ;;
            --update-interval=*)
                interval=${1#*=} ;;
            -l|--logfile)
                logfile=''
                if (( $# > 1 )) && [[ $2 != -* ]]; then
                    logfile=$2
                    shift
                fi ;;
            --logfile=*)
                logfile=${1#*=} ;;
            -L|--log-interval)
                log_interval=${2:-}
                shift ;;
            --log-interval=*)
                log_interval=${1#*=} ;;
            *)
                printf 'wtemp: unknown argument: %s. Try wtemp --help\n' \
                    "$1" >&2
                return 2 ;;
        esac
        shift
    done

    if ! micros "$interval"; then
        printf 'wtemp: the update interval must be a number of seconds above zero. Try wtemp --help\n' >&2
        return 2
    fi
    interval_us=$micro log_us=$micro
    if [[ -v logfile && -z $logfile ]]; then
        logfile=wtemp_logs.md
    fi
    logfile=${logfile:-}
    if [[ -v log_interval ]]; then
        if ! micros "$log_interval"; then
            printf 'wtemp: the log interval must be a number of seconds above zero. Try wtemp --help\n' >&2
            return 2
        fi
        log_us=$micro
        if [[ -z $logfile ]]; then
            printf \
                'wtemp: --log-interval needs --logfile. Try wtemp --help\n' >&2
            return 2
        fi
    else
        log_interval=$interval
    fi
    if [[ -n $logfile ]]; then
        if [[ $logfile != /* ]]; then
            logfile=$PWD/$logfile
        fi
        if ! { : >> "$logfile"; } 2>/dev/null; then
            printf 'wtemp: cannot write to the log file %s\n' "$logfile" >&2
            return 1
        fi
    fi

    # Built by appending so the bars stay correct in a non-UTF-8 locale, where
    # slicing a string of block characters would cut them mid-character.
    filled[0]='' hollow[0]='' rule=''
    for (( cell = 1; cell <= 16; cell++ )); do
        filled[cell]=${filled[cell - 1]}█
        hollow[cell]=${hollow[cell - 1]}░
    done
    for (( cell = 0; cell < 76; cell++ )); do
        rule+=─
    done
    banner='' logged=0
    for (( cell = 0; cell < 80; cell++ )); do
        banner+=═
    done

    # shade DEGREES WARM HOT leaves the matching color in $tone.
    shade() {
        if (( $1 >= $3 )); then
            tone=$red
        elif (( $1 >= $2 )); then
            tone=$yellow
        else
            tone=$green
        fi
    }

    # row KEY LABEL MILLIDEGREES WARM HOT leaves the finished row in $line.
    row() {
        local key label milli warm hot degrees cells top
        key=$1 label=$2 milli=$3 warm=$4 hot=$5
        degrees=$(( milli / 1000 ))
        top=${peak[$key]:-0}
        if (( milli > top )); then
            top=$milli
            peak[$key]=$milli
        fi
        shade "$degrees" "$warm" "$hot"
        cells=$(( (degrees - 20) / 5 ))
        if (( cells < 0 )); then
            cells=0
        elif (( cells > 16 )); then
            cells=16
        fi
        printf -v line '   %-36.36s %s%3d.%d°C%s  %s%s%s%s%s  %speak %3d.%d%s%s\n' \
            "$label" "$tone" "$degrees" "$(( milli % 1000 / 100 ))" "$reset" \
            "$tone" "${filled[cells]}" "$reset$dim" "${hollow[16 - cells]}" \
            "$reset" "$dim" "$(( top / 1000 ))" "$(( top % 1000 / 100 ))" \
            "$reset" "$eol"
    }

    # The threads of a core share one clock, and on a Ryzen each L3 cache group
    # is a chiplet with a single Tccd sensor, so CPUs are mapped to cores and
    # cores to groups once here.
    for (( cpu_id = 0; ; cpu_id++ )); do
        path=/sys/devices/system/cpu/cpu$cpu_id
        [[ -d $path ]] || break
        { read -r threads < "$path/topology/thread_siblings_list"; } \
            2>/dev/null || continue
        shared=all
        { read -r shared < "$path/cache/index3/shared_cpu_list"; } 2>/dev/null
        if [[ -z ${core_of[$threads]:-} ]]; then
            core=${#core_group[@]}
            core_of[$threads]=$core
            group=${group_of[$shared]:-}
            if [[ -z $group ]]; then
                group=$(( ${#group_of[@]} + 1 ))
                group_of[$shared]=$group
                group_first[group]=$core
            fi
            core_group[core]=$group
            group_span[group]=${group_first[group]}-$core
        fi
        cpu_core[cpu_id]=${core_of[$threads]}
    done

    # nvidia-smi has no hotspot or memory temperature for GeForce cards, but
    # LACT does. It names a card by an ID that ends in the PCI address.
    if command -v lact >/dev/null; then
        while read -r _ value _; do
            bus=${value,,}
            if (( ${#bus} >= 12 )); then
                lact_id[${bus: -12}]=$value
            fi
        done < <(timeout 2 lact cli list 2>/dev/null)
    fi

    # A failed log write is reported from here, after the dashboard screen has
    # been left.
    fault='' tty_state=''
    trap '
        if (( live )); then printf "\e[?25h\e[?1049l"; fi
        if [[ -n $tty_state ]]; then stty "$tty_state"; fi
        if [[ -n $fault ]]; then printf "wtemp: %s\n" "$fault" >&2; fi
    ' EXIT
    if (( live )); then
        # Ctrl+C ends the key read below before it can turn echo and line
        # editing back on, so the EXIT trap puts back the terminal settings
        # saved here.
        tty_state=$(stty -g 2>/dev/null)
        trap 'exit 130' INT TERM
        printf '\e[?1049h\e[?25l'
    fi
    next_draw=0 next_log=0

    while true; do
        cpu='' cpu_whole='' gpu='' board='' board_other='' drives='' \
            seen=' ' dimm=0

        # An idle thread reports a stale speed, so a core shows the faster of
        # its threads.
        core_khz=() speeds=() placed=()
        for cpu_id in "${!cpu_core[@]}"; do
            path=/sys/devices/system/cpu/cpu$cpu_id/cpufreq/scaling_cur_freq
            { read -r value < "$path"; } 2>/dev/null || continue
            [[ $value =~ ^[0-9]+$ ]] || continue
            core=${cpu_core[cpu_id]}
            if (( value > ${core_khz[core]:-0} )); then
                core_khz[core]=$value
            fi
        done
        for core in "${!core_khz[@]}"; do
            group=${core_group[core]}
            printf -v speed 'core %2d  %4d MHz' "$core" \
                "$(( core_khz[core] / 1000 ))"
            if (( ${placed[group]:-0} % 3 == 0 )); then
                speeds[group]+=${speeds[group]:+$eol$'\n'}"     $speed"
            else
                speeds[group]+="    $speed"
            fi
            placed[group]=$(( ${placed[group]:-0} + 1 ))
        done

        if command -v nvidia-smi >/dev/null; then
            while IFS=, read -r index name value fan power load bus; do
                value=${value# }
                whole=${value%%.*}
                [[ $whole =~ ^[0-9]+$ ]] || continue
                tenth=0
                if [[ $value == *.[0-9]* ]]; then
                    tenth=${value#*.}
                    tenth=${tenth:0:1}
                fi
                name=${name# }
                row "nvidia$index" "${name#NVIDIA } core" \
                    "$(( 10#$whole * 1000 + tenth * 100 ))" 70 84
                gpu+=$line
                extra=''
                [[ ${fan# } =~ ^[0-9.]+$ ]] && extra+="fan ${fan# }%   "
                [[ ${power# } =~ ^[0-9.]+$ ]] && extra+="${power# } W   "
                [[ ${load# } =~ ^[0-9.]+$ ]] && extra+="${load# }% load"
                if [[ -n $extra ]]; then
                    printf -v line '     %s%s%s%s\n' \
                        "$dim" "$extra" "$reset" "$eol"
                    gpu+=$line
                fi

                bus=${bus,,}
                bus=${bus: -12}
                [[ -n ${lact_id[$bus]:-} ]] || continue
                sensors=$(timeout 2 lact cli -g "${lact_id[$bus]}" stats \
                    2>/dev/null)
                [[ $sensors =~ Temperatures:\ ([^$'\n']+) ]] || continue
                IFS=, read -ra gpu_temps <<< "${BASH_REMATCH[1]}"
                chips='' chip_count=0
                for sensor in "${gpu_temps[@]}"; do
                    [[ $sensor =~ ^\ *(.+):\ ([0-9]+) ]] || continue
                    name=${BASH_REMATCH[1]} value=${BASH_REMATCH[2]}
                    # LACT releases differ in what they call a sensor.
                    case $name in
                        'GPU Hotspot'|junction)
                            row "nvidia$index hotspot" \
                                'Hotspot (hottest part of the core)' \
                                "$(( value * 1000 ))" 85 100
                            gpu+=$line ;;
                        VRAM|mem)
                            row "nvidia$index memory" \
                                'Memory junction (VRAM)' \
                                "$(( value * 1000 ))" 90 100
                            gpu+=$line ;;
                        'VRAM Chip '*)
                            shade "$value" 90 100
                            if (( chip_count == 0 )); then
                                chips='     chips'
                            elif (( chip_count % 6 == 0 )); then
                                chips+=$eol$'\n''          '
                            fi
                            printf -v line '  %s %s%3d°C%s' \
                                "${name#VRAM Chip }" "$tone" "$value" \
                                "$reset"
                            chips+=$line
                            chip_count=$(( chip_count + 1 )) ;;
                    esac
                done
                if (( chip_count > 0 )); then
                    gpu+=$chips$eol$'\n'
                fi
            done < <(nvidia-smi --format=csv,noheader,nounits \
                --query-gpu=index,name,temperature.gpu,fan.speed,power.draw,utilization.gpu,pci.bus_id 2>/dev/null)
        fi

        # hwmon numbers change between boots, so every chip is identified by its
        # driver name.
        for hwmon in /sys/class/hwmon/hwmon*; do
            { read -r chip < "$hwmon/name"; } 2>/dev/null || continue
            for input in "$hwmon"/temp*_input; do
                { read -r value < "$input"; } 2>/dev/null || continue
                [[ $value =~ ^-?[0-9]+$ ]] || continue
                # An unconnected header reports a value such as -63 degrees.
                (( value > 0 && value < 150000 )) || continue
                label=''
                { read -r label < "${input%_input}_label"; } 2>/dev/null
                case $chip in
                    k10temp|zenpower|coretemp)
                        group=0
                        if [[ $label =~ ^Tccd([0-9]+)$ ]]; then
                            group=${BASH_REMATCH[1]}
                        fi
                        if [[ -n ${speeds[group]:-} ]]; then
                            name="Cores ${group_span[group]}, chiplet sensor $label"
                            row "$input" "$name" "$value" 75 90
                            cpu+=$line${speeds[group]}$eol$'\n'
                            unset 'speeds[group]'
                        else
                            if [[ $label == Tctl ]]; then
                                label='Whole CPU (Tctl)'
                            fi
                            row "$input" "${label:-$chip}" "$value" 75 90
                            cpu_whole+=$line
                        fi ;;
                    nvme|drivetemp)
                        [[ $input == */temp1_input ]] || continue
                        model='' block=''
                        { read -r model < "$hwmon/device/model"; } 2>/dev/null
                        for path in "$hwmon"/device/nvme*n* \
                            "$hwmon"/device/block/*; do
                            if [[ -e $path ]]; then
                                block=${path##*/}
                                break
                            fi
                        done
                        seen+="$block "
                        row "$input" "${block:-$chip} $model" "$value" 55 70
                        drives+=$line ;;
                    amdgpu|radeon|nouveau|i915|xe)
                        row "$input" "$chip${label:+ $label}" "$value" 70 85
                        gpu+=$line ;;
                    spd5118|jc42)
                        dimm=$(( dimm + 1 ))
                        row "$input" "RAM module $dimm" "$value" 65 85
                        board_other+=$line ;;
                    r8169*)
                        row "$input" "Ethernet controller" "$value" 65 85
                        board_other+=$line ;;
                    prom21_xhci)
                        row "$input" "Chipset USB controller" "$value" 65 85
                        board_other+=$line ;;
                    *)
                        if [[ $label == CPU* ]]; then
                            row "$input" "$label ($chip)" "$value" 75 90
                            cpu_whole+=$line
                        elif [[ -n $label ]]; then
                            row "$input" "$label" "$value" 65 85
                            board+=$line
                        else
                            row "$input" "$chip" "$value" 65 85
                            board_other+=$line
                        fi ;;
                esac
            done
        done

        # A CPU without chiplet sensors still lists its core speeds.
        for group in "${!speeds[@]}"; do
            cpu+=${speeds[group]}$eol$'\n'
        done

        for path in /sys/block/sd*; do
            [[ -e $path ]] || continue
            block=${path##*/}
            [[ $seen == *" $block "* ]] && continue
            model=''
            { read -r model < "$path/device/model"; } 2>/dev/null
            printf -v line '   %-36.36s %s%9s%s%s\n' "$block $model" \
                "$dim" 'no sensor' "$reset" "$eol"
            drives+=$line
        done
        if [[ ! -d /sys/module/drivetemp ]]; then
            printf -v line '   %sSATA drives report only after: sudo modprobe drivetemp%s%s\n' "$dim" "$reset" "$eol"
            drives+=$line
        fi

        body=''
        for name in CPU GPU MOTHERBOARD DRIVES; do
            case $name in
                CPU) line=$cpu$cpu_whole ;;
                GPU) line=$gpu ;;
                MOTHERBOARD) line=$board$board_other ;;
                DRIVES) line=$drives ;;
            esac
            if [[ -z $line ]]; then
                printf -v line '   %sno sensor found%s%s\n' \
                    "$dim" "$reset" "$eol"
            fi
            body+="$eol"$'\n'" $bold$name$reset$eol"$'\n'"$line"
        done

        # The screen and the log each have their own due time, in microseconds.
        stamp=${EPOCHREALTIME//[^0-9]/}
        if [[ -n $logfile ]] && (( stamp >= next_log )); then
            printf -v day '%(%Y-%m-%d %H:%M:%S)T' -1
            entry=$body
            for code in "$bold" "$dim" "$red" "$yellow" "$green" "$cyan" \
                "$reset" "$eol"; do
                if [[ -n $code ]]; then
                    entry=${entry//"$code"/}
                fi
            done
            # Three more spaces put every line at least four deep, which
            # Markdown reads as a code block, so the columns stay lined up there
            # as well as in a terminal.
            entry=${entry#$'\n'}
            entry="   ${entry//$'\n'/$'\n'   }"
            entry=${entry//$'\n'   $'\n'/$'\n\n'}
            entry=${entry%   }
            logged=$(( logged + 1 ))
            printf -v entry '%s\n  %-19s    %-14s%41s\n%s\n\n%s\n\n' \
                "$banner" "$day" "entry $logged" "${HOSTNAME:-}" "$banner" \
                "$entry"
            if ! { printf '%s' "$entry" >> "$logfile"; } 2>/dev/null; then
                fault="cannot write to the log file $logfile"
                exit 1
            fi
            next_log=$(( next_log + log_us ))
            if (( next_log <= stamp )); then
                next_log=$(( stamp + log_us ))
            fi
        fi

        printf -v now '%(%H:%M:%S)T' -1
        printf -v frame ' %s%-38s%s %s%37s%s%s\n %s%s%s%s\n%s' \
            "$bold$cyan" "TEMPERATURES  ${HOSTNAME:-}" "$reset" "$dim" \
            "$now   every ${interval}s" "$reset" "$eol" \
            "$dim" "$rule" "$reset" "$eol" "$body"
        if (( ! live )); then
            printf '%s' "$frame"
            return
        fi
        if (( stamp >= next_draw )); then
            frame+="$eol"$'\n'" $dim$rule$reset$eol"$'\n'
            frame+=" ${green}█${reset} normal   ${yellow}█${reset} warm   ${red}█${reset} hot"
            frame+="   ${dim}q, Esc or Ctrl+C quits${reset}$eol"
            if [[ -n $logfile ]]; then
                frame+=$'\n'" ${dim}log every ${log_interval}s  $logfile${reset}$eol"
            fi
            printf '\e[H%s\e[J' "$frame"
            next_draw=$(( next_draw + interval_us ))
            if (( next_draw <= stamp )); then
                next_draw=$(( stamp + interval_us ))
            fi
        fi

        pause=$(( next_draw - stamp ))
        if [[ -n $logfile ]] && (( next_log - stamp < pause )); then
            pause=$(( next_log - stamp ))
        fi
        # A wait of zero would make read return at once without taking a key.
        if (( pause < 10000 )); then
            pause=10000
        fi
        printf -v pause '%d.%06d' "$(( pause / 1000000 ))" \
            "$(( pause % 1000000 ))"

        if [[ -t 0 ]]; then
            key=''
            IFS= read -rsn1 -t "$pause" key
            if [[ $key == $'\e' ]]; then
                # Arrow keys and the scroll wheel send Esc with more bytes
                # behind it, and only an Esc on its own may quit.
                extra=''
                IFS= read -rsn64 -t 0.05 extra
                if [[ -n $extra ]]; then
                    key=''
                fi
            fi
            if [[ $key == [qQ] || $key == $'\e' ]]; then
                return
            fi
        else
            sleep "$pause"
        fi
    done
)

nvme_temp() {
    local device found status
    found=false
    status=0

    for device in /dev/nvme*n1; do
        [[ -b "$device" ]] || continue
        found=true
        printf '\n%s:\n' "$device"
        sudo nvme smart-log "$device" || status=1
    done
    if [[ "$found" == false ]]; then
        printf 'No NVMe namespace devices found.\n' >&2
        return 1
    fi
    return "$status"
}


# ==============================================================================
# MAINTENANCE
# ==============================================================================

# Disables the drive's volatile write cache until the next power cycle.
wcache() {
    local answer choice

    lsblk -d -o NAME,MODEL,SIZE,TRAN
    echo
    read -r -p "Enter the drive id to turn off write caching (sdX w/o /dev/): " choice || return 1
    if [[ ! "$choice" =~ ^[A-Za-z0-9]+$ || ! -b "/dev/$choice" ]]; then
        printf 'Not a block device: /dev/%s\n' "$choice" >&2
        return 1
    fi
    read -r -p "Disable write caching on /dev/$choice? [y/N] " answer ||
        return 1
    [[ $answer == [yY] || $answer == [yY][eE][sS] ]] || return 1
    sudo hdparm -W 0 "/dev/$choice"
}

chostname() {
    local name
    clear

    if [[ -z "${1-}" ]]; then
        read -r -p "Please enter the new hostname: " name || return 1
    else
        name="$1"
    fi
    if [[ -z "$name" ]]; then
        printf 'The hostname cannot be empty.\n' >&2
        return 1
    fi

    sudo nmcli g hostname "$name" || return
    clear
    printf "%s\n\n" "The new hostname is listed below."
    hostname
}

# pacman cleanup exists only on Arch (JDESKTOP).
if [[ -f /etc/arch-release ]]; then
_clean_packages() {
    local orphans
    local -a targets=()
    orphans=$(pacman -Qdtq) || [[ $? == 1 && -z $orphans ]] || return 1
    if [[ -n $orphans ]]; then
        mapfile -t targets <<< "$orphans"
        sudo pacman -Rns -- "${targets[@]}" || return
    else
        printf 'No orphaned packages.\n'
    fi
    sudo pacman -Sc
}

sys_cleanup() {
    local answer cache resolved
    printf 'Review orphan removal and package cache cleanup, vacuum journals older than 7 days,\nand clear your thumbnail, Chrome and Firefox caches.\n'
    read -r -p 'Continue? [y/N] ' answer || return 1
    [[ ${answer,,} == y || ${answer,,} == yes ]] || return 1
    _clean_packages || {
        printf \
            'Package cleanup stopped. Journals and caches were left alone.\n' \
            >&2
        return 1
    }
    sudo journalctl --vacuum-time=7d || return
    for cache in "${HOME:?}"/.cache/thumbnails \
        "$HOME"/.cache/google-chrome/Default/Cache \
        "$HOME"/.cache/mozilla/firefox/*/cache2; do
        [[ -d $cache ]] || continue
        resolved=$(realpath -e -- "$cache") || return
        [[ $resolved == "$cache" ]] || {
            printf 'Refusing redirected cache: %s\n' "$cache" >&2
            return 1
        }
        find "$cache" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} + || return
    done
    df -h / | awk 'NR==2{print "Available on /: " $4}'
}
fi

analyze_logs() (
    local log_file lines
    local -a reader=()
    log_file=${1-}
    lines=${2-100}
    [[ $lines =~ ^[1-9][0-9]*$ ]] || {
        printf 'Expected a positive line count.\n' >&2
        return 2
    }
    if [[ -n $log_file ]]; then
        [[ -f $log_file && -r $log_file ]] || {
            printf 'Cannot read %s\n' "$log_file" >&2
            return 1
        }
        reader=(tail -n "$lines" -- "$log_file")
    else
        reader=(journalctl -q --no-pager -n "$lines")
    fi
    printf 'Log analysis of %s (last %s lines)\n' \
        "${log_file:-system journal}" "$lines"
    set -o pipefail
    "${reader[@]}" | awk '
        tolower($0) ~ /error/ { if (++errors <= 5) e[errors]=$0 }
        tolower($0) ~ /warning/ { if (++warnings <= 5) w[warnings]=$0 }
        END {
            print "ERRORS:"
            for (i=1;i<=errors && i<=5;i++) print e[i]
            print "WARNINGS:"
            for (i=1;i<=warnings && i<=5;i++) print w[i]
            printf "Total lines: %d\nErrors: %d\nWarnings: %d\n", NR, errors, warnings
        }'
)

# ==============================================================================
# SYSTEMD SERVICES
# ==============================================================================

# Succeeds when UNIT names an installed unit file; a bare name means
# NAME.service.
_unit_exists() {
    local unit state
    unit="$1"
    [[ "$unit" == *.* ]] || unit+=".service"
    state=$(systemctl show --property=LoadState --value -- "$unit") || return
    [[ -n $state && $state != not-found ]]
}


# Searches for a systemd service by keyword(s).
# Usage: find_service <keyword1> [keyword2] ...
find_service() {
    local term color
    local -a terms=()
    if [[ $# -eq 0 ]]; then
        echo "Error: Please provide at least one search term." >&2
        echo "Usage: find_service <keyword1> [keyword2] ..." >&2
        return 1
    fi
    color=auto
    [[ -v NO_COLOR ]] && color=never
    for term in "$@"; do terms+=(-e "$term"); done
    systemctl list-units --type=service --all --no-pager |
        grep -F --color="$color" "${terms[@]}"
}

# Helper function to display usage and best practices for start_service.
_start_service_usage() {
    echo "The 'start_service' command helps you activate and enable systemd services."
    echo ""
    echo "Usage: start_service [-s] [-e] [-h] service1.service [service2.service ...]"
    echo ""
    echo "Arguments:"
    echo "  -s         Start the service(s) for the current session."
    echo "  -e         Enable the service(s) to start automatically on boot."
    echo "  -h         Display this help menu."
    echo ""
    echo "--- Best Practices ---"
    echo "1. Start vs. Enable: What's the difference?"
    echo "   - 'Starting' a service (-s) runs it right now, but it won't restart after a reboot."
    echo "   - 'Enabling' a service (-e) tells the system to run it on the next boot, but it doesn't start it now."
    echo ""
    echo "2. The Most Common Use Case (Do Both):"
    echo "   To make a service persistent and run it immediately, use both flags: 'start_service -e -s your.service'"
    echo "   This is the same as 'systemctl enable --now'."
    echo ""
    echo "3. Check Your Work:"
    echo "   You can always verify a service's status with: 'systemctl status your.service'"
    echo "   The command will show if the service is 'active (running)' and 'enabled'."
    echo ""
    echo "4. Idempotency (It's Safe to Re-run):"
    echo "   This script won't cause errors if a service is already active or enabled. It will simply"
    echo "   report the current state, so you can run it without worrying about breaking things."
}

# Starts and optionally enables one or more systemd services.
# Usage: start_service [-s] [-e] [-h] service1.service [service2.service ...]
start_service() {
    local start opt service enable show_help error_occurred OPTIND OPTARG \
        started_count enabled_count services_processed
    start=false
    enable=false
    show_help=false
    error_occurred=false
    OPTIND=1

    while getopts ":seh" opt; do
        case $opt in
            s) start=true ;;
            e) enable=true ;;
            h) show_help=true ;;
            \?) echo "Error: Invalid option -$OPTARG" >&2
                _start_service_usage
                return 1
                ;;
        esac
    done

    if [[ "$show_help" == true ]]; then
        _start_service_usage
        return 0
    fi

    shift $((OPTIND - 1))

    if [[ $# -eq 0 ]]; then
        echo "Error: No service names provided." >&2
        _start_service_usage
        return 1
    fi

    if [[ "$start" == false && "$enable" == false ]]; then
        echo "No action flags (-s or -e) provided. Nothing to do." >&2
        _start_service_usage
        return 1
    fi

    started_count=0
    enabled_count=0
    services_processed=0

    for service in "$@"; do
        services_processed=$((services_processed + 1))
        echo "--- Processing '$service' ---"

        if ! _unit_exists "$service"; then
            printf "Cannot find service '%s'. Skipping.\n" "$service" >&2
            error_occurred=true
            continue
        fi

        if [[ "$start" == true ]]; then
            if ! sudo systemctl is-active --quiet "$service"; then
                echo "Starting service..."
                if sudo systemctl start "$service"; then
                    echo "Successfully started."
                    started_count=$((started_count + 1))
                else
                    echo "Error: Failed to start '$service'." >&2
                    error_occurred=true
                fi
            else
                echo "Service is already active."
            fi
        fi

        if [[ "$enable" == true ]]; then
            if ! sudo systemctl is-enabled --quiet "$service"; then
                echo "Enabling service..."
                if sudo systemctl enable "$service"; then
                    echo "Successfully enabled."
                    enabled_count=$((enabled_count + 1))
                else
                    echo "Error: Failed to enable '$service'." >&2
                    error_occurred=true
                fi
            else
                echo "Service is already enabled."
            fi
        fi
    done

    echo "========================================"
    echo "Task Complete. Processed $services_processed service(s)."

    if [[ "$start" == true ]]; then
        echo "Started $started_count service(s)."
    fi
    if [[ "$enable" == true ]]; then
        echo "Enabled $enabled_count service(s)."
    fi

    if [[ "$error_occurred" == true ]]; then
        echo "Warning: One or more errors occurred during the operation."
        return 1
    fi
    return 0
}

# Stops and optionally disables one or more systemd services.
# Usage: kill_service [-d] service1.service [service2.service ...]
kill_service() {
    local disable opt service error_occurred OPTIND OPTARG stopped_count \
        disabled_count services_processed
    disable=false
    error_occurred=false
    OPTIND=1

    while getopts ":d" opt; do
        case $opt in
            d) disable=true ;;
            *)
                echo "Error: Invalid option -$OPTARG" >&2
                echo "Usage: kill_service [-d] service1.service [service2.service ...]" >&2
                return 1
                ;;
        esac
    done
    shift $((OPTIND - 1))

    if [[ $# -eq 0 ]]; then
        echo "Error: No service names provided." >&2
        echo "Usage: kill_service [-d] service1.service [service2.service ...]" >&2
        return 1
    fi

    stopped_count=0
    disabled_count=0
    services_processed=0

    for service in "$@"; do
        services_processed=$((services_processed + 1))
        echo "--- Processing '$service' ---"

        if ! _unit_exists "$service"; then
            printf "Cannot find service '%s'. Skipping.\n" "$service" >&2
            error_occurred=true
            continue
        fi

        if sudo systemctl is-active --quiet "$service"; then
            echo "Stopping service..."
            if sudo systemctl stop "$service"; then
                echo "Successfully stopped."
                stopped_count=$((stopped_count + 1))
            else
                echo "Error: Failed to stop '$service'." >&2
                error_occurred=true
            fi
        else
            echo "Service is already inactive."
        fi

        if [[ "$disable" == true ]]; then
            if sudo systemctl is-enabled --quiet "$service"; then
                echo "Disabling service..."
                if sudo systemctl disable "$service"; then
                    echo "Successfully disabled."
                    disabled_count=$((disabled_count + 1))
                else
                    echo "Error: Failed to disable '$service'." >&2
                    error_occurred=true
                fi
            else
                echo "Service is already disabled."
            fi
        fi
    done

    echo "========================================"
    echo "Task Complete. Processed $services_processed service(s)."
    echo "Confirmation: Successfully stopped $stopped_count service(s)."

    if [[ "$disable" == true ]]; then
        echo "Confirmation: Successfully disabled $disabled_count service(s)."
    fi

    if [[ "$error_occurred" == true ]]; then
        echo "Warning: One or more errors occurred during the operation."
        return 1
    fi
}


# ==============================================================================
# DOCKER
# ==============================================================================

drp() {
    local choice restart_policy
    local -a containers=()

    if (($# > 0)); then
        containers=("$@")
    else
        docker ps -a --format 'table {{.ID}}\t{{.Names}}\t{{.Status}}' || return
        read -r -a containers -p 'Container name(s) or ID(s): ' || return 1
    fi
    if ((${#containers[@]} == 0)); then
        printf 'No containers selected.\n' >&2
        return 1
    fi

    printf "%s\n\n%s\n%s\n%s\n%s\n\n" \
        "Change the Docker restart policy" \
        "[1] Restart Always" \
        "[2] Restart Unless Stopped " \
        "[3] On Failure" \
        "[4] No"
    read -r -p "Your choices are (1 to 4): " choice || return 1

    case "$choice" in
        1)      restart_policy="always" ;;
        2)      restart_policy="unless-stopped" ;;
        3)      restart_policy="on-failure" ;;
        4)      restart_policy="no" ;;
        *)
                printf "%s\n\n" "Bad user input. Please try again..."
                return 1
                ;;
    esac

    docker update --restart="${restart_policy}" -- "${containers[@]}"
}

# Docker container manager
docker_manager() {
    local containers container_name action
    echo "Docker Container Manager"
    echo "============================"
    echo

    containers=$(docker ps -a \
        --format "table {{.Names}}\t{{.Status}}\t{{.Image}}") || return

    if [[ $containers != *$'\n'* ]]; then
        echo "No Docker containers found"
        return 0
    fi

    echo "$containers"
    echo

    read -rp "Enter container name to manage (or 'q' to quit): " container_name

    if [[ -z $container_name || $container_name == -* ||
        $container_name == q ]]; then
        return 0
    fi

    echo
    echo "Container: $container_name"
    echo "Actions: [s]tart [st]op [r]estart [l]ogs [e]xec [d]elete"
    read -rp "Choose action: " action

    case "$action" in
        s) docker start "$container_name" ;;
        st) docker stop "$container_name" ;;
        r) docker restart "$container_name" ;;
        l) docker logs -f "$container_name" ;;
        e) docker exec -it "$container_name" sh -c \
            'if command -v bash >/dev/null; then exec bash; else exec sh; fi'
            ;;
        d) read -r -p "Remove $container_name? [y/N] " action &&
            [[ $action == [yY] ]] && docker rm -- "$container_name" ;;
        *) echo "Invalid action" ;;
    esac
}

docker_cleanup() {
    local running answer
    local -a ids=()
    docker ps -a --format "table {{.Names}}\t{{.Status}}" || return
    running=$(docker ps -q) || return
    printf 'Stop all running containers and remove all stopped containers, their writable layers,\ndangling images and unused networks. Volumes will be kept.\n'
    read -r -p 'Continue? [y/N] ' answer || return 1
    [[ ${answer,,} == y || ${answer,,} == yes ]] || return 1
    if [[ -n $running ]]; then
        mapfile -t ids <<< "$running"
        docker stop -- "${ids[@]}" || return
    fi
    docker container prune -f || return
    docker image prune -f || return
    docker network prune -f || return
    docker system df
}
