#!/bin/bash
set -euo pipefail

# User-session LaunchAgent watchdog for Shadowrocket on macOS.
# Automatically recycles Shadowrocket's MacPacketTunnel when:
#   1) The active physical interface or its IPv4 address changes while
#      MacPacketTunnel keeps running with the same PID (which causes
#      Shadowrocket's direct-dns-server sockets to go stale and silently fall
#      back to overseas proxy DNS, breaking/slowing domestic sites), OR
#   2) Shadowrocket is Connected AND physical en* underlay has working internet,
#      yet local DNS (198.18.0.2), domestic DIRECT (2 independent URLs), or
#      overseas PROXY (2 independent URLs) fails 2 consecutive probes 15s apart.
#
# Safeguards:
#   - Never acts when Shadowrocket is manually disconnected or transitioning.
#   - Never acts when physical en* itself has no internet (Wi-Fi/ISP outage).
#   - Never interrupts on a single transient blip (dual-URL + 2-strike check).
#   - Exponential backoff (3m -> 10m -> 30m -> 60m) prevents restart loops if
#     the remote proxy server itself is down.
#   - OnDemand-aware: scutil --nc stop triggers instant OnDemand restart when
#     enabled; falls back to scutil --nc start if OnDemand is off.

export PATH="/usr/sbin:/sbin:/usr/bin:/bin"

VPN_SERVICE="${SHADOWROCKET_VPN_SERVICE:-Shadowrocket}"
STATE_DIR="${HOME}/Library/Application Support/network-privacy-kit/watchdog"
STATE_FILE="${STATE_DIR}/state.env"
LOCK_DIR="${STATE_DIR}/run.lock"
PAUSE_FILE="${STATE_DIR}/paused"
LOG_FILE="${HOME}/Library/Logs/shadowrocket-watchdog.log"

ACTION="check"
DRY_RUN=0

for arg in "$@"; do
  case "$arg" in
    check|status|reconnect|on|off)
      ACTION="$arg"
      ;;
    --dry-run)
      DRY_RUN=1
      ;;
    -h|--help)
      cat <<'USAGE'
Usage: shadowrocket-watchdog.sh [check|status|reconnect|on|off] [--dry-run]

Commands:
  check       Run underlay + IP-change + health checks and auto-recover if wedged (default)
  status      Show Shadowrocket VPN status, MacPacketTunnel PID, underlay IP, state, and live probes
  reconnect   Manually recycle Shadowrocket tunnel (OnDemand-aware)
  on          Resume automatic watchdog checks
  off         Temporarily pause automatic watchdog checks

Options:
  --dry-run   Print planned actions without reconnecting or modifying state
USAGE
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

/bin/mkdir -p "$STATE_DIR" "${HOME}/Library/Logs"

LOCK_ACQUIRED=0
cleanup() {
  if [[ "$LOCK_ACQUIRED" -eq 1 ]]; then
    /bin/rmdir "$LOCK_DIR" 2>/dev/null || true
  fi
}
trap cleanup EXIT

log() {
  echo "$(/bin/date '+%Y-%m-%d %H:%M:%S') [shadowrocket-watchdog] $*"
  if [[ "$DRY_RUN" -eq 0 && -w "$LOG_FILE" ]]; then
    local lines
    lines="$(/usr/bin/wc -l < "$LOG_FILE" 2>/dev/null || echo 0)"
    if (( lines > 500 )); then
      local tmp="${LOG_FILE}.tmp.$$"
      /usr/bin/tail -n 200 "$LOG_FILE" > "$tmp" && /bin/mv -f "$tmp" "$LOG_FILE" || true
    fi
  fi
}

acquire_lock() {
  if /bin/mkdir "$LOCK_DIR" 2>/dev/null; then
    LOCK_ACQUIRED=1
    return 0
  fi
  if [[ -d "$LOCK_DIR" ]]; then
    local now mtime
    now="$(/bin/date '+%s')"
    mtime="$(/usr/bin/stat -f '%m' "$LOCK_DIR" 2>/dev/null || echo "$now")"
    if (( now - mtime > 120 )); then
      /bin/rmdir "$LOCK_DIR" 2>/dev/null || true
      if /bin/mkdir "$LOCK_DIR" 2>/dev/null; then
        LOCK_ACQUIRED=1
        return 0
      fi
    fi
  fi
  return 1
}

