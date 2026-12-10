#!/usr/bin/env bash
# =============================================================================
#  health_monitor.sh — System Health Monitor for Linux
# =============================================================================
#  Read-only.  No root required.  No files written.  Requires a UTF-8 locale
#  for box-drawing glyphs (falls back to ASCII otherwise).
#
#  Exit codes: 0 healthy · 1 warning · 2 critical · 3 usage/script error
# =============================================================================

VERSION="3.4"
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
OVERALL=0
LAST_STATUS=0
STOP=0
CLEAR_SCREEN=1
RENDER_W=80
declare -A PREV_D=()
declare -A STREAK=()

# ── 3. SMALL HELPERS ─────────────────────────────────────────────────────────

log_error()      { printf 'Error: %s\n' "$*" >&2; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
is_number()      { [[ $1 =~ ^[0-9]+([.][0-9]+)?$ ]]; }
float_ge()       { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a >= b) }'; }

join_by() {
    local sep=$1 out="" item; shift
    for item in "$@"; do out+="${out:+$sep}$item"; done
    printf '%s' "$out"
}

# Visible length of a string (ANSI escape sequences ignored).
vis_len() {
    local s
    s=$(printf '%s' "$1" | sed 's/\x1b\[[0-9;]*[mK]//g')
    printf '%s' "${#s}"
}

# ── 4. TERMINAL & STYLING ────────────────────────────────────────────────────

setup_colors() {
    if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
        RED=$'\e[31m'; YELLOW=$'\e[33m'; GREEN=$'\e[32m'
        DIM=$'\e[2m';  BOLD=$'\e[1m';   RESET=$'\e[0m'
    else
        RED=""; YELLOW=""; GREEN=""; DIM=""; BOLD=""; RESET=""
    fi
}

setup_charset() {
    local loc="${LC_ALL:-${LC_CTYPE:-${LANG:-}}}"
    if [[ $loc == *[Uu][Tt][Ff]-8* || $loc == *[Uu][Tt][Ff]8* ]]; then
        BOX_TL="╭"; BOX_TR="╮"; BOX_BL="╰"; BOX_BR="╯"
        BOX_H="─";  BOX_V="│"; DOT="●"; DOT_EMPTY="○"
    else
        BOX_TL="+"; BOX_TR="+"; BOX_BL="+"; BOX_BR="+"
        BOX_H="-";  BOX_V="|"; DOT="*"; DOT_EMPTY="."
    fi
}

term_width() {
    local w=${COLUMNS:-}
    [[ $w =~ ^[0-9]+$ ]] || w=$(tput cols 2>/dev/null)
    [[ $w =~ ^[0-9]+$ ]] || w=80
    (( w < 60 )) && w=60
    (( w > 100 )) && w=100
    printf '%s' "$w"
}

# ── Section rule:  "  BOLD TITLE  ─────...────"
section() {
    local title=$1 pad bar
    pad=$(( RENDER_W - 4 - ${#title} ))
    (( pad < 4 )) && pad=4
    printf -v bar '%*s' "$pad" ''
    bar=${bar// /$BOX_H}
    printf '  %s%s%s  %s%s%s\n' "$BOLD" "$title" "$RESET" "$DIM" "$bar" "$RESET"
}

status_tag() {
    local padded
    case $1 in
        ok)   padded=$(printf '%-6s' '[OK]');   printf '%s%s%s' "$GREEN"  "$padded" "$RESET" ;;
        warn) padded=$(printf '%-6s' '[WARN]'); printf '%s%s%s' "$YELLOW" "$padded" "$RESET" ;;
        crit) padded=$(printf '%-6s' '[CRIT]'); printf '%s%s%s' "$RED"    "$padded" "$RESET" ;;
        na)   padded=$(printf '%-6s' '[N/A]');  printf '%s' "$padded" ;;
        *)    printf '%-6s' '' ;;
    esac
}

