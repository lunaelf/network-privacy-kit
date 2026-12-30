#!/bin/bash
set -euo pipefail

# Always-on macOS pf guard ("com.local.claude-guard") that blocks direct
# (non-tunnel) outbound IPv4 and IPv6 traffic to Claude / Anthropic endpoints
# on all physical interfaces (en*, bridge*, etc.) 24/7 — including during
# boot, sleep/wake, Wi-Fi switches, Shadowrocket restarts, or when VPN is off.
#
# Traffic traversing loopback (lo0) or VPN tunnels (utun*) passes untouched so
# Shadowrocket (FakeIP or real-IP TUN) and Tailscale continue working normally.

export PATH="/usr/sbin:/sbin:/usr/bin:/bin"

PF_CONF="/etc/pf.conf"
PF_LOCK_DIR="/var/run/com.local.pf-conf.lock"
PF_ANCHOR="com.local.claude-guard"
PF_ANCHOR_FILE="/etc/pf.anchors/${PF_ANCHOR}"
IPV6_ANCHOR="com.local.ipv6-guard"
IPV6_ANCHOR_FILE="/etc/pf.anchors/${IPV6_ANCHOR}"
PF_TABLE_NAME="claude_blocked"
PF_TABLE_FILE="/etc/pf.anchors/${PF_ANCHOR}.table"
PF_DYNAMIC_CACHE="/etc/pf.anchors/${PF_ANCHOR}.dynamic"
PAUSE_FILE="/var/db/claude-guard.paused"
STAMP_FILE="/var/db/claude-guard.last-refresh"
LOG_FILE="/var/log/claude-pf-guard.log"
REFRESH_MIN_AGE_SEC=3600

# Static Anthropic PBC official allocations (AS399358) — always blocked on
# non-tunnel interfaces even offline or at boot before DNS is reachable.
STATIC_ENTRIES=(
  "160.79.104.0/21"
  "153.61.208.0/20"
  "38.46.212.0/24"
  "38.84.152.0/24"
  "209.249.57.0/24"
  "2607:6bc0::/32"
)

# Seeded IPs for non-AS399358 Claude endpoints (downloads.claude.ai,
# anthropic.auth0.com) used before the first successful DoH refresh.
SEED_DYNAMIC_ENTRIES=(
  "35.190.46.17"
  "2600:1901:0:b25e::"
  "104.18.37.18"
  "172.64.150.238"
  "2606:4700:4407::ac40:96ee"
  "2a06:98c1:310b::6812:2512"
)

# Domains periodically resolved via encrypted DoH (1.1.1.1 / 8.8.8.8) so any
# new Anthropic/Claude edge IPs outside AS399358 are picked up automatically.
CLAUDE_DOMAINS=(
  "claude.ai"
  "api.anthropic.com"
  "anthropic.com"
  "claude.com"
  "console.anthropic.com"
  "platform.claude.com"
  "code.claude.com"
  "claudeusercontent.com"
  "claudestudio.com"
  "mcp-proxy.anthropic.com"
  "downloads.claude.ai"
  "anthropic.auth0.com"
)

ACTION="sync"
DRY_RUN=0
FORCE_REFRESH=0

for arg in "$@"; do
  case "$arg" in
    sync|on|off|status|test)
      ACTION="$arg"
      ;;
    --dry-run)
      DRY_RUN=1
      ;;
    --force-refresh|--refresh)
      FORCE_REFRESH=1
      ;;
    -h|--help)
      cat <<'USAGE'
Usage: claude-pf-guard.sh [sync|on|off|status|test] [--dry-run] [--force-refresh]

Commands:
  sync             Ensure pf is enabled, anchor/table loaded, and refresh DNS if stale (default)
  on               Unpause guard, force DNS refresh, load pf rules, and kill stale direct states
  off              Temporarily pause guard and flush com.local.claude-guard anchor
  status           Show pf status, anchor rules/counters, and <claude_blocked> table entries
  test             Verify direct en* egress to Anthropic is blocked while VPN access works

