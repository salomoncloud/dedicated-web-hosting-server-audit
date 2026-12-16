#!/usr/bin/env bash
# =============================================================================
#  server_audit.sh  -  WHC quarterly server audit report
#
#  Collects everything we check during a server audit and writes it as a
#  human-readable text file named:   server_report_Q<quarter>_<year>.txt
#  e.g. server_report_Q4_2026.txt
#
#  READ-ONLY: this script changes nothing on the server. It only runs
#  status/inspection commands.
#
#  Usage (as root):
#     bash server_audit.sh                 # writes report to current directory
#     bash server_audit.sh -o /root        # writes report to /root
#     bash server_audit.sh -v              # also print the full report on screen
#     bash server_audit.sh --no-network    # skip blacklist/update checks that go online
#
#  Targets AlmaLinux / CloudLinux / RHEL 8-9 with cPanel/WHM, and degrades
#  gracefully on other Linux servers (sections that don't apply are skipped).
# =============================================================================

SCRIPT_VERSION="1.0"
OUT_DIR="$(pwd)"
VERBOSE=0
NETWORK=1
CMD_TIMEOUT=60

while [ $# -gt 0 ]; do
  case "$1" in
    -o|--output)  OUT_DIR="$2"; shift 2 ;;
    -v|--verbose) VERBOSE=1; shift ;;
    --no-network) NETWORK=0; shift ;;
    -h|--help)    sed -n '2,20p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1 (use -h for help)"; exit 1 ;;
  esac
done

export LC_ALL=C
export PATH="$PATH:/usr/local/sbin:/usr/sbin:/sbin:/usr/local/cpanel/bin:/usr/local/cpanel/scripts"

# ---------- file naming: server_report_QUARTER_YEAR --------------------------
MONTH=$(date +%-m)
YEAR=$(date +%Y)
QUARTER=$(( (MONTH - 1) / 3 + 1 ))
REPORT_NAME="server_report_Q${QUARTER}_${YEAR}.txt"
REPORT="${OUT_DIR%/}/${REPORT_NAME}"

mkdir -p "$OUT_DIR" || { echo "Cannot create $OUT_DIR"; exit 1; }
if [ -f "$REPORT" ]; then
  # Keep the earlier run from the same quarter instead of overwriting it
  mv "$REPORT" "${REPORT%.txt}.prev_$(date +%Y%m%d%H%M%S).txt"
fi

BODY=$(mktemp /tmp/server_audit_body.XXXXXX)
trap 'rm -f "$BODY"' EXIT

IS_ROOT=0; [ "$(id -u)" -eq 0 ] && IS_ROOT=1
IS_CPANEL=0; [ -x /usr/local/cpanel/cpanel ] && IS_CPANEL=1

CRIT=(); WARN=(); INFO=()
BAR="=============================================================================="

# ---------- helpers ----------------------------------------------------------
have()    { command -v "$1" >/dev/null 2>&1; }
crit()    { CRIT+=("$*"); }
warn()    { WARN+=("$*"); }
info()    { INFO+=("$*"); }
progress(){ printf '  - %s\n' "$1"; }

section() {
  progress "$1"
  printf '\n\n%s\n  %s\n%s\n' "$BAR" "$1" "$BAR" >>"$BODY"
}

# run "Label" "shell command"  -> prints label, the command, and its output
run() {
  local label="$1"; shift
  local cmd="$*"
  printf '\n--- %s ---\n$ %s\n' "$label" "$cmd" >>"$BODY"
  timeout "$CMD_TIMEOUT" bash -c "$cmd" >>"$BODY" 2>&1
  local rc=$?
  [ "$rc" -eq 124 ] && echo "[timed out after ${CMD_TIMEOUT}s]" >>"$BODY"
  return 0
}

# note "text" -> free-form line in the report
note() { printf '%s\n' "$*" >>"$BODY"; }

svc_exists() { systemctl list-unit-files --type=service --no-legend "$1.service" 2>/dev/null | grep -q .; }
svc_active() { systemctl is-active --quiet "$1" 2>/dev/null; }

echo "WHC server audit v${SCRIPT_VERSION} - collecting data on $(hostname -f 2>/dev/null || hostname)"
[ "$IS_ROOT" -eq 0 ] && echo "  ! Not running as root: many checks will be incomplete. Re-run with sudo/root."

