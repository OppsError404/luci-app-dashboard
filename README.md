# LuCI Realtime Dashboard

Real-time system monitoring dashboard and vnStat database backup manager for OpenWrt. Local charts and statistics work without internet access; internet reachability checks, public IP/ISP lookups, and update checks use external services.

**Official upstream repository for the OpenWrt luci-app-dashboard package.**

---

> **GitHub downloads:** GitHub [dropped support for an older HTTPS security method][1]. Package downloads use `curl` because OpenWrt's built-in `wget` can time out on GitHub release links.

[1]: https://github.blog/changelog/2026-09-15-sha-1-in-https-on-github-sunset "GitHub changelog: SHA-1 in HTTPS on GitHub sunset"

## Installation

### For OpenWrt v25.12 or newer (.apk)

```bash
apk update && \
apk add curl && \
curl -fL -o /tmp/luci-app-dashboard.apk "https://github.com/OppsError404/luci-app-dashboard/releases/download/v2.0.0-r8/luci-app-dashboard-2.0.0-r8.apk" && \
apk add --allow-untrusted /tmp/luci-app-dashboard.apk && \
rm -f /tmp/luci-app-dashboard.apk
```

### For OpenWrt v24.10.5 or older (.ipk)

```bash
opkg update && \
opkg install curl && \
curl -fL -o /tmp/luci-app-dashboard.ipk "https://github.com/OppsError404/luci-app-dashboard/releases/download/v2.0.0-r8/luci-app-dashboard_2.0.0-r8.ipk" && \
opkg install /tmp/luci-app-dashboard.ipk && \
rm -f /tmp/luci-app-dashboard.ipk
```

## Uninstallation

### For OpenWrt v25.12 or newer (.apk)

```bash
apk del luci-app-dashboard
```

### For OpenWrt v24.10.5 or older (.ipk)

```bash
opkg remove luci-app-dashboard
```

## Features

### Dashboard

- WAN RX/TX live rates with rolling chart
- Internet ping status and RTT
- PPPoE / DHCP / Static WAN detection and uptime
- Public IP, ISP name, ASN (12h cache)
- CPU usage — overall + per-core bars + line chart
- CPU and Wi-Fi chip temperatures
- RAM arc gauge, bar, and sparkline chart
- System uptime
- Device model
- vnStat daily and monthly traffic totals (optional)

### vnStat Backup

- Automated 12-hour scheduled backups to persistent flash storage
- On-demand backup and restore via web UI or CLI
- Compressed gzip backups to save flash space
- Persistent timestamp tracking across reboots
- Global CLI commands: `vnstat_backup` and `vnstat_restore`

---

## Usage

### Web Interface

Navigate to **Dashboard** in the LuCI menu.

### Service Commands

```bash
/etc/init.d/dashboard status                  # Show full service status
/etc/init.d/dashboard vnstat_enable           # Enable vnStat card
/etc/init.d/dashboard vnstat_disable          # Disable vnStat card
/etc/init.d/dashboard vnstat_backup_enable    # Enable scheduled 12h DB backup
/etc/init.d/dashboard vnstat_backup_disable   # Final backup then disable
/etc/init.d/dashboard vnstat_backup_fix       # Repair missing cron job
/etc/init.d/dashboard vnstat_backup           # Immediate backup
/etc/init.d/dashboard vnstat_restore          # Immediate restore
```

### Global CLI Shims

```bash
vnstat_backup   # Same as /etc/init.d/dashboard vnstat_backup
vnstat_restore  # Same as /etc/init.d/dashboard vnstat_restore
```

---

## Configuration

Edit `/etc/config/dashboard`:

```
config dashboard 'settings'
    option vnstat   '1'     # Show vnStat traffic card (0/1)
    option vnstat_db '0'    # Enable automatic vnStat DB backups (0/1)
    option multi_core '1'   # Show per-core CPU graphs (0/1)
```

Apply changes:

```bash
/etc/init.d/dashboard restart
```

---

## Dependencies

These are the dependencies declared by the current source tree. The package manager resolves dependencies for the release you install.

### Required packages

| Package | Purpose |
|---------|---------|
| `luci-base` | LuCI web framework and JavaScript APIs |
| `cgi-io` | Web upload and download of vnStat backups |
| `rpcd-mod-file` | File-operation support in rpcd |
| `rpcd-mod-iwinfo` | Wi-Fi interface and client information |
| `rpcd-mod-ucode` | Loads the dashboard's ucode RPC plugin |
| `ucode` | Runs the collector, RPC backend, and service helpers |
| `ucode-mod-fs` | Filesystem access for collection, caching, and backups |
| `ucode-mod-ubus` | Access to OpenWrt services over ubus |
| `ucode-mod-uci` | Reads and writes OpenWrt configuration |
| `ucode-mod-math` | Calculations for metrics and reachability checks |

### Optional packages

| Package | Purpose |
|---------|---------|
| `vnstat2` | Traffic history and vnStat database backup/restore. The dashboard works without it. |

Chart.js 4.4.7 and the SVG icons are bundled. No frontend CDN is required.

---

## LuCI URLs

| Page | Path |
|------|------|
| Dashboard | `/cgi-bin/luci/admin/dashboard` |
| vnStat Backup (with `vnstat2`) | `/cgi-bin/luci/admin/status/vnstat2/backup` |

Dashboard data and force-refresh requests use the authenticated `dashboard` ubus object via LuCI.

---

## Notes

- `vnstatd` must be running for traffic statistics to accumulate.
- Dashboard caches live in `/tmp` and reset on reboot.
- The saved backup at `/etc/vnstat/backup/vnstat.db.gz` persists across reboots.

---

## Screenshots

![OpenWrt LuCI Realtime Dashboard System Monitoring Interface](dashboard_screenshot.png)
![OpenWrt LuCI vnStat Backup Manager Plugin Panel](vnstat_backup.png)

---

### License

MIT License

---

## See Also
* [luci-app-client-monitor](https://github.com/OppsError404/luci-app-client-monitor) - Realtime per-client bandwidth usage and traffic monitor.