status_dot() {
    case $1 in
        0) printf '%s%s%s' "$GREEN"  "$DOT" "$RESET" ;;
        1) printf '%s%s%s' "$YELLOW" "$DOT" "$RESET" ;;
        2) printf '%s%s%s' "$RED"    "$DOT" "$RESET" ;;
        *) printf '%s'      "$DOT_EMPTY" ;;
    esac
}

# ── 5. USAGE & SETTINGS ──────────────────────────────────────────────────────

usage() {
    cat <<EOF
System Health Monitor $VERSION (Linux)

Usage: $(basename "$0") [OPTIONS]

  (no options)          live dashboard, refresh every ${REFRESH_SECS}s
  --once                run a single check, print it and exit
  -i, --interval SEC    live dashboard refresh interval (integer seconds)
  -c, --config FILE     threshold configuration file
  -t, --set KEY=VALUE   override one threshold for this run (repeatable)
  -h, --help            show this help

Exit codes: 0 healthy, 1 warning, 2 critical, 3 usage/script error.
In the live dashboard press Q to quit.
EOF
}

apply_setting() {
    local key=$1 value=$2
    case $key in
        CPU_WARN|CPU_CRIT|RAM_WARN|RAM_CRIT|SWAP_WARN|SWAP_CRIT|DISK_WARN|DISK_CRIT|\
        LOAD_WARN|LOAD_CRIT|CPU_HOG|MEM_HOG|RUNAWAY_MIN_CPU)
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
        (( CONFIG_EXPLICIT )) && \
            echo "Note: config file not found ($file) — using built-in defaults." >&2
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
    local metric warn crit key value
    for key in CPU_WARN CPU_CRIT RAM_WARN RAM_CRIT SWAP_WARN SWAP_CRIT DISK_WARN DISK_CRIT \
               CPU_HOG MEM_HOG RUNAWAY_MIN_CPU; do
        value=${!key}
        if ! is_number "$value" || ! float_ge "$value" 0 || ! float_ge 100 "$value"; then
            log_error "$key must be between 0 and 100 (got '$value')"
            exit 3
        fi
    done
    for metric in CPU RAM SWAP DISK LOAD; do
        warn="${metric}_WARN"; crit="${metric}_CRIT"
        if ! float_ge "${!crit}" "${!warn}"; then
            log_error "${metric}_WARN (${!warn}) must not exceed ${metric}_CRIT (${!crit})"
            exit 3
        fi
    done
    if ! is_number "$LOAD_WARN" || ! is_number "$LOAD_CRIT" || \
       ! float_ge "$LOAD_WARN" 0 || ! float_ge "$LOAD_CRIT" 0; then
        log_error "LOAD_WARN and LOAD_CRIT must be non-negative numbers"
        exit 3
    fi
    if (( MAX_PROCS < 1 )); then
        log_error "MAX_PROCS must be at least 1"; exit 3
    fi
    if ! [[ $REFRESH_SECS =~ ^[0-9]+$ ]] || (( REFRESH_SECS < 1 )); then
        log_error "refresh interval must be a positive integer"; exit 3
    fi
}

