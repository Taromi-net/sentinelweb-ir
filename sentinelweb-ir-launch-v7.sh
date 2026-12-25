#!/usr/bin/env bash
# SentinelWeb unified .ir launch on sw-de (v7: no Certbot/ACME; robust ParsPack CDN ACL parsing).
# Promotes the already-verified release without rebuilding it, clones the live
# .xyz PostgreSQL data into an isolated .ir database, and keeps .xyz untouched.
# Public visitors must use the existing ParsPack WCDN HTTPS edge. The origin hop
# is temporarily HTTP, restricted to ParsPack's published CDN source ranges.
# This is a migration bridge, NOT end-to-end TLS; replace it with Cloudflare
# Origin CA + Full (strict) after the zone is moved to Cloudflare.
set -Eeuo pipefail
umask 077

SHA="f9774b1fc93b76b2b1626f05e6e0b42a560ff59c"
OLD_ROOT="/var/www/sentinelweb-app"
IR_ROOT="/var/www/sentinelweb-ir-app"
STAGE="/var/www/sentinelweb-pr153-f9774b1fc93b-20261225T122949Z"
SOURCE_DB="sentinelweb"
IR_DB="sentinelweb_ir"
APP_USER="swapp"
APP_GROUP="swapp"
WEB_PORT="5100"
ADMIN_PORT="5101"
WEB_SERVICE="sentinelweb-ir-web"
ADMIN_SERVICE="sentinelweb-ir-admin"
SITE="sentinelweb.ir"
WWW="www.sentinelweb.ir"
PARS_CDN_IP_URL="https://parspack.com/cdnips.txt"
PARS_CDN_ACL="/etc/nginx/snippets/sentinelweb-parspack-origin-allow.conf"
PARS_CDN_UPDATE="/usr/local/sbin/sw-update-parspack-cdn-acl.sh"
PARS_CDN_SERVICE="sentinelweb-parspack-acl-refresh.service"
PARS_CDN_TIMER="sentinelweb-parspack-acl-refresh.timer"
FINAL_SITE="/etc/nginx/sites-available/sentinelweb-ir.conf"
FINAL_LINK="/etc/nginx/sites-enabled/sentinelweb-ir.conf"
BACKUP_DIR="/var/backups/sw-de"
BACKUP_RECIPIENT="719A39189E91985E4EBD768544FC29313C1C7DCB"
BACKUP_GNUPGHOME="/root/.gnupg-backup"
STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
LOG_DIR="/var/log/sentinelweb-ir-launch"
LOG="$LOG_DIR/$STAMP.log"
TMP=""
PARS_CDN_ACL_INSTALLED=0
IR_SERVICES_STARTED=0
FINAL_NGINX_INSTALLED=0
TEST_DB=""

mkdir -p "$LOG_DIR"
exec > >(tee -a "$LOG") 2>&1

