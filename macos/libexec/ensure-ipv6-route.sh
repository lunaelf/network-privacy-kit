#!/bin/bash
set -euo pipefail

# Automatically maintain:
# 1) A macOS pf anchor ("com.local.ipv6-guard") whenever a proxy VPN/TUN
#    (Shadowrocket, Clash Verge Rev, etc.) is active, blocking outbound public
#    IPv6 (2000::/3 TCP/UDP) on the active physical interface (en*) to prevent
#    browsers, WebRTC, and system apps from leaking real IPv6 outside the VPN.
# 2) Automatic Tailscale Standalone coexistence:
#    - If a root-owned Tailscale daemon (UID 0: Standalone macOS system
#      extension or Homebrew tailscaled) is running:
#        * Allows UID 0 (root) on 2000::/3 in pf so Tailscale keeps native IPv6 P2P.
#        * Maintains a non-scoped 2000::/3 -> fe80::...%en* route when a VPN
#          (such as Shadowrocket) demotes the physical IPv6 default route to scoped (I).
#    - If no root-owned Tailscale daemon is running (pure anti-leak mode):
#        * Does NOT add any 2000::/3 route (removes stale ones if present).
#        * Blocks ALL outbound 2000::/3 TCP/UDP (including root) on physical en*.
#
# When no VPN/TUN is active, both any 2000::/3 route and the pf guard are
# automatically cleared so normal dual-stack IPv6 works uninterrupted.

DRY_RUN=0
if [[ "${1:-}" == "--dry-run" ]]; then
  DRY_RUN=1
fi

PF_CONF="/etc/pf.conf"
PF_LOCK_DIR="/var/run/com.local.pf-conf.lock"
CLAUDE_ANCHOR="com.local.claude-guard"
CLAUDE_ANCHOR_FILE="/etc/pf.anchors/${CLAUDE_ANCHOR}"
PF_ANCHOR="com.local.ipv6-guard"
PF_ANCHOR_FILE="/etc/pf.anchors/${PF_ANCHOR}"
LOG_FILE="/var/log/ensure-ipv6-route.log"

log() {
  echo "$(/bin/date '+%Y-%m-%d %H:%M:%S') [ensure-ipv6-route] $*"
  # Keep log file bounded when running as LaunchDaemon
  if [[ "$DRY_RUN" -eq 0 && -w "$LOG_FILE" ]]; then
    local lines
    lines="$(/usr/bin/wc -l < "$LOG_FILE" 2>/dev/null || echo 0)"
    if (( lines > 500 )); then
      local tmp="${LOG_FILE}.tmp.$$"
      /usr/bin/tail -n 200 "$LOG_FILE" > "$tmp" && /bin/mv -f "$tmp" "$LOG_FILE" || true
    fi
  fi
}

# Build candidate physical interfaces (en*) ordered by macOS Service Order from
# scutil --nwi first, then fall back to any remaining en* with a fe80:: IPv6
# default route in netstat.
CANDIDATE_IFS=()
while read -r iface; do
  [[ -z "$iface" ]] && continue
  CANDIDATE_IFS+=("$iface")
done < <(
  {
    /usr/sbin/scutil --nwi 2>/dev/null | /usr/bin/awk '
      /^Network interfaces:/ {
        for (i = 3; i <= NF; i++) {
          if ($i ~ /^en[0-9]+$/) print $i
        }
      }
    '
    /usr/sbin/netstat -rn -f inet6 | /usr/bin/awk '
      $1 == "default" && $2 ~ /^fe80::/ && $4 ~ /^en[0-9]+$/ {
        print $4
      }
    '
  } | /usr/bin/awk '!seen[$0]++'
)

TARGET_GW=""
TARGET_IF=""
TARGET_DEFAULT_FLAGS=""

