#!/usr/bin/env bash
# =============================================================================
# health_monitor.sh - System Health Monitor (Linux)
# =============================================================================
# Collects system information, resource usage, top processes, abnormal
# processes, drivers, services and network status, compares them with
# thresholds, and displays a live terminal dashboard.
#
# Read-only: it never changes anything on the system and needs no root.
# No report or log files are created.
#
# Exit codes:  0 = HEALTHY   1 = WARNING   2 = CRITICAL   3 = script/usage error
# Requires:    Bash 4.0+, Linux (/proc), standard tools (ps, free, df, awk, ...)
#
# Quick start:
#   chmod +x health_monitor.sh
#   ./health_monitor.sh --once            one check
#   ./health_monitor.sh                   interactive menu
#   ./health_monitor.sh -i 2              refresh every 2 seconds (Ctrl+C stops)
#   ./health_monitor.sh -t CPU_WARN=50    change a threshold for this run
#   ./health_monitor.sh --help
# =============================================================================

VERSION="2.1"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# -----------------------------------------------------------------------------
# 1. CONFIGURATION
# -----------------------------------------------------------------------------
CPU_WARN=70;   CPU_CRIT=90
RAM_WARN=75;   RAM_CRIT=90
SWAP_WARN=25;  SWAP_CRIT=60
DISK_WARN=80;  DISK_CRIT=95
LOAD_WARN=1.0; LOAD_CRIT=2.0
TEMP_WARN=75;  TEMP_CRIT=90
CPU_HOG=80
MEM_HOG=25
MAX_PROCS=500
RUNAWAY_MIN_CPU=20
PING_TARGET="8.8.8.8"
DNS_TEST_HOST="example.com"

SAMPLE_SECS=1
CONFIG_FILE="$SCRIPT_DIR/thresholds.conf"
CONFIG_EXPLICIT=0

# -----------------------------------------------------------------------------
# 2. GLOBAL STATE
# -----------------------------------------------------------------------------
MODE=""                 # once | loop | menu
INTERVAL=""
COUNT=""
CLI_SETTINGS=()
ISSUES=()
OVERALL=0
LAST_STATUS=0
STOP=0
REFRESH_COUNT=0
declare -A PREV_D=()
declare -A STREAK=()

# -----------------------------------------------------------------------------
# 3. SMALL HELPERS
# -----------------------------------------------------------------------------
log_error()      { echo "Error: $*" >&2; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
is_number()      { [[ $1 =~ ^[0-9]+([.][0-9]+)?$ ]]; }
float_ge()       { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a >= b) }'; }

join_by() {
    local sep=$1 out="" item
    shift
    for item in "$@"; do out+="${out:+$sep}$item"; done
    printf '%s' "$out"
}

run_with_timeout() {
    local secs=$1
    shift
    if command_exists timeout; then timeout "$secs" "$@"; else "$@"; fi
}

setup_colors() {
    if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
        RED=$'\e[91m'; YELLOW=$'\e[93m'; GREEN=$'\e[92m'
        CYAN=$'\e[96m'; GRAY=$'\e[90m'
        BOLD=$'\e[1m'; RESET=$'\e[0m'
    else
        RED=""; YELLOW=""; GREEN=""; CYAN=""; GRAY=""; BOLD=""; RESET=""
    fi
}

usage() {
    cat <<EOF
System Health Monitor $VERSION (Linux)

Usage: $(basename "$0") [options]

  -o, --once            Run one check and exit
  -i, --interval SEC    Refresh the dashboard every SEC seconds (minimum 2)
  -n, --count N         Stop after N refreshes (use with --interval)
  -c, --config FILE     Optional KEY=VALUE settings file
  -t, --set KEY=VALUE   Override one setting, e.g. -t CPU_WARN=50 (repeatable)
  -h, --help            Show this help

With no options in a terminal, an interactive menu is shown.
Exit codes: 0 HEALTHY, 1 WARNING, 2 CRITICAL, 3 error.
EOF
}