LAST_NET=""
LAST_PID=""
LAST_RECONNECT_TS=0
BACKOFF_LEVEL=0

load_state() {
  if [[ -f "$STATE_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$STATE_FILE" 2>/dev/null || true
  fi
  [[ "${LAST_RECONNECT_TS:-}" =~ ^[0-9]+$ ]] || LAST_RECONNECT_TS=0
  [[ "${BACKOFF_LEVEL:-}" =~ ^[0-9]+$ ]] || BACKOFF_LEVEL=0
}

save_state() {
  if [[ "$DRY_RUN" -eq 1 ]]; then
    return 0
  fi
  local tmp="${STATE_FILE}.tmp.$$"
  cat > "$tmp" <<EOF
LAST_NET='${LAST_NET}'
LAST_PID='${LAST_PID}'
LAST_RECONNECT_TS=${LAST_RECONNECT_TS}
BACKOFF_LEVEL=${BACKOFF_LEVEL}
EOF
  /bin/mv -f "$tmp" "$STATE_FILE"
}

get_vpn_status() {
  /usr/sbin/scutil --nc status "$VPN_SERVICE" 2>/dev/null | /usr/bin/head -n 1 || true
}

get_tunnel_pid() {
  /usr/bin/pgrep -x MacPacketTunnel 2>/dev/null | /usr/bin/head -n 1 || true
}

# Find highest-priority active physical en* interface with a real (non-169.254) IPv4.
# Outputs "<iface> <ipv4>" or empty string.
get_active_physical_net() {
  local iface ip if_info
  while read -r iface; do
    [[ -z "$iface" ]] && continue
    if_info="$(/sbin/ifconfig "$iface" 2>/dev/null || true)"
    echo "$if_info" | /usr/bin/grep -q 'status: active' || continue
    ip="$(/usr/sbin/ipconfig getifaddr "$iface" 2>/dev/null || true)"
    if [[ -z "$ip" ]]; then
      ip="$(echo "$if_info" | /usr/bin/awk '$1 == "inet" { print $2; exit }')"
    fi
    [[ -z "$ip" ]] && continue
    case "$ip" in
      169.254.*|127.*) continue ;;
    esac
    printf '%s %s' "$iface" "$ip"
    return 0
  done < <(
    {
      /usr/sbin/scutil --nwi 2>/dev/null | /usr/bin/awk '
        /^Network interfaces:/ {
          for (i = 3; i <= NF; i++) {
            if ($i ~ /^en[0-9]+$/) print $i
          }
        }
      '
      /usr/sbin/netstat -rn -f inet 2>/dev/null | /usr/bin/awk '
        $1 == "default" && $4 ~ /^en[0-9]+$/ { print $4 }
      '
    } | /usr/bin/awk '!seen[$0]++'
  )
  return 1
}

# Probe direct IPv4 TLS reachability on physical en* (no DNS dependency).
# Succeeds if EITHER 223.5.5.5 or 1.12.12.12 responds with any HTTP status.
probe_underlay() {
  local phys_if="$1"
  local code
  code="$(/usr/bin/curl --interface "$phys_if" -4 -sS -o /dev/null -w '%{http_code}' \
    --connect-timeout 2 --max-time 3 \
    'https://223.5.5.5/resolve?name=qq.com&type=A' 2>/dev/null || echo '000')"
  [[ "$code" != "000" ]] && return 0

  code="$(/usr/bin/curl --interface "$phys_if" -4 -sS -o /dev/null -w '%{http_code}' \
    --connect-timeout 2 --max-time 3 \
    'https://1.12.12.12/dns-query' 2>/dev/null || echo '000')"
  [[ "$code" != "000" ]] && return 0

  return 1
}

# Probe Shadowrocket's Fake-IP local DNS server (198.18.0.2).
probe_sr_dns() {
  local ans
  ans="$(/usr/bin/dig +time=2 +tries=1 @198.18.0.2 www.taobao.com A +short 2>/dev/null | /usr/bin/head -n 1 || true)"
  [[ "$ans" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]
}

# Probe domestic DIRECT path through Shadowrocket (dual independent URLs, non-skip-proxy).
probe_domestic() {
  local code
  code="$(/usr/bin/curl -4 -sS -o /dev/null -w '%{http_code}' \
    --connect-timeout 3 --max-time 4 \
    'http://connect.rom.miui.com/generate_204' 2>/dev/null || echo '000')"
  [[ "$code" != "000" ]] && return 0

  code="$(/usr/bin/curl -4 -sS -I -o /dev/null -w '%{http_code}' \
    --connect-timeout 3 --max-time 4 \
    'https://www.taobao.com' 2>/dev/null || echo '000')"
  [[ "$code" != "000" ]] && return 0

  return 1
}

# Probe overseas PROXY path through Shadowrocket (dual independent URLs).
probe_proxy() {
  local code
  code="$(/usr/bin/curl -4 -sS -o /dev/null -w '%{http_code}' \
    --connect-timeout 4 --max-time 5 \
    'http://www.gstatic.com/generate_204' 2>/dev/null || echo '000')"
  [[ "$code" != "000" ]] && return 0

  code="$(/usr/bin/curl -4 -sS -I -o /dev/null -w '%{http_code}' \
    --connect-timeout 4 --max-time 5 \
    'https://cp.cloudflare.com/generate_204' 2>/dev/null || echo '000')"
  [[ "$code" != "000" ]] && return 0

  return 1
}

run_health_probes() {
  local failures=""
  if ! probe_sr_dns; then
    failures="${failures:+${failures},}dns"
  fi
  if ! probe_domestic; then
    failures="${failures:+${failures},}domestic"
  fi
  if ! probe_proxy; then
    failures="${failures:+${failures},}proxy"
  fi
  if [[ -z "$failures" ]]; then
    return 0
  fi
  printf '%s' "$failures"
  return 1
}

cooldown_for_backoff() {
  local level="$1"
  case "$level" in
    0) echo 180 ;;
    1) echo 600 ;;
    2) echo 1800 ;;
    *) echo 3600 ;;
  esac
}