for iface in ${CANDIDATE_IFS[@]+"${CANDIDATE_IFS[@]}"}; do
  if_info="$(/sbin/ifconfig "$iface" 2>/dev/null || true)"
  # Require interface link active
  echo "$if_info" | /usr/bin/grep -q 'status: active' || continue
  # Require at least one non-deprecated, non-tentative, non-duplicated global unicast IPv6 (2000::/3)
  echo "$if_info" | /usr/bin/awk '
    /inet6 [23][0-9a-fA-F]{3}:/ && !/deprecated/ && !/tentative/ && !/duplicated/ {
      found = 1
      exit
    }
    END { exit !found }
  ' || continue

  # Find its fe80:: IPv6 default route and flags
  gw_and_flags="$(
    /usr/sbin/netstat -rn -f inet6 | /usr/bin/awk -v target="$iface" '
      $1 == "default" && $2 ~ /^fe80::/ && $4 == target {
        print $2, $3
        exit
      }
    '
  )"
  [[ -z "$gw_and_flags" ]] && continue

  TARGET_IF="$iface"
  TARGET_GW="${gw_and_flags%% *}"
  TARGET_DEFAULT_FLAGS="${gw_and_flags#* }"
  break
done

# Inspect current non-scoped 2000::/3 route (if any)
CURRENT_ROUTE="$(
  /usr/sbin/netstat -rn -f inet6 | /usr/bin/awk '
    $1 == "2000::/3" && $3 !~ /I/ {
      print $2, $4
      exit
    }
  '
)"

# Detect active IPv4 TUN VPN (e.g. Clash Verge / Mihomo / sing-box utun* using
# split routes such as 1/8 or 128.0/1, or a non-scoped utun default route) even
# when the VPN does not demote the physical IPv6 default route to scoped (I).
ACTIVE_TUN_IF="$(
  /usr/sbin/netstat -rn -f inet | /usr/bin/awk '
    ($1 == "1" || $1 == "1.0.0.0/8" || $1 == "128.0/1" || $1 == "128.0.0.0/1" || ($1 == "default" && $3 !~ /I/)) && $4 ~ /^utun[0-9]+$/ {
      print $4
      exit
    }
  '
)"

# Detect whether a root-owned Tailscale daemon (UID 0) is running:
#   - Standalone macOS app: io.tailscale.ipn.macsys.network-extension
#   - Homebrew / CLI daemon: tailscaled
# Absent (or App Store sandboxed UID 501) -> strict pure-anti-leak mode.
TAILSCALE_ROOT_ACTIVE=0
if /bin/ps -axo uid=,comm= 2>/dev/null | /usr/bin/awk '
  $1 == 0 && ($2 ~ /io\.tailscale\.ipn\.macsys\.network-extension/ || $2 ~ /(^|\/)tailscaled$/) {
    found = 1
  }
  END { exit !found }
'; then
  TAILSCALE_ROOT_ACTIVE=1
fi

# Inspect current pf anchor rules (if pf is accessible)
CURRENT_PF_RULES="$(/sbin/pfctl -a "$PF_ANCHOR" -s rules 2>/dev/null || true)"