# ── 6. DATA COLLECTION ───────────────────────────────────────────────────────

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
    read -r total1 idle1 < <(cpu_ticks); snap1=$(proc_ticks)
    sleep "$SAMPLE_SECS"
    read -r total2 idle2 < <(cpu_ticks); snap2=$(proc_ticks)

    CPU_PCT=$(awk -v t1="$total1" -v t2="$total2" -v i1="$idle1" -v i2="$idle2" \
        'BEGIN { dt=t2-t1; di=i2-i1; printf "%.1f", (dt>0) ? 100*(dt-di)/dt : 0 }')

    elapsed=$(awk -v dt="$((total2 - total1))" -v c="$CORES" -v tck="$CLK_TCK" \
        'BEGIN { e = dt/(c*tck); if (e <= 0) e = 1; print e }')

    PROC_CPU=$(awk -v tck="$CLK_TCK" -v el="$elapsed" '
        FILENAME == ARGV[1] { before[$1] = $2; next }
        ($1 in before) { d = $2 - before[$1]; if (d < 0) d = 0
                         printf "%s %.1f %s\n", $1, 100*d/(tck*el), $3 }
    ' <(printf '%s\n' "$snap1") <(printf '%s\n' "$snap2") | sort -k2,2 -nr)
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
    MEM_USED=$(( MEM_TOTAL - MEM_AVAIL ))
    MEM_PCT=$(awk -v u="$MEM_USED" -v t="$MEM_TOTAL" 'BEGIN { printf "%.1f", (t>0) ? 100*u/t : 0 }')

    read -r SWAP_TOTAL SWAP_USED < <(free -m | awk '/^Swap:/ { print $2, $3 }')
    if [[ ${SWAP_TOTAL:-0} -gt 0 ]]; then
        SWAP_PCT=$(awk -v u="$SWAP_USED" -v t="$SWAP_TOTAL" 'BEGIN { printf "%.1f", 100*u/t }')
    else
        SWAP_PCT="N/A"
    fi
}

get_disk() {
    DISK_PCT=$(df -P /  | awk 'NR==2 { gsub("%","",$5); print $5 }')
    read -r DISK_USED DISK_SIZE DISK_AVAIL < <(df -hP / | awk 'NR==2 { print $3, $2, $4 }')
    INODE_PCT=$(df -Pi / | awk 'NR==2 { gsub("%","",$5); print $5 }')
}

get_battery() {
    BATTERY="No battery detected"
    local d cap status
    for d in /sys/class/power_supply/*; do
        [[ -d $d ]] || continue
        [[ $(cat "$d/type" 2>/dev/null) == "Battery" ]] || continue
        cap=$(cat "$d/capacity" 2>/dev/null); [[ $cap =~ ^[0-9]+$ ]] || cap="N/A"
        status=$(cat "$d/status" 2>/dev/null)
        BATTERY="${cap}% (${status:-status unavailable})"
        return 0
    done
}

check_network() {
    NET_STATUS="N/A"; DNS_STATUS="N/A"; LATENCY="N/A"
    WIFI_STATUS="No Wi-Fi adapter detected"
    local result iface quality connection wifi_found=0 f

    if command_exists ping; then
        result=$(ping -n -c 1 -W 1 "$PING_TARGET" 2>/dev/null)
        if [[ $? -eq 0 ]]; then
            NET_STATUS="ONLINE"
            LATENCY=$(sed -n 's/.*time=\([0-9.]*\).*/\1 ms/p' <<< "$result" | head -n1)
            LATENCY=${LATENCY:-"<1 ms"}
        else
            NET_STATUS="OFFLINE"
        fi
    fi
    if command_exists getent; then
        getent hosts "$DNS_TEST_HOST" >/dev/null 2>&1 && DNS_STATUS="OK" || DNS_STATUS="FAILED"
    fi

    if command_exists nmcli; then
        while IFS=: read -r iface type state connection; do
            [[ $type == wifi ]] || continue
            wifi_found=1
            if [[ $state == connected ]]; then
                WIFI_STATUS="Connected: ${connection:-$iface} ($iface)"
            else
                WIFI_STATUS="Wi-Fi adapter: $iface ($state)"
            fi
            break
        done < <(nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status 2>/dev/null)
    fi

    if (( ! wifi_found )); then
        for f in /sys/class/net/*; do
            [[ -d $f/wireless || -e $f/phy80211 ]] || continue
            iface=${f##*/}; wifi_found=1
            if command_exists iw; then
                result=$(iw dev "$iface" link 2>/dev/null)
                if grep -q '^Connected to ' <<< "$result"; then
                    connection=$(awk -F': ' '/^SSID:/ {print $2; exit}' <<< "$result")
                    quality=$(awk '/signal:/ {print $2 " dBm"; exit}' <<< "$result")
                    WIFI_STATUS="Connected: ${connection:-$iface} ($iface${quality:+, $quality})"
                else
                    WIFI_STATUS="Wi-Fi adapter: $iface (not connected)"
                fi
            else
                WIFI_STATUS="Wi-Fi adapter detected: $iface (install iw or NetworkManager for details)"
            fi
            break
        done
    fi
}