# -----------------------------------------------------------------------------
# 4. SETTINGS
# -----------------------------------------------------------------------------
apply_setting() {
    local key=$1 value=$2
    case $key in
        CPU_WARN|CPU_CRIT|RAM_WARN|RAM_CRIT|SWAP_WARN|SWAP_CRIT|DISK_WARN|DISK_CRIT|\
        LOAD_WARN|LOAD_CRIT|TEMP_WARN|TEMP_CRIT|CPU_HOG|MEM_HOG|RUNAWAY_MIN_CPU)
            if is_number "$value"; then printf -v "$key" '%s' "$value"
            else log_error "$key must be a number (got '$value')"; return 1; fi ;;
        MAX_PROCS)
            if [[ $value =~ ^[0-9]+$ ]]; then MAX_PROCS=$value
            else log_error "MAX_PROCS must be a whole number (got '$value')"; return 1; fi ;;
        PING_TARGET|DNS_TEST_HOST)
            if [[ $value =~ ^[A-Za-z0-9.:-]+$ ]]; then printf -v "$key" '%s' "$value"
            else log_error "$key has invalid characters: '$value'"; return 1; fi ;;
        *)  log_error "unknown setting: $key"; return 1 ;;
    esac
}

load_config() {
    local file=$1 key value
    if [[ ! -r $file ]]; then
        (( CONFIG_EXPLICIT )) && echo "Note: config file not found ($file) - using built-in defaults." >&2
        return 0
    fi
    while IFS='=' read -r key value; do
        value=${value%%#*}
        key=${key//[[:space:]]/}
        value=${value//[[:space:]]/}
        [[ -z $key || $key == \#* ]] && continue
        apply_setting "$key" "$value" || echo "  (ignored in $file)" >&2
    done < "$file"
}

validate_thresholds() {
    local metric warn crit
    for metric in CPU RAM SWAP DISK LOAD TEMP; do
        warn="${metric}_WARN"; crit="${metric}_CRIT"
        if ! float_ge "${!crit}" "${!warn}"; then
            log_error "${metric}_WARN (${!warn}) must not be higher than ${metric}_CRIT (${!crit})"
            exit 3
        fi
    done
}

# -----------------------------------------------------------------------------
# 5. DATA COLLECTION
# -----------------------------------------------------------------------------
init_system() {
    CORES=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo)
    [[ $CORES =~ ^[0-9]+$ && $CORES -gt 0 ]] || CORES=1
    CLK_TCK=$(getconf CLK_TCK 2>/dev/null || echo 100)
    OS_NAME=$(grep -m1 '^PRETTY_NAME=' /etc/os-release 2>/dev/null | cut -d= -f2- | tr -d '"')
    OS_NAME=${OS_NAME:-Linux}
    KERNEL=$(uname -r)
}

get_system_info() {
    HOST_NAME=$(hostname 2>/dev/null || uname -n)
    NOW=$(date '+%Y-%m-%d %H:%M:%S')
    UPTIME_TEXT=$(awk '{ s=int($1); printf "%dd %dh %dm", s/86400, (s%86400)/3600, (s%3600)/60 }' /proc/uptime)
}

cpu_ticks() { awk '/^cpu / { t=0; for (i=2; i<=9; i++) t+=$i; print t, $5+$6 }' /proc/stat; }

proc_ticks() {
    cat /proc/[0-9]*/stat 2>/dev/null | awk '{
        name=$0; sub(/^[^(]*\(/, "", name); sub(/\)[^)]*$/, "", name); gsub(/ /, "_", name)
        rest=$0; sub(/^.*\) /, "", rest); split(rest, f, " ")
        print $1, f[12] + f[13], name
    }'
}

sample_cpu_and_processes() {
    local total1 idle1 total2 idle2 snap1 snap2 elapsed
    read -r total1 idle1 < <(cpu_ticks)
    snap1=$(proc_ticks)
    sleep "$SAMPLE_SECS"
    read -r total2 idle2 < <(cpu_ticks)
    snap2=$(proc_ticks)

    CPU_PCT=$(awk -v t1="$total1" -v t2="$total2" -v i1="$idle1" -v i2="$idle2" \
        'BEGIN { dt=t2-t1; di=i2-i1; if (dt > 0) printf "%.1f", 100*(dt-di)/dt; else printf "0.0" }')

    elapsed=$(awk -v dt="$((total2 - total1))" -v c="$CORES" -v tck="$CLK_TCK" \
        'BEGIN { e = dt/(c*tck); if (e <= 0) e = 1; print e }')

    PROC_CPU=$(awk -v tck="$CLK_TCK" -v el="$elapsed" '
        NR == FNR { before[$1] = $2; next }
        ($1 in before) { d = $2 - before[$1]; if (d < 0) d = 0
                         printf "%s %.1f %s\n", $1, 100*d/(tck*el), $3 }
    ' <(echo "$snap1") <(echo "$snap2") | sort -k2,2 -nr)
}

get_load() {
    local l1 l5 l15
    read -r l1 l5 l15 _ < /proc/loadavg
    LOAD_TEXT="$l1 $l5 $l15"
    LOAD_PER_CORE=$(awk -v l="$l1" -v c="$CORES" 'BEGIN { printf "%.2f", l/c }')
}

get_memory() {
    read -r MEM_TOTAL MEM_AVAIL < <(free -m | awk '/^Mem:/ { print $2, $7 }')
    [[ -n ${MEM_AVAIL:-} ]] || MEM_AVAIL=$(awk '/^MemAvailable:/ { print int($2/1024) }' /proc/meminfo)
    MEM_USED=$((MEM_TOTAL - MEM_AVAIL))
    MEM_PCT=$(awk -v u="$MEM_USED" -v t="$MEM_TOTAL" 'BEGIN { printf "%.1f", (t > 0) ? 100*u/t : 0 }')

    read -r SWAP_TOTAL SWAP_USED < <(free -m | awk '/^Swap:/ { print $2, $3 }')
    if [[ ${SWAP_TOTAL:-0} -gt 0 ]]; then
        SWAP_PCT=$(awk -v u="$SWAP_USED" -v t="$SWAP_TOTAL" 'BEGIN { printf "%.1f", 100*u/t }')
    else
        SWAP_PCT="N/A"
    fi
}

get_disk() {
    DISK_PCT=$(df -P / | awk 'NR==2 { gsub("%", "", $5); print $5 }')
    read -r DISK_USED DISK_SIZE DISK_AVAIL < <(df -hP / | awk 'NR==2 { print $3, $2, $4 }')
    INODE_PCT=$(df -Pi / | awk 'NR==2 { gsub("%", "", $5); print $5 }')
}

get_temperature() {
    TEMP_C="N/A"
    local f t max=0 found=0
    for f in /sys/class/thermal/thermal_zone*/temp; do
        [[ -r $f ]] || continue
        read -r t 2>/dev/null < "$f" || continue
        [[ $t =~ ^[0-9]+$ ]] || continue
        t=$((t / 1000))
        (( t > max )) && max=$t
        found=1
    done
    (( found )) && TEMP_C=$max
}

get_battery() {
    BATTERY="N/A"
    local d cap status
    for d in /sys/class/power_supply/BAT*; do
        [[ -r $d/capacity ]] || continue
        read -r cap < "$d/capacity"
        status=$(cat "$d/status" 2>/dev/null)
        BATTERY="${cap}% (${status:-unknown})"
        return 0
    done
}

check_network() {
    NET_STATUS="N/A"; DNS_STATUS="N/A"
    if command_exists ping; then
        if ping -c 1 -W 3 "$PING_TARGET" >/dev/null 2>&1; then NET_STATUS="ONLINE"; else NET_STATUS="OFFLINE"; fi
    elif command_exists timeout; then
        if timeout 3 bash -c "exec 3<>/dev/tcp/$PING_TARGET/53" 2>/dev/null; then NET_STATUS="ONLINE"; else NET_STATUS="OFFLINE"; fi
    fi
    if command_exists getent; then
        if run_with_timeout 5 getent hosts "$DNS_TEST_HOST" >/dev/null 2>&1; then DNS_STATUS="OK"; else DNS_STATUS="FAILED"; fi
    fi
}

collect_top_processes() {
    # Aggregate by command name, sort by total RSS
    TOP_PROC_TABLE=$(ps -eo comm=,rss=,pmem= | awk '
        {
            pmem=$NF
            rss=$(NF-1)
            name=""
            for (i=1; i<NF-1; i++) name=name (i>1?" ":"") $i
            
            sum_rss[name]+=rss;
            sum_pmem[name]+=pmem;
            count[name]++;
        }
        END {
            for (n in sum_rss) {
                printf "%s|%d|%.1f|%.2f\n", n, count[n], sum_rss[n]/1024, sum_pmem[n]
            }
        }' | sort -t'|' -k3 -nr | head -n 5 | awk -F'|' '{
            printf " %-22s %9s %14s %9s\n", substr($1,1,22), $2, $3, $4"%"
        }')
}

find_abnormal_processes() {
    ABNORMAL=()
    PROC_COUNT=0
    local kind pid val name
    local -A cur_d=() new_streak=()

    while read -r kind pid val name; do
        case $kind in
            ZOMBIE) ABNORMAL+=("zombie process: $name (PID $pid)") ;;
            DSTATE) cur_d[$pid]=1
                    [[ -n ${PREV_D[$pid]:-} ]] &&
                        ABNORMAL+=("stuck in uninterruptible sleep (D state): $name (PID $pid)") ;;
            MEMHOG) ABNORMAL+=("memory hog: $name (PID $pid) uses ${val}% of RAM") ;;
            COUNT)  PROC_COUNT=$pid ;;
        esac
    done < <(ps -eo pid=,stat=,pmem=,comm= 2>/dev/null | awk -v memhog="$MEM_HOG" '{
        st = substr($2, 1, 1); name = $4
        for (i=5; i<=NF; i++) name = name " " $i
        total++
        if (st == "Z") print "ZOMBIE", $1, 0, name
        else if (st == "D") print "DSTATE", $1, 0, name
        if ($3 + 0 >= memhog + 0) print "MEMHOG", $1, $3, name
    } END { print "COUNT", total + 0, 0, "-" }')

    PREV_D=()
    for pid in "${!cur_d[@]}"; do PREV_D[$pid]=1; done

    while read -r pid val name; do
        [[ -n $pid ]] && ABNORMAL+=("CPU hog: $name (PID $pid) uses ${val}% of one core")
    done < <(echo "$PROC_CPU" | awk -v h="$CPU_HOG" 'NF && $2 + 0 >= h + 0 { print $1, $2, $3 }')

    while read -r pid val name; do
        [[ -n $pid ]] || continue
        if float_ge "$val" "$RUNAWAY_MIN_CPU"; then
            new_streak[$pid]=$(( ${STREAK[$pid]:-0} + 1 ))
            (( new_streak[$pid] >= 3 )) &&
                ABNORMAL+=("possible runaway: $name (PID $pid) high CPU for ${new_streak[$pid]} checks in a row")
        fi
    done < <(echo "$PROC_CPU" | head -n 5)
    STREAK=()
    for pid in "${!new_streak[@]}"; do STREAK[$pid]=${new_streak[$pid]}; done

    if (( PROC_COUNT > MAX_PROCS )); then
        ABNORMAL+=("too many processes: $PROC_COUNT (limit $MAX_PROCS)")
    fi
}

