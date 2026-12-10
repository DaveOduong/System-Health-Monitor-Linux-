#!/usr/bin/env bash
# =============================================================================
# health_monitor.sh — System Health Monitor for Linux
# =============================================================================
# Read-only live dashboard. No root required. No files are written.
# Requires Bash 4+ and Linux /proc. Optional: ping, getent, nmcli, iw,
# systemctl and dmesg.
#
# Exit codes: 0 healthy | 1 warning | 2 critical | 3 usage/script error
# =============================================================================

VERSION="3.5.1"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# ── 1. CONFIGURATION ─────────────────────────────────────────────────────────
CPU_WARN=75;   CPU_CRIT=90
RAM_WARN=85;   RAM_CRIT=95
SWAP_WARN=25;  SWAP_CRIT=60
DISK_WARN=85;  DISK_CRIT=95
LOAD_WARN=1.0; LOAD_CRIT=2.0
CPU_HOG=80
MEM_HOG=25
MAX_PROCS=500
RUNAWAY_MIN_CPU=20
PING_TARGET="8.8.8.8"
DNS_TEST_HOST="example.com"

SAMPLE_SECS=1
REFRESH_SECS=2
CONFIG_FILE="$SCRIPT_DIR/thresholds.conf"
CONFIG_EXPLICIT=0

# ── 2. RUNTIME STATE ─────────────────────────────────────────────────────────
MODE="loop"
CLI_SETTINGS=()
ISSUES=()
ABNORMAL=()
OVERALL=0
LAST_STATUS=0
STOP=0
CLEAR_SCREEN=1
RENDER_W=80
declare -A PREV_D=() STREAK=()

# ── 3. HELPERS ───────────────────────────────────────────────────────────────
log_error()      { printf 'Error: %s\n' "$*" >&2; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
is_number()      { [[ ${1:-} =~ ^[0-9]+([.][0-9]+)?$ ]]; }
float_ge()       { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a >= b) }'; }

join_by() {
    local sep=$1 out="" item; shift
    for item in "$@"; do out+="${out:+$sep}$item"; done
    printf '%s' "$out"
}

vis_len() {
    local s
    s=$(printf '%s' "$1" | sed $'s/\033\\[[0-9;]*[[:alpha:]]//g')
    printf '%s' "${#s}"
}

setup_colors() {
    if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
        RED=$'\e[31m'; YELLOW=$'\e[33m'; GREEN=$'\e[32m'
        DIM=$'\e[2m'; BOLD=$'\e[1m'; RESET=$'\e[0m'
    else
        RED=""; YELLOW=""; GREEN=""; DIM=""; BOLD=""; RESET=""
    fi
}

setup_charset() {
    local loc="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
    if [[ $loc == *[Uu][Tt][Ff]-8* || $loc == *[Uu][Tt][Ff]8* ]]; then
        BOX_TL="╭"; BOX_TR="╮"; BOX_BL="╰"; BOX_BR="╯"; BOX_H="─"; BOX_V="│"; DOT="●"; DOT_EMPTY="○"
    else
        BOX_TL="+"; BOX_TR="+"; BOX_BL="+"; BOX_BR="+"; BOX_H="-"; BOX_V="|"; DOT="*"; DOT_EMPTY="."
    fi
}

term_width() {
    local w=${COLUMNS:-}
    [[ $w =~ ^[0-9]+$ ]] || w=$(tput cols 2>/dev/null)
    [[ $w =~ ^[0-9]+$ ]] || w=80
    (( w < 60 )) && w=60
    (( w > 110 )) && w=110
    printf '%s' "$w"
}

section() {
    local title=$1 pad bar
    pad=$(( RENDER_W - 4 - ${#title} )); (( pad < 4 )) && pad=4
    printf -v bar '%*s' "$pad" ''; bar=${bar// /$BOX_H}
    printf '  %s%s%s  %s%s%s\n' "$BOLD" "$title" "$RESET" "$DIM" "$bar" "$RESET"
}

status_tag() {
    local text
    case $1 in
        ok)   text='[OK]'   ; printf '%s%-6s%s' "$GREEN" "$text" "$RESET" ;;
        warn) text='[WARN]' ; printf '%s%-6s%s' "$YELLOW" "$text" "$RESET" ;;
        crit) text='[CRIT]' ; printf '%s%-6s%s' "$RED" "$text" "$RESET" ;;
        na)   printf '%-6s' '[N/A]' ;;
        *)    printf '%-6s' '' ;;
    esac
}

status_dot() {
    case $1 in
        0) printf '%s%s%s' "$GREEN" "$DOT" "$RESET" ;;
        1) printf '%s%s%s' "$YELLOW" "$DOT" "$RESET" ;;
        2) printf '%s%s%s' "$RED" "$DOT" "$RESET" ;;
        *) printf '%s' "$DOT_EMPTY" ;;
    esac
}