collect_top_ram() {
    TOP_RAM_TEXT=$(ps -eo pmem=,rss=,comm= 2>/dev/null | awk '
        { pct[$3]+=$1; rss[$3]+=$2 }
        END { for (n in pct) if (pct[n] >= 5) printf "%.1f|%s|%.0f\n", pct[n], n, rss[n]/1024 }
    ' | sort -t'|' -k1,1nr | head -n 5 | awk -F'|' '
        { printf "%-22s %5.1f%% RAM (%s MB)\n", $2, $1, $3 }
    ')
}

collect_top_cpu() {
    TOP_CPU_TEXT=$(printf '%s\n' "$PROC_CPU" | head -n 5 | awk 'NF {
        printf "%s%s %.1f%%", (NR>1 ? "  " : ""), $3, $2
    }')
}

find_abnormal_processes() {
    ABNORMAL=(); PROC_COUNT=0
    local kind pid val name
    local -A cur_d=() new_streak=()

    while read -r kind pid val name; do
        case $kind in
            ZOMBIE) ABNORMAL+=("zombie process: $name (PID $pid)") ;;
            DSTATE) cur_d[$pid]=1
                    [[ -n ${PREV_D[$pid]:-} ]] && \
                        ABNORMAL+=("stuck in D-state: $name (PID $pid)") ;;
            MEMHOG) ABNORMAL+=("memory hog: $name (PID $pid) uses ${val}% of RAM") ;;
            COUNT)  PROC_COUNT=$pid ;;
        esac
    done < <(ps -eo pid=,stat=,pmem=,comm= 2>/dev/null | awk -v memhog="$MEM_HOG" '{
        st = substr($2, 1, 1); name = $4
        for (i=5; i<=NF; i++) name = name " " $i
        total++
        if      (st == "Z") print "ZOMBIE", $1, 0, name
        else if (st == "D") print "DSTATE", $1, 0, name
        if ($3 + 0 >= memhog + 0) print "MEMHOG", $1, $3, name
    } END { print "COUNT", total + 0, 0, "-" }')

    PREV_D=(); for pid in "${!cur_d[@]}"; do PREV_D[$pid]=1; done

    while read -r pid val name; do
        [[ -n $pid ]] && ABNORMAL+=("CPU hog: $name (PID $pid) uses ${val}% of one core")
    done < <(printf '%s\n' "$PROC_CPU" | awk -v h="$CPU_HOG" 'NF && $2+0 >= h+0 { print $1, $2, $3 }')

    while read -r pid val name; do
        [[ -n $pid ]] || continue
        if float_ge "$val" "$RUNAWAY_MIN_CPU"; then
            new_streak[$pid]=$(( ${STREAK[$pid]:-0} + 1 ))
            (( new_streak[$pid] >= 3 )) && \
                ABNORMAL+=("possible runaway: $name (PID $pid) high CPU for ${new_streak[$pid]} checks")
        fi
    done < <(printf '%s\n' "$PROC_CPU" | head -n 5)
    STREAK=(); for pid in "${!new_streak[@]}"; do STREAK[$pid]=${new_streak[$pid]}; done

    (( PROC_COUNT > MAX_PROCS )) && ABNORMAL+=("too many processes: $PROC_COUNT (limit $MAX_PROCS)")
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
                if      (cls ~ /VGA|3D|Display/)              cat = "GPU"
                else if (cls ~ /Ethernet/)                    cat = "Ethernet"
                else if (cls ~ /Network/)                     cat = "Network"
                else if (cls ~ /Audio/)                       cat = "Audio"
                else if (cls ~ /Non-Volatile|SATA|RAID|SCSI/) cat = "Storage"
                else return
                if (drv == "") print "MISSING|" cat "|" desc "|"
                else           print "OK|" cat "|" desc "|" drv
            }
            /^[^[:space:]]/ { emit(); name = $0; drv = ""; next }
            /Kernel driver in use:/ { sub(/.*Kernel driver in use: */, ""); drv = $0 }
            END { emit() }')
    else
        DRIVER_NOTE="lspci not installed — showing network drivers only"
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
        KERNEL_ERR_LAST=$(printf '%s\n' "$out" | tail -n 1 | cut -c1-70)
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
    get_battery
    check_network
    collect_top_ram
    collect_top_cpu
    find_abnormal_processes
    collect_drivers
    collect_kernel_errors
    collect_failed_services
}