Options:
  --dry-run        Print planned actions without changing pf or files
  --force-refresh  Force DoH resolution refresh regardless of cache age
USAGE
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

log() {
  echo "$(/bin/date '+%Y-%m-%d %H:%M:%S') [claude-pf-guard] $*"
  if [[ "$DRY_RUN" -eq 0 && -w "$LOG_FILE" ]]; then
    local lines
    lines="$(/usr/bin/wc -l < "$LOG_FILE" 2>/dev/null || echo 0)"
    if (( lines > 500 )); then
      local tmp="${LOG_FILE}.tmp.$$"
      /usr/bin/tail -n 200 "$LOG_FILE" > "$tmp" && /bin/mv -f "$tmp" "$LOG_FILE" || true
    fi
  fi
}

require_root() {
  if [[ "$EUID" -ne 0 ]]; then
    echo "Please run with sudo: sudo $0 $*" >&2
    exit 1
  fi
}

# Reject private, loopback, link-local, CGNAT (Tailscale), FakeIP (198.18/15),
# multicast, and malformed addresses so dynamic DNS can never poison the table.
is_safe_public_ip() {
  local ip="$1"
  if [[ "$ip" =~ ^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$ ]]; then
    local a="${BASH_REMATCH[1]}"
    local b="${BASH_REMATCH[2]}"
    local c="${BASH_REMATCH[3]}"
    local d="${BASH_REMATCH[4]}"
    (( a <= 255 && b <= 255 && c <= 255 && d <= 255 )) || return 1
    (( a == 0 || a == 10 || a == 127 || a >= 224 )) && return 1
    (( a == 100 && b >= 64 && b <= 127 )) && return 1
    (( a == 169 && b == 254 )) && return 1
    (( a == 172 && b >= 16 && b <= 31 )) && return 1
    (( a == 192 && b == 168 )) && return 1
    (( a == 198 && (b == 18 || b == 19) )) && return 1
    return 0
  fi

  if [[ "$ip" == *:* ]] && [[ "$ip" =~ ^[0-9a-fA-F:]+$ ]]; then
    local lower
    lower="$(printf '%s' "$ip" | /usr/bin/tr '[:upper:]' '[:lower:]')"
    case "$lower" in
      ::|::1|fe[89ab]*|fc*|fd*|ff*|::ffff:*)
        return 1
        ;;
      [23]*)
        return 0
        ;;
      *)
        return 1
        ;;
    esac
  fi

  return 1
}

# Check if an IPv4/IPv6 address is already covered by our main static CIDRs
# (purely to keep the dynamic cache clean; static CIDRs always stay in table).
is_in_primary_static_cidr() {
  local ip="$1"
  case "$ip" in
    160.79.10[4-9].*|160.79.11[01].*)
      return 0
      ;;
    2607:6bc0:*|2607:6bc0::*)
      return 0
      ;;
  esac
  return 1
}

build_utun_allow_list() {
  local base_max=31
  local extra_utuns=()
  local n
  while read -r n; do
    [[ -z "$n" ]] && continue
    if (( n > base_max )); then
      extra_utuns+=("$n")
    fi
  done < <(/sbin/ifconfig -l 2>/dev/null | /usr/bin/tr ' ' '\n' | /usr/bin/sed -n 's/^utun\([0-9][0-9]*\)$/\1/p')

  # Always include utun1024 (Clash Verge Rev default TUN device) alongside utun0..utun31
  # and any active higher-numbered utun interfaces without expanding every intermediate number.
  extra_utuns+=("1024")

  local list="lo0"
  local i=0
  while (( i <= base_max )); do
    list="${list}, utun${i}"
    i=$(( i + 1 ))
  done

  while read -r n; do
    [[ -z "$n" ]] && continue
    list="${list}, utun${n}"
  done < <(printf '%s\n' "${extra_utuns[@]}" | /usr/bin/sort -nu)

  printf '%s' "$list"
}