recycle_shadowrocket() {
  local reason="$1"
  local old_pid new_pid st i
  old_pid="$(get_tunnel_pid)"

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: would recycle $VPN_SERVICE (PID ${old_pid:-none}) due to: $reason"
    return 0
  fi

  log "Recycling $VPN_SERVICE (PID ${old_pid:-none}) — reason: $reason"
  /usr/sbin/scutil --nc stop "$VPN_SERVICE" >/dev/null 2>&1 || true

  # If VPN On Demand is enabled, macOS restarts MacPacketTunnel automatically within 1-2s.
  for i in 1 2 3 4; do
    /bin/sleep 1
    st="$(get_vpn_status)"
    new_pid="$(get_tunnel_pid)"
    if [[ "$st" == "Connected" && -n "$new_pid" && "$new_pid" != "$old_pid" ]]; then
      log "Recycled $VPN_SERVICE via OnDemand (PID ${old_pid:-none} -> ${new_pid}) in ${i}s"
      LAST_PID="$new_pid"
      return 0
    fi
  done

  st="$(get_vpn_status)"
  if [[ "$st" != "Connected" && "$st" != "Connecting" ]]; then
    /usr/sbin/scutil --nc start "$VPN_SERVICE" >/dev/null 2>&1 || true
  fi

  for i in 1 2 3 4 5 6 7 8 9 10; do
    /bin/sleep 1
    st="$(get_vpn_status)"
    new_pid="$(get_tunnel_pid)"
    if [[ "$st" == "Connected" && -n "$new_pid" ]]; then
      log "Recycled $VPN_SERVICE (PID ${old_pid:-none} -> ${new_pid})"
      LAST_PID="$new_pid"
      return 0
    fi
  done

  log "WARN: $VPN_SERVICE did not return to Connected within timeout (status=$(get_vpn_status), PID=$(get_tunnel_pid))"
  return 1
}