collect_drivers() {
    DRIVER_OK=(); DRIVER_MISSING=(); DRIVER_NOTE=""
    local kind cat desc drv iface d
    if command_exists lspci; then
        while IFS='|' read -r kind cat desc drv; do
            case $kind in
                OK)      DRIVER_OK+=("$cat: $drv") ;;
                MISSING) DRIVER_MISSING+=("$cat: $desc") ;;
            esac
        done < <(lspci -k 2>/dev/null | awk '
            function emit(   i, cls, desc, cat) {
                if (name == "") return
                sub(/^[^ ]+ /, "", name)
                i = index(name, ": ")
                cls = substr(name, 1, i - 1); desc = substr(name, i + 2)
                if      (cls ~ /VGA|3D|Display/)               cat = "GPU"
                else if (cls ~ /Ethernet/)                     cat = "Ethernet"
                else if (cls ~ /Network/)                      cat = "Network"
                else if (cls ~ /Audio/)                        cat = "Audio"
                else if (cls ~ /Non-Volatile|SATA|RAID|SCSI/)  cat = "Storage"
                else return
                if (drv == "") print "MISSING|" cat "|" desc "|"
                else           print "OK|" cat "|" desc "|" drv
            }
            /^[^[:space:]]/ { emit(); name = $0; drv = ""; next }
            /Kernel driver in use:/ { sub(/.*Kernel driver in use: */, ""); drv = $0 }
            END { emit() }')
    else
        DRIVER_NOTE="lspci not installed - showing network drivers only"
        for d in /sys/class/net/*/device/driver; do
            [[ -e $d ]] || continue
            iface=${d#/sys/class/net/}; iface=${iface%%/*}
            DRIVER_OK+=("Net($iface): $(basename "$(readlink -f "$d")")")
        done
    fi
}

collect_kernel_errors() {
    KERNEL_ERRORS="N/A"; KERNEL_ERR_LAST=""
    command_exists dmesg || return 0
    local out
    if out=$(dmesg --level=err,crit,alert,emerg 2>/dev/null); then
        KERNEL_ERRORS=$(printf '%s\n' "$out" | grep -c .)
        KERNEL_ERR_LAST=$(printf '%s\n' "$out" | tail -n 1 | cut -c1-90)
    fi
}

collect_failed_services() {
    FAILED_SERVICES=(); SERVICES_OK=0
    command_exists systemctl || return 0
    local out unit
    out=$(systemctl --failed --no-legend --plain 2>/dev/null) || return 0
    SERVICES_OK=1
    while read -r unit _; do
        [[ -n $unit ]] && FAILED_SERVICES+=("$unit")
    done <<< "$out"
}

collect_all() {
    get_system_info
    sample_cpu_and_processes
    get_load
    get_memory
    get_disk
    get_temperature
    get_battery
    check_network
    collect_top_processes
    find_abnormal_processes
    collect_drivers
    collect_kernel_errors
    collect_failed_services
}

# -----------------------------------------------------------------------------
# 6. EVALUATION
# -----------------------------------------------------------------------------
add_issue() {
    local level=$1 label="WARNING"
    shift
    (( level >= 2 )) && label="CRITICAL"
    ISSUES+=("$label: $*")
    (( level > OVERALL )) && OVERALL=$level
}

evaluate() {
    local name=$1 value=$2 warn=$3 crit=$4 unit=${5:-}
    LEVEL=0; TAG="[N/A]"
    is_number "$value" || return 0
    if float_ge "$value" "$crit"; then
        LEVEL=2; TAG="${RED}[CRIT]${RESET}"
        add_issue 2 "$name is ${value}${unit} (critical at ${crit}${unit})"
    elif float_ge "$value" "$warn"; then
        LEVEL=1; TAG="${YELLOW}[WARN]${RESET}"
        add_issue 1 "$name is ${value}${unit} (warning at ${warn}${unit})"
    else
        TAG="${GREEN}[OK]${RESET}"
    fi
}

run_evaluation() {
    local item
    evaluate "CPU usage"        "$CPU_PCT"       "$CPU_WARN"  "$CPU_CRIT"  "%";  CPU_TAG=$TAG
    evaluate "Load per core"    "$LOAD_PER_CORE" "$LOAD_WARN" "$LOAD_CRIT" "";   LOAD_TAG=$TAG
    evaluate "RAM usage"        "$MEM_PCT"       "$RAM_WARN"  "$RAM_CRIT"  "%";  RAM_TAG=$TAG
    evaluate "Swap usage"       "$SWAP_PCT"      "$SWAP_WARN" "$SWAP_CRIT" "%";  SWAP_TAG=$TAG
    evaluate "Disk usage (/)"   "$DISK_PCT"      "$DISK_WARN" "$DISK_CRIT" "%";  DISK_TAG=$TAG
    evaluate "Inode usage (/)"  "$INODE_PCT"     "$DISK_WARN" "$DISK_CRIT" "%";  INODE_TAG=$TAG
    evaluate "CPU temperature"  "$TEMP_C"        "$TEMP_WARN" "$TEMP_CRIT" "C";  TEMP_TAG=$TAG

    case $NET_STATUS in
        ONLINE)  NET_TAG="${GREEN}[OK]${RESET}" ;;
        OFFLINE) NET_TAG="${YELLOW}[WARN]${RESET}"
                 add_issue 1 "no internet connectivity (cannot reach $PING_TARGET)" ;;
        *)       NET_TAG="[N/A]" ;;
    esac
    if [[ $DNS_STATUS == "FAILED" && $NET_STATUS != "OFFLINE" ]]; then
        add_issue 1 "DNS lookup failed for $DNS_TEST_HOST"
    fi

    for item in "${ABNORMAL[@]}";        do add_issue 1 "$item"; done
    for item in "${DRIVER_MISSING[@]}";  do add_issue 1 "device without a driver - $item"; done
    for item in "${FAILED_SERVICES[@]}"; do add_issue 1 "failed service: $item"; done

    if is_number "$KERNEL_ERRORS" && (( KERNEL_ERRORS > 0 && ${#FAILED_SERVICES[@]} > 0 )); then
        add_issue 2 "$KERNEL_ERRORS kernel error(s) together with failed services"
    fi
}

# -----------------------------------------------------------------------------
# 7. REPORTING (Styled & Flicker-Free)
# -----------------------------------------------------------------------------
row() {
    printf '  %-11s: %s' "$1" "$2"
    if [[ -n ${3:-} ]]; then printf '  %s' "$3"; fi
    printf '\033[K\n'
}

display_report() {
    local bar="================================================================"
    local subbar="----------------------------------------------------------------"
    local status_text status_color
    case $OVERALL in
        0) status_text="HEALTHY";  status_color=$GREEN ;;
        1) status_text="WARNING";  status_color=$YELLOW ;;
        *) status_text="CRITICAL"; status_color=$RED ;;
    esac

    echo -e " ${CYAN}${bar}${RESET}\033[K"
    echo -e " ${BOLD}${CYAN}SYSTEM OVERVIEW${RESET}\033[K"
    echo -e " ${CYAN}${bar}${RESET}\033[K"
    row "Host"      "$HOST_NAME"
    row "System"    "$OS_NAME, kernel $KERNEL"
    row "Date/Time" "$NOW  |  Uptime: $UPTIME_TEXT"
    row "Refresh"   "#$REFRESH_COUNT | Updated every ${INTERVAL:-once}s"
    row "Status"    "${status_color}${status_text}${RESET}"
    
    echo -e "\033[K"
    echo -e " ${GRAY}${subbar}${RESET}\033[K"
    echo -e " ${BOLD}${CYAN}VITALS${RESET}\033[K"
    echo -e " ${GRAY}${subbar}${RESET}\033[K"
    row "CPU Usage" "${CPU_PCT}%" "$CPU_TAG"
    row "Load Avg"  "$LOAD_TEXT ($CORES cores, ${LOAD_PER_CORE}/core)" "$LOAD_TAG"
    row "RAM"       "$MEM_USED / $MEM_TOTAL MB used (${MEM_PCT}%), $MEM_AVAIL MB available" "$RAM_TAG"
    if is_number "$SWAP_PCT"; then
        row "Swap" "$SWAP_USED / $SWAP_TOTAL MB (${SWAP_PCT}%)" "$SWAP_TAG"
    else
        row "Swap" "no swap configured"
    fi
    row "Disk (/)"  "$DISK_USED / $DISK_SIZE used (${DISK_PCT}%), $DISK_AVAIL available" "$DISK_TAG"
    if is_number "$INODE_PCT"; then row "Inodes (/)" "${INODE_PCT}% used" "$INODE_TAG"; fi
    if is_number "$TEMP_C"; then row "Temp" "${TEMP_C}°C" "$TEMP_TAG"; else row "Temp" "N/A (no sensor found)"; fi
    row "Battery"   "$BATTERY"
    
    echo -e "\033[K"
    echo -e " ${GRAY}${subbar}${RESET}\033[K"
    echo -e " ${BOLD}${CYAN}STORAGE & NETWORK${RESET}\033[K"
    echo -e " ${GRAY}${subbar}${RESET}\033[K"
    row "Internet"  "$NET_STATUS (ping $PING_TARGET)" "$NET_TAG"
    row "DNS"       "$DNS_STATUS ($DNS_TEST_HOST)"
    
    echo -e "\033[K"
    echo -e " ${CYAN}${bar}${RESET}\033[K"
    echo -e " ${BOLD}${CYAN}HIGH MEMORY PROCESSES${RESET}\033[K"
    echo -e " ${CYAN}${bar}${RESET}\033[K"
    row "Processes" "$PROC_COUNT running | Abnormal: ${#ABNORMAL[@]}"
    
    echo -e " ${BOLD}${YELLOW}PROCESS                INSTANCES         RAM (MB)    PERCENT${RESET}\033[K"
    echo -e " ${GRAY}----------------------------------------------------------------${RESET}\033[K"
    echo -e "$TOP_PROC_TABLE\033[K"
    
    echo -e "\033[K"
    echo -e " ${CYAN}${bar}${RESET}\033[K"
    echo -e " ${BOLD}LIVE | Refresh: ${INTERVAL:-once}s | Press Ctrl+C to quit${RESET}\033[K"
    
    if (( ${#ISSUES[@]} > 0 )); then
        echo -e "\033[K"
        echo -e " ${BOLD}${YELLOW}WARNINGS:${RESET}\033[K"
        for item in "${ISSUES[@]}"; do
            if [[ $item == CRITICAL* ]]; then 
                echo -e "   ${RED}! $item${RESET}\033[K"
            else 
                echo -e "   ${YELLOW}! $item${RESET}\033[K"
            fi
        done
        echo -e " ${CYAN}${bar}${RESET}\033[K"
    fi
    printf '\033[J' # Clear everything below the current cursor
}

# -----------------------------------------------------------------------------
# 8. RUNNING
# -----------------------------------------------------------------------------
run_check() {
    ISSUES=(); OVERALL=0
    collect_all
    run_evaluation
    display_report
    LAST_STATUS=$OVERALL
}

run_loop() {
    local interval=$1 max=${2:-0} n=0
    STOP=0
    REFRESH_COUNT=0
    trap 'STOP=1' INT
    
    # Enter Alt Screen and hide cursor
    printf '\033[?1049h\033[?25l' 
    
    while (( STOP == 0 )); do
        REFRESH_COUNT=$((REFRESH_COUNT + 1))
        printf '\033[H' # Move cursor to top-left instead of clearing screen
        run_check
        n=$((n + 1))
        (( max > 0 && n >= max )) && break
        sleep "$interval" & SLEEP_PID=$!
        wait "$SLEEP_PID" 2>/dev/null
        kill "$SLEEP_PID" 2>/dev/null
    done
    trap - INT
    
    # Restore cursor and exit Alt Screen
    printf '\033[?25h\033[?1049l' 
    echo "Monitoring stopped after $n check(s)."
}

show_menu() {
    local choice iv
    while true; do
        echo
        echo "${BOLD}System Health Monitor $VERSION${RESET}"
        echo "  1) Check system once"
        echo "  2) Open live dashboard"
        echo "  3) Quit"
        read -r -p "Choose [1-3]: " choice || break
        case $choice in
            1) INTERVAL="" ; run_check ;;
            2) read -r -p "Refresh interval in seconds [2]: " iv
               iv=${iv:-2}
               if [[ $iv =~ ^[0-9]+$ ]] && (( iv >= 2 )); then 
                   INTERVAL=$iv
                   run_loop "$iv" 0
               else echo "Please enter a whole number of 2 or more." ; fi ;;
            3|q|Q) break ;;
            *) echo "Invalid choice - enter 1, 2, or 3." ;;
        esac
    done
}

# -----------------------------------------------------------------------------
# 9. COMMAND LINE
# -----------------------------------------------------------------------------
need_value() { [[ $2 -ge 2 ]] || { log_error "option $1 needs a value"; usage >&2; exit 3; }; }

parse_args() {
    while (( $# )); do
        case $1 in
            -o|--once)     MODE="once" ;;
            -i|--interval) need_value "$1" $#; INTERVAL=$2; shift ;;
            -n|--count)    need_value "$1" $#; COUNT=$2; shift ;;
            -c|--config)   need_value "$1" $#; CONFIG_FILE=$2; CONFIG_EXPLICIT=1; shift ;;
            -t|--set)      need_value "$1" $#; CLI_SETTINGS+=("$2"); shift ;;
            -h|--help)     usage; exit 0 ;;
            *) log_error "unknown option: $1"; usage >&2; exit 3 ;;
        esac
        shift
    done

    if [[ -n $INTERVAL ]]; then
        if ! [[ $INTERVAL =~ ^[0-9]+$ ]] || (( INTERVAL < 2 )); then
            log_error "--interval must be a whole number of 2 or more"; exit 3
        fi
        MODE="loop"
    fi
    if [[ -n $COUNT ]]; then
        if ! [[ $COUNT =~ ^[0-9]+$ ]] || (( COUNT < 1 )); then
            log_error "--count must be a whole number of 1 or more"; exit 3
        fi
        [[ -n $INTERVAL ]] || { log_error "--count needs --interval"; exit 3; }
    fi
    if [[ -z $MODE ]]; then
        if [[ -t 0 && -t 1 ]]; then MODE="menu"; else MODE="once"; fi
    fi
}

main() {
    if (( BASH_VERSINFO[0] < 4 )); then log_error "Bash 4.0 or newer is required"; exit 3; fi
    if [[ $(uname -s) != "Linux" ]]; then
        log_error "This script supports Linux only"; exit 3
    fi
    setup_colors
    parse_args "$@"
    load_config "$CONFIG_FILE"
    local s
    for s in "${CLI_SETTINGS[@]}"; do
        [[ $s == *=* ]] || { log_error "-t expects KEY=VALUE (got '$s')"; exit 3; }
        apply_setting "${s%%=*}" "${s#*=}" || exit 3
    done
    validate_thresholds
    init_system

    case $MODE in
        once) run_check;                       exit "$LAST_STATUS" ;;
        loop) run_loop "$INTERVAL" "${COUNT:-0}"; exit "$LAST_STATUS" ;;
        menu) show_menu;                       exit 0 ;;
    esac
}

main "$@"