# ── 7. EVALUATION ────────────────────────────────────────────────────────────

add_issue() {
    local level=$1 label="WARNING"; shift
    (( level >= 2 )) && label="CRITICAL"
    ISSUES+=("$label: $*")
    (( level > OVERALL )) && OVERALL=$level
}

# eval_metric NAME VALUE WARN CRIT UNIT  →  sets EVAL_KEY to ok|warn|crit|na
eval_metric() {
    local name=$1 value=$2 warn=$3 crit=$4 unit=${5:-}
    EVAL_KEY="na"
    is_number "$value" || return 0
    if float_ge "$value" "$crit"; then
        EVAL_KEY="crit"
        add_issue 2 "$name is ${value}${unit} (critical at ${crit}${unit})"
    elif float_ge "$value" "$warn"; then
        EVAL_KEY="warn"
        add_issue 1 "$name is ${value}${unit} (warning at ${warn}${unit})"
    else
        EVAL_KEY="ok"
    fi
}

run_evaluation() {
    local item
    eval_metric "CPU usage"       "$CPU_PCT"       "$CPU_WARN"  "$CPU_CRIT"  "%";  CPU_TAG=$EVAL_KEY
    eval_metric "Load per core"   "$LOAD_PER_CORE" "$LOAD_WARN" "$LOAD_CRIT" "";   LOAD_TAG=$EVAL_KEY
    eval_metric "RAM usage"       "$MEM_PCT"       "$RAM_WARN"  "$RAM_CRIT"  "%";  RAM_TAG=$EVAL_KEY
    eval_metric "Swap usage"      "$SWAP_PCT"      "$SWAP_WARN" "$SWAP_CRIT" "%";  SWAP_TAG=$EVAL_KEY
    eval_metric "Disk usage (/)"  "$DISK_PCT"      "$DISK_WARN" "$DISK_CRIT" "%";  DISK_TAG=$EVAL_KEY
    eval_metric "Inode usage (/)" "$INODE_PCT"     "$DISK_WARN" "$DISK_CRIT" "%";  INODE_TAG=$EVAL_KEY

    case $NET_STATUS in
        ONLINE)  NET_TAG="ok" ;;
        OFFLINE) NET_TAG="warn"
                 add_issue 1 "no internet connectivity (cannot reach $PING_TARGET)" ;;
        *)       NET_TAG="na" ;;
    esac
    if [[ $DNS_STATUS == "FAILED" && $NET_STATUS != "OFFLINE" ]]; then
        add_issue 1 "DNS lookup failed for $DNS_TEST_HOST"
    fi

    for item in "${ABNORMAL[@]}";        do add_issue 1 "$item"; done
    for item in "${DRIVER_MISSING[@]}";  do add_issue 1 "no kernel driver for $item"; done
    for item in "${FAILED_SERVICES[@]}"; do add_issue 1 "failed service: $item"; done
    if [[ $KERNEL_ERRORS =~ ^[0-9]+$ ]] && (( KERNEL_ERRORS > 0 )); then
        add_issue 1 "$KERNEL_ERRORS kernel error(s) in dmesg (last: $KERNEL_ERR_LAST)"
    fi
}

