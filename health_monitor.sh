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
# Thresholds are set in section 1 below. An optional thresholds.conf can override them.
# Optional:    lspci (drivers), systemctl (services), dmesg (kernel errors)
# =============================================================================

VERSION="3.0"
SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# -----------------------------------------------------------------------------
# 1. CONFIGURATION (defaults - overridden by thresholds.conf, then by -t)
# -----------------------------------------------------------------------------
CPU_WARN=75;   CPU_CRIT=90
RAM_WARN=85;   RAM_CRIT=95
SWAP_WARN=25;  SWAP_CRIT=60
DISK_WARN=85;  DISK_CRIT=95
LOAD_WARN=1.0; LOAD_CRIT=2.0
TEMP_WARN=75;  TEMP_CRIT=90
CPU_HOG=80
MEM_HOG=25
MAX_PROCS=500
RUNAWAY_MIN_CPU=20
PING_TARGET="8.8.8.8"
DNS_TEST_HOST="example.com"

SAMPLE_SECS=1                                   # CPU/process sampling window
REFRESH_SECS=2
CONFIG_FILE="$SCRIPT_DIR/thresholds.conf"   # optional; ignored if missing
CONFIG_EXPLICIT=0

# -----------------------------------------------------------------------------
# 2. GLOBAL STATE
# -----------------------------------------------------------------------------
MODE="loop"
CLI_SETTINGS=()         # optional values from -t KEY=VALUE
ISSUES=()               # warnings found during the current check
OVERALL=0               # 0 HEALTHY, 1 WARNING, 2 CRITICAL
LAST_STATUS=0
STOP=0
declare -A PREV_D=()    # PIDs seen in D state on the previous check
declare -A STREAK=()    # PID -> consecutive checks with high CPU

# -----------------------------------------------------------------------------
# 3. SMALL HELPERS
# -----------------------------------------------------------------------------
log_error()      { echo "Error: $*" >&2; }
command_exists() { command -v "$1" >/dev/null 2>&1; }
is_number()      { [[ $1 =~ ^[0-9]+([.][0-9]+)?$ ]]; }
float_ge()       { awk -v a="$1" -v b="$2" 'BEGIN { exit !(a >= b) }'; }

join_by() {   # join_by SEPARATOR item1 item2 ...
    local sep=$1 out="" item
    shift
    for item in "$@"; do out+="${out:+$sep}$item"; done
    printf '%s' "$out"
}

run_with_timeout() {   # run_with_timeout SECONDS command args...
    local secs=$1
    shift
    if command_exists timeout; then timeout "$secs" "$@"; else "$@"; fi
}

setup_colors() {
    if [[ -t 1 && -z ${NO_COLOR:-} ]]; then
        RED=$'\e[31m'; YELLOW=$'\e[33m'; GREEN=$'\e[32m'
        BOLD=$'\e[1m'; RESET=$'\e[0m'
    else
        RED=""; YELLOW=""; GREEN=""; BOLD=""; RESET=""
    fi
}

usage() {
    cat <<EOF
System Health Monitor $VERSION (Linux)

Usage: $(basename "$0") [--help] [-c FILE] [-t KEY=VALUE]

Starts the live dashboard immediately and refreshes every 2 seconds.
Press Q to quit.
EOF
}

# -----------------------------------------------------------------------------
# 4. SETTINGS: config file, command-line overrides, validation
# -----------------------------------------------------------------------------
apply_setting() {   # apply_setting KEY VALUE   (returns 1 if rejected)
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

load_config() {   # load_config FILE  - parsed line by line, never sourced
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
    local metric warn crit key value
    for key in CPU_WARN CPU_CRIT RAM_WARN RAM_CRIT SWAP_WARN SWAP_CRIT DISK_WARN DISK_CRIT TEMP_WARN TEMP_CRIT CPU_HOG MEM_HOG RUNAWAY_MIN_CPU; do
        value=${!key}
        if ! is_number "$value" || ! float_ge "$value" 0 || ! float_ge 100 "$value"; then
            log_error "$key must be between 0 and 100 (got '$value')"
            exit 3
        fi
    done
    for metric in CPU RAM SWAP DISK LOAD TEMP; do
        warn="${metric}_WARN"; crit="${metric}_CRIT"
        if ! float_ge "${!crit}" "${!warn}"; then
            log_error "${metric}_WARN (${!warn}) must not be higher than ${metric}_CRIT (${!crit})"
            exit 3
        fi
    done
    if ! is_number "$LOAD_WARN" || ! is_number "$LOAD_CRIT" || ! float_ge "$LOAD_WARN" 0 || ! float_ge "$LOAD_CRIT" 0; then
        log_error "LOAD_WARN and LOAD_CRIT must be non-negative numbers"
        exit 3
    fi
    if (( MAX_PROCS < 1 )); then log_error "MAX_PROCS must be at least 1"; exit 3; fi
}

# -----------------------------------------------------------------------------
# 5. DATA COLLECTION - each function fills global variables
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

# Total and idle CPU ticks from /proc/stat (user nice system idle iowait irq softirq steal)
cpu_ticks() { awk '/^cpu / { t=0; for (i=2; i<=9; i++) t+=$i; print t, $5+$6 }' /proc/stat; }

# "pid cpu_ticks name" for every process, read straight from /proc (fast, no ps)
proc_ticks() {
    cat /proc/[0-9]*/stat 2>/dev/null | awk '{
        name=$0; sub(/^[^(]*\(/, "", name); sub(/\)[^)]*$/, "", name); gsub(/ /, "_", name)
        rest=$0; sub(/^.*\) /, "", rest); split(rest, f, " ")
        print $1, f[12] + f[13], name
    }'
}