usage() {
    cat <<USAGE
System Health Monitor $VERSION (Linux)

Usage: $(basename "$0") [OPTIONS]
  (no options)          start the live dashboard
  --once                run one check and exit
  -i, --interval SEC    refresh interval in whole seconds
  -c, --config FILE     load threshold settings from FILE
  -t, --set KEY=VALUE   override a setting (repeatable)
  -h, --help            show this help

Live dashboard: press Q to quit. Exit codes: 0 healthy, 1 warning,
2 critical, 3 usage/script error.
USAGE
}

# ── 4. SETTINGS ──────────────────────────────────────────────────────────────
apply_setting() {
    local key=$1 value=$2
    case $key in
        CPU_WARN|CPU_CRIT|RAM_WARN|RAM_CRIT|SWAP_WARN|SWAP_CRIT|DISK_WARN|DISK_CRIT|CPU_HOG|MEM_HOG|RUNAWAY_MIN_CPU)
            if is_number "$value"; then printf -v "$key" '%s' "$value"
            else log_error "$key must be a number (got '$value')"; return 1; fi ;;
        LOAD_WARN|LOAD_CRIT)
            if is_number "$value"; then printf -v "$key" '%s' "$value"
            else log_error "$key must be a non-negative number (got '$value')"; return 1; fi ;;
        MAX_PROCS)
            if [[ $value =~ ^[0-9]+$ ]]; then MAX_PROCS=$value
            else log_error "MAX_PROCS must be a whole number (got '$value')"; return 1; fi ;;
        PING_TARGET|DNS_TEST_HOST)
            if [[ $value =~ ^[A-Za-z0-9.:-]+$ ]]; then printf -v "$key" '%s' "$value"
            else log_error "$key has invalid characters: '$value'"; return 1; fi ;;
        *) log_error "unknown setting: $key"; return 1 ;;
    esac
}