cleanup() {
  # Remove pre-vhost CDN ACL scaffolding after an early failure so a safe retry
  # can start cleanly. Once the final vhost is active, preserve the ACL and updater.
  if [[ "$PARS_CDN_ACL_INSTALLED" == 1 && "$FINAL_NGINX_INSTALLED" != 1 ]]; then
    rm -f "$PARS_CDN_ACL" "$PARS_CDN_UPDATE" \
      "/etc/systemd/system/$PARS_CDN_SERVICE" "/etc/systemd/system/$PARS_CDN_TIMER"
    systemctl daemon-reload >/dev/null 2>&1 || true
    PARS_CDN_ACL_INSTALLED=0
  fi
  if [[ -n "$TEST_DB" ]]; then
    runuser -u postgres -- dropdb --if-exists "$TEST_DB" >/dev/null 2>&1 || true
    TEST_DB=""
  fi
  if [[ -n "$TMP" && -d "$TMP" ]]; then rm -rf "$TMP"; fi
  TMP=""
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

say()  { printf '\n[%s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }
FAIL_REASON=""
on_error() {
  local rc="${1:-$?}"
  echo
  echo "LAUNCH-FAILED (exit $rc), line ${BASH_LINENO[0]:-unknown}."
  [[ -z "$FAIL_REASON" ]] || echo "STOP: $FAIL_REASON"
  cleanup
  echo "The existing .xyz application and its database were not switched or stopped."
  if [[ "$IR_SERVICES_STARTED" == 1 ]]; then
    echo "The separate .ir services may be active; inspect with:"
    echo "  systemctl status $WEB_SERVICE $ADMIN_SERVICE --no-pager"
    echo "To stop only the new .ir services:"
    echo "  systemctl disable --now $ADMIN_SERVICE $WEB_SERVICE"
  fi
  if [[ "$FINAL_NGINX_INSTALLED" == 1 ]]; then
    echo "The new .ir Nginx vhost may be active; to disable only it:"
    echo "  rm -f $FINAL_LINK && nginx -t && systemctl reload nginx"
  fi
  echo "No automatic rollback or deletion of the .ir database was performed."
  echo "Log: $LOG"
  exit "$rc"
}
trap 'on_error $?' ERR

die() { FAIL_REASON="$*"; on_error 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "Required command is missing: $1"; }

run_as_app() { runuser -u "$APP_USER" -- "$@"; }

say "SentinelWeb unified launch v7: $SITE"
say "Release: $SHA"
say "Strategy: independent .ir app + cloned database; existing .xyz stays online."

# ---------------------------------------------------------------------------
# 1. Single consolidated preflight
# ---------------------------------------------------------------------------
say "1/8 — Consolidated preflight"
[[ $EUID -eq 0 ]] || die "Run this script as root on sw-de."
for cmd in bash curl tar gzip python3 openssl nginx systemctl runuser pg_dump pg_restore psql createdb dropdb gpg ss df; do need "$cmd"; done
[[ "$(hostname)" == "sw-de" ]] || die "Unexpected host: $(hostname); expected sw-de."
[[ -r /etc/sentinelweb/deploy.conf ]] || die "/etc/sentinelweb/deploy.conf is missing."
# Existing deployment configuration is intentionally still the .xyz configuration.
grep -Eq '^APP_DIR=/var/www/sentinelweb-app$' /etc/sentinelweb/deploy.conf || die "Legacy APP_DIR no longer matches the inspected .xyz instance."
grep -Eq '^SITE_HOST=sentinelweb\.xyz$' /etc/sentinelweb/deploy.conf || die "Legacy SITE_HOST is not sentinelweb.xyz; refusing to assume the live setup."
grep -Eq '^DB=postgres:sentinelweb$' /etc/sentinelweb/deploy.conf || die "Legacy deployment DB is not postgres:sentinelweb."
[[ -r "$OLD_ROOT/shared/.env" ]] || die "Current .xyz environment file is missing."
[[ -x "$OLD_ROOT/current/run.sh" && -x "$OLD_ROOT/current/run_admin.sh" ]] || die "Current .xyz release entrypoints are missing."
[[ -x /usr/local/sbin/sw-de-backup.sh ]] || die "The known encrypted backup script is missing."
[[ -x "$STAGE/releases/$SHA/run.sh" ]] || die "The already-verified release is not present at $STAGE/releases/$SHA."
[[ "$(cat "$STAGE/releases/$SHA/RELEASE")" == "$SHA" ]] || die "Staged release SHA does not match the expected commit."
[[ -s "$STAGE/unittest.log" ]] || die "The staged full unit-test log is missing."
grep -q 'Ran 1125 tests' "$STAGE/unittest.log" || die "The staged test log does not show the expected 1,125-test suite."
grep -q '^OK (skipped=6)' "$STAGE/unittest.log" || die "The staged full test suite is not recorded as successful."
[[ ! -e "$IR_ROOT" ]] || die "$IR_ROOT already exists; refusing to overwrite it."
[[ ! -e "$FINAL_SITE" && ! -e "$FINAL_LINK" ]] || die "An .ir Nginx site file already exists; refusing to overwrite it."
[[ ! -e "$PARS_CDN_ACL" ]] || die "The ParsPack origin allow-list already exists; inspect it before retrying: $PARS_CDN_ACL."
[[ ! -e "$PARS_CDN_UPDATE" ]] || die "The ParsPack CDN ACL updater already exists; inspect it before retrying: $PARS_CDN_UPDATE."
[[ ! -e "/etc/systemd/system/$PARS_CDN_SERVICE" && ! -e "/etc/systemd/system/$PARS_CDN_TIMER" ]] || die "A ParsPack ACL refresh unit already exists; inspect it before retrying."
[[ ! -e "/etc/systemd/system/$WEB_SERVICE.service" && ! -e "/etc/systemd/system/$ADMIN_SERVICE.service" ]] || die "An .ir systemd unit already exists."
[[ ! -e "$BACKUP_DIR" || -d "$BACKUP_DIR" ]] || die "Backup path is not a directory."

systemctl is-active --quiet nginx || die "Nginx is not active."
systemctl is-active --quiet sentinelweb-web || die "The existing .xyz web service is not active."
systemctl is-active --quiet sentinelweb-admin || die "The existing .xyz admin service is not active."
run_as_app psql -XqAt -v ON_ERROR_STOP=1 -d "$SOURCE_DB" -c 'select 1' >/dev/null \
  || die "swapp cannot access the existing PostgreSQL database $SOURCE_DB."
runuser -u postgres -- psql -XqAt -c "SELECT 1 FROM pg_roles WHERE rolname='$APP_USER' AND rolcanlogin" | grep -qx 1 \
  || die "PostgreSQL role $APP_USER is missing or cannot log in."
if runuser -u postgres -- psql -XqAt -tAc "SELECT 1 FROM pg_database WHERE datname='$IR_DB'" | grep -qx 1; then
  die "Database $IR_DB already exists; refusing to overwrite an unknown database."
fi
for port in "$WEB_PORT" "$ADMIN_PORT"; do
  if ss -ltnH | awk '{print $4}' | grep -Eq "(^|:)$port$"; then
    die "Port $port is already in use; no existing service will be interrupted."
  fi
done
NGINX_DUMP="$(nginx -T 2>/dev/null)" || die "Could not read the active Nginx configuration."
# Ignore comments and unrelated references (for example documentation or proxy
# snippets). Stop only when an active server_name directive already claims the
# apex, www host, or a wildcard that would overlap either hostname.
ACTIVE_IR_SERVER_NAMES="$(awk '
  /^# configuration file / { source = $0; next }
  {
    original = $0
    line = $0
    sub(/[[:space:]]*#.*/, "", line)
    if (line !~ /^[[:space:]]*server_name[[:space:]]/) next
    sub(/^[[:space:]]*server_name[[:space:]]*/, "", line)
    n = split(line, names, /[[:space:],;]+/)
    for (i = 1; i <= n; i++) {
      name = names[i]
      if (name == "sentinelweb.ir" || name == "www.sentinelweb.ir" ||
          name == ".sentinelweb.ir" || name == "*.sentinelweb.ir" ||
          (name ~ /^~/ && name ~ /sentinelweb/ && name ~ /ir/)) {
        print source ": " original
        break
      }
    }
  }
' <<<"$NGINX_DUMP")"
if [[ -n "$ACTIVE_IR_SERVER_NAMES" ]]; then
  printf '%s\n' "$ACTIVE_IR_SERVER_NAMES"
  die "An active Nginx server_name already claims sentinelweb.ir or www.sentinelweb.ir; refusing a duplicate vhost."
fi
FREE_MB=$(df -Pm /var/www | awk 'NR==2 {print $4}')
STAGE_MB=$(du -sm "$STAGE" | awk '{print $1}')
SHARED_MB=$(du -sm "$OLD_ROOT/shared" | awk '{print $1}')
NEEDED_MB=$((STAGE_MB + SHARED_MB + 1200))
(( FREE_MB >= NEEDED_MB )) || die "Insufficient free disk: ${FREE_MB} MB free, approximately ${NEEDED_MB} MB needed."

say "Preflight OK: .xyz remains active; $SHA is the tested release; ${FREE_MB} MB disk free."

# ---------------------------------------------------------------------------
# 2. Encrypted backup of the current live .xyz state
# ---------------------------------------------------------------------------
say "2/8 — Encrypted pre-launch backup of the existing .xyz site"
mkdir -p "$BACKUP_DIR"

# The server intentionally holds only the backup recipient's PUBLIC key. Its
# PRIVATE decryption key stays off-server. Consequently `gpg --list-packets`
# recognizes the OpenPGP packet structure but exits 2 after reporting
# "No secret key". That is expected and must not be mistaken for a bad archive.
# We check that the configured recipient's public key is installed, that the
# packet stream contains a public-key-encrypted session key + encrypted-data
# packet, and that the packet key ID belongs to that recipient. This is a
# structural check, NOT a decrypt/restore test; a restore test must be done
# separately on a trusted machine holding the private recovery key.
validate_encrypted_backup() {
  local file="$1" report rc ids matched=0 id
  [[ -s "$file" ]] || { say "Backup file is missing or empty: $file"; return 1; }

  ids="$(gpg --homedir "$BACKUP_GNUPGHOME" --batch \
    --with-colons --with-subkey-fingerprint --list-keys "$BACKUP_RECIPIENT" 2>/dev/null \
    | awk -F: '($1 == "pub" || $1 == "sub") && length($5) == 16 { print toupper($5) }')"
  [[ -n "$ids" ]] || { say "Configured backup recipient public key is unavailable: $BACKUP_RECIPIENT"; return 1; }

  report="$(mktemp /tmp/sw-ir-gpg-packets.XXXXXX)"
  if gpg --homedir "$BACKUP_GNUPGHOME" --batch --no-tty --list-packets "$file" >"$report" 2>&1; then
    rc=0
  else
    rc=$?
  fi

  if ! grep -Fq ':pubkey enc packet:' "$report" || \
     ! grep -Eq ':(aead encrypted|encrypted data) packet:' "$report"; then
    say "GPG did not recognize the expected encrypted OpenPGP packet sequence in $file."
    sed -n '1,18p' "$report"
    rm -f "$report"
    return 1
  fi

  while IFS= read -r id; do
    [[ -n "$id" ]] || continue
    if grep -Eiq "keyid[[:space:]]+$id([[:space:]]|$)" "$report"; then
      matched=1
      break
    fi
  done <<< "$ids"
  if [[ "$matched" != 1 ]]; then
    say "The encrypted backup packet does not identify the configured recipient key."
    sed -n '1,18p' "$report"
    rm -f "$report"
    return 1
  fi

  if [[ "$rc" == 0 ]]; then
    say "GPG packet structure and configured recipient recognized."
  elif [[ "$rc" == 2 ]] && grep -Fq 'No secret key' "$report"; then
    say "GPG packet structure and recipient recognized; no secret key on this server is expected."
    say "This is not a decryption/restore test. Keep the private recovery key off-server and test recovery on its trusted device."
  else
    say "Unexpected GPG packet diagnostic (exit $rc) for $file."
    sed -n '1,24p' "$report"
    rm -f "$report"
    return 1
  fi
  rm -f "$report"
  return 0
}

# Avoid producing another ~77 MB archive on every retry. Reuse the recent
# archive produced by the known backup helper after a structural/recipient check.
BACKUP_FILE=""
RECENT_BACKUP="$(find "$BACKUP_DIR" -maxdepth 1 -type f -name 'sw-de-*.tar.gz.gpg' -mmin -360 -printf '%T@ %p\n' 2>/dev/null | sort -nr | head -1 | cut -d' ' -f2-)"
if [[ -n "$RECENT_BACKUP" ]] && validate_encrypted_backup "$RECENT_BACKUP"; then
  BACKUP_FILE="$RECENT_BACKUP"
  say "Reusing recent encrypted backup: $BACKUP_FILE"
else
  BACKUP_OUTPUT="$(/usr/local/sbin/sw-de-backup.sh 2>&1)" || die "The existing encrypted backup command failed: $BACKUP_OUTPUT"
  printf '%s\n' "$BACKUP_OUTPUT"
  BACKUP_FILE="$(printf '%s\n' "$BACKUP_OUTPUT" | awk '/^ok / {print $2}' | tail -1)"
  [[ -n "$BACKUP_FILE" && -s "$BACKUP_FILE" ]] || die "Backup script returned success but its encrypted archive was not found."
  validate_encrypted_backup "$BACKUP_FILE" || die "The new encrypted backup did not pass the OpenPGP packet/recipient check."
  say "New encrypted backup accepted: $BACKUP_FILE"
fi

# ---------------------------------------------------------------------------
# 3. No origin certificate issuance: use the existing ParsPack HTTPS edge,
#    and temporarily allow HTTP origin pulls only from ParsPack CDN addresses.
# ---------------------------------------------------------------------------
say "3/8 — Configure the existing ParsPack WCDN edge; no Certbot or ACME"
echo "IMPORTANT SECURITY MODE: visitor -> ParsPack edge is HTTPS; ParsPack -> this VPS is HTTP."
echo "The origin hop is not encrypted. The Nginx vhost will allow only ParsPack's published CDN IP ranges."
echo "This is temporary until Cloudflare Origin CA (or another validated origin TLS certificate) is installed."
read -r -p "Type HTTP-ORIGIN-TEMPORARY to acknowledge and continue: " HTTP_ORIGIN_ACK
[[ "$HTTP_ORIGIN_ACK" == "HTTP-ORIGIN-TEMPORARY" ]] || die "Temporary HTTP origin was not acknowledged; no .ir deployment changes were made."

mkdir -p /etc/nginx/snippets
PARS_IPS_FILE="$(mktemp /tmp/sw-parspack-cdn-ips.XXXXXX)"
PARS_ACL_FILE="$(mktemp /tmp/sw-parspack-cdn-acl.XXXXXX)"
PARS_SNAPSHOT_FILE="$(mktemp /tmp/sw-parspack-cdn-snapshot.XXXXXX)"
trap 'rm -f "${PARS_IPS_FILE:-}" "${PARS_ACL_FILE:-}" "${PARS_SNAPSHOT_FILE:-}"; cleanup' EXIT

# Parse the feed as bytes, not UTF-8 text. The official URL has occasionally
# returned non-UTF-8 response bytes to this VPS even though its published CIDR
# records are ASCII. Ignore comments before decoding, then strictly validate
# every non-empty record. Never install an HTML/error page as an Nginx ACL.
parse_parspack_ip_file() {
  python3 - "$1" "$2" <<'PY_ACL'
import ipaddress
import sys
from pathlib import Path
src, dst = map(Path, sys.argv[1:])
data = src.read_bytes()
if not data or len(data) > 65536:
    raise SystemExit(f"Unexpected ParsPack feed size: {len(data)} bytes")
networks = []
for number, raw in enumerate(data.splitlines(), 1):
    if number == 1:
        raw = raw.removeprefix(b"\xef\xbb\xbf")
    raw = raw.split(b"#", 1)[0].strip()
    if not raw:
        continue
    try:
        value = raw.decode("ascii")
    except UnicodeDecodeError:
        raise SystemExit(f"Non-ASCII CIDR record at line {number}; refusing this response (hex={raw[:24].hex()}).")
    try:
        network = ipaddress.ip_network(value, strict=False)
    except ValueError as exc:
        raise SystemExit(f"Invalid CIDR record at line {number}: {value!r}: {exc}")
    if network not in networks:
        networks.append(network)
if not 10 <= len(networks) <= 250:
    raise SystemExit(f"Unexpected ParsPack CDN range count: {len(networks)}; refusing an incomplete ACL.")
lines = [
    "# Generated from the official ParsPack CDN IP feed; daily refresh is validated before replacement.",
    "allow 127.0.0.1;",
    "allow ::1;",
]
lines.extend(f"allow {network};" for network in networks)
lines.append("deny all;")
dst.write_text("\n".join(lines) + "\n", encoding="ascii")
print(f"Validated {len(networks)} ParsPack CDN network ranges.")
PY_ACL
}

# Try the live provider feed first. curl follows HTTPS redirects and decompresses
# supported encodings; parsing remains strict. If the provider's edge returns a
# malformed/encoded interstitial, use the exact official list retrieved on
# 2026-12-25 (50 CIDRs, source: https://parspack.com/cdnips.txt) as a bootstrap.
FETCH_META="$(curl --noproxy '*' --silent --show-error --fail --location --compressed \
  --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --connect-timeout 10 --max-time 30 -H 'Accept: text/plain' \
  -o "$PARS_IPS_FILE" -w '%{http_code}|%{content_type}' \
  "$PARS_CDN_IP_URL" 2>/dev/null || true)"
if [[ "$FETCH_META" == 200\|* ]] && parse_parspack_ip_file "$PARS_IPS_FILE" "$PARS_ACL_FILE"; then
  say "Using the current ParsPack CDN IP feed ($FETCH_META)."
else
  say "Live ParsPack feed was not valid CIDR text (response metadata: ${FETCH_META:-unavailable})."
  say "Bootstrapping from the official published CIDR snapshot retrieved on 2026-12-25."
  cat > "$PARS_SNAPSHOT_FILE" <<'PARS_IPS'
185.208.173.0/24
194.26.195.0/24
185.239.1.0/24
31.214.248.208/28
94.182.153.64/28
45.139.11.240/28
45.139.11.144/28
77.237.66.128/28
79.175.148.128/28
5.160.143.64/28
130.185.79.128/28
2.144.23.191/32
89.36.162.32/28
87.236.161.96/28
207.148.69.96/28
167.179.93.112/28
158.247.223.48/28
139.84.177.16/28
65.20.72.128/28
95.179.164.96/28
195.181.174.64/28
195.88.208.176/28
89.187.169.48/28
45.32.154.64/28
95.179.140.112/28
95.179.220.128/28
84.17.42.224/28
45.76.132.16/28
64.176.64.80/28
65.20.113.240/28
208.85.22.32/28
213.183.48.16/28
144.202.78.96/28
144.202.114.128/28
155.138.162.96/28
144.202.58.96/28
45.32.131.160/28
45.77.211.208/28
45.77.223.80/28
158.51.122.240/28
217.197.97.48/28
64.176.15.176/28
216.238.117.0/28
139.84.236.0/28
89.187.169.11/32
89.187.169.12/32
89.187.169.13/32
84.17.42.173/32
84.17.42.174/32
84.17.42.175/32
PARS_IPS
  parse_parspack_ip_file "$PARS_SNAPSHOT_FILE" "$PARS_ACL_FILE" \
    || die "Both the live ParsPack feed and the checked 2026-12-25 snapshot failed CIDR validation."
fi
install -o root -g root -m 0644 "$PARS_ACL_FILE" "$PARS_CDN_ACL"
PARS_CDN_ACL_INSTALLED=1
rm -f "$PARS_IPS_FILE" "$PARS_ACL_FILE" "$PARS_SNAPSHOT_FILE"

# Install a safe updater: validate a complete new list first, then atomically
# replace the ACL. On any failure the last-known-good file remains in place.
cat > "$PARS_CDN_UPDATE" <<'UPDATER'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 022
URL="https://parspack.com/cdnips.txt"
DEST="/etc/nginx/snippets/sentinelweb-parspack-origin-allow.conf"
TMP_IPS="$(mktemp /tmp/sw-parspack-ips.XXXXXX)"
TMP_ACL="$(mktemp /tmp/sw-parspack-acl.XXXXXX)"
OLD="$(mktemp /tmp/sw-parspack-old.XXXXXX)"
HAD_OLD=0
cleanup() { rm -f "$TMP_IPS" "$TMP_ACL" "$OLD"; }
trap cleanup EXIT
curl --noproxy '*' --fail --silent --show-error --location --compressed \
  --proto '=https' --proto-redir '=https' --tlsv1.2 \
  --connect-timeout 10 --max-time 30 -H 'Accept: text/plain' "$URL" -o "$TMP_IPS"
python3 - "$TMP_IPS" "$TMP_ACL" <<'PY'
import ipaddress, sys
from pathlib import Path
src, dst = map(Path, sys.argv[1:])
data = src.read_bytes()
if not data or len(data) > 65536:
    raise SystemExit(f"Unexpected feed size: {len(data)} bytes")
nets=[]
for number, raw in enumerate(data.splitlines(), 1):
    if number == 1:
        raw = raw.removeprefix(b"\xef\xbb\xbf")
    raw = raw.split(b"#", 1)[0].strip()
    if not raw:
        continue
    try:
        value = raw.decode("ascii")
    except UnicodeDecodeError:
        raise SystemExit(f"Non-ASCII CIDR record at line {number}; refusing feed.")
    net=ipaddress.ip_network(value, strict=False)
    if net not in nets: nets.append(net)
if not 10 <= len(nets) <= 250:
    raise SystemExit(f"Unexpected CIDR count: {len(nets)}")
lines=["# Generated from the official ParsPack CDN IP feed", "allow 127.0.0.1;", "allow ::1;"]
lines.extend(f"allow {n};" for n in nets)
lines.append("deny all;")
dst.write_text("\n".join(lines)+"\n", encoding="ascii")
print(f"Validated {len(nets)} ParsPack CDN ranges.")
PY
if [[ -f "$DEST" ]]; then cp -a "$DEST" "$OLD"; HAD_OLD=1; fi
install -o root -g root -m 0644 "$TMP_ACL" "$DEST.new"
mv -f "$DEST.new" "$DEST"
if nginx -t && systemctl reload nginx; then
  echo "ParsPack origin ACL refreshed successfully."
else
  if [[ "$HAD_OLD" == 1 ]]; then cp -a "$OLD" "$DEST"; else rm -f "$DEST"; fi
  nginx -t && systemctl reload nginx || true
  echo "ACL refresh failed; restored the last-known-good configuration." >&2
  exit 1
fi
UPDATER
chmod 0755 "$PARS_CDN_UPDATE"

cat > "/etc/systemd/system/$PARS_CDN_SERVICE" <<UNIT
[Unit]
Description=Refresh SentinelWeb ParsPack CDN origin allow-list
After=network-online.target nginx.service
Wants=network-online.target

[Service]
Type=oneshot
ExecStart=$PARS_CDN_UPDATE
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=true
ReadWritePaths=/etc/nginx/snippets /var/log/nginx
UNIT
cat > "/etc/systemd/system/$PARS_CDN_TIMER" <<UNIT
[Unit]
Description=Daily refresh of ParsPack CDN origin allow-list

[Timer]
OnCalendar=*-*-* 04:23:00
RandomizedDelaySec=20m
Persistent=true
Unit=$PARS_CDN_SERVICE

[Install]
WantedBy=timers.target
UNIT
systemctl daemon-reload
say "ParsPack CDN origin allow-list installed. Only listed CDN ranges and localhost can reach the .ir origin vhost."
say "Origin TLS/ACME is intentionally not configured in this transitional mode; keep WCDN edge HTTPS enabled."

# ---------------------------------------------------------------------------
# 4. Prepare a separate .ir app root and environment, preserving shared data
#    and uploaded files. The old .xyz root remains unchanged.
# ---------------------------------------------------------------------------
say "4/8 — Prepare the isolated .ir release and configuration"
cp -a "$STAGE/." "$IR_ROOT/"
mkdir -p "$IR_ROOT/shared"
# Copy persistent shared assets from .xyz but never copy its environment or SQLite data.
python3 - "$OLD_ROOT/shared" "$IR_ROOT/shared" <<'PY'
from pathlib import Path
import shutil, sys
src, dst = map(Path, sys.argv[1:])
for item in src.iterdir():
    if item.name in {".env", "data"}:
        continue
    target = dst / item.name
    if item.is_dir() and not item.is_symlink():
        shutil.copytree(item, target, dirs_exist_ok=True, symlinks=True)
    elif item.is_symlink():
        if target.exists() or target.is_symlink():
            target.unlink()
        target.symlink_to(item.readlink())
    else:
        shutil.copy2(item, target, follow_symlinks=False)
PY

python3 - "$OLD_ROOT/shared/.env" "$IR_ROOT/shared/.env" <<'PY'
from pathlib import Path
import secrets, re, sys
src, dst = map(Path, sys.argv[1:])
updates = {
    "SECRET_KEY": secrets.token_urlsafe(48),
    "ADMIN_SECRET_KEY": secrets.token_urlsafe(48),
    "SITE_PROFILE": "ir",
    "BASE_URL": "https://sentinelweb.ir",
    "PLATFORM_DOMAIN": "sentinelweb.ir",
    "DATABASE_URL": "postgresql+psycopg2:///sentinelweb_ir",
    "ADMIN_URL_PREFIX": "/admin",
    "ADMIN_BASE_URL": "https://sentinelweb.ir/admin",
    "BIND_ADDRESS": "127.0.0.1:5100",
    "ADMIN_BIND_ADDRESS": "127.0.0.1:5101",
    "SESSION_COOKIE_DOMAIN": "",
    "ADMIN_COOKIE_DOMAIN": "",
}
seen = set()
out = []
for line in src.read_text().splitlines():
    m = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)=(.*)$", line)
    if not m:
        out.append(line.replace("sentinelweb.xyz", "sentinelweb.ir"))
        continue
    key, value = m.groups()
    if key in updates:
        if key not in seen:
            out.append(f"{key}={updates[key]}")
            seen.add(key)
        continue
    out.append(line.replace("sentinelweb.xyz", "sentinelweb.ir"))
for key, value in updates.items():
    if key not in seen:
        out.append(f"{key}={value}")
dst.write_text("\n".join(out) + "\n")
dst.chmod(0o600)
PY

ln -sfn "releases/$SHA" "$IR_ROOT/current"
chown -R "$APP_USER:$APP_GROUP" "$IR_ROOT"
mkdir -p "$IR_ROOT/shared/data"
chown -R "$APP_USER:$APP_GROUP" "$IR_ROOT/shared"
chmod 700 "$IR_ROOT/shared"
chmod 600 "$IR_ROOT/shared/.env"
[[ -x "$IR_ROOT/current/run.sh" && -x "$IR_ROOT/current/run_admin.sh" ]] || die "Promoted release entrypoints are not executable."

# Install release-matched deployment helpers for future .ir updates. The .xyz
# deploy.conf and old helper commands remain untouched.
tar -xOzf "$IR_ROOT/staging-in/sw-$SHA.tar.gz" deploy/server/build-release.sh > /usr/local/bin/sw-build-release-ir.sh
tar -xOzf "$IR_ROOT/staging-in/sw-$SHA.tar.gz" deploy/server/sw-deploy.sh > /usr/local/sbin/sw-deploy-ir-core.sh
tar -xOzf "$IR_ROOT/staging-in/sw-$SHA.tar.gz" deploy/server/sw-fetch-source.sh > /usr/local/sbin/sw-fetch-source-ir-core.sh
chmod 755 /usr/local/bin/sw-build-release-ir.sh /usr/local/sbin/sw-deploy-ir-core.sh /usr/local/sbin/sw-fetch-source-ir-core.sh
bash -n /usr/local/bin/sw-build-release-ir.sh /usr/local/sbin/sw-deploy-ir-core.sh /usr/local/sbin/sw-fetch-source-ir-core.sh
cat > /etc/sentinelweb/deploy-ir.conf <<'CONF'
APP_DIR=/var/www/sentinelweb-ir-app
APP_USER=swapp
SITE_HOST=sentinelweb.ir
BUILD_CMD="A=/var/www/sentinelweb-ir-app /usr/local/bin/sw-build-release-ir.sh %SHA%"
BACKUP_CMD="/usr/local/sbin/sw-de-backup-all.sh"
SERVICES="sentinelweb-ir-web sentinelweb-ir-admin"
WEB_PORT=5100
ADMIN_PORT=5101
CHECK_PATHS="/ /auth/login /auth/register /services /robots.txt /llms.txt /en/ /ar/"
ADMIN_LOGIN_PATH=/admin/login
DB=postgres:sentinelweb_ir
MIN_FREE_MB=1500
BUILD_TIMEOUT_MIN=40
CONF
cat > /usr/local/sbin/sw-deploy-ir <<'WRAPPER'
#!/usr/bin/env bash
set -euo pipefail
export SW_DEPLOY_CONF=/etc/sentinelweb/deploy-ir.conf
exec /usr/local/sbin/sw-deploy-ir-core.sh "$@"
WRAPPER
cat > /usr/local/sbin/sw-fetch-source-ir <<'WRAPPER'
#!/usr/bin/env bash
set -euo pipefail
export APP_DIR=/var/www/sentinelweb-ir-app
export APP_USER=swapp
exec /usr/local/sbin/sw-fetch-source-ir-core.sh "$@"
WRAPPER
chmod 755 /usr/local/sbin/sw-deploy-ir /usr/local/sbin/sw-fetch-source-ir

# ---------------------------------------------------------------------------
# 5. Clone production data to a new isolated database and test migration first
# ---------------------------------------------------------------------------
say "5/8 — Clone .xyz PostgreSQL data; validate migrations on a disposable copy"
TMP="$(mktemp -d /var/tmp/sentinelweb-ir-launch.XXXXXX)"
chown "$APP_USER:$APP_GROUP" "$TMP"
chmod 700 "$TMP"
run_as_app pg_dump -Fc -d "$SOURCE_DB" > "$TMP/$SOURCE_DB.dump"
chown "$APP_USER:$APP_GROUP" "$TMP/$SOURCE_DB.dump"
chmod 600 "$TMP/$SOURCE_DB.dump"
[[ -s "$TMP/$SOURCE_DB.dump" ]] || die "PostgreSQL dump of $SOURCE_DB is empty."
pg_restore -l "$TMP/$SOURCE_DB.dump" >/dev/null || die "PostgreSQL dump failed its archive-list integrity check."

# Preserve an independently encrypted database snapshot, in addition to the full server backup.
gpg --homedir "$BACKUP_GNUPGHOME" --batch --yes --trust-model always \
  --recipient "$BACKUP_RECIPIENT" --encrypt \
  --output "$BACKUP_DIR/${SOURCE_DB}-before-ir-$STAMP.dump.gpg" "$TMP/$SOURCE_DB.dump"
chmod 600 "$BACKUP_DIR/${SOURCE_DB}-before-ir-$STAMP.dump.gpg"

TEST_DB="sw_ir_migtest_$$"
runuser -u postgres -- createdb --owner="$APP_USER" --encoding=UTF8 --template=template0 --locale=C.UTF-8 "$TEST_DB"
run_as_app pg_restore --no-owner --exit-on-error -d "$TEST_DB" "$TMP/$SOURCE_DB.dump"
run_migration() {
  local db="$1"
  runuser -u "$APP_USER" -- bash -c '
    set -euo pipefail
    release="$1"; env_file="$2"; db_url="$3"
    cd "$release"
    set -a
    . "$env_file"
    set +a
    export FLASK_APP=app:create_app FLASK_ENV=production FX_AUTO_REFRESH=0 DATABASE_URL="$db_url"
    .venv/bin/python scripts/init_native.py
  ' _ "$IR_ROOT/releases/$SHA" "$IR_ROOT/shared/.env" "postgresql+psycopg2:///$db"
}
if ! run_migration "$TEST_DB"; then
  runuser -u postgres -- dropdb --if-exists "$TEST_DB" || true
  die "Migration test failed on the disposable clone. The live .xyz DB was not modified."
fi
TEST_HEAD="$(run_as_app psql -XqAt -v ON_ERROR_STOP=1 -d "$TEST_DB" -c 'select version_num from public.alembic_version limit 1' | head -1)"
[[ -n "$TEST_HEAD" ]] || { runuser -u postgres -- dropdb --if-exists "$TEST_DB"; die "Migration test did not create an Alembic version."; }
runuser -u postgres -- dropdb "$TEST_DB"
TEST_DB=""
say "Migration test passed on a clone; Alembic head: $TEST_HEAD."

# Create the isolated production DB only after the migration test has passed.
runuser -u postgres -- createdb --owner="$APP_USER" --encoding=UTF8 --template=template0 --locale=C.UTF-8 "$IR_DB"
run_as_app pg_restore --no-owner --exit-on-error -d "$IR_DB" "$TMP/$SOURCE_DB.dump"
run_migration "$IR_DB"
IR_HEAD="$(run_as_app psql -XqAt -v ON_ERROR_STOP=1 -d "$IR_DB" -c 'select version_num from public.alembic_version limit 1' | head -1)"
[[ -n "$IR_HEAD" ]] || die "Production .ir database has no Alembic version after migration."
say "New isolated DB $IR_DB is migrated. Alembic head: $IR_HEAD. Existing DB $SOURCE_DB is untouched."

# ---------------------------------------------------------------------------
# 6. Install independent systemd services on loopback-only ports
# ---------------------------------------------------------------------------
say "6/8 — Install and start the separate .ir services"
cat > "/etc/systemd/system/$WEB_SERVICE.service" <<UNIT
[Unit]
Description=SentinelWeb .ir public application
After=network.target postgresql.service

[Service]
Type=simple
User=$APP_USER
Group=$APP_GROUP
WorkingDirectory=$IR_ROOT/current
EnvironmentFile=$IR_ROOT/shared/.env
Environment=HOME=$IR_ROOT/shared
Environment=PYTHONDONTWRITEBYTECODE=1
ExecStart=$IR_ROOT/current/run.sh
Restart=on-failure
RestartSec=5
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=read-only
ReadWritePaths=$IR_ROOT/shared

[Install]
WantedBy=multi-user.target
UNIT

cat > "/etc/systemd/system/$ADMIN_SERVICE.service" <<UNIT
[Unit]
Description=SentinelWeb .ir admin panel
After=network.target postgresql.service $WEB_SERVICE.service

[Service]
Type=simple
User=$APP_USER
Group=$APP_GROUP
WorkingDirectory=$IR_ROOT/current
EnvironmentFile=$IR_ROOT/shared/.env
Environment=HOME=$IR_ROOT/shared
Environment=PYTHONDONTWRITEBYTECODE=1
ExecStart=$IR_ROOT/current/run_admin.sh
Restart=on-failure
RestartSec=5
UMask=0027
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=full
ProtectHome=read-only
ReadWritePaths=$IR_ROOT/shared

[Install]
WantedBy=multi-user.target
UNIT
systemctl daemon-reload
IR_SERVICES_STARTED=1
systemctl enable --now "$WEB_SERVICE.service"
systemctl enable --now "$ADMIN_SERVICE.service"

for i in $(seq 1 30); do
  if systemctl is-active --quiet "$WEB_SERVICE" && systemctl is-active --quiet "$ADMIN_SERVICE"; then break; fi
  sleep 2
done
systemctl is-active --quiet "$WEB_SERVICE" || die "The new .ir web service did not become active."
systemctl is-active --quiet "$ADMIN_SERVICE" || die "The new .ir admin service did not become active."

for port in "$WEB_PORT" "$ADMIN_PORT"; do
  BIND_LINE="$(ss -ltnH | awk -v p=":$port" '$4 ~ p"$" {print $4}' | head -1)"
  [[ "$BIND_LINE" == "127.0.0.1:$port" || "$BIND_LINE" == "[::1]:$port" ]] || die "Port $port is not bound exclusively to loopback (found: ${BIND_LINE:-none})."
done

for path in / /auth/login /auth/register /services /robots.txt /llms.txt /en/ /ar/; do
  code="$(curl -sS -o /dev/null --max-time 20 -w '%{http_code}' -H "Host: $SITE" -H 'X-Forwarded-Proto: https' "http://127.0.0.1:$WEB_PORT$path" || true)"
  [[ "$code" == 200 ]] || die "New .ir app direct health check failed: $path -> $code."
done
ADMIN_CODE="$(curl -sS -o /dev/null --max-time 20 -w '%{http_code}' -H "Host: $SITE" -H 'X-Forwarded-Proto: https' "http://127.0.0.1:$ADMIN_PORT/admin/login" || true)"
[[ "$ADMIN_CODE" == 200 ]] || die "New .ir admin direct health check failed: /admin/login -> $ADMIN_CODE."
say "New .ir web and admin apps are healthy on loopback ports $WEB_PORT/$ADMIN_PORT."

# ---------------------------------------------------------------------------
# 7. Install the .ir Nginx vhost and route only .ir traffic to the new app
# ---------------------------------------------------------------------------
say "7/8 — Install the .ir Nginx vhost; leave all .xyz configuration unchanged"
mkdir -p /etc/nginx/conf.d /etc/nginx/sites-available /etc/nginx/sites-enabled
cat > /etc/nginx/conf.d/sentinelweb-ir-admin-limit.conf <<'LIMIT'
limit_req_zone $binary_remote_addr zone=sentinelweb_ir_admin:10m rate=10r/m;
LIMIT

cat > "$FINAL_SITE" <<'NGINX'
server {
    listen 80;
    listen [::]:80;
    server_name sentinelweb.ir www.sentinelweb.ir;

    # Public HTTPS terminates at the ParsPack WCDN edge. The edge pulls this
    # origin over HTTP temporarily; restrict access to published CDN ranges.
    include /etc/nginx/snippets/sentinelweb-parspack-origin-allow.conf;
    server_tokens off;
    client_max_body_size 20M;

    location ~* ^/static/(?:css|js)/.*\.(?:css|js)$ {
        root /var/www/sentinelweb-ir-app/current/app;
        expires 1h;
        access_log off;
        add_header X-Content-Type-Options "nosniff" always;
    }

    location /static/ {
        alias /var/www/sentinelweb-ir-app/current/app/static/;
        expires 30d;
        access_log off;
        add_header X-Content-Type-Options "nosniff" always;
    }

    location = /admin { return 301 /admin/; }
    location ^~ /admin/ {
        limit_req zone=sentinelweb_ir_admin burst=20 nodelay;
        proxy_pass http://127.0.0.1:5101;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        # Browser-to-edge is HTTPS. Preserve public scheme for secure cookies
        # and URL generation, although the temporary edge-to-origin hop is HTTP.
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 60s;
        client_max_body_size 8M;
    }

    location ^~ /socket.io/ {
        proxy_pass http://127.0.0.1:5100;
        proxy_http_version 1.1;
        proxy_set_header Upgrade $http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 300s;
        proxy_buffering off;
    }

    location / {
        proxy_pass http://127.0.0.1:5100;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $remote_addr;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_buffering on;
    }
}
NGINX

# Reuse gzip settings where present. Do not reuse the old .xyz error-page alias,
# which points into the .xyz release tree. Mount To-Infinity only if its complete
# Nginx dependencies exist and its separate service is already listening.
python3 - "$FINAL_SITE" <<'PY_SNIPPETS'
from pathlib import Path
import subprocess, sys
p = Path(sys.argv[1])
s = p.read_text()
includes = []
if Path("/etc/nginx/snippets/sentinelweb-compress.conf").is_file():
    includes.append("/etc/nginx/snippets/sentinelweb-compress.conf")
mahdi_files = [
    Path("/etc/nginx/snippets/mahdi-to-infinity.conf"),
    Path("/etc/nginx/mahdi-proxy-headers.conf"),
    Path("/etc/nginx/mahdi-no-store.conf"),
]
try:
    listening = subprocess.check_output(["ss", "-ltnH"], text=True)
except Exception:
    listening = ""
try:
    nginx_dump = subprocess.check_output(["nginx", "-T"], stderr=subprocess.DEVNULL, text=True)
except Exception:
    nginx_dump = ""
if all(x.is_file() for x in mahdi_files) and "127.0.0.1:3100" in listening and "zone=mahdi_login" in nginx_dump:
    includes.append("/etc/nginx/snippets/mahdi-to-infinity.conf")
else:
    print("INFO: To-Infinity path was not attached; its full service/Nginx dependency set is not active.")
marker = "    client_max_body_size 20M;\n"
if includes and marker in s:
    s = s.replace(marker, marker + "\n".join(f"    include {x};" for x in includes) + "\n", 1)
p.write_text(s)
PY_SNIPPETS
ln -s "$FINAL_SITE" "$FINAL_LINK"
FINAL_NGINX_INSTALLED=1
if ! nginx -t; then
  rm -f "$FINAL_LINK" "$FINAL_SITE" /etc/nginx/conf.d/sentinelweb-ir-admin-limit.conf
  FINAL_NGINX_INSTALLED=0
  nginx -t && systemctl reload nginx || true
  die "Nginx rejected the final .ir vhost. The .xyz vhost was not changed."
fi
systemctl reload nginx

# Local HTTP checks bypass the public edge but still traverse the new Nginx vhost.
# The vhost allows loopback for these checks and sets X-Forwarded-Proto=https.
for path in / /auth/login /services /robots.txt /llms.txt /en/ /ar/ /admin/login; do
  code="$(curl --noproxy '*' --resolve "$SITE:80:127.0.0.1" -sS -o /dev/null --max-time 20 -w '%{http_code}' "http://$SITE$path" || true)"
  [[ "$code" == 200 ]] || die "Nginx origin health check failed: http://$SITE$path -> $code."
done
# Enable the daily allow-list refresh only after the active vhost includes it.
systemctl enable --now "$PARS_CDN_TIMER"
say "Local Nginx origin checks passed; the ParsPack ACL refresh timer is enabled."

# ---------------------------------------------------------------------------
# 8. Extend the existing daily encrypted backup to include both databases and
#    both shared directories, then report external DNS/CDN reachability.
# ---------------------------------------------------------------------------
say "8/8 — Extend scheduled encrypted backups to cover .xyz and .ir"
cat > /usr/local/sbin/sw-de-backup-all.sh <<'BACKUP_SCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077
D=/var/backups/sw-de
FPR=719A39189E91985E4EBD768544FC29313C1C7DCB
export GNUPGHOME=/root/.gnupg-backup
APP_USER=swapp
DBS=(sentinelweb sentinelweb_ir)
SHARES=(var/www/sentinelweb-app/shared var/www/sentinelweb-ir-app/shared)
mkdir -p "$D"
gpg --batch --list-keys "$FPR" >/dev/null 2>&1 || { echo "backup recipient key is missing" >&2; exit 1; }
T=$(mktemp -d); chmod 700 "$T"; trap 'rm -rf "$T"' EXIT
for db in "${DBS[@]}"; do
  runuser -u "$APP_USER" -- pg_dump -Fc -d "$db" > "$T/$db.pgdump"
  pg_restore -l "$T/$db.pgdump" >/dev/null
 done
PATHS=(etc)
[[ ! -d /home/sentinel ]] || PATHS+=(home/sentinel)
PATHS+=("${SHARES[@]}")
OUT="$D/sw-de-all-$(date +%F_%H%M%S%N).tar.gz.gpg"
tar --warning=no-file-changed \
  --exclude='var/www/sentinelweb-app/shared/data' \
  --exclude='var/www/sentinelweb-ir-app/shared/data' \
  -czf - -C / "${PATHS[@]}" -C "$T" sentinelweb.pgdump sentinelweb_ir.pgdump 2>/dev/null \
  | gpg --batch --yes --trust-model always -r "$FPR" -o "$OUT.part" -e
mv "$OUT.part" "$OUT"
find "$D" -name 'sw-de-*.tar.gz.gpg' -mtime +14 -delete
find "$D" -name '*.part' -mmin +120 -delete
echo "ok $OUT $(stat -c %s "$OUT")"
BACKUP_SCRIPT
chmod 700 /usr/local/sbin/sw-de-backup-all.sh
bash -n /usr/local/sbin/sw-de-backup-all.sh

# First run it directly. If it fails, retain the already-working old backup timer.
NEW_BACKUP_OUTPUT="$(/usr/local/sbin/sw-de-backup-all.sh 2>&1)" || {
  echo "WARNING: the expanded backup test failed; the existing backup timer was left unchanged."
  printf '%s\n' "$NEW_BACKUP_OUTPUT"
  echo "WARNING: the new .ir site is online, but scheduled backup expansion remains pending."
  BACKUP_ALL_READY=0
}
printf '%s\n' "$NEW_BACKUP_OUTPUT"
NEW_BACKUP_FILE="$(printf '%s\n' "$NEW_BACKUP_OUTPUT" | awk '/^ok / {print $2}' | tail -1)"
if [[ -n "$NEW_BACKUP_FILE" && -s "$NEW_BACKUP_FILE" ]]; then
  BACKUP_ALL_READY=1
else
  BACKUP_ALL_READY=0
  echo "WARNING: expanded backup file was not verified; the existing timer was left unchanged."
fi

# Override only the ExecStart of the existing scheduled backup service; timer timing is preserved.
if [[ "${BACKUP_ALL_READY:-0}" == 1 ]]; then
  mkdir -p /etc/systemd/system/sw-de-backup.service.d
  cat > /etc/systemd/system/sw-de-backup.service.d/20-sentinelweb-ir.conf <<'OVERRIDE'
[Service]
ExecStart=
ExecStart=/usr/local/sbin/sw-de-backup-all.sh
OVERRIDE
  systemctl daemon-reload
  if systemctl start sw-de-backup.service && systemctl is-active --quiet sw-de-backup.timer; then
    say "Existing daily backup timer now runs the expanded .xyz + .ir encrypted backup."
  else
    rm -f /etc/systemd/system/sw-de-backup.service.d/20-sentinelweb-ir.conf
    systemctl daemon-reload
    echo "WARNING: could not update the scheduled backup service; removed the override and retained the original backup behavior."
  fi
else
  echo "WARNING: keeping the pre-existing backup timer unchanged; add .ir backup coverage before relying on daily .ir backups."
fi

say "Final origin-local health checks passed."
echo
printf 'Release:        %s\n' "$SHA"
printf 'Profile:        SITE_PROFILE=ir\n'
printf 'Canonical URL:  https://%s/\n' "$SITE"
printf 'Web service:    %s (127.0.0.1:%s)\n' "$WEB_SERVICE" "$WEB_PORT"
printf 'Admin service:  %s (127.0.0.1:%s)\n' "$ADMIN_SERVICE" "$ADMIN_PORT"
printf 'Database:       %s (cloned from %s; migrated to %s)\n' "$IR_DB" "$SOURCE_DB" "$IR_HEAD"
printf 'Visitor HTTPS:  Existing ParsPack WCDN edge certificate (must remain enabled)\n'
printf 'Origin link:    HTTP, restricted to ParsPack CDN IP ranges; temporary until Cloudflare Origin CA + Full (strict)\n' 
if [[ "${BACKUP_ALL_READY:-0}" == 1 ]]; then printf 'Daily backup:   expanded .xyz + .ir backup configured/tested\n'; else printf 'Daily backup:   existing .xyz backup retained; .ir coverage pending\n'; fi
printf 'Previous site:  https://sentinelweb.xyz/ (left running and unchanged)\n'
printf 'Log:            %s\n' "$LOG"

echo
echo "Checking public DNS/CDN path from the VPS (informational only; NAT hairpin restrictions can affect this test)..."
PUBLIC_OK=1
for host in "$SITE" "$WWW"; do
  status="$(curl -4sS -o /dev/null --connect-timeout 8 --max-time 25 -w '%{http_code}' "https://$host/" || true)"
  status="${status:-000}"
  printf '  https://%-24s HTTP %s\n' "$host/" "$status"
  [[ "$status" =~ ^(2|3)[0-9][0-9]$ ]] || PUBLIC_OK=0
done

echo
if [[ "$PUBLIC_OK" == 1 ]]; then
  echo "LAUNCH-ONLINE-TEMPORARY-EDGE-HTTPS $SHA"
  echo "Both public .ir hostnames responded successfully through the existing ParsPack edge. Origin transport is HTTP and must be upgraded to validated HTTPS after Cloudflare migration."
else
  echo "LAUNCH-ORIGIN-OK $SHA"
  echo "The .ir origin is healthy, but public DNS/WCDN routing still needs attention. Origin transport remains temporary HTTP behind the ParsPack IP allow-list."
fi