# One short sampling window gives total CPU usage AND per-process CPU usage.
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

    # "pid cpu% name" sorted by CPU (cpu% is relative to ONE core, like top)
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
    CPU_TEMP="N/A"; GPU_TEMP="N/A"; TEMP_C="N/A"
    local f label raw val best_cpu=-1 best_gpu=-1 sensor_name zone_type

    # Prefer hwmon sensors; use both the sensor label and chip name.
    for f in /sys/class/hwmon/hwmon*/temp*_input; do
        [[ -r $f ]] || continue
        raw=$(<"$f")
        [[ $raw =~ ^[0-9]+$ ]] || continue
        val=$(awk -v n="$raw" 'BEGIN { printf "%.1f", n/1000 }')
        label_file="${f%_input}_label"
        label=$(cat "$label_file" 2>/dev/null)
        sensor_name=$(cat "${f%/temp*_input}/name" 2>/dev/null)
        case "${label,,} ${sensor_name,,}" in
            *gpu*|*amdgpu*|*nvidia*|*nouveau*)
                awk -v n="$val" -v old="$best_gpu" 'BEGIN { exit !(n>old) }' && best_gpu=$val ;;
            *cpu*|*core*|*package*|*k10temp*|*coretemp*|*zenpower*|*cpu_thermal*)
                awk -v n="$val" -v old="$best_cpu" 'BEGIN { exit !(n>old) }' && best_cpu=$val ;;
        esac
    done

    # sensors(1) can expose useful labels on systems where hwmon names are generic.
    if command_exists sensors; then
        while IFS='|' read -r sensor_label sensor_value; do
            [[ $sensor_value =~ ^[+-]?[0-9]+([.][0-9]+)?$ ]] || continue
            val=${sensor_value#+}; val=${val#-}
            case "${sensor_label,,}" in
                *gpu*|*edge*|*junction*)
                    if [[ ${sensor_label,,} == *gpu* || ${sensor_label,,} == *edge* || ${sensor_label,,} == *junction* ]]; then
                        awk -v n="$val" -v old="$best_gpu" 'BEGIN { exit !(n>old) }' && best_gpu=$val
                    fi ;;
                *cpu*|*package*|*tctl*|*tdie*|*core*)
                    awk -v n="$val" -v old="$best_cpu" 'BEGIN { exit !(n>old) }' && best_cpu=$val ;;
            esac
        done < <(sensors 2>/dev/null | awk '/^[^[:space:]].*:/ { label=$0; sub(/:.*/, "", label) } /\+[0-9]+([.][0-9]+)?°C/ { v=$0; sub(/^.*\+/, "+", v); sub(/°C.*/, "", v); print label "|" v }')
    fi

    [[ $best_cpu != -1 ]] && CPU_TEMP=$best_cpu
    [[ $best_gpu != -1 ]] && GPU_TEMP=$best_gpu

    # Thermal zones are a fallback only when their type identifies a CPU sensor.
    if [[ $CPU_TEMP == N/A ]]; then
        local z t max=-1
        for z in /sys/class/thermal/thermal_zone*/temp; do
            [[ -r $z ]] || continue
            zone_type=$(cat "${z%/temp}/type" 2>/dev/null)
            [[ ${zone_type,,} == *cpu* || ${zone_type,,} == *x86_pkg* || ${zone_type,,} == *soc* ]] || continue
            read -r t < "$z"
            [[ $t =~ ^[0-9]+$ ]] || continue
            t=$(awk -v n="$t" 'BEGIN { printf "%.1f", n/1000 }')
            awk -v n="$t" -v old="$max" 'BEGIN { exit !(n>old) }' && max=$t
        done
        [[ $max != -1 ]] && CPU_TEMP=$max
    fi
    TEMP_C=$CPU_TEMP
}