# ── 8. DASHBOARD RENDERING ───────────────────────────────────────────────────

render_header() {
    local status status_color inner hr left right llen rlen gap
    case $OVERALL in
        0) status="HEALTHY";  status_color=$GREEN  ;;
        1) status="WARNING";  status_color=$YELLOW ;;
        *) status="CRITICAL"; status_color=$RED    ;;
    esac
    inner=$(( RENDER_W - 2 ))
    printf -v hr '%*s' "$inner" ''; hr=${hr// /$BOX_H}

    left="  ${BOLD}SYSTEM HEALTH MONITOR${RESET} ${DIM}v${VERSION}${RESET}"
    right="${status_color}${DOT} ${status}${RESET}  "
    llen=$(vis_len "$left"); rlen=$(vis_len "$right")
    gap=$(( inner - llen - rlen )); (( gap < 0 )) && gap=0

    printf '%s%s%s%s%s%s\n' "$DIM" "$BOX_TL" "$hr" "$BOX_TR" "$RESET" ''
    printf '%s%s%s%s%s%*s%s%s%s%s\n' \
        "$DIM" "$BOX_V" "$RESET" "$left" '' "$gap" '' "$right" "$DIM" "$BOX_V" "$RESET"
    printf '%s%s%s%s%s%s\n' "$DIM" "$BOX_BL" "$hr" "$BOX_BR" "$RESET" ''
}

render_system() {
    printf '\n'
    printf '  %s%-9s%s %s\n'              "$DIM" "HOST"    "$RESET" "$HOST_NAME"
    printf '  %s%-9s%s %s · Kernel %s\n'  "$DIM" "SYSTEM"  "$RESET" "$OS_NAME" "$KERNEL"
    printf '  %s%-9s%s %s\n'              "$DIM" "UPTIME"  "$RESET" "$UPTIME_TEXT"
    printf '  %s%-9s%s %s\n'              "$DIM" "UPDATED" "$RESET" "$NOW"
}

# Two-column metric line.  Fields: label1 value1 tag1 label2 value2 tag2
metric2() {
    local l1=$1 lv1=$2 lt1=$3 l2=$4 lv2=$5 lt2=$6
    local half=$(( RENDER_W / 2 )) lseg rseg lvis pad
    lseg=$(printf '    %-10s %7s  %s' "$l1" "$lv1" "$(status_tag "$lt1")")
    rseg=$(printf '%-10s %7s  %s'     "$l2" "$lv2" "$(status_tag "$lt2")")
    lvis=$(vis_len "$lseg")
    pad=$(( half - lvis )); (( pad < 1 )) && pad=1
    printf '%s%*s%s\n' "$lseg" "$pad" '' "$rseg"
}

render_resources() {
    local swap_disp
    section "RESOURCES"
    metric2 "CPU"  "${CPU_PCT}%"  "$CPU_TAG" \
            "LOAD" "$LOAD_PER_CORE" "$LOAD_TAG"
    if [[ $SWAP_PCT == "N/A" ]]; then swap_disp="N/A"; else swap_disp="${SWAP_PCT}%"; fi
    metric2 "RAM"  "${MEM_PCT}%"  "$RAM_TAG" \
            "SWAP" "$swap_disp"   "$SWAP_TAG"
    metric2 "DISK" "${DISK_PCT}%" "$DISK_TAG" \
            "INODE" "${INODE_PCT}%" "$INODE_TAG"
    printf '    %s%-10s%s %s  (load 1/5/15: %s)\n' \
        "$DIM" "LOAD AVG" "$RESET" "$LOAD_TEXT" "$LOAD_PER_CORE"
}

