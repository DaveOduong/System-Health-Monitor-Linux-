# System Health Monitor (Linux) 2.1

A Bash-based monitoring tool that checks Linux system performance, detects abnormal processes, and displays system health through a live terminal dashboard.

### Features
- CPU, RAM, swap and disk usage
- CPU temperature and battery status
- Network and DNS connectivity checks
- Top memory-consuming processes
- Abnormal process detection
- Driver and failed service checks
- Configurable warning and critical thresholds
- Single-check and live monitoring modes

### Technologies
- Bash 4.0+
- Linux `/proc` and `/sys`
- `ps`, `free`, `df`, `awk`
- `systemctl`, `lspci`, `ping`

### Requirements
- Linux
- Bash 4.0+
- Standard Linux command-line utilities

### Run
```bash
chmod +x health_monitor.sh
./health_monitor.sh
```

### Options
```bash
./health_monitor.sh --once
./health_monitor.sh -i 2
./health_monitor.sh -t CPU_WARN=50
./health_monitor.sh --help
```

**Read-only:** Requires no root access and creates no report or log files.
