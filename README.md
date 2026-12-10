# System Health Monitor (Linux)

A Bash-based, read-only system monitoring tool that displays a live dashboard of system performance and health.
<img width="366" height="1568" alt="image" src="https://github.com/user-attachments/assets/972a7798-2608-4174-8694-925d1f242d11" />

### Features
- CPU, RAM, swap and disk usage monitoring.
- System load and uptime tracking.
- Top CPU and memory-consuming processes.
- Network connectivity, DNS and Wi-Fi status.
- Battery and systemd service monitoring.
- Kernel error detection and abnormal process alerts.
- Configurable warning and critical thresholds.
- Live dashboard with color-coded status indicators.

### Requirements
- Linux
- Bash 4+
- `/proc` filesystem
- Standard Linux utilities (`awk`, `ps`, `df`, etc.).

### Usage
```bash
chmod +x health_monitor.sh
./health_monitor.sh
```

**Options**
```bash
./health_monitor.sh --once
./health_monitor.sh --interval 5
./health_monitor.sh --config thresholds.conf
./health_monitor.sh --set CPU_WARN=80
./health_monitor.sh --help
```

### Technical Details
- Version: 3.5.1
- Language: Bash
- No root privileges required.
- Read-only operation; does not modify system files.
- Supports configurable monitoring thresholds.

### Exit Codes
- `0` – Healthy
- `1` – Warning
- `2` – Critical
- `3` – Usage or script error