# =============================================================================
# 1. SYSTEM OVERVIEW
# =============================================================================
section "1. SYSTEM OVERVIEW"
run "Hostname / FQDN"            "hostname; hostname -f"
run "OS release"                 "cat /etc/os-release 2>/dev/null || cat /etc/redhat-release"
run "Kernel"                     "uname -a"
run "Uptime and load"            "uptime"
run "Virtualization"             "systemd-detect-virt 2>/dev/null || echo unknown"
run "Hardware vendor / model"    "cat /sys/class/dmi/id/sys_vendor /sys/class/dmi/id/product_name 2>/dev/null"
run "CPU"                        "lscpu | grep -E '^(Model name|Architecture|CPU\\(s\\)|Thread|Core|Socket)'"
run "Timezone and time sync"     "timedatectl 2>/dev/null"
have chronyc && run "Chrony tracking" "chronyc tracking"
run "Last reboots"               "last -x reboot 2>/dev/null | head -5"

. /etc/os-release 2>/dev/null
OS_DESC="${PRETTY_NAME:-unknown}"
case "${ID:-}${VERSION_ID:-}" in
  centos7*|centos6*|cloudlinux6*|cloudlinux7*) crit "OS is end-of-life: $OS_DESC" ;;
esac

UPTIME_DAYS=$(awk '{print int($1/86400)}' /proc/uptime)
[ "$UPTIME_DAYS" -gt 180 ] && warn "Uptime is ${UPTIME_DAYS} days - kernel patches likely not applied"

if have timedatectl && timedatectl show -p NTPSynchronized --value 2>/dev/null | grep -qi no; then
  warn "System clock is NOT synchronized (NTP)"
fi

# =============================================================================
# 2. RESOURCES: CPU / MEMORY / DISK
# =============================================================================
section "2. RESOURCES (CPU, MEMORY, DISK, INODES)"
run "Load average vs CPU cores"  "cat /proc/loadavg; echo cores: \$(nproc)"
run "Memory"                     "free -h"
run "Disk usage"                 "df -hT -x tmpfs -x devtmpfs -x squashfs -x overlay"
run "Inode usage"                "df -hi -x tmpfs -x devtmpfs -x squashfs -x overlay"
run "Block devices"              "lsblk -o NAME,SIZE,TYPE,FSTYPE,MOUNTPOINT"
[ -f /proc/mdstat ] && run "Software RAID" "cat /proc/mdstat"
if have smartctl && [ "$IS_ROOT" -eq 1 ]; then
  run "Disk SMART health" "for d in \$(lsblk -dno NAME,TYPE | awk '\$2==\"disk\"{print \$1}'); do echo \"/dev/\$d: \$(smartctl -H /dev/\$d 2>/dev/null | grep -iE 'result|status' | head -1)\"; done"
fi
run "Top 10 processes by CPU"    "ps -eo pid,user,%cpu,%mem,etime,comm --sort=-%cpu | head -11"
run "Top 10 processes by memory" "ps -eo pid,user,%cpu,%mem,rss,comm --sort=-%mem | head -11"
run "Largest directories in /home, /var, /backup (top level)" "du -xsh /home/* /var/* /backup 2>/dev/null | sort -rh | head -15"

CORES=$(nproc)
LOAD5=$(awk '{print $2}' /proc/loadavg)
if awk -v l="$LOAD5" -v c="$CORES" 'BEGIN{exit !(l > 2*c)}'; then
  crit "5-min load ${LOAD5} is more than 2x CPU cores (${CORES})"
elif awk -v l="$LOAD5" -v c="$CORES" 'BEGIN{exit !(l > c)}'; then
  warn "5-min load ${LOAD5} exceeds CPU cores (${CORES})"
fi

MEM_TOTAL=$(awk '/^MemTotal/{print $2}' /proc/meminfo)
MEM_AVAIL=$(awk '/^MemAvailable/{print $2}' /proc/meminfo)
MEM_PCT_FREE=$(( MEM_AVAIL * 100 / MEM_TOTAL ))
[ "$MEM_PCT_FREE" -lt 5 ]  && crit "Only ${MEM_PCT_FREE}% memory available"
[ "$MEM_PCT_FREE" -ge 5 ] && [ "$MEM_PCT_FREE" -lt 10 ] && warn "Only ${MEM_PCT_FREE}% memory available"

SWAP_TOTAL=$(awk '/^SwapTotal/{print $2}' /proc/meminfo)
SWAP_FREE=$(awk '/^SwapFree/{print $2}' /proc/meminfo)
if [ "$SWAP_TOTAL" -gt 0 ]; then
  SWAP_USED_PCT=$(( (SWAP_TOTAL - SWAP_FREE) * 100 / SWAP_TOTAL ))
  [ "$SWAP_USED_PCT" -ge 50 ] && warn "Swap ${SWAP_USED_PCT}% used"