generate_anchor_content() {
  local allow_ifs
  allow_ifs="$(build_utun_allow_list)"
  cat <<EOF
# Managed by claude-pf-guard.sh — do not edit manually.
# Blocks direct (non-tunnel) outbound IPv4/IPv6 connections to Claude/Anthropic
# 24/7 while keeping loopback (lo0) and VPN tunnels (utun*) unaffected.
table <${PF_TABLE_NAME}> persist file "${PF_TABLE_FILE}"

pass out quick on { ${allow_ifs} } inet from any to <${PF_TABLE_NAME}> no state
pass out quick on { ${allow_ifs} } inet6 from any to <${PF_TABLE_NAME}> no state
block return out quick inet from any to <${PF_TABLE_NAME}>
block return out quick inet6 from any to <${PF_TABLE_NAME}>
EOF
}

doh_query_ips() {
  local domain="$1"
  local qtype="$2"
  local endpoint resp
  for endpoint in "https://1.1.1.1/dns-query" "https://8.8.8.8/dns-query"; do
    resp="$(/usr/bin/curl -fsS --max-time 3 --connect-timeout 2 \
      -H 'accept: application/dns-json' \
      "${endpoint}?name=${domain}&type=${qtype}" 2>/dev/null || true)"
    if [[ -n "$resp" ]]; then
      # Extract "data":"<value>" entries from Answer objects for A (1) / AAAA (28)
      printf '%s\n' "$resp" \
        | /usr/bin/tr '{}' '\n' \
        | /usr/bin/awk -v qt="$qtype" '
            (qt == "A" && /"type"[[:space:]]*:[[:space:]]*1([^0-9]|$)/) ||
            (qt == "AAAA" && /"type"[[:space:]]*:[[:space:]]*28([^0-9]|$)/) {
              if (match($0, /"data"[[:space:]]*:[[:space:]]*"[^"]+"/)) {
                s = substr($0, RSTART, RLENGTH)
                sub(/^"data"[[:space:]]*:[[:space:]]*"/, "", s)
                sub(/"$/, "", s)
                print s
              }
            }
          '
      return 0
    fi
  done
  return 1
}

should_refresh_dns() {
  if [[ "$FORCE_REFRESH" -eq 1 ]]; then
    return 0
  fi
  if [[ ! -f "$STAMP_FILE" || ! -f "$PF_DYNAMIC_CACHE" ]]; then
    return 0
  fi
  local now mtime age
  now="$(/bin/date '+%s')"
  mtime="$(/usr/bin/stat -f '%m' "$STAMP_FILE" 2>/dev/null || echo 0)"
  age=$(( now - mtime ))
  (( age >= REFRESH_MIN_AGE_SEC ))
}

refresh_dynamic_cache() {
  local resolved=()
  local any_success=0
  local domain ip

  for domain in "${CLAUDE_DOMAINS[@]}"; do
    for qtype in A AAAA; do
      while read -r ip; do
        [[ -z "$ip" ]] && continue
        any_success=1
        if is_safe_public_ip "$ip" && ! is_in_primary_static_cidr "$ip"; then
          resolved+=("$ip")
        fi
      done < <(doh_query_ips "$domain" "$qtype" || true)
    done
  done

  if [[ "$any_success" -eq 0 ]]; then
    log "DoH refresh skipped/unreachable; keeping existing dynamic IP cache"
    return 1
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: DoH refresh resolved ${#resolved[@]} non-AS399358 entries"
    if (( ${#resolved[@]} > 0 )); then
      printf '  %s\n' "${resolved[@]}" | /usr/bin/sort -u
    fi
    return 0
  fi

  local tmp="${PF_DYNAMIC_CACHE}.tmp.$$"
  {
    echo "# Dynamically resolved non-AS399358 Claude/Anthropic IPs (updated $(/bin/date '+%Y-%m-%d %H:%M:%S'))"
    if (( ${#resolved[@]} > 0 )); then
      printf '%s\n' "${resolved[@]}" | /usr/bin/sort -u
    fi
  } > "$tmp"

  /bin/mv -f "$tmp" "$PF_DYNAMIC_CACHE"
  /usr/sbin/chown root:wheel "$PF_DYNAMIC_CACHE" 2>/dev/null || true
  /bin/chmod 0644 "$PF_DYNAMIC_CACHE" 2>/dev/null || true
  /usr/bin/touch "$STAMP_FILE" 2>/dev/null || true
  log "Refreshed dynamic Claude/Anthropic IP cache (${#resolved[@]} non-AS399358 entries)"
  return 0
}

write_table_file() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: would update table file $PF_TABLE_FILE"
    return 0
  fi

  local tmp="${PF_TABLE_FILE}.tmp.$$"
  {
    echo "# Managed by claude-pf-guard.sh — do not edit manually."
    echo "# Static Anthropic PBC official prefixes (AS399358)"
    printf '%s\n' "${STATIC_ENTRIES[@]}"
    echo "# Dynamic / non-AS399358 Claude endpoints (e.g. downloads.claude.ai, anthropic.auth0.com)"
    if [[ -f "$PF_DYNAMIC_CACHE" ]]; then
      /usr/bin/grep -v -E '^[[:space:]]*(#|$)' "$PF_DYNAMIC_CACHE" || true
    else
      printf '%s\n' "${SEED_DYNAMIC_ENTRIES[@]}"
    fi
  } | /usr/bin/awk '
      /^[[:space:]]*#/ { print; next }
      NF > 0 && !seen[$0]++ { print }
    ' > "$tmp"

  /bin/mv -f "$tmp" "$PF_TABLE_FILE"
  /usr/sbin/chown root:wheel "$PF_TABLE_FILE" 2>/dev/null || true
  /bin/chmod 0644 "$PF_TABLE_FILE" 2>/dev/null || true
}

acquire_pf_conf_lock() {
  local attempts=0
  while ! /bin/mkdir "$PF_LOCK_DIR" 2>/dev/null; do
    if [[ -d "$PF_LOCK_DIR" ]]; then
      local now mtime
      now="$(/bin/date '+%s')"
      mtime="$(/usr/bin/stat -f '%m' "$PF_LOCK_DIR" 2>/dev/null || echo "$now")"
      if (( now - mtime > 60 )); then
        /bin/rmdir "$PF_LOCK_DIR" 2>/dev/null || true
        continue
      fi
    fi
    attempts=$(( attempts + 1 ))
    if (( attempts >= 50 )); then
      return 1
    fi
    /bin/sleep 0.1
  done
  return 0
}

release_pf_conf_lock() {
  /bin/rmdir "$PF_LOCK_DIR" 2>/dev/null || true
}

# Self-heal /etc/pf.conf if a macOS software update resets it to Apple defaults,
# ensuring com.local.claude-guard is always attached (and ordered BEFORE
# com.local.ipv6-guard) in both /etc/pf.conf and the live kernel pf ruleset.
ensure_pf_conf_anchors() {
  local conf_ok=0
  local kernel_ok=0

  if /usr/bin/grep -q "anchor \"${PF_ANCHOR}\"" "$PF_CONF" 2>/dev/null \
    && /usr/bin/grep -q "load anchor \"${PF_ANCHOR}\" from \"${PF_ANCHOR_FILE}\"" "$PF_CONF" 2>/dev/null; then
    conf_ok=1
  fi
  if /sbin/pfctl -s anchors 2>/dev/null | /usr/bin/grep -qx "$PF_ANCHOR"; then
    kernel_ok=1
  fi

  if [[ "$conf_ok" -eq 1 && "$kernel_ok" -eq 1 ]]; then
    return 0
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: would repair/reload $PF_CONF so kernel attaches anchor $PF_ANCHOR (conf_ok=$conf_ok kernel_ok=$kernel_ok)"
    return 0
  fi

  if ! acquire_pf_conf_lock; then
    log "WARN: timed out waiting for $PF_LOCK_DIR; skipping $PF_CONF repair"
    return 1
  fi

  # Re-check under lock in case sibling daemon just repaired it
  conf_ok=0
  kernel_ok=0
  if /usr/bin/grep -q "anchor \"${PF_ANCHOR}\"" "$PF_CONF" 2>/dev/null \
    && /usr/bin/grep -q "load anchor \"${PF_ANCHOR}\" from \"${PF_ANCHOR_FILE}\"" "$PF_CONF" 2>/dev/null; then
    conf_ok=1
  fi
  if /sbin/pfctl -s anchors 2>/dev/null | /usr/bin/grep -qx "$PF_ANCHOR"; then
    kernel_ok=1
  fi

  if [[ "$conf_ok" -eq 0 ]]; then
    local include_ipv6=0
    if [[ -f "$IPV6_ANCHOR_FILE" || -x /usr/local/libexec/ensure-ipv6-route.sh ]]; then
      include_ipv6=1
      if [[ ! -f "$IPV6_ANCHOR_FILE" ]]; then
        : > "$IPV6_ANCHOR_FILE"
        /usr/sbin/chown root:wheel "$IPV6_ANCHOR_FILE" 2>/dev/null || true
        /bin/chmod 0644 "$IPV6_ANCHOR_FILE" 2>/dev/null || true
      fi
    fi

    local tmp_pf="${PF_CONF}.tmp.$$"
    /usr/bin/grep -v -E "(# Local Claude/Anthropic direct-egress guard|# Local IPv6 leak guard|${PF_ANCHOR}|${IPV6_ANCHOR})" "$PF_CONF" \
      | /usr/bin/awk '{ lines[NR] = $0 } END { n = NR; while (n > 0 && lines[n] ~ /^[[:space:]]*$/) n--; for (i = 1; i <= n; i++) print lines[i] }' > "$tmp_pf"

    cat >> "$tmp_pf" <<EOF

# Local Claude/Anthropic direct-egress guard (always block non-tunnel traffic to Claude/Anthropic)
anchor "${PF_ANCHOR}"
load anchor "${PF_ANCHOR}" from "${PF_ANCHOR_FILE}"
EOF
    if [[ "$include_ipv6" -eq 1 ]]; then
      cat >> "$tmp_pf" <<EOF

# Local IPv6 leak guard (allow root/Tailscale only on physical en* when VPN active)
anchor "${IPV6_ANCHOR}"
load anchor "${IPV6_ANCHOR}" from "${IPV6_ANCHOR_FILE}"
EOF
    fi

    if /sbin/pfctl -nvf "$tmp_pf" >/dev/null 2>&1; then
      /bin/cp -p "$PF_CONF" "${PF_CONF}.bak.$(/bin/date '+%Y%m%d%H%M%S')" 2>/dev/null || true
      /bin/mv -f "$tmp_pf" "$PF_CONF"
      /usr/sbin/chown root:wheel "$PF_CONF" 2>/dev/null || true
      /bin/chmod 0644 "$PF_CONF" 2>/dev/null || true
      /sbin/pfctl -f "$PF_CONF" >/dev/null 2>&1 || true
      log "Self-healed $PF_CONF (re-attached $PF_ANCHOR after system update/reset)"
    else
      /bin/rm -f "$tmp_pf"
      log "ERROR: self-healed $PF_CONF failed pfctl syntax validation; keeping existing file"
      release_pf_conf_lock
      return 1
    fi
  elif [[ "$kernel_ok" -eq 0 ]]; then
    /sbin/pfctl -f "$PF_CONF" >/dev/null 2>&1 || true
    log "Reloaded $PF_CONF to attach missing kernel anchor $PF_ANCHOR"
  fi

  release_pf_conf_lock
  return 0
}

ensure_pf_enabled() {
  if /sbin/pfctl -s info 2>/dev/null | /usr/bin/grep -q '^Status: Enabled'; then
    return 0
  fi
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: would enable pf via pfctl -E"
    return 0
  fi
  /sbin/pfctl -E >/dev/null 2>&1 || true
  log "Enabled pf (pfctl -E)"
}

kill_direct_states() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: would kill existing pf states to Anthropic primary CIDRs"
    return 0
  fi
  /sbin/pfctl -k 0.0.0.0/0 -k 160.79.104.0/21 >/dev/null 2>&1 || true
  /sbin/pfctl -k ::/0 -k 2607:6bc0::/32 >/dev/null 2>&1 || true
}

do_sync() {
  if [[ -f "$PAUSE_FILE" ]]; then
    log "Guard is paused ($PAUSE_FILE exists); skipping sync (run 'on' to resume)"
    return 0
  fi

  if [[ "$DRY_RUN" -eq 0 ]]; then
    require_root
    /bin/mkdir -p /etc/pf.anchors /var/db
  fi

  # 1. Ensure table file exists immediately (even before DNS) so anchor can load fast
  if [[ ! -f "$PF_TABLE_FILE" ]]; then
    write_table_file
  fi

  # 2. Ensure anchor rules file is up to date & validated
  local desired_anchor tmp_anchor current_anchor=""
  desired_anchor="$(generate_anchor_content)"
  if [[ -f "$PF_ANCHOR_FILE" ]]; then
    current_anchor="$(/bin/cat "$PF_ANCHOR_FILE" 2>/dev/null || true)"
  fi

  local need_anchor_reload=0
  local live_rules
  live_rules="$(/sbin/pfctl -a "$PF_ANCHOR" -s rules 2>/dev/null || true)"
  if [[ -z "$live_rules" || "$current_anchor" != "$desired_anchor" ]]; then
    need_anchor_reload=1
  fi

  if [[ "$need_anchor_reload" -eq 1 ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: would write and load pf anchor $PF_ANCHOR ($PF_ANCHOR_FILE)"
    else
      tmp_anchor="${PF_ANCHOR_FILE}.tmp.$$"
      printf '%s\n' "$desired_anchor" > "$tmp_anchor"
      if ! /sbin/pfctl -nvf "$tmp_anchor" >/dev/null 2>&1; then
        log "ERROR: generated pf anchor failed syntax check; keeping previous rules"
        /bin/rm -f "$tmp_anchor"
        return 1
      fi
      /bin/mv -f "$tmp_anchor" "$PF_ANCHOR_FILE"
      /usr/sbin/chown root:wheel "$PF_ANCHOR_FILE" 2>/dev/null || true
      /bin/chmod 0644 "$PF_ANCHOR_FILE" 2>/dev/null || true
      /sbin/pfctl -a "$PF_ANCHOR" -f "$PF_ANCHOR_FILE" >/dev/null 2>&1
      log "Loaded pf anchor $PF_ANCHOR (non-tunnel Claude/Anthropic block active)"
    fi
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: pf anchor $PF_ANCHOR already loaded and up to date"
  fi

  # 3. Ensure /etc/pf.conf still attaches our anchor (self-heal after macOS updates)
  #    and ensure pf is enabled (critical at boot before VPN connects).
  ensure_pf_conf_anchors
  ensure_pf_enabled

  # 4. Periodically refresh dynamic IPs via DoH and atomically replace table
  if should_refresh_dns; then
    if refresh_dynamic_cache; then
      write_table_file
      if [[ "$DRY_RUN" -eq 0 ]]; then
        /sbin/pfctl -a "$PF_ANCHOR" -t "$PF_TABLE_NAME" -T replace -f "$PF_TABLE_FILE" >/dev/null 2>&1 || true
      fi
    elif [[ ! -f "$PF_TABLE_FILE" ]]; then
      write_table_file
      if [[ "$DRY_RUN" -eq 0 ]]; then
        /sbin/pfctl -a "$PF_ANCHOR" -t "$PF_TABLE_NAME" -T replace -f "$PF_TABLE_FILE" >/dev/null 2>&1 || true
      fi
    fi
  fi
}

do_on() {
  require_root
  /bin/rm -f "$PAUSE_FILE"
  do_sync
  kill_direct_states
  log "Claude direct-egress pf guard enabled"
}

do_off() {
  require_root
  /bin/mkdir -p /var/db
  /usr/bin/touch "$PAUSE_FILE"
  /sbin/pfctl -a "$PF_ANCHOR" -F rules >/dev/null 2>&1 || true
  /sbin/pfctl -a "$PF_ANCHOR" -t "$PF_TABLE_NAME" -T flush >/dev/null 2>&1 || true
  log "Claude direct-egress pf guard paused and anchor flushed ($PAUSE_FILE created)"
}

do_status() {
  echo "=== Claude pf Guard Status ==="
  if [[ -f "$PAUSE_FILE" ]]; then
    echo "Guard state : PAUSED ($PAUSE_FILE exists)"
  else
    echo "Guard state : ACTIVE"
  fi
  if [[ "$EUID" -eq 0 ]]; then
    echo "PF status   : $(/sbin/pfctl -s info 2>/dev/null | /usr/bin/grep '^Status:' || echo 'unknown')"
    if /sbin/pfctl -s anchors 2>/dev/null | /usr/bin/grep -qx "$PF_ANCHOR"; then
      echo "Main anchor : ATTACHED in kernel (${PF_CONF})"
    else
      echo "Main anchor : DETACHED! Run 'sudo claude-guard sync' to repair ${PF_CONF}"
    fi
    echo ""
    echo "--- Anchor rules & counters (${PF_ANCHOR}) ---"
    /sbin/pfctl -a "$PF_ANCHOR" -vs rules 2>/dev/null || echo "(empty)"
    echo ""
    echo "--- Table <${PF_TABLE_NAME}> entries ---"
    /sbin/pfctl -a "$PF_ANCHOR" -t "$PF_TABLE_NAME" -T show 2>/dev/null || echo "(empty)"
  else
    echo "(Run with sudo for live pfctl kernel state and counters)"
    echo ""
    echo "--- Persisted table file (${PF_TABLE_FILE}) ---"
    /bin/cat "$PF_TABLE_FILE" 2>/dev/null || echo "(missing)"
  fi
}

do_test() {
  local phys_if
  phys_if="$(/usr/sbin/scutil --nwi 2>/dev/null | /usr/bin/awk '/^Network interfaces:/ { for (i=3; i<=NF; i++) if ($i ~ /^en[0-9]+$/) { print $i; exit } }')"
  if [[ -z "$phys_if" ]]; then
    phys_if="en0"
  fi
  echo "Using physical interface: $phys_if"

  echo ""
  echo "[1/3] Testing direct IPv4 to Anthropic (160.79.104.10) via ${phys_if} (MUST FAIL):"
  if /usr/bin/curl -4 -skI --interface "$phys_if" --max-time 3 https://160.79.104.10 >/dev/null 2>&1; then
    echo "  FAIL: direct IPv4 connection succeeded!"
    return 1
  else
    local out
    out="$(/usr/bin/curl -4 -sSkI --interface "$phys_if" --max-time 3 https://160.79.104.10 2>&1 || true)"
    echo "  PASS: blocked ($out)"
  fi

  echo ""
  echo "[2/3] Testing direct IPv6 to Anthropic (2607:6bc0::10) via ${phys_if} (MUST FAIL):"
  if /usr/bin/curl -6 -g -skI --interface "$phys_if" --max-time 3 'https://[2607:6bc0::10]/' >/dev/null 2>&1; then
    echo "  FAIL: direct IPv6 connection succeeded!"
    return 1
  else
    local out6
    out6="$(/usr/bin/curl -6 -g -sSkI --interface "$phys_if" --max-time 3 'https://[2607:6bc0::10]/' 2>&1 || true)"
    echo "  PASS: blocked ($out6)"
  fi

  echo ""
  echo "[3/3] Testing normal access to https://api.anthropic.com via Shadowrocket (MUST SUCCEED):"
  local http_code
  http_code="$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' --max-time 8 https://api.anthropic.com 2>/dev/null || echo '000')"
  if [[ "$http_code" != "000" ]]; then
    echo "  PASS: reachable via VPN (HTTP $http_code)"
  else
    echo "  WARN: https://api.anthropic.com unreachable (is Shadowrocket connected?)"
  fi
}

case "$ACTION" in
  sync)   do_sync ;;
  on)     do_on ;;
  off)    do_off ;;
  status) do_status ;;
  test)   do_test ;;
esac