get_battery() {
    BATTERY="No battery detected"; BATTERY_HEALTH="Unavailable"
    local d cap status full design health
    for d in /sys/class/power_supply/*; do
        [[ -d $d ]] || continue
        [[ $(cat "$d/type" 2>/dev/null) == "Battery" ]] || continue
        cap=$(cat "$d/capacity" 2>/dev/null)
        [[ $cap =~ ^[0-9]+$ ]] || cap="N/A"
        status=$(cat "$d/status" 2>/dev/null)
        BATTERY="${cap}% (${status:-status unavailable})"

        # Use matching units only: energy with energy, or charge with charge.
        full=$(cat "$d/energy_full" 2>/dev/null)
        design=$(cat "$d/energy_full_design" 2>/dev/null)
        if [[ ! $full =~ ^[0-9]+$ || ! $design =~ ^[0-9]+$ ]]; then
            full=$(cat "$d/charge_full" 2>/dev/null)
            design=$(cat "$d/charge_full_design" 2>/dev/null)
        fi
        if [[ $full =~ ^[0-9]+$ && $design =~ ^[0-9]+$ ]] && (( design > 0 )); then
            health=$(awk -v f="$full" -v d="$design" 'BEGIN { printf "%.0f", 100*f/d }')
            BATTERY_HEALTH="${health}% of design capacity"
        fi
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

    # NetworkManager provides the connection name and device state when available.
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

    # Fall back to kernel wireless interfaces; this works without NetworkManager.
    if (( ! wifi_found )); then
        for f in /sys/class/net/*; do
            [[ -d $f/wireless || -e $f/phy80211 ]] || continue
            iface=${f##*/}; wifi_found=1
            connection=""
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
                WIFI_STATUS="Wi-Fi adapter detected: $iface (install/use iw or NetworkManager for connection details)"
            fi
            break
        done
    fi
}