load_config() {
    local file=$1 key value
    if [[ ! -r $file ]]; then
        (( CONFIG_EXPLICIT )) && printf 'Note: config file not found (%s); using defaults.\n' "$file" >&2
        return 0
    fi
    while IFS='=' read -r key value || [[ -n $key ]]; do
        [[ $key =~ ^[[:space:]]*# || -z ${key//[[:space:]]/} ]] && continue
        key=${key//[[:space:]]/}
        value=${value%%#*}
        value=${value//[[:space:]]/}
        apply_setting "$key" "$value" || printf '  (ignored in %s)\n' "$file" >&2
    done < "$file"
}

validate_thresholds() {
    local metric warn crit key value
    for key in CPU_WARN CPU_CRIT RAM_WARN RAM_CRIT SWAP_WARN SWAP_CRIT DISK_WARN DISK_CRIT CPU_HOG MEM_HOG RUNAWAY_MIN_CPU; do
        value=${!key}
        if ! is_number "$value" || ! float_ge "$value" 0 || ! float_ge 100 "$value"; then
            log_error "$key must be between 0 and 100 (got '$value')"; exit 3
        fi
    done
    for metric in CPU RAM SWAP DISK LOAD; do
        warn="${metric}_WARN"; crit="${metric}_CRIT"
        if ! float_ge "${!crit}" "${!warn}"; then
            log_error "${warn} (${!warn}) must not exceed ${crit} (${!crit})"; exit 3
        fi
    done
    if (( MAX_PROCS < 1 )); then log_error 'MAX_PROCS must be at least 1'; exit 3; fi
    if [[ ! $REFRESH_SECS =~ ^[0-9]+$ ]] || (( REFRESH_SECS < 1 )); then
        log_error 'refresh interval must be a positive whole number'; exit 3
    fi
    if [[ ! $SAMPLE_SECS =~ ^[0-9]+$ ]] || (( SAMPLE_SECS < 1 )); then
        log_error 'sample interval must be a positive whole number'; exit 3
    fi
}

# ── 5. SYSTEM INFORMATION ────────────────────────────────────────────────────
init_system() {
    CORES=$(nproc 2>/dev/null || grep -c '^processor' /proc/cpuinfo 2>/dev/null)
    [[ $CORES =~ ^[0-9]+$ && $CORES -gt 0 ]] || CORES=1
    CLK_TCK=$(getconf CLK_TCK 2>/dev/null || printf '100')
    [[ $CLK_TCK =~ ^[0-9]+$ && $CLK_TCK -gt 0 ]] || CLK_TCK=100
    OS_NAME=$(awk -F= '/^PRETTY_NAME=/ { gsub(/^"|"$/, "", $2); print $2; exit }' /etc/os-release 2>/dev/null)
    OS_NAME=${OS_NAME:-Linux}
    KERNEL=$(uname -r 2>/dev/null || printf 'unknown')
}

get_system_info() {
    HOST_NAME=$(hostname 2>/dev/null || uname -n)
    NOW=$(date '+%Y-%m-%d %H:%M:%S')
    UPTIME_TEXT=$(awk '{s=int($1); printf "%dd %dh %dm", s/86400, (s%86400)/3600, (s%3600)/60}' /proc/uptime)
}

cpu_ticks() {
    awk '/^cpu / {t=0; for(i=2;i<=9;i++) t+=$i; print t, $5+$6}' /proc/stat
}

proc_ticks() {
    cat /proc/[0-9]*/stat 2>/dev/null | awk '{
        pid=$1
        name=$0; sub(/^[^(]*\(/, "", name)
        for(i=length(name); i>0; i--) if(substr(name,i,2)==") ") {name=substr(name,1,i-1); break}
        rest=$0; sub(/^.*\)[[:space:]]+/, "", rest); split(rest,a," ")
        gsub(/[[:space:]]+/,"_",name)
        print pid, a[12]+a[13], name
    }'
}

sample_cpu_and_processes() {
    local total1 idle1 total2 idle2 snap1 snap2 elapsed
    read -r total1 idle1 < <(cpu_ticks)
    snap1=$(proc_ticks)
    sleep "$SAMPLE_SECS"
    read -r total2 idle2 < <(cpu_ticks)
    snap2=$(proc_ticks)

    CPU_PCT=$(awk -v t1="${total1:-0}" -v t2="${total2:-0}" -v i1="${idle1:-0}" -v i2="${idle2:-0}" \
        'BEGIN {dt=t2-t1; di=i2-i1; printf "%.1f", (dt>0 ? 100*(dt-di)/dt : 0)}')
    elapsed=$(awk -v dt="$(( ${total2:-0} - ${total1:-0} ))" -v c="$CORES" -v t="$CLK_TCK" \
        'BEGIN {e=dt/(c*t); if(e<=0)e=1; printf "%.4f",e}')

    PROC_CPU=$(awk -v tck="$CLK_TCK" -v el="$elapsed" '
        FILENAME==ARGV[1] {before[$1]=$2; next}
        ($1 in before) {d=$2-before[$1]; if(d<0)d=0; printf "%s %.1f %s\n",$1,100*d/(tck*el),$3}
    ' <(printf '%s\n' "$snap1") <(printf '%s\n' "$snap2") | sort -k2,2nr)
}

get_load() {
    local l1 l5 l15
    read -r l1 l5 l15 _ < /proc/loadavg
    LOAD_TEXT="${l1:-0} ${l5:-0} ${l15:-0}"
    LOAD_PER_CORE=$(awk -v l="${l1:-0}" -v c="$CORES" 'BEGIN {printf "%.2f",l/c}')
}

get_memory() {
    read -r MEM_TOTAL_KB MEM_AVAIL_KB SWAP_TOTAL_KB SWAP_FREE_KB < <(
        awk '
            /^MemTotal:/ {m=$2} /^MemAvailable:/ {a=$2}
            /^SwapTotal:/ {s=$2} /^SwapFree:/ {f=$2}
            END {printf "%d %d %d %d\n",m,a,s,f}
        ' /proc/meminfo
    )
    MEM_TOTAL_KB=${MEM_TOTAL_KB:-0}; MEM_AVAIL_KB=${MEM_AVAIL_KB:-0}
    SWAP_TOTAL_KB=${SWAP_TOTAL_KB:-0}; SWAP_FREE_KB=${SWAP_FREE_KB:-0}
    (( MEM_AVAIL_KB > MEM_TOTAL_KB )) && MEM_AVAIL_KB=$MEM_TOTAL_KB
    MEM_USED_KB=$(( MEM_TOTAL_KB - MEM_AVAIL_KB ))
    MEM_TOTAL=$(( (MEM_TOTAL_KB + 512) / 1024 ))
    MEM_USED=$(( (MEM_USED_KB + 512) / 1024 ))
    MEM_PCT=$(awk -v u="$MEM_USED_KB" -v t="$MEM_TOTAL_KB" 'BEGIN {printf "%.1f",(t>0?100*u/t:0)}')
    if (( SWAP_TOTAL_KB > 0 )); then
        SWAP_USED_KB=$(( SWAP_TOTAL_KB - SWAP_FREE_KB ))
        SWAP_TOTAL=$(( (SWAP_TOTAL_KB + 512) / 1024 ))
        SWAP_USED=$(( (SWAP_USED_KB + 512) / 1024 ))
        SWAP_PCT=$(awk -v u="$SWAP_USED_KB" -v t="$SWAP_TOTAL_KB" 'BEGIN {printf "%.1f",100*u/t}')
    else
        SWAP_USED_KB=0; SWAP_TOTAL=0; SWAP_USED=0; SWAP_PCT='N/A'
    fi
}

get_disk() {
    local row inode_row
    row=$(df -P / 2>/dev/null | awk 'NR==2 {print $3, $2, $4, $5}')
    read -r DISK_USED DISK_SIZE DISK_AVAIL DISK_PCT < <(printf '%s\n' "$row" | awk '{gsub(/%/,"",$4); print $1,$2,$3,$4}')
    inode_row=$(df -Pi / 2>/dev/null | awk 'NR==2 {gsub(/%/,"",$5); print $5}')
    INODE_PCT=${inode_row:-N/A}; DISK_PCT=${DISK_PCT:-N/A}
    DISK_USED=${DISK_USED:-N/A}; DISK_SIZE=${DISK_SIZE:-N/A}; DISK_AVAIL=${DISK_AVAIL:-N/A}
    if [[ $DISK_USED =~ ^[0-9]+$ ]]; then
        DISK_USED_H=$(awk -v k="$DISK_USED" 'BEGIN {printf "%.1fG",k/1048576}')
        DISK_SIZE_H=$(awk -v k="$DISK_SIZE" 'BEGIN {printf "%.1fG",k/1048576}')
        DISK_AVAIL_H=$(awk -v k="$DISK_AVAIL" 'BEGIN {printf "%.1fG",k/1048576}')
    else
        DISK_USED_H=$DISK_USED; DISK_SIZE_H=$DISK_SIZE; DISK_AVAIL_H=$DISK_AVAIL
    fi
}

get_battery() {
    BATTERY=''
    local d cap status name
    for d in /sys/class/power_supply/*; do
        [[ -d $d && -r $d/type ]] || continue
        [[ $(<"$d/type") == Battery ]] || continue
        name=${d##*/}
        cap=$(cat "$d/capacity" 2>/dev/null)
        [[ $cap =~ ^[0-9]+$ ]] || cap='N/A'
        status=$(cat "$d/status" 2>/dev/null)
        BATTERY+="${BATTERY:+ | }$name: $cap% (${status:-status unavailable})"
    done
    [[ -n $BATTERY ]] || BATTERY='No battery detected'
}

# ── 6. NETWORK ───────────────────────────────────────────────────────────────
get_wifi_details() {
    WIFI_STATUS='No Wi-Fi adapter detected'
    local iface type state connection link ssid signal f wifi_found=0

    if command_exists nmcli; then
        while IFS=: read -r iface type state; do
            [[ $type == wifi ]] || continue
            wifi_found=1
            connection=$(nmcli -g GENERAL.CONNECTION device show "$iface" 2>/dev/null | head -n1)
            link=''
            if command_exists iw; then link=$(iw dev "$iface" link 2>/dev/null); fi
            if grep -q '^Connected to ' <<< "$link"; then
                ssid=$(awk -F': ' '/^SSID:/ {print substr($0,index($0,": ")+2); exit}' <<< "$link")
                signal=$(awk '/signal:/ {print $2 " dBm"; exit}' <<< "$link")
                WIFI_STATUS="Connected: ${ssid:-${connection:-$iface}} ($iface${signal:+, $signal})"
            elif [[ $state == connected* ]]; then
                ssid=$(nmcli -g 802-11-wireless.ssid connection show "$connection" 2>/dev/null | head -n1)
                # FIX: nmcli marks the connected AP with '*' in IN-USE, not "yes".
                signal=$(nmcli -t --escape no -f IN-USE,SIGNAL device wifi list ifname "$iface" 2>/dev/null \
                         | awk -F: '$1=="*" {print $2 "%"; exit}')
                WIFI_STATUS="Connected: ${ssid:-${connection:-$iface}} ($iface${signal:+, signal $signal})"
            else
                WIFI_STATUS="Wi-Fi adapter: $iface (${state:-state unknown})"
            fi
            break
        done < <(nmcli --terse --escape no --fields DEVICE,TYPE,STATE device status 2>/dev/null)
    fi

    if (( ! wifi_found )); then
        for f in /sys/class/net/*; do
            [[ -d $f/wireless || -e $f/phy80211 ]] || continue
            iface=${f##*/}; wifi_found=1
            link=''
            if command_exists iw; then link=$(iw dev "$iface" link 2>/dev/null); fi
            if grep -q '^Connected to ' <<< "$link"; then
                ssid=$(awk -F': ' '/^SSID:/ {print substr($0,index($0,": ")+2); exit}' <<< "$link")
                signal=$(awk '/signal:/ {print $2 " dBm"; exit}' <<< "$link")
                WIFI_STATUS="Connected: ${ssid:-$iface} ($iface${signal:+, $signal})"
            else
                WIFI_STATUS="Wi-Fi adapter detected: $iface (not connected or connection details unavailable)"
            fi
            break
        done
    fi
}

check_network() {
    NET_STATUS='UNKNOWN'; DNS_STATUS='N/A'; LATENCY='N/A'
    local ping_ok=0 dns_ok=0 result latency
    get_wifi_details

    if command_exists getent && getent ahosts "$DNS_TEST_HOST" >/dev/null 2>&1; then
        DNS_STATUS='OK'; dns_ok=1
    elif command_exists getent; then
        DNS_STATUS='FAILED'
    fi

    if command_exists ping; then
        result=$(ping -n -c 1 -W 1 "$PING_TARGET" 2>/dev/null)
        if [[ $? -eq 0 ]]; then
            ping_ok=1
            latency=$(sed -nE 's/.*time[=<]([0-9.]+)[[:space:]]*ms.*/\1/p' <<< "$result" | head -n1)
            # FIX: preserve the "<" form when the kernel reports sub-millisecond RTT.
            if [[ -n $latency ]]; then
                if grep -q 'time<' <<< "$result"; then
                    LATENCY="<${latency} ms"
                else
                    LATENCY="${latency} ms"
                fi
            else
                LATENCY="<1 ms"
            fi
        fi
    fi

    if (( ping_ok )); then
        NET_STATUS='ONLINE'
    elif (( dns_ok )); then
        NET_STATUS='ONLINE (PING UNAVAILABLE)'
    elif [[ $DNS_STATUS == FAILED ]]; then
        NET_STATUS='OFFLINE'
    fi
}

# ── 7. PROCESS MONITORING ────────────────────────────────────────────────────
collect_top_ram() {
    TOP_RAM_TEXT=$(ps -eo rss=,comm= 2>/dev/null | awk -v total="$MEM_TOTAL_KB" '
        NF>=2 {rss[$2]+=$1}
        END {if(total>0) for(n in rss) {pct=100*rss[n]/total; if(pct>=5) printf "%.2f|%s|%.0f\n",pct,n,rss[n]/1024}}
    ' | sort -t'|' -k1,1nr | head -n 5 | awk -F'|' '{printf "%-20s %5.1f%% RAM (%s MB)\n",$2,$1,$3}')
}

collect_top_cpu() {
    TOP_CPU_TEXT=$(printf '%s\n' "$PROC_CPU" | head -n 5 | awk 'NF {printf "PID %-7s %-18s %5.1f%%\n",$1,$3,$2}')
}

find_abnormal_processes() {
    ABNORMAL=(); PROC_COUNT=0
    local kind pid val name
    local -A cur_d=() new_streak=()

    while read -r kind pid val name; do
        case $kind in
            ZOMBIE) ABNORMAL+=("zombie process: $name (PID $pid)") ;;
            DSTATE) cur_d[$pid]=1
                    [[ -n ${PREV_D[$pid]:-} ]] && ABNORMAL+=("stuck in D-state: $name (PID $pid)") ;;
            MEMHOG) ABNORMAL+=("memory hog: $name (PID $pid) uses ${val}% of RAM") ;;
            COUNT) PROC_COUNT=$pid ;;
        esac
    done < <(ps -eo pid=,stat=,pmem=,comm= 2>/dev/null | awk -v memhog="$MEM_HOG" '{
        st=substr($2,1,1); name=$4; for(i=5;i<=NF;i++) name=name " " $i; total++
        if(st=="Z") print "ZOMBIE",$1,0,name
        else if(st=="D") print "DSTATE",$1,0,name
        if($3+0>=memhog+0) print "MEMHOG",$1,$3,name
    } END {print "COUNT",total+0,0,"-"}')

    PREV_D=(); for pid in "${!cur_d[@]}"; do PREV_D[$pid]=1; done

    while read -r pid val name; do
        [[ -n $pid ]] && ABNORMAL+=("CPU hog: $name (PID $pid) uses ${val}% of one core")
    done < <(printf '%s\n' "$PROC_CPU" | awk -v h="$CPU_HOG" 'NF && $2+0>=h+0 {print $1,$2,$3}')

    while read -r pid val name; do
        [[ -n $pid ]] || continue
        if float_ge "$val" "$RUNAWAY_MIN_CPU"; then
            new_streak[$pid]=$(( ${STREAK[$pid]:-0} + 1 ))
            (( new_streak[$pid] == 3 )) && ABNORMAL+=("possible runaway: $name (PID $pid) high CPU for 3 consecutive checks")
        fi
    done <<< "$PROC_CPU"
    STREAK=(); for pid in "${!new_streak[@]}"; do STREAK[$pid]=${new_streak[$pid]}; done

    (( PROC_COUNT > MAX_PROCS )) && ABNORMAL+=("too many processes: $PROC_COUNT (limit $MAX_PROCS)")
}

collect_kernel_errors() {
    KERNEL_ERRORS='N/A'; KERNEL_ERR_LAST=''
    command_exists dmesg || return 0
    local out
    if out=$(dmesg --level=err,crit,alert,emerg 2>/dev/null); then
        KERNEL_ERRORS=$(printf '%s\n' "$out" | grep -c .)
        KERNEL_ERR_LAST=$(printf '%s\n' "$out" | tail -n1 | cut -c1-90)
    fi
}

collect_failed_services() {
    FAILED_SERVICES=(); SERVICES_OK=0
    command_exists systemctl || return 0
    local out unit
    out=$(systemctl --failed --no-legend --plain 2>/dev/null) || return 0
    SERVICES_OK=1
    while read -r unit _; do [[ -n $unit ]] && FAILED_SERVICES+=("$unit"); done <<< "$out"
}

collect_all() {
    get_system_info
    sample_cpu_and_processes
    get_load
    get_memory
    get_disk
    get_battery
    check_network
    collect_top_ram
    collect_top_cpu
    find_abnormal_processes
    collect_kernel_errors
    collect_failed_services
}

# ── 8. EVALUATION ────────────────────────────────────────────────────────────
add_issue() {
    local level=$1 label='WARNING'; shift
    (( level >= 2 )) && label='CRITICAL'
    ISSUES+=("$label: $*")
    (( level > OVERALL )) && OVERALL=$level
    return 0
}

eval_metric() {
    local name=$1 value=$2 warn=$3 crit=$4 unit=${5:-}
    EVAL_KEY='na'
    is_number "$value" || return 0
    if float_ge "$value" "$crit"; then
        EVAL_KEY='crit'; add_issue 2 "$name is ${value}${unit} (critical at ${crit}${unit})"
    elif float_ge "$value" "$warn"; then
        EVAL_KEY='warn'; add_issue 1 "$name is ${value}${unit} (warning at ${warn}${unit})"
    else
        EVAL_KEY='ok'
    fi
}

run_evaluation() {
    local item
    eval_metric 'CPU usage' "$CPU_PCT" "$CPU_WARN" "$CPU_CRIT" '%'; CPU_TAG=$EVAL_KEY
    eval_metric 'Load per core' "$LOAD_PER_CORE" "$LOAD_WARN" "$LOAD_CRIT" ''; LOAD_TAG=$EVAL_KEY
    eval_metric 'RAM usage' "$MEM_PCT" "$RAM_WARN" "$RAM_CRIT" '%'; RAM_TAG=$EVAL_KEY
    eval_metric 'Swap usage' "$SWAP_PCT" "$SWAP_WARN" "$SWAP_CRIT" '%'; SWAP_TAG=$EVAL_KEY
    eval_metric 'Disk usage (/)' "$DISK_PCT" "$DISK_WARN" "$DISK_CRIT" '%'; DISK_TAG=$EVAL_KEY
    eval_metric 'Inode usage (/)' "$INODE_PCT" "$DISK_WARN" "$DISK_CRIT" '%'; INODE_TAG=$EVAL_KEY

    case $NET_STATUS in
        ONLINE) NET_TAG='ok' ;;
        'ONLINE (PING UNAVAILABLE)') NET_TAG='ok' ;;
        OFFLINE) NET_TAG='warn'; add_issue 1 "network test failed (ping to $PING_TARGET and DNS lookup failed)" ;;
        *) NET_TAG='na' ;;
    esac
    [[ $DNS_STATUS == FAILED ]] && add_issue 1 "DNS lookup failed for $DNS_TEST_HOST"
    for item in "${ABNORMAL[@]}"; do add_issue 1 "$item"; done
    for item in "${FAILED_SERVICES[@]}"; do add_issue 1 "failed service: $item"; done
    if [[ $KERNEL_ERRORS =~ ^[0-9]+$ ]] && (( KERNEL_ERRORS > 0 )); then
        add_issue 1 "$KERNEL_ERRORS kernel error(s) in dmesg (last: $KERNEL_ERR_LAST)"
    fi
}