clear_pf_guard() {
  local reason="$1"
  if [[ -n "$CURRENT_PF_RULES" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: would flush pf anchor $PF_ANCHOR ($reason)"
    else
      /sbin/pfctl -a "$PF_ANCHOR" -F rules >/dev/null 2>&1 || true
      : > "$PF_ANCHOR_FILE" 2>/dev/null || true
      log "Flushed pf anchor $PF_ANCHOR ($reason)"
    fi
  fi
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
# keeping com.local.claude-guard BEFORE com.local.ipv6-guard when present.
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
    local include_claude=0
    if [[ -f "$CLAUDE_ANCHOR_FILE" || -x /usr/local/libexec/claude-pf-guard.sh ]]; then
      include_claude=1
      if [[ ! -f "$CLAUDE_ANCHOR_FILE" ]]; then
        : > "$CLAUDE_ANCHOR_FILE"
        /usr/sbin/chown root:wheel "$CLAUDE_ANCHOR_FILE" 2>/dev/null || true
        /bin/chmod 0644 "$CLAUDE_ANCHOR_FILE" 2>/dev/null || true
      fi
    fi

    local tmp_pf="${PF_CONF}.tmp.$$"
    /usr/bin/grep -v -E "(# Local Claude/Anthropic direct-egress guard|# Local IPv6 leak guard|${CLAUDE_ANCHOR}|${PF_ANCHOR})" "$PF_CONF" \
      | /usr/bin/awk '{ lines[NR] = $0 } END { n = NR; while (n > 0 && lines[n] ~ /^[[:space:]]*$/) n--; for (i = 1; i <= n; i++) print lines[i] }' > "$tmp_pf"

    if [[ "$include_claude" -eq 1 ]]; then
      cat >> "$tmp_pf" <<EOF

# Local Claude/Anthropic direct-egress guard (always block non-tunnel traffic to Claude/Anthropic)
anchor "${CLAUDE_ANCHOR}"
load anchor "${CLAUDE_ANCHOR}" from "${CLAUDE_ANCHOR_FILE}"
EOF
    fi
    cat >> "$tmp_pf" <<EOF

# Local IPv6 leak guard (allow root/Tailscale only on physical en* when VPN active)
anchor "${PF_ANCHOR}"
load anchor "${PF_ANCHOR}" from "${PF_ANCHOR_FILE}"
EOF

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

ensure_pf_guard() {
  local iface="$1"
  local desired_rules
  local mode_desc
  if [[ "$TAILSCALE_ROOT_ACTIVE" -eq 1 ]]; then
    mode_desc="Tailscale coexistence: allow root (UID 0) only for 2000::/3 TCP/UDP"
    desired_rules="$(cat <<EOF
pass out quick on ${iface} inet6 proto tcp from any to 2000::/3 user = 0 flags S/SA keep state
pass out quick on ${iface} inet6 proto udp from any to 2000::/3 user = 0 keep state
block return out quick on ${iface} inet6 proto tcp from any to 2000::/3
block return out quick on ${iface} inet6 proto udp from any to 2000::/3
EOF
)"
  else
    mode_desc="pure anti-leak: block all outbound 2000::/3 TCP/UDP (no root Tailscale active)"
    desired_rules="$(cat <<EOF
block return out quick on ${iface} inet6 proto tcp from any to 2000::/3
block return out quick on ${iface} inet6 proto udp from any to 2000::/3
EOF
)"
  fi

  local pf_enabled=0
  if /sbin/pfctl -s info 2>/dev/null | /usr/bin/grep -q '^Status: Enabled'; then
    pf_enabled=1
  fi

  local anchor_attached=0
  if /sbin/pfctl -s anchors 2>/dev/null | /usr/bin/grep -qx "$PF_ANCHOR"; then
    anchor_attached=1
  fi

  if [[ "$CURRENT_PF_RULES" == "$desired_rules" && "$pf_enabled" -eq 1 && "$anchor_attached" -eq 1 ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: pf anchor $PF_ANCHOR already active and attached for $iface ($mode_desc)"
    fi
    return 0
  fi

  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: would load pf anchor $PF_ANCHOR for $iface ($mode_desc), ensure $PF_CONF attaches it, and ensure pf enabled"
    return 0
  fi

  if [[ ! -f "$PF_ANCHOR_FILE" ]] && [[ -d /etc/pf.anchors ]]; then
    : > "$PF_ANCHOR_FILE"
  fi
  printf '%s\n' "$desired_rules" > "$PF_ANCHOR_FILE"
  ensure_pf_conf_anchors
  /sbin/pfctl -a "$PF_ANCHOR" -f "$PF_ANCHOR_FILE" >/dev/null 2>&1
  if [[ "$pf_enabled" -eq 0 ]]; then
    /sbin/pfctl -E >/dev/null 2>&1 || true
  fi
  log "Enabled pf IPv6 guard on $iface ($mode_desc)"
}

# Case 1: No active physical interface with valid global IPv6
if [[ -z "$TARGET_GW" ]]; then
  if [[ -n "$CURRENT_ROUTE" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: would delete stale 2000::/3 route ($CURRENT_ROUTE)"
    else
      /sbin/route -n delete -inet6 2000::/3 >/dev/null 2>&1 || true
      log "Removed stale 2000::/3 route (no active valid global IPv6 on en*)"
    fi
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: no active valid global IPv6 on en*, nothing to do"
  fi
  clear_pf_guard "no active global IPv6"
  exit 0
fi

# Case 2: Physical interface IPv6 default route is NOT scoped
if [[ "$TARGET_DEFAULT_FLAGS" != *I* ]]; then
  # Physical en* already has a non-scoped IPv6 default route, so a manual 2000::/3
  # route is unnecessary; remove any leftover 2000::/3 route.
  if [[ -n "$CURRENT_ROUTE" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: physical $TARGET_IF has non-scoped default ($TARGET_DEFAULT_FLAGS); would delete 2000::/3"
    else
      /sbin/route -n delete -inet6 2000::/3 >/dev/null 2>&1 || true
      log "Removed 2000::/3 route ($TARGET_IF has non-scoped default)"
    fi
  fi

  # Case 2a: Split-TUN VPN (e.g. Clash Verge / Mihomo with ipv6: false) is active on utun*
  # Keep pf IPv6 guard enabled so non-root apps/browsers cannot leak real IPv6 over en*
  # while root (Tailscale) continues using native IPv6 via the non-scoped default route.
  if [[ -n "$ACTIVE_TUN_IF" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: IPv4 TUN VPN active on $ACTIVE_TUN_IF (physical $TARGET_IF IPv6 default non-scoped); keeping pf IPv6 guard active"
    fi
    ensure_pf_guard "$TARGET_IF"
    exit 0
  fi

  # Case 2b: No VPN active at all -> flush pf guard and restore normal dual-stack IPv6
  if [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: VPN inactive ($TARGET_IF default flags: $TARGET_DEFAULT_FLAGS), nothing to do"
  fi
  clear_pf_guard "VPN inactive"
  exit 0
fi

# Case 3: VPN is active and demoted physical IPv6 default route to scoped (I)
if [[ "$TAILSCALE_ROOT_ACTIVE" -eq 1 ]]; then
  DESIRED_ROUTE="$TARGET_GW $TARGET_IF"
  if [[ "$CURRENT_ROUTE" == "$DESIRED_ROUTE" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: 2000::/3 already points to $DESIRED_ROUTE (Tailscale coexistence mode)"
    fi
  else
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: would set 2000::/3 -> $TARGET_GW (via $TARGET_IF) for Tailscale coexistence"
    else
      /sbin/route -n delete -inet6 2000::/3 >/dev/null 2>&1 || true
      /sbin/route -n add -inet6 2000::/3 "$TARGET_GW" >/dev/null
      log "Updated 2000::/3 -> $TARGET_GW (via $TARGET_IF) for Tailscale coexistence"
    fi
  fi
else
  # Pure anti-leak mode: no root Tailscale active, so do not inject 2000::/3 route
  if [[ -n "$CURRENT_ROUTE" ]]; then
    if [[ "$DRY_RUN" -eq 1 ]]; then
      log "DRY-RUN: no root Tailscale active; would delete unneeded 2000::/3 route ($CURRENT_ROUTE)"
    else
      /sbin/route -n delete -inet6 2000::/3 >/dev/null 2>&1 || true
      log "Removed 2000::/3 route (no root Tailscale active; pure IPv6 anti-leak mode)"
    fi
  elif [[ "$DRY_RUN" -eq 1 ]]; then
    log "DRY-RUN: VPN active (scoped $TARGET_IF default), no root Tailscale; skipping 2000::/3 route"
  fi
fi

ensure_pf_guard "$TARGET_IF"