render_network() {
    local net_dot dns_dot
    section "NETWORK"
    printf '    %s%-10s%s %s\n' "$DIM" "WI-FI" "$RESET" "$WIFI_STATUS"
    case $NET_STATUS in
        ONLINE)  net_dot=$(status_dot 0) ;;
        OFFLINE) net_dot=$(status_dot 1) ;;
        *)       net_dot=$(status_dot -1) ;;
    esac
    printf '    %s%-10s%s %s %s · Latency: %s\n' \
        "$DIM" "INTERNET" "$RESET" "$net_dot" "$NET_STATUS" "$LATENCY"
    case $DNS_STATUS in
        OK)     dns_dot=$(status_dot 0) ;;
        FAILED) dns_dot=$(status_dot 1) ;;
        *)      dns_dot=$(status_dot -1) ;;
    esac
    printf '    %s%-10s%s %s %s\n' "$DIM" "DNS" "$RESET" "$dns_dot" "$DNS_STATUS"
}

render_processes() {
    section "TOP CPU PROCESSES"
    if [[ -n $TOP_CPU_TEXT ]]; then
        printf '    %s\n' "$TOP_CPU_TEXT"
    else
        printf '    %sNo process data available.%s\n' "$DIM" "$RESET"
    fi
    printf '\n'
    section "HIGH MEMORY PROCESSES"
    if [[ -n $TOP_RAM_TEXT ]]; then
        while IFS= read -r line; do printf '    %s\n' "$line"; done <<< "$TOP_RAM_TEXT"
    else
        printf '    %sNo process groups currently use 5%% or more RAM.%s\n' "$DIM" "$RESET"
    fi
}