# ── 9. DASHBOARD ─────────────────────────────────────────────────────────────
render_header() {
    local status status_color inner hr left right llen rlen gap
    case $OVERALL in
        0) status='HEALTHY'; status_color=$GREEN ;;
        1) status='WARNING'; status_color=$YELLOW ;;
        *) status='CRITICAL'; status_color=$RED ;;
    esac
    inner=$(( RENDER_W - 2 )); printf -v hr '%*s' "$inner" ''; hr=${hr// /$BOX_H}
    left="  ${BOLD}SYSTEM HEALTH MONITOR${RESET} ${DIM}v${VERSION}${RESET}"
    right="${status_color}${DOT} ${status}${RESET}  "
    llen=$(vis_len "$left"); rlen=$(vis_len "$right")
    gap=$(( inner - llen - rlen )); (( gap < 1 )) && gap=1
    printf '%s%s%s%s%s\n' "$DIM" "$BOX_TL" "$hr" "$BOX_TR" "$RESET"
    # FIX: trailing RESET after the closing │ so DIM does not leak to the next line.
    printf '%s%s%s%s%*s%s%s%s%s\n' "$DIM" "$BOX_V" "$RESET" "$left" "$gap" '' "$right" "$DIM" "$BOX_V" "$RESET"
    printf '%s%s%s%s%s\n' "$DIM" "$BOX_BL" "$hr" "$BOX_BR" "$RESET"
}