do_check() {
  if [[ -f "$PAUSE_FILE" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: watchdog is paused ($PAUSE_FILE exists)"
    fi
    return 0
  fi

  if ! acquire_lock; then
    return 0
  fi

  load_state

  local st
  st="$(get_vpn_status)"
  if [[ "$st" != "Connected" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: $VPN_SERVICE status is '${st:-unknown}' (not Connected); skipping"
    fi
    return 0
  fi

  local tunnel_pid
  tunnel_pid="$(get_tunnel_pid)"
  if [[ -z "$tunnel_pid" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: MacPacketTunnel PID not found; skipping"
    fi
    return 0
  fi

  local phys_net phys_if phys_ip
  if ! phys_net="$(get_active_physical_net)"; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: no active physical en* with IPv4; skipping"
    fi
    return 0
  fi
  phys_if="${phys_net%% *}"
  phys_ip="${phys_net#* }"
  local current_net="${phys_if}:${phys_ip}"

  if ! probe_underlay "$phys_if"; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: physical underlay ($current_net) cannot reach 223.5.5.5/1.12.12.12 (ISP/Wi-Fi down); skipping"
    fi
    return 0
  fi

  local now
  now="$(/bin/date '+%s')"

  # If user or system already restarted MacPacketTunnel since our last run, reset backoff.
  if [[ -n "$LAST_PID" && "$tunnel_pid" != "$LAST_PID" ]]; then
    BACKOFF_LEVEL=0
  fi

  # Trigger A: Physical interface or IPv4 changed while MacPacketTunnel kept the same PID.
  # Verified live: this leaves MacPacketTunnel's direct-dns-server sockets bound to the old IP,
  # causing silent fallback to overseas proxy DNS and domestic site timeouts.
  if [[ -n "$LAST_NET" && "$current_net" != "$LAST_NET" && -n "$LAST_PID" && "$tunnel_pid" == "$LAST_PID" ]]; then
    local since_last=$(( now - LAST_RECONNECT_TS ))
    if (( since_last >= 30 )); then
      if [[ "$DRY_RUN" -eq 1 ]]; then
        log "DRY-RUN: physical network changed (${LAST_NET} -> ${current_net}) while MacPacketTunnel PID ${tunnel_pid} unchanged; would recycle $VPN_SERVICE"
        return 0
      fi
      /bin/sleep 2
      if [[ "$(get_vpn_status)" == "Connected" && "$(get_tunnel_pid)" == "$tunnel_pid" ]]; then
        LAST_RECONNECT_TS="$(/bin/date '+%s')"
        BACKOFF_LEVEL=0
        recycle_shadowrocket "physical IP changed (${LAST_NET} -> ${current_net}) with stale PID ${tunnel_pid}" || true
        LAST_NET="$current_net"
        LAST_PID="$(get_tunnel_pid)"
        save_state
        return 0
      fi
    else
      log "Physical network changed (${LAST_NET} -> ${current_net}) within 30s of last reconnect; deferring"
    fi
  fi

  # Trigger B: Reactive health probes (DNS + domestic DIRECT + overseas PROXY).
  local fail_reason=""
  if fail_reason="$(run_health_probes)"; then
    if (( BACKOFF_LEVEL > 0 )); then
      log "Connectivity healthy ($current_net, PID $tunnel_pid); resetting backoff level from $BACKOFF_LEVEL to 0"
      BACKOFF_LEVEL=0
    elif [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: healthy (underlay=$current_net, PID=$tunnel_pid, DNS+domestic+proxy OK)"
    fi
    LAST_NET="$current_net"
    LAST_PID="$tunnel_pid"
    save_state
    return 0
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: initial probe failed ($fail_reason) on $current_net (PID=$tunnel_pid); would confirm after 15s and recycle if still failing"
    return 0
  fi

  # 2-strike confirmation after 15s to eliminate transient single-blip false positives.
  log "Health probe failed ($fail_reason) on $current_net (PID=$tunnel_pid); re-checking in 15s"
  /bin/sleep 15

  if [[ "$(get_vpn_status)" != "Connected" ]]; then
    return 0
  fi
  if ! probe_underlay "$phys_if"; then
    log "Underlay ($current_net) went offline during re-check; aborting reconnect"
    return 0
  fi

  local fail_reason2=""
  if fail_reason2="$(run_health_probes)"; then
    log "Re-check passed (transient blip on $fail_reason); no reconnect needed"
    LAST_NET="$current_net"
    LAST_PID="$(get_tunnel_pid)"
    save_state
    return 0
  fi

  now="$(/bin/date '+%s')"
  local cooldown elapsed
  cooldown="$(cooldown_for_backoff "$BACKOFF_LEVEL")"
  elapsed=$(( now - LAST_RECONNECT_TS ))
  if (( elapsed < cooldown )); then
    log "Confirmed failure ($fail_reason2) but in backoff cooldown (${elapsed}s/${cooldown}s, level=${BACKOFF_LEVEL}); skipping reconnect"
    LAST_NET="$current_net"
    LAST_PID="$(get_tunnel_pid)"
    save_state
    return 0
  fi

  LAST_RECONNECT_TS="$now"
  recycle_shadowrocket "confirmed probe failure ($fail_reason2)" || true
  /bin/sleep 3

  local post_fail=""
  if post_fail="$(run_health_probes)"; then
    BACKOFF_LEVEL=0
    log "Post-reconnect verification PASSED (PID=$(get_tunnel_pid))"
  else
    if (( BACKOFF_LEVEL < 3 )); then
      BACKOFF_LEVEL=$(( BACKOFF_LEVEL + 1 ))
    fi
    log "WARN: post-reconnect probe still failing ($post_fail); raising backoff level to ${BACKOFF_LEVEL} (next cooldown $(cooldown_for_backoff "$BACKOFF_LEVEL")s)"
  fi

  LAST_NET="$current_net"
  LAST_PID="$(get_tunnel_pid)"
  save_state
}

do_status() {
  load_state
  local st pid phys_net phys_if phys_ip
  st="$(get_vpn_status)"
  pid="$(get_tunnel_pid)"
  phys_net="$(get_active_physical_net || true)"
  phys_if="${phys_net%% *}"
  phys_ip="${phys_net#* }"

  echo "=== Shadowrocket Watchdog Status ==="
  if [[ -f "$PAUSE_FILE" ]]; then
    echo "Watchdog    : PAUSED ($PAUSE_FILE exists)"
  else
    echo "Watchdog    : ACTIVE"
  fi
  echo "VPN Service : ${VPN_SERVICE} (${st:-unknown})"
  echo "Tunnel PID  : ${pid:-none}"
  echo "Underlay    : ${phys_if:-none} (${phys_ip:-none})"
  echo "Tracked Net : ${LAST_NET:-none} (tracked PID: ${LAST_PID:-none})"
  echo "Backoff     : level=${BACKOFF_LEVEL} (cooldown=$(cooldown_for_backoff "$BACKOFF_LEVEL")s, last_reconnect_ts=${LAST_RECONNECT_TS})"
  echo "Log file    : ${LOG_FILE}"
  echo ""
  echo "--- Live Probes ---"
  if [[ -n "$phys_if" ]] && probe_underlay "$phys_if"; then
    echo "Underlay en* : OK ($phys_if -> 223.5.5.5/1.12.12.12)"
  else
    echo "Underlay en* : FAIL"
  fi
  if probe_sr_dns; then
    echo "SR DNS       : OK (198.18.0.2)"
  else
    echo "SR DNS       : FAIL"
  fi
  if probe_domestic; then
    echo "Domestic     : OK (miui/taobao)"
  else
    echo "Domestic     : FAIL"
  fi
  if probe_proxy; then
    echo "Proxy        : OK (gstatic/cloudflare)"
  else
    echo "Proxy        : FAIL"
  fi
}

do_reconnect() {
  load_state
  recycle_shadowrocket "manual reconnect"
  local phys_net
  if phys_net="$(get_active_physical_net)"; then
    LAST_NET="${phys_net%% *}:${phys_net#* }"
  fi
  LAST_PID="$(get_tunnel_pid)"
  LAST_RECONNECT_TS="$(/bin/date '+%s')"
  BACKOFF_LEVEL=0
  save_state
}

do_on() {
  /bin/rm -f "$PAUSE_FILE"
  log "Shadowrocket watchdog resumed"
}

do_off() {
  /usr/bin/touch "$PAUSE_FILE"
  log "Shadowrocket watchdog paused ($PAUSE_FILE created)"
}

case "$ACTION" in
  check)     do_check ;;
  status)    do_status ;;
  reconnect) do_reconnect ;;
  on)        do_on ;;
  off)       do_off ;;
esac