collect_top_ram() {
    # Group by command name and retain groups using at least 5% of physical RAM.
    TOP_RAM_TEXT=$(ps -eo pmem=,rss=,comm= 2>/dev/null | awk '
        { pct[$3]+=$1; rss[$3]+=$2 }
        END { for (n in pct) if (pct[n] >= 5) printf "%.1f|%s|%.0f\n", pct[n], n, rss[n]/1024 }
    ' | sort -t'|' -k1,1nr | head -n 5 | awk -F'|' '
        { printf "  %-20s %5.1f%% RAM (%s MB)\n", $2, $1, $3 }
    ')
    [[ -n $TOP_RAM_TEXT ]] || TOP_RAM_TEXT="  No process groups currently use 5% or more RAM."
}

collect_top_cpu() {
    TOP_CPU_TEXT=$(echo "$PROC_CPU" | head -n 5 | awk 'NF { printf "%s%s %s%%", (NR > 1 ? " | " : ""), $3, $2 }')
}

# Abnormal processes: zombies, stuck (D state twice in a row), CPU/memory hogs,
# too many processes, and possible runaways (high CPU on 3 consecutive checks).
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

# Drivers: the kernel driver in use for GPU, network, audio and storage devices.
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

collect_kernel_errors() {   # needs permission to read the kernel log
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
    collect_top_ram
    collect_top_cpu
    find_abnormal_processes
}

# -----------------------------------------------------------------------------
# 6. EVALUATION - compare with thresholds, decide overall status
# -----------------------------------------------------------------------------
add_issue() {   # add_issue LEVEL message...   (1 = warning, 2 = critical)
    local level=$1 label="WARNING"
    shift
    (( level >= 2 )) && label="CRITICAL"
    ISSUES+=("$label: $*")
    (( level > OVERALL )) && OVERALL=$level
}

evaluate() {   # evaluate NAME VALUE WARN CRIT UNIT  -> sets LEVEL and TAG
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
    evaluate "System temperature" "$TEMP_C"        "$TEMP_WARN" "$TEMP_CRIT" "C";  TEMP_TAG=$TAG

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
}

# -----------------------------------------------------------------------------
# 7. LIVE DASHBOARD (PowerShell-style layout)
# -----------------------------------------------------------------------------
bar="============================================================"
line() { printf '%-22s %s\n' "$1" "$2"; }

render_dashboard() {
    local status status_color item disk_line wifi_line temp_line alert_text
    case $OVERALL in
        0) status="HEALTHY"; status_color=$GREEN ;;
        1) status="WARNING"; status_color=$YELLOW ;;
        *) status="CRITICAL"; status_color=$RED ;;
    esac
    printf '\033[H'
    printf '%s\n' "$bar"
    printf '  %sSYSTEM HEALTH MONITOR %s%s\n' "$BOLD" "$VERSION" "$RESET"
    printf '%s\n' "$bar"
    line "SYSTEM" "$HOST_NAME | $OS_NAME | Kernel $KERNEL"
    line "UPTIME" "$UPTIME_TEXT"
    line "LAST UPDATED" "$NOW"
    line "OVERALL HEALTH" "${status_color}${status}${RESET}"
    printf '\n%s\n' "------------------------- VITALS --------------------------"
    line "CPU" "${CPU_PCT}%  $CPU_TAG"
    line "RAM" "${MEM_PCT}%  ($MEM_USED / $MEM_TOTAL MB)  $RAM_TAG"
    line "PAGE FILE / SWAP" "${SWAP_PCT}% (${SWAP_USED:-0} / ${SWAP_TOTAL:-0} MB)"
    line "BATTERY" "$BATTERY | Health: $BATTERY_HEALTH"
    line "CPU TEMPERATURE" "$([[ $CPU_TEMP == N/A ]] && echo Unavailable || echo "${CPU_TEMP}°C")"
    line "GPU TEMPERATURE" "$([[ $GPU_TEMP == N/A ]] && echo Unavailable || echo "${GPU_TEMP}°C")"
    printf '\n%s\n' "-------------------- STORAGE & NETWORK --------------------"
    line "SYSTEM DRIVE (/)" "$DISK_USED / $DISK_SIZE (${DISK_PCT}%) | Free: $DISK_AVAIL"
    line "WI-FI" "$WIFI_STATUS"
    line "INTERNET" "$NET_STATUS | Latency: $LATENCY"
    line "DNS" "$DNS_STATUS"
    printf '\n%s\n' "-------------------- HIGH MEMORY PROCESSES ----------------"
    printf '%s\n' "$TOP_RAM_TEXT"
    printf '\n%s\n' "------------------------- ALERTS --------------------------"
    if (( ${#ABNORMAL[@]} == 0 && ${#ISSUES[@]} == 0 )); then
        printf '  No active alerts.\n'
    else
        for item in "${ISSUES[@]}"; do printf '  %s! %s%s\n' "$YELLOW" "$item" "$RESET"; done
    fi
    printf '\n%s\n' "$bar"
    printf '  Refresh: every %ss | Press Q to quit\n' "$REFRESH_SECS"
    printf '%s\n\033[J' "$bar"
}

# -----------------------------------------------------------------------------
# 8. CONTINUOUS MONITORING - starts immediately; Q exits
# -----------------------------------------------------------------------------
run_check() {
    ISSUES=(); OVERALL=0
    collect_all
    run_evaluation
    render_dashboard
    LAST_STATUS=$OVERALL
}

run_loop() {
    local started elapsed remaining key
    STOP=0
    if [[ -t 1 ]]; then
        printf '\033[?1049h\033[?25l\033[2J\033[H'
        trap 'STOP=1' INT TERM
        trap 'printf "\033[?25h\033[?1049l"' EXIT
    fi
    while (( STOP == 0 )); do
        started=$SECONDS
        run_check
        elapsed=$((SECONDS - started))
        remaining=$((REFRESH_SECS - elapsed))
        (( remaining < 0 )) && remaining=0
        # Poll every 0.1 seconds so Q exits without needing Enter.
        waited=0
        target=$((remaining * 10))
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

# -----------------------------------------------------------------------------
# 9. STARTUP
# -----------------------------------------------------------------------------
main() {
    if (( BASH_VERSINFO[0] < 4 )); then log_error "Bash 4.0 or newer is required"; exit 3; fi
    [[ $(uname -s) == Linux ]] || { log_error "This script supports Linux only"; exit 3; }
    setup_colors
    local cmd arg
    for cmd in awk ps free df date hostname uname sed; do
        command_exists "$cmd" || { log_error "required command not found: $cmd"; exit 3; }
    done
    # Optional configuration; no menu, no one-shot mode, no numbered choices.
    for ((i=1; i<=$#; i++)); do
        arg=${!i}
        case $arg in
            --help|-h) usage; exit 0 ;;
            -c|--config) j=$((i+1)); CONFIG_FILE=${!j}; (( i++ )) ;;
            -t|--set) j=$((i+1)); CLI_SETTINGS+=("${!j}"); (( i++ )) ;;
            *) log_error "unknown option: $arg"; usage >&2; exit 3 ;;
        esac
    done
    load_config "$CONFIG_FILE"
    local setting
    for setting in "${CLI_SETTINGS[@]}"; do
        [[ $setting == *=* ]] || { log_error "-t expects KEY=VALUE"; exit 3; }
        apply_setting "${setting%%=*}" "${setting#*=}" || exit 3
    done
    validate_thresholds
    init_system
    run_loop
}

main "$@"