render_system() {
    printf '\n'
    printf '  %s%-9s%s %s\n' "$DIM" HOST "$RESET" "$HOST_NAME"
    printf '  %s%-9s%s %s | Kernel %s\n' "$DIM" SYSTEM "$RESET" "$OS_NAME" "$KERNEL"
    printf '  %s%-9s%s %s\n' "$DIM" UPTIME "$RESET" "$UPTIME_TEXT"
    printf '  %s%-9s%s %s\n' "$DIM" UPDATED "$RESET" "$NOW"
}

metric2() {
    local l1=$1 lv1=$2 lt1=$3 l2=$4 lv2=$5 lt2=$6
    local half=$(( RENDER_W / 2 )) lseg rseg lvis pad
    lseg=$(printf '    %-10s %7s  %s' "$l1" "$lv1" "$(status_tag "$lt1")")
    rseg=$(printf '%-10s %7s  %s' "$l2" "$lv2" "$(status_tag "$lt2")")
    lvis=$(vis_len "$lseg"); pad=$(( half - lvis )); (( pad < 1 )) && pad=1
    printf '%s%*s%s\n' "$lseg" "$pad" '' "$rseg"
}

render_resources() {
    local swap_disp disk_disp inode_disp
    section 'RESOURCES'
    metric2 CPU "${CPU_PCT}%" "$CPU_TAG" LOAD "$LOAD_PER_CORE" "$LOAD_TAG"
    [[ $SWAP_PCT  == N/A ]] && swap_disp='N/A'  || swap_disp="${SWAP_PCT}%"
    # FIX: avoid printing "N/A%" when df failed.
    [[ $DISK_PCT  == N/A ]] && disk_disp='N/A'  || disk_disp="${DISK_PCT}%"
    [[ $INODE_PCT == N/A ]] && inode_disp='N/A' || inode_disp="${INODE_PCT}%"
    metric2 RAM "${MEM_PCT}%" "$RAM_TAG" SWAP "$swap_disp" "$SWAP_TAG"
    metric2 DISK "$disk_disp" "$DISK_TAG" INODE "$inode_disp" "$INODE_TAG"
    printf '    %s%-10s%s %s (1/5/15 min)\n' "$DIM" 'LOAD AVG' "$RESET" "$LOAD_TEXT"
}