fi

while read -r pct mnt; do
  p=${pct%\%}
  [ "$p" -ge 95 ] && crit "Disk ${mnt} at ${pct}"
  [ "$p" -ge 85 ] && [ "$p" -lt 95 ] && warn "Disk ${mnt} at ${pct}"
done < <(df -P -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR>1 && $5 ~ /%/{print $5, $6}')

while read -r pct mnt; do
  p=${pct%\%}
  [ "$p" -ge 90 ] && warn "Inodes on ${mnt} at ${pct}"
done < <(df -Pi -x tmpfs -x devtmpfs -x squashfs -x overlay 2>/dev/null | awk 'NR>1 && $5 ~ /%/{print $5, $6}')

if [ -f /proc/mdstat ] && grep -q '\[.*_.*\]' /proc/mdstat; then
  crit "Software RAID array is degraded (see /proc/mdstat)"
fi

# =============================================================================
# 3. PATCHING / UPDATES / CVEs
# =============================================================================
section "3. PATCHING, UPDATES AND REBOOT STATUS"
run "Running kernel"             "uname -r"
if have rpm; then
  run "Installed kernels (newest first)" "rpm -q kernel kernel-core --last 2>/dev/null | head -5"
  run "Last 15 package changes"  "rpm -qa --last | head -15"
fi
if have dnf || have yum; then
  PKG=$(have dnf && echo dnf || echo yum)
  if have needs-restarting; then
    run "Reboot required? (needs-restarting -r)" "needs-restarting -r"
    needs-restarting -r >/dev/null 2>&1; [ $? -eq 1 ] && warn "Reboot required to load updated kernel/core libraries"
  fi
  if [ "$NETWORK" -eq 1 ]; then
    run "Pending security updates" "$PKG -q updateinfo list --security 2>/dev/null | head -50"
    run "Pending updates (count)"   "$PKG -q check-update 2>/dev/null | grep -cE '^[[:alnum:]]'"
    SEC_COUNT=$(timeout 120 $PKG -q updateinfo list --security 2>/dev/null | grep -c .)
    [ "${SEC_COUNT:-0}" -gt 0 ] && warn "${SEC_COUNT} pending security update(s)"
  fi
elif have apt; then
  [ -f /var/run/reboot-required ] && warn "Reboot required (/var/run/reboot-required present)"
  if [ "$NETWORK" -eq 1 ]; then
    run "Pending upgrades" "apt list --upgradable 2>/dev/null | head -50"
  fi
fi

if have rpm; then
  NEWEST_KERNEL=$(rpm -q kernel-core --last 2>/dev/null | head -1 | awk '{print $1}' | sed 's/^kernel-core-//')
  [ -z "$NEWEST_KERNEL" ] && NEWEST_KERNEL=$(rpm -q kernel --last 2>/dev/null | head -1 | awk '{print $1}' | sed 's/^kernel-//')
  if [ -n "$NEWEST_KERNEL" ] && [ "$NEWEST_KERNEL" != "$(uname -r)" ]; then
    warn "Running kernel $(uname -r) is not the newest installed ($NEWEST_KERNEL) - reboot pending"
  fi
fi
have kcarectl && run "KernelCare status" "kcarectl --info; kcarectl --uname"

# =============================================================================
# 4. SERVICES
# =============================================================================
section "4. SERVICES"
run "Failed systemd units"       "systemctl --failed --no-legend"
FAILED_UNITS=$(systemctl --failed --no-legend 2>/dev/null | grep -c .)
[ "$FAILED_UNITS" -gt 0 ] && warn "${FAILED_UNITS} failed systemd unit(s)"

note ""
note "--- Key service status ---"
KEY_SERVICES="sshd crond cpanel httpd lsws nginx mariadb mysqld mysql exim dovecot named pdns lfd imunify360 icinga2 chronyd jetbackup5d cpanel_php_fpm ea-php74-php-fpm ea-php80-php-fpm ea-php81-php-fpm ea-php82-php-fpm ea-php83-php-fpm"
for s in $KEY_SERVICES; do
  if svc_exists "$s"; then
    state=$(systemctl is-active "$s" 2>/dev/null)
    enabled=$(systemctl is-enabled "$s" 2>/dev/null)
    printf '  %-22s %-10s (boot: %s)\n' "$s" "$state" "$enabled" >>"$BODY"
    if [ "$state" != "active" ] && [ "$enabled" = "enabled" ]; then
      crit "Service ${s} is enabled but ${state}"
    fi
  fi
done
run "Listening ports"            "ss -tulpn 2>/dev/null | awk 'NR==1 || /LISTEN|UNCONN/' | sort -k5 | head -60"

# =============================================================================
# 5. CPANEL / WHM
# =============================================================================
if [ "$IS_CPANEL" -eq 1 ]; then
  section "5. CPANEL / WHM"
  run "cPanel version"           "/usr/local/cpanel/cpanel -V"
  run "Update tier (/etc/cpupdate.conf)" "cat /etc/cpupdate.conf"
  run "cPanel license"           "/usr/local/cpanel/cpkeyclt --list 2>/dev/null || /usr/local/cpanel/whostmgr/bin/whostmgr2 --updatetweaksettings 2>/dev/null | head -1"
  have cldetect && run "CloudLinux license / edition" "cldetect --get-license; cldetect --detect-edition 2>/dev/null"
  run "Web server (Apache / LiteSpeed)" "httpd -v 2>/dev/null; /usr/local/lsws/bin/lshttpd -v 2>/dev/null"
  run "Installed EA4 PHP versions" "ls -1 /opt/cpanel 2>/dev/null | grep -E '^ea-php[0-9]+' ; echo; whmapi1 php_get_system_default_version 2>/dev/null | grep -E 'version:'"
  if have python3; then
    run "PHP version per domain" "whmapi1 --output=json php_get_vhost_versions 2>/dev/null | python3 -c '
import json,sys
v=json.load(sys.stdin)[\"data\"][\"versions\"]
print(\"%-45s %-16s %-12s %s\" % (\"DOMAIN\",\"ACCOUNT\",\"PHP\",\"PHP-FPM\"))
for x in sorted(v,key=lambda x:x.get(\"vhost\",\"\")):
    print(\"%-45s %-16s %-12s %s\" % (x.get(\"vhost\"),x.get(\"account\"),x.get(\"version\"),\"yes\" if x.get(\"php_fpm\") else \"no\"))
'"
  else
    run "PHP version per domain" "whmapi1 php_get_vhost_versions 2>/dev/null | grep -E '(vhost|version):'"
  fi

  ACCT_COUNT=$(ls -1 /var/cpanel/users 2>/dev/null | grep -vc '^system$')
  SUSP_COUNT=$(ls -1 /var/cpanel/suspended 2>/dev/null | grep -vc '\.lock$')
  note ""
  note "--- Account summary ---"
  note "  Total cPanel accounts : ${ACCT_COUNT}"
  note "  Suspended accounts    : ${SUSP_COUNT}"
  info "${ACCT_COUNT} cPanel account(s), ${SUSP_COUNT} suspended"

  if have python3; then
    run "cPanel accounts (user, domain, plan, disk used, suspended)" "whmapi1 --output=json listaccts want=user,domain,plan,diskused,disklimit,suspended,ip 2>/dev/null | python3 -c '
import json,sys
d=json.load(sys.stdin)[\"data\"][\"acct\"]
print(\"%-16s %-40s %-25s %10s %10s %-15s %s\" % (\"USER\",\"DOMAIN\",\"PLAN\",\"DISK\",\"LIMIT\",\"IP\",\"SUSP\"))
for a in sorted(d,key=lambda x:x[\"user\"]):
    print(\"%-16s %-40s %-25s %10s %10s %-15s %s\" % (a[\"user\"],a[\"domain\"],a[\"plan\"][:25],a[\"diskused\"],a[\"disklimit\"],a[\"ip\"],\"YES\" if a[\"suspended\"] else \"\"))
'"
  else
    run "cPanel accounts (user: domain)" "cat /etc/trueuserdomains"
  fi
  run "Domains on server (count)" "wc -l < /etc/userdomains"
  run "Reseller accounts"        "cat /var/cpanel/resellers 2>/dev/null | cut -d: -f1"

  # ---- SSL certificates ----
  note ""
  note "--- SSL certificates installed on Apache vhosts ---"
  SSL_EXPIRED=0; SSL_SOON=0; NOW=$(date +%s)
  for cert in /var/cpanel/ssl/apache_tls/*/combined; do
    [ -f "$cert" ] || continue
    dom=$(basename "$(dirname "$cert")")
    end=$(openssl x509 -noout -enddate -in "$cert" 2>/dev/null | cut -d= -f2)
    issuer=$(openssl x509 -noout -issuer -in "$cert" 2>/dev/null | sed -n 's/.*O *= *\([^,]*\).*/\1/p')
    [ -z "$end" ] && continue
    end_s=$(date -d "$end" +%s 2>/dev/null)
    days=$(( (end_s - NOW) / 86400 ))
    flag=""
    if [ "$days" -lt 0 ]; then flag="EXPIRED"; SSL_EXPIRED=$((SSL_EXPIRED+1))
    elif [ "$days" -lt 14 ]; then flag="EXPIRING SOON"; SSL_SOON=$((SSL_SOON+1)); fi
    printf '  %-45s %5s days  %-25s %s\n' "$dom" "$days" "${issuer:0:25}" "$flag" >>"$BODY"
  done
  [ "$SSL_EXPIRED" -gt 0 ] && warn "${SSL_EXPIRED} SSL certificate(s) expired"
  [ "$SSL_SOON" -gt 0 ]    && warn "${SSL_SOON} SSL certificate(s) expire within 14 days"
  run "AutoSSL provider"         "whmapi1 get_autossl_providers 2>/dev/null | grep -B1 -A1 'enabled: 1' | grep display_name"
  run "Hostname SSL certificate" "openssl x509 -noout -subject -enddate -in /var/cpanel/ssl/cpanel/cpanel.pem 2>/dev/null"

  # ---- Backups ----
  run "cPanel backup configuration" "whmapi1 backup_config_get 2>/dev/null | grep -E 'backupenable|backuptype|backupdays|backup_daily_retention|backup_weekly_retention|backup_monthly_retention|backupdir|backupaccts|backup_daily_enable|backup_weekly_enable|backup_monthly_enable'"
  run "Backup destinations"      "whmapi1 backup_destination_list 2>/dev/null | grep -E 'name:|type:|disabled:'"
  BK_DIR=$(whmapi1 backup_config_get 2>/dev/null | awk '/backupdir:/{print $2}')
  [ -n "$BK_DIR" ] && run "Most recent local backups in $BK_DIR" "ls -lt --time-style=long-iso '$BK_DIR' 2>/dev/null | head -8; ls -lt --time-style=long-iso '$BK_DIR'/*/ 2>/dev/null | head -8"
  BK_ON=$(whmapi1 backup_config_get 2>/dev/null | awk '/backupenable:/{print $2}' | head -1)
  if have jetbackup5api || svc_exists jetbackup5d; then
    run "JetBackup 5 jobs"       "jetbackup5api -F listBackupJobs 2>/dev/null | grep -E 'name:|last_run:|next_run:|disabled:' | head -40"
    info "JetBackup 5 is installed"
  elif [ "$BK_ON" != "1" ] && [ "$BK_ON" != "yes" ]; then
    crit "cPanel backups are DISABLED and no JetBackup found"
  fi

  # ---- Mail ----
  run "Exim mail queue size"     "exim -bpc"
  run "Oldest messages in queue" "exim -bp 2>/dev/null | head -20"
  run "Top senders today (exim_mainlog)" "grep \"\$(date +%Y-%m-%d)\" /var/log/exim_mainlog 2>/dev/null | grep -o 'A=dovecot_[a-z]*:[^ ]*' | sort | uniq -c | sort -rn | head -10"
  QUEUE=$(timeout 30 exim -bpc 2>/dev/null)
  if [ -n "$QUEUE" ]; then
    [ "$QUEUE" -ge 2000 ] && crit "Mail queue has ${QUEUE} messages (possible spam/compromise)"
    [ "$QUEUE" -ge 500 ] && [ "$QUEUE" -lt 2000 ] && warn "Mail queue has ${QUEUE} messages"
  fi
  run "Email accounts per cPanel user (count)" "for u in \$(ls /var/cpanel/users | grep -v '^system\$'); do n=\$(find /home/\$u/etc -maxdepth 2 -name passwd -exec cat {} + 2>/dev/null | grep -c .); echo \"\$u \$n\"; done | sort -k2 -rn | head -25 | column -t"

  # ---- DNS ----
  run "Nameservers configured in WHM" "grep -E '^NS[0-9]?' /etc/wwwacct.conf"
  run "DNS zones on server (count)" "ls /var/named/*.db 2>/dev/null | wc -l"
  run "DNS cluster"              "ls /var/cpanel/cluster/root/config/ 2>/dev/null || echo 'no DNS cluster configured'"
fi

# =============================================================================
# 6. DATABASES
# =============================================================================
section "6. DATABASES (MySQL / MariaDB)"
run "Database server version"    "mysql -V 2>/dev/null || mariadb -V 2>/dev/null || echo 'mysql client not found'"
if have rpm; then
  run "Database server packages installed" "rpm -qa | grep -iE '^(mariadb|mysql)(-community)?-(server|common|client)|^MariaDB-(server|client|common)' | sort"
  DB_SERVER_PKG=$(rpm -qa 2>/dev/null | grep -icE '^(mariadb-server|MariaDB-server|mysql-community-server|mysql-server|cpanel-mysql-server)')
  if [ "$IS_CPANEL" -eq 1 ] && [ "$DB_SERVER_PKG" -eq 0 ]; then
    crit "No MySQL/MariaDB SERVER package installed - database will not start after reboot"
  fi
fi
DB_SVC=""
for s in mariadb mysqld mysql; do svc_exists "$s" && { DB_SVC=$s; break; }; done
if [ -n "$DB_SVC" ]; then
  run "Database service ($DB_SVC)" "systemctl status $DB_SVC --no-pager -l 2>/dev/null | head -12"
  if svc_active "$DB_SVC"; then
    run "Database status"        "mysqladmin status 2>/dev/null; mysqladmin variables 2>/dev/null | grep -E ' (version|max_connections|innodb_buffer_pool_size|datadir) '"
    run "Database count"         "mysql -Nse 'SELECT COUNT(*) FROM information_schema.schemata' 2>/dev/null"
    run "20 largest databases (MB)" "mysql -te 'SELECT table_schema AS db, ROUND(SUM(data_length+index_length)/1024/1024,1) AS size_mb FROM information_schema.tables GROUP BY table_schema ORDER BY size_mb DESC LIMIT 20' 2>/dev/null"
    run "Non-InnoDB tables (count by engine)" "mysql -te \"SELECT engine, COUNT(*) AS tables FROM information_schema.tables WHERE table_schema NOT IN ('mysql','information_schema','performance_schema','sys') GROUP BY engine\" 2>/dev/null"
  else
    crit "Database service ${DB_SVC} is not running"
  fi
  run "Recent database errors"   "tail -n 30 \$(ls /var/lib/mysql/*.err /var/log/mariadb/*.log /var/log/mysqld.log 2>/dev/null | head -1) 2>/dev/null | grep -iE 'error|warn' | tail -15"
else
  note "No MySQL/MariaDB service found."
fi

# =============================================================================
# 7. MONITORING (ICINGA2)
# =============================================================================
section "7. MONITORING (ICINGA2 AGENT)"
if have icinga2 || svc_exists icinga2; then
  run "Icinga2 version"          "icinga2 --version 2>/dev/null | head -2"
  run "Icinga2 service"          "systemctl status icinga2 --no-pager 2>/dev/null | head -8"
  run "Icinga2 enabled features" "icinga2 feature list 2>/dev/null"
  run "Configured endpoints / parent zone" "grep -E 'object (Endpoint|Zone)|host *=|endpoints|parent' /etc/icinga2/zones.conf 2>/dev/null"
  run "Agent certificates"       "ls -l /var/lib/icinga2/certs/ 2>/dev/null; openssl x509 -noout -subject -enddate -in /var/lib/icinga2/certs/\$(hostname -f).crt 2>/dev/null"
  run "Connections to master (port 5665)" "ss -tnp 2>/dev/null | grep ':5665' || echo 'no active 5665 connections'"
  run "Recent Icinga2 errors"    "grep -iE 'critical|error' /var/log/icinga2/icinga2.log 2>/dev/null | tail -10"
  if ! svc_active icinga2; then
    crit "Icinga2 agent installed but NOT running - server is unmonitored"
  elif ! ss -tn 2>/dev/null | grep -q ':5665'; then
    warn "Icinga2 is running but has no connection to the master on port 5665"
  fi
else
  note "Icinga2 agent is NOT installed."
  warn "Icinga2 monitoring agent not installed - server is unmonitored"
fi

# =============================================================================
# 8. SECURITY
# =============================================================================
section "8. SECURITY"
run "SSH effective settings"     "sshd -T 2>/dev/null | grep -E '^(port|permitrootlogin|passwordauthentication|pubkeyauthentication|maxauthtries|x11forwarding|allowusers|allowgroups) '"
SSH_ROOT=$(sshd -T 2>/dev/null | awk '/^permitrootlogin /{print $2}')
SSH_PASS=$(sshd -T 2>/dev/null | awk '/^passwordauthentication /{print $2}')
[ "$SSH_ROOT" = "yes" ] && [ "$SSH_PASS" = "yes" ] && warn "SSH allows root login WITH password authentication"

run "SELinux"                    "getenforce 2>/dev/null || echo 'not installed'"
FW="none"
if have csf; then
  run "CSF firewall"             "csf -v; grep -E '^(TESTING|TCP_IN|TCP_OUT|LF_DAEMON) ' /etc/csf/csf.conf"
  grep -q '^TESTING *= *"1"' /etc/csf/csf.conf 2>/dev/null && warn "CSF firewall is in TESTING mode"
  svc_active lfd && FW="csf"
fi
if svc_active firewalld; then FW="firewalld"; run "firewalld" "firewall-cmd --list-all"; fi
if have nft && [ "$FW" = "none" ] && [ "$(nft list ruleset 2>/dev/null | grep -c .)" -gt 5 ]; then FW="nftables"; fi
if have iptables && [ "$FW" = "none" ] && [ "$(iptables -S 2>/dev/null | grep -vc '^-P')" -gt 0 ]; then FW="iptables"; fi
note ""; note "Active firewall detected: ${FW}"
[ "$FW" = "none" ] && crit "No active firewall detected"

if have imunify360-agent; then
  run "Imunify360"               "imunify360-agent version; imunify360-agent malware malicious list --limit 20 2>/dev/null | head -25"
  info "Imunify360 installed"
elif have imunify-antivirus; then
  run "ImunifyAV"                "imunify-antivirus version"
fi
have cagefsctl && run "CageFS status" "cagefsctl --cagefs-status 2>/dev/null; echo users in CageFS: \$(cagefsctl --list-enabled 2>/dev/null | wc -l)"
[ -d /etc/apache2/conf.d/modsec ] && run "ModSecurity rule sets" "ls /etc/apache2/conf.d/modsec/ /etc/apache2/conf.d/modsec_vendor_configs/ 2>/dev/null"

run "Accounts with UID 0"        "awk -F: '\$3==0{print \$1}' /etc/passwd"
UID0=$(awk -F: '$3==0' /etc/passwd | grep -vc '^root:')
[ "$UID0" -gt 0 ] && crit "${UID0} non-root account(s) with UID 0"
run "Sudoers"                    "grep -vE '^\\s*(#|$)' /etc/sudoers /etc/sudoers.d/* 2>/dev/null"
run "Root authorized SSH keys"   "awk '{print \$NF}' /root/.ssh/authorized_keys 2>/dev/null"
run "Last 15 logins"             "last -n 15 -w 2>/dev/null | grep -v '^$'"
run "Failed SSH logins (last 7 days, top IPs)" "journalctl -u sshd --since '7 days ago' 2>/dev/null | grep -oE 'Failed password .* from [0-9.]+' | awk '{print \$NF}' | sort | uniq -c | sort -rn | head -10"
run "Recently modified files in /etc (7 days)" "find /etc -xdev -type f -mtime -7 2>/dev/null | head -30"
run "Executable files in /tmp, /var/tmp, /dev/shm" "find /tmp /var/tmp /dev/shm -xdev -type f -perm -u+x 2>/dev/null | head -20"

# =============================================================================
# 9. SCHEDULED TASKS
# =============================================================================
section "9. SCHEDULED TASKS (CRON)"
run "Root crontab"               "crontab -l -u root 2>/dev/null | grep -vE '^\\s*(#|$)'"
run "/etc/cron.d"                "grep -vE '^\\s*(#|$)' /etc/cron.d/* 2>/dev/null"
run "Users with crontabs"        "ls -1 /var/spool/cron/ 2>/dev/null"

# =============================================================================
# 10. NETWORK AND DNS
# =============================================================================
section "10. NETWORK AND DNS"
run "IP addresses"               "ip -br addr"
run "Routes"                     "ip route"
run "DNS resolvers"              "grep -v '^#' /etc/resolv.conf"
run "Hostname resolves to"       "getent hosts \$(hostname -f) || echo 'hostname does not resolve'"
MAIN_IP=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
note ""; note "Main outbound IPv4: ${MAIN_IP:-unknown}"
if have dig && [ -n "$MAIN_IP" ]; then
  run "Reverse DNS (PTR) of main IP" "dig +short -x $MAIN_IP"
  if [ "$NETWORK" -eq 1 ]; then
    note ""; note "--- Email blacklist check for ${MAIN_IP} ---"
    REV=$(echo "$MAIN_IP" | awk -F. '{print $4"."$3"."$2"."$1}')
    for bl in zen.spamhaus.org bl.spamcop.net b.barracudacentral.org dnsbl.sorbs.net psbl.surriel.com; do
      ans=$(timeout 10 dig +short "${REV}.${bl}" A 2>/dev/null | head -1)
      if [ -z "$ans" ]; then res="clean"
      elif echo "$ans" | grep -q '^127\.255\.255\.'; then res="lookup refused (resolver blocked by list)"
      else res="LISTED ($ans)"; warn "Main IP ${MAIN_IP} is listed on ${bl}"; fi
      printf '  %-25s %s\n' "$bl" "$res" >>"$BODY"
    done
  fi
fi

# =============================================================================
# 11. LOGS AND KERNEL EVENTS
# =============================================================================
section "11. LOGS AND KERNEL EVENTS"
run "Errors in journal (last 7 days, last 40)" "journalctl -p err --since '7 days ago' --no-pager 2>/dev/null | tail -40"
run "Kernel: OOM kills, I/O and hardware errors" "dmesg -T 2>/dev/null | grep -iE 'out of memory|oom-kill|killed process|i/o error|hardware error|mce:|ext4-fs error|xfs.*error' | tail -20"
OOM=$(dmesg 2>/dev/null | grep -ciE 'killed process|oom-kill')
[ "$OOM" -gt 0 ] && warn "${OOM} OOM kill event(s) since last boot"
IOERR=$(dmesg 2>/dev/null | grep -ciE 'i/o error|ext4-fs error|xfs.*(error|corrupt)')
[ "$IOERR" -gt 0 ] && crit "${IOERR} disk/filesystem error(s) in kernel log since last boot"
run "Log directory size"         "du -sh /var/log 2>/dev/null"

# =============================================================================
# ASSEMBLE REPORT: header + summary of findings + detail
# =============================================================================
{
  echo "$BAR"
  echo "  WHC SERVER AUDIT REPORT  -  Q${QUARTER} ${YEAR}"
  echo "$BAR"
  printf '  %-18s %s\n' "Server:"       "$(hostname -f 2>/dev/null || hostname)"
  printf '  %-18s %s\n' "Main IP:"      "${MAIN_IP:-unknown}"
  printf '  %-18s %s\n' "OS:"           "$OS_DESC"
  printf '  %-18s %s\n' "Kernel:"       "$(uname -r)"
  [ "$IS_CPANEL" -eq 1 ] && printf '  %-18s %s\n' "cPanel:" "$(/usr/local/cpanel/cpanel -V 2>/dev/null)"
  printf '  %-18s %s\n' "Uptime:"       "${UPTIME_DAYS} days"
  printf '  %-18s %s\n' "Generated:"    "$(date '+%Y-%m-%d %H:%M:%S %Z')"
  printf '  %-18s %s\n' "Run as:"       "$(id -un)$( [ "$IS_ROOT" -eq 0 ] && echo '  (NOT ROOT - results incomplete)')"
  printf '  %-18s %s\n' "Script version:" "$SCRIPT_VERSION"
  echo
  echo "$BAR"
  echo "  SUMMARY OF FINDINGS"
  echo "$BAR"
  printf '  Critical: %d    Warnings: %d\n\n' "${#CRIT[@]}" "${#WARN[@]}"
  if [ "${#CRIT[@]}" -eq 0 ] && [ "${#WARN[@]}" -eq 0 ]; then
    echo "  [ OK ] No issues flagged by automatic checks."
  fi
  for m in "${CRIT[@]}"; do echo "  [CRIT] $m"; done
  for m in "${WARN[@]}"; do echo "  [WARN] $m"; done
  for m in "${INFO[@]}"; do echo "  [INFO] $m"; done
  echo
  echo "  Automatic thresholds: disk >=85% warn / >=95% crit, inodes >=90%, load > cores,"
  echo "  memory available <10%, swap >=50%, SSL expiring <14 days, mail queue >=500,"
  echo "  uptime >180 days. Review the detail below for anything the checks can't judge."
  cat "$BODY"
  echo
  echo "$BAR"
  echo "  END OF REPORT"
  echo "$BAR"
} >"$REPORT"

chmod 600 "$REPORT" 2>/dev/null

[ "$VERBOSE" -eq 1 ] && cat "$REPORT"

echo
echo "Report written to: $REPORT"
printf 'Critical: %d   Warnings: %d\n' "${#CRIT[@]}" "${#WARN[@]}"
for m in "${CRIT[@]}"; do echo "  [CRIT] $m"; done
for m in "${WARN[@]}"; do echo "  [WARN] $m"; done