render_hardware() {
    local sdot smsg kdot kmsg item
    section "SYSTEM HEALTH"

    if (( ${#DRIVER_OK[@]} )); then
        printf '    %s%-10s%s %s\n' "$DIM" "DRIVERS" "$RESET" \
            "$(join_by ' · ' "${DRIVER_OK[@]}")"
    fi
    for item in "${DRIVER_MISSING[@]}"; do
        printf '    %s%-10s%s %s no driver: %s\n' "$DIM" "MISSING" "$RESET" "$(status_dot 1)" "$item"
    done
    [[ -n $DRIVER_NOTE ]] && \
        printf '    %s%-10s%s %s\n' "$DIM" "NOTE" "$RESET" "$DRIVER_NOTE"
    if (( ! ${#DRIVER_OK[@]} && ! ${#DRIVER_MISSING[@]} && ${#DRIVER_NOTE} == 0 )); then
        printf '    %s%-10s%s %sNo driver information available.%s\n' \
            "$DIM" "DRIVERS" "$RESET" "$DIM" "$RESET"
    fi

    if (( ! SERVICES_OK )); then
        sdot=$(status_dot -1); smsg="systemctl not available"
    elif (( ${#FAILED_SERVICES[@]} )); then
        sdot=$(status_dot 1);  smsg="$(join_by ', ' "${FAILED_SERVICES[@]}") — failed"
    else
        sdot=$(status_dot 0);  smsg="No failed units"
    fi
    printf '    %s%-10s%s %s %s\n' "$DIM" "SERVICES" "$RESET" "$sdot" "$smsg"

    if [[ $KERNEL_ERRORS == "N/A" ]]; then
        kdot=$(status_dot -1); kmsg="Not available (dmesg missing or permission denied)"
    elif [[ $KERNEL_ERRORS == 0 ]]; then
        kdot=$(status_dot 0);  kmsg="0 errors"
    else
        kdot=$(status_dot 1);  kmsg="$KERNEL_ERRORS entries (last: $KERNEL_ERR_LAST)"
    fi
    printf '    %s%-10s%s %s %s\n' "$DIM" "KERNEL" "$RESET" "$kdot" "$kmsg"

    printf '    %s%-10s%s %s\n' "$DIM" "BATTERY" "$RESET" "$BATTERY"
}

render_alerts() {
    local item dot
    section "ALERTS"
    if (( ${#ISSUES[@]} == 0 )); then
        printf '    %s No active alerts.\n' "$(status_dot 0)"
    else
        for item in "${ISSUES[@]}"; do
            case $item in
                CRITICAL:*) dot=$(status_dot 2) ;;
                *)          dot=$(status_dot 1) ;;
            esac
            printf '    %s %s\n' "$dot" "$item"
        done
    fi
}

render_footer() {
    [[ -t 1 ]] || return
    printf '\n  %sRefresh: %ss  ·  Press Q to quit%s\n' "$DIM" "$REFRESH_SECS" "$RESET"
}

render_dashboard() {
    RENDER_W=$(term_width)
    if [[ -t 1 ]] && (( CLEAR_SCREEN )); then printf '\033[H'; fi

    render_header
    render_system
    render_resources
    render_network
    render_processes
    render_hardware
    render_alerts
    render_footer

    if [[ -t 1 ]] && (( CLEAR_SCREEN )); then printf '\033[J'; fi
}

# ── 9. MONITORING LOOP ───────────────────────────────────────────────────────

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
            if [[ -t 0 ]] && read -r -s -n 1 -t 0.1 key; then
                [[ ${key,,} == q ]] && STOP=1
            fi
            ((waited++))
        done
        if [[ -t 0 ]] && read -r -s -n 1 -t 0.01 key; then
            [[ ${key,,} == q ]] && STOP=1
        fi
    done
    if [[ -t 1 ]]; then printf '\033[?25h\033[?1049l'; trap - EXIT INT TERM; fi
}

# ── 10. ENTRY POINT ──────────────────────────────────────────────────────────

main() {
    if (( BASH_VERSINFO[0] < 4 )); then log_error "Bash 4.0 or newer required"; exit 3; fi
    [[ $(uname -s) == Linux ]] || { log_error "Linux only"; exit 3; }

    setup_colors
    setup_charset

    local cmd
    for cmd in awk ps free df date hostname uname sed tr; do
        command_exists "$cmd" || { log_error "required command not found: $cmd"; exit 3; }
    done

    while (( $# )); do
        case $1 in
            --help|-h) usage; exit 0 ;;
            --once)    MODE="once"; CLEAR_SCREEN=0; shift ;;
            -i|--interval)
                [[ $# -ge 2 ]] || { log_error "$1 needs an argument"; exit 3; }
                [[ $2 =~ ^[0-9]+$ ]] || { log_error "interval must be a positive integer"; exit 3; }
                REFRESH_SECS=$2; shift 2 ;;
            -c|--config)
                [[ $# -ge 2 ]] || { log_error "$1 needs an argument"; exit 3; }
                CONFIG_FILE=$2; CONFIG_EXPLICIT=1; shift 2 ;;
            -t|--set)
                [[ $# -ge 2 ]] || { log_error "$1 needs an argument"; exit 3; }
                CLI_SETTINGS+=("$2"); shift 2 ;;
            *) log_error "unknown option: $1"; usage >&2; exit 3 ;;
        esac
    done

    load_config "$CONFIG_FILE"
    local setting
    for setting in "${CLI_SETTINGS[@]}"; do
        [[ $setting == *=* ]] || { log_error "-t expects KEY=VALUE"; exit 3; }
        apply_setting "${setting%%=*}" "${setting#*=}" || exit 3
    done
    validate_thresholds

    [[ -t 1 ]] || CLEAR_SCREEN=0
    if [[ $MODE == loop ]] && ! [[ -t 1 ]]; then
        echo "Note: output is not a terminal — running a single check." >&2
        MODE=once
    fi

    init_system

    case $MODE in
        once) run_check;      exit "$OVERALL"     ;;
        *)    run_loop;       exit "$LAST_STATUS" ;;
    esac
}

main "$@"