render_network() {
    local ndot ddot
    section 'NETWORK'
    printf '    %s%-10s%s %s\n' "$DIM" 'WI-FI' "$RESET" "$WIFI_STATUS"
    case $NET_TAG in ok) ndot=$(status_dot 0);; warn) ndot=$(status_dot 1);; *) ndot=$(status_dot -1);; esac
    printf '    %s%-10s%s %s %s | Latency: %s\n' "$DIM" INTERNET "$RESET" "$ndot" "$NET_STATUS" "$LATENCY"
    case $DNS_STATUS in OK) ddot=$(status_dot 0);; FAILED) ddot=$(status_dot 1);; *) ddot=$(status_dot -1);; esac
    printf '    %s%-10s%s %s %s\n' "$DIM" DNS "$RESET" "$ddot" "$DNS_STATUS"
}

render_processes() {
    local line
    section 'TOP CPU PROCESSES'
    if [[ -n $TOP_CPU_TEXT ]]; then
        while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$TOP_CPU_TEXT"
    else
        printf '    %sNo process data available.%s\n' "$DIM" "$RESET"
    fi
    printf '\n'
    section 'HIGH MEMORY PROCESSES (GROUPED)'
    if [[ -n $TOP_RAM_TEXT ]]; then
        while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$TOP_RAM_TEXT"
    else
        printf '    %sNo process groups currently use 5%% or more RAM.%s\n' "$DIM" "$RESET"
    fi
}

render_system_health() {
    local sdot kdot smsg kmsg
    section 'SYSTEM HEALTH'
    if (( SERVICES_OK == 0 )); then sdot=$(status_dot -1); smsg='systemd status unavailable'
    elif (( ${#FAILED_SERVICES[@]} )); then sdot=$(status_dot 1); smsg="$(join_by ', ' "${FAILED_SERVICES[@]}") — failed"
    else sdot=$(status_dot 0); smsg='No failed services'; fi
    printf '    %s%-10s%s %s %s\n' "$DIM" SERVICES "$RESET" "$sdot" "$smsg"
    if [[ $KERNEL_ERRORS == N/A ]]; then kdot=$(status_dot -1); kmsg='Unavailable (dmesg permission or command)'
    elif [[ $KERNEL_ERRORS == 0 ]]; then kdot=$(status_dot 0); kmsg='0 errors'
    else kdot=$(status_dot 1); kmsg="$KERNEL_ERRORS errors (last: $KERNEL_ERR_LAST)"; fi
    printf '    %s%-10s%s %s %s\n' "$DIM" KERNEL "$RESET" "$kdot" "$kmsg"
    printf '    %s%-10s%s %s\n' "$DIM" BATTERY "$RESET" "$BATTERY"
}

render_alerts() {
    local item dot count=0
    section 'ALERTS'
    if (( ${#ISSUES[@]} == 0 )); then printf '    %s No active alerts.\n' "$(status_dot 0)"; return; fi
    for item in "${ISSUES[@]}"; do
        ((count++))
        (( count > 7 )) && { printf '    ... and %d more alert(s)\n' "$(( ${#ISSUES[@]} - 7 ))"; break; }
        case $item in CRITICAL:*) dot=$(status_dot 2);; *) dot=$(status_dot 1);; esac
        printf '    %s %s\n' "$dot" "$item"
    done
}

render_dashboard() {
    RENDER_W=$(term_width)
    # FIX: respect --once (CLEAR_SCREEN=0) and use home + clear-to-end instead
    # of a full \033[2J, which causes visible flicker on every refresh.
    if [[ -t 1 ]] && (( CLEAR_SCREEN )); then printf '\033[H'; fi
    render_header
    render_system
    render_resources
    render_network
    render_processes
    render_system_health
    render_alerts
    printf '\n  %sRefresh: %ss | Press Q to quit%s\n' "$DIM" "$REFRESH_SECS" "$RESET"
    if [[ -t 1 ]] && (( CLEAR_SCREEN )); then printf '\033[J'; fi
}

# ── 10. MONITOR LOOP ─────────────────────────────────────────────────────────
run_check() {
    ISSUES=(); OVERALL=0
    collect_all
    run_evaluation
    render_dashboard
    LAST_STATUS=$OVERALL
}

run_loop() {
    local started elapsed remaining key waited target
    STOP=0
    if [[ -t 1 ]]; then
        printf '\033[?1049h\033[?25l\033[2J\033[H'
        trap 'STOP=1' INT TERM
        trap 'printf "\033[?25h\033[?1049l"' EXIT
    fi
    while (( STOP == 0 )); do
        started=$SECONDS
        run_check
        elapsed=$(( SECONDS - started ))
        remaining=$(( REFRESH_SECS - elapsed )); (( remaining < 0 )) && remaining=0
        waited=0; target=$(( remaining * 10 ))
        while (( waited < target && STOP == 0 )); do
            if [[ -t 0 ]] && IFS= read -r -s -n 1 -t 0.1 key; then
                [[ ${key,,} == q ]] && STOP=1
            fi
            ((waited++))
        done
        if [[ -t 0 ]] && IFS= read -r -s -n 1 -t 0.01 key; then
            [[ ${key,,} == q ]] && STOP=1
        fi
    done
    if [[ -t 1 ]]; then printf '\033[?25h\033[?1049l'; trap - EXIT INT TERM; fi
}

# ── 11. ENTRY POINT ──────────────────────────────────────────────────────────
main() {
    if (( BASH_VERSINFO[0] < 4 )); then log_error 'Bash 4.0 or newer is required'; exit 3; fi
    [[ $(uname -s) == Linux ]] || { log_error 'Linux only'; exit 3; }

    setup_colors
    setup_charset
    local cmd
    for cmd in awk ps df date hostname uname grep sed sort head sleep; do
        command_exists "$cmd" || { log_error "required command not found: $cmd"; exit 3; }
    done

    while (( $# )); do
        case $1 in
            --help|-h) usage; exit 0 ;;
            --once) MODE=once; CLEAR_SCREEN=0; shift ;;
            -i|--interval)
                [[ $# -ge 2 && $2 =~ ^[0-9]+$ && $2 -ge 1 ]] || { log_error "$1 requires a positive whole number"; exit 3; }
                REFRESH_SECS=$2; shift 2 ;;
            -c|--config)
                [[ $# -ge 2 && -n $2 ]] || { log_error "$1 requires a file path"; exit 3; }
                CONFIG_FILE=$2; CONFIG_EXPLICIT=1; shift 2 ;;
            -t|--set)
                [[ $# -ge 2 && $2 == *=* ]] || { log_error "$1 requires KEY=VALUE"; exit 3; }
                CLI_SETTINGS+=("$2"); shift 2 ;;
            *) log_error "unknown option: $1"; usage >&2; exit 3 ;;
        esac
    done

    load_config "$CONFIG_FILE"
    local setting
    for setting in "${CLI_SETTINGS[@]}"; do
        apply_setting "${setting%%=*}" "${setting#*=}" || exit 3
    done
    validate_thresholds
    init_system

    if [[ $MODE == loop && ! -t 1 ]]; then
        printf 'Note: output is not a terminal; running one check.\n' >&2
        MODE=once; CLEAR_SCREEN=0
    fi
    if [[ $MODE == once ]]; then run_check; exit "$OVERALL"; fi
    run_loop
    exit "$LAST_STATUS"
}

main "$@"
