#!/bin/bash
set -euo pipefail

# One-click anti-leak verification script for network-privacy-kit (macOS).
# Automatically detects:
#   - Active proxy client (Shadowrocket vs Clash Verge Rev)
#   - Tailscale mode (UID 0 Standalone coexistence vs Pure anti-leak without Tailscale)
#   - Network IPv6 availability
#
# Run without sudo for user-space checks, or with sudo for full kernel pfctl +
# root Tailscale netcheck verification:
#   ./scripts/verify.sh
#   sudo ./scripts/verify.sh

export PATH="/usr/local/bin:/opt/homebrew/bin:/usr/sbin:/sbin:/usr/bin:/bin:$PATH"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

PASS_COUNT=0
WARN_COUNT=0
FAIL_COUNT=0
SKIP_COUNT=0

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf '  [PASS] %s\n' "$*"
}

warn() {
  WARN_COUNT=$((WARN_COUNT + 1))
  printf '  [WARN] %s\n' "$*"
}

fail() {
  FAIL_COUNT=$((FAIL_COUNT + 1))
  printf '  [FAIL] %s\n' "$*"
}

skip() {
  SKIP_COUNT=$((SKIP_COUNT + 1))
  printf '  [SKIP] %s\n' "$*"
}

usage() {
  cat <<'USAGE'
Usage: ./scripts/verify.sh [OPTIONS]

Auto-detects Shadowrocket / Clash Verge Rev and whether Tailscale is active,
then verifies DNS hijack, IPv6 leak protection, pf anchors, Claude direct-egress
guard, and (if active) Tailscale coexistence.

Options:
  -h, --help    Show this help message

Tip: Run with `sudo ./scripts/verify.sh` to include live kernel `pfctl` checks
     (and `tailscale netcheck` when Tailscale is active).
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

if [[ "$(uname -s)" != "Darwin" ]]; then
  echo "ERROR: scripts/verify.sh is intended for macOS." >&2
  exit 1
fi

# Resolve non-root user for user-space tests when invoked via sudo
NON_ROOT_USER=""
if [[ "$EUID" -eq 0 ]]; then
  if [[ -n "${SUDO_USER:-}" && "${SUDO_USER}" != "root" ]]; then
    NON_ROOT_USER="$SUDO_USER"
  else
    console_user="$(stat -f '%Su' /dev/console 2>/dev/null || true)"
    if [[ -n "$console_user" && "$console_user" != "root" && "$console_user" != "loginwindow" ]]; then
      NON_ROOT_USER="$console_user"
    fi
  fi
fi

run_as_user() {
  if [[ "$EUID" -eq 0 && -n "$NON_ROOT_USER" ]]; then
    sudo -u "$NON_ROOT_USER" "$@"
  else
    "$@"
  fi
}

# 1. Detect environment
PHYS_IF=""
PHYS_HAS_IPV6=0
PHYS_IPV6_SCOPED=0

while read -r iface; do
  [[ -z "$iface" ]] && continue
  if_info="$(/sbin/ifconfig "$iface" 2>/dev/null || true)"
  echo "$if_info" | /usr/bin/grep -q 'status: active' || continue
  if [[ -z "$PHYS_IF" ]]; then
    PHYS_IF="$iface"
  fi
  if echo "$if_info" | /usr/bin/awk '
    /inet6 [23][0-9a-fA-F]{3}:/ && !/deprecated/ && !/tentative/ && !/duplicated/ { found=1 }
    END { exit !found }
  '; then
    gw_flags="$(/usr/sbin/netstat -rn -f inet6 | /usr/bin/awk -v t="$iface" '!found && $1=="default" && $2~/^fe80::/ && $4==t { print $3; found=1 }')"
    if [[ -n "$gw_flags" ]]; then
      PHYS_IF="$iface"
      PHYS_HAS_IPV6=1
      [[ "$gw_flags" == *I* ]] && PHYS_IPV6_SCOPED=1
      break
    fi
  fi
done < <(
  {
    /usr/sbin/scutil --nwi 2>/dev/null | /usr/bin/awk '/^Network interfaces:/ { for (i=3; i<=NF; i++) if ($i ~ /^en[0-9]+$/) print $i }'
    /usr/sbin/netstat -rn -f inet6 | /usr/bin/awk '$1=="default" && $2~/^fe80::/ && $4~/^en[0-9]+$/ { print $4 }'
  } | /usr/bin/awk '!seen[$0]++'
)
[[ -z "$PHYS_IF" ]] && PHYS_IF="en0"

# Detect proxy client(s)
SR_CONNECTED=0
sr_status="$(/usr/sbin/scutil --nc status Shadowrocket 2>/dev/null | /usr/bin/awk 'NR==1 { print }' || true)"
if [[ "$sr_status" == "Connected" ]]; then
  SR_CONNECTED=1
fi

CLASH_ACTIVE=0
CLASH_TUN_IF=""
if /sbin/ifconfig utun1024 >/dev/null 2>&1; then
  CLASH_ACTIVE=1
  CLASH_TUN_IF="utun1024"
elif pgrep -x "clash-verge" >/dev/null 2>&1; then
  split_tun="$(/usr/sbin/netstat -rn -f inet | /usr/bin/awk '!found && ($1=="1" || $1=="1.0.0.0/8" || $1=="128.0/1" || $1=="128.0.0.0/1") && $4~/^utun[0-9]+$/ { print $4; found=1 }')"
  if [[ -n "$split_tun" ]]; then
    CLASH_ACTIVE=1
    CLASH_TUN_IF="$split_tun"
  fi
fi

ANY_VPN_ACTIVE=0
ACTIVE_TUN_IF="$(/usr/sbin/netstat -rn -f inet | /usr/bin/awk '!found && ($1=="1" || $1=="1.0.0.0/8" || $1=="128.0/1" || $1=="128.0.0.0/1" || ($1=="default" && $3!~/I/)) && $4~/^utun[0-9]+$/ { print $4; found=1 }')"
if [[ "$SR_CONNECTED" -eq 1 || "$CLASH_ACTIVE" -eq 1 || "$PHYS_IPV6_SCOPED" -eq 1 || -n "$ACTIVE_TUN_IF" ]]; then
  ANY_VPN_ACTIVE=1
fi

# Detect Tailscale
TAILSCALE_ROOT_ACTIVE=0
TAILSCALE_SANDBOX_ACTIVE=0
if /bin/ps -axo uid=,comm= 2>/dev/null | /usr/bin/awk '
  $1 == 0 && ($2 ~ /io\.tailscale\.ipn\.macsys\.network-extension/ || $2 ~ /(^|\/)tailscaled$/) { found=1 }
  END { exit !found }
'; then
  TAILSCALE_ROOT_ACTIVE=1
elif /bin/ps -axo uid=,comm= 2>/dev/null | /usr/bin/awk '
  $1 != 0 && $2 ~ /IPNExtension/ { found=1 }
  END { exit !found }
'; then
  TAILSCALE_SANDBOX_ACTIVE=1
fi

echo "=== network-privacy-kit Environment ==="
echo "Physical interface : ${PHYS_IF} (global IPv6: $([[ "$PHYS_HAS_IPV6" -eq 1 ]] && echo "yes" || echo "no"))"
if [[ "$SR_CONNECTED" -eq 1 && "$CLASH_ACTIVE" -eq 1 ]]; then
  echo "Proxy client       : Shadowrocket AND Clash Verge Rev (${CLASH_TUN_IF}) — BOTH ACTIVE!"
elif [[ "$SR_CONNECTED" -eq 1 ]]; then
  echo "Proxy client       : Shadowrocket (Connected)"
elif [[ "$CLASH_ACTIVE" -eq 1 ]]; then
  echo "Proxy client       : Clash Verge Rev (${CLASH_TUN_IF})"
elif [[ -n "$ACTIVE_TUN_IF" ]]; then
  echo "Proxy client       : Generic TUN VPN (${ACTIVE_TUN_IF})"
else
  echo "Proxy client       : None detected (VPN disconnected)"
fi

if [[ "$TAILSCALE_ROOT_ACTIVE" -eq 1 ]]; then
  echo "Tailscale mode     : Tailscale coexistence (UID 0 Standalone/tailscaled active)"
elif [[ "$TAILSCALE_SANDBOX_ACTIVE" -eq 1 ]]; then
  echo "Tailscale mode     : App Store sandboxed (UID != 0) — NOT compatible with root IPv6 coexistence!"
else
  echo "Tailscale mode     : Pure anti-leak (no Tailscale active)"
fi
echo "Privilege level    : $([[ "$EUID" -eq 0 ]] && echo "root (full kernel pfctl checks enabled)" || echo "user (run with sudo for live pfctl checks)")"

echo ""
echo "=== 0. Installed Daemon Version Check ==="
DAEMON_OUTDATED=0
DAEMON_MISSING=0
for daemon_name in claude-pf-guard.sh ensure-ipv6-route.sh shadowrocket-watchdog.sh; do
  repo_file="${ROOT_DIR}/macos/libexec/${daemon_name}"
  inst_file="/usr/local/libexec/${daemon_name}"
  if [[ ! -f "$repo_file" ]]; then
    continue
  fi
  if [[ ! -f "$inst_file" ]]; then
    DAEMON_MISSING=$((DAEMON_MISSING + 1))
    warn "Installed daemon missing: ${inst_file} (run 'sudo bash install.sh')"
  elif ! /usr/bin/cmp -s "$repo_file" "$inst_file"; then
    DAEMON_OUTDATED=$((DAEMON_OUTDATED + 1))
    warn "Installed daemon differs from repo: ${inst_file} (re-run 'sudo bash install.sh' to upgrade)"
  fi
done
if (( DAEMON_MISSING == 0 && DAEMON_OUTDATED == 0 )); then
  pass "All installed /usr/local/libexec daemon scripts match current repo"
fi

echo ""
echo "=== 1. Proxy & DNS Anti-Leak ==="
if [[ "$SR_CONNECTED" -eq 1 && "$CLASH_ACTIVE" -eq 1 ]]; then
  warn "Both Shadowrocket and Clash Verge Rev TUN appear active; disable one to avoid routing conflicts."
fi

if [[ "$ANY_VPN_ACTIVE" -eq 0 ]]; then
  warn "No active proxy VPN/TUN detected — connect Shadowrocket or Clash Verge Rev before verifying DNS/IPv6 leak protection."
else
  for resolver in 9.9.9.9 223.5.5.5; do
    ans="$(/usr/bin/dig +time=2 +tries=2 "@${resolver}" google.com A +short 2>/dev/null | /usr/bin/awk 'NR==1 { print }' || true)"
    if [[ "$ans" == 198.18.* ]]; then
      pass "UDP 53 hijack @${resolver} -> Fake-IP (${ans})"
    elif [[ -n "$ans" ]]; then
      fail "UDP 53 @${resolver} returned real IP (${ans}) instead of Fake-IP 198.18.x.x (DNS leak risk!)"
    else
      fail "UDP 53 hijack check @${resolver} timed out / empty response"
    fi
  done

  if [[ "$CLASH_ACTIVE" -eq 1 ]]; then
    if /sbin/ifconfig "$CLASH_TUN_IF" 2>/dev/null | /usr/bin/grep -q 'UP'; then
      pass "Clash Verge TUN interface ${CLASH_TUN_IF} is UP"
    else
      fail "Clash Verge TUN interface ${CLASH_TUN_IF} is not UP"
    fi

    if /usr/sbin/scutil --dns 2>/dev/null | /usr/bin/awk '
      /^resolver #1/ { in_r1=1; next }
      /^resolver #/  { in_r1=0 }
      in_r1 && /nameserver\[0\] : 198\.18\.0\.2/ { found=1 }
      END { exit !found }
    '; then
      pass "Clash Verge Native DNS active (resolver #1 -> 198.18.0.2)"
    else
      fail "Clash Verge resolver #1 is NOT 198.18.0.2 (run './scripts/install-clash-verge.sh' to enforce tun.dns-mode: native)"
    fi
  fi
fi

echo ""
echo "=== 2. IPv6 Leak Protection ==="
if [[ "$PHYS_HAS_IPV6" -eq 0 ]]; then
  skip "No active global IPv6 (2000::/3) on ${PHYS_IF}; IPv6 leak checks not applicable on this network"
elif [[ "$ANY_VPN_ACTIVE" -eq 0 ]]; then
  skip "VPN is disconnected; IPv6 guard stays idle when VPN is off"
else
  if [[ "$EUID" -eq 0 && -z "$NON_ROOT_USER" ]]; then
    skip "Cannot determine non-root user to test non-root curl -6"
  else
    if run_as_user /usr/bin/curl -6 -g -sk --max-time 2 'https://[2400:3200::1]/' >/dev/null 2>&1; then
      fail "Non-root curl -6 to [2400:3200::1] SUCCEEDED (IPv6 leak!)"
    else
      pass "Non-root public IPv6 blocked (curl -6 to [2400:3200::1] failed as expected)"
    fi
  fi

  if [[ "$EUID" -eq 0 ]]; then
    ipv6_rules="$(/sbin/pfctl -a com.local.ipv6-guard -s rules 2>/dev/null || true)"
    rule_count="$(printf '%s\n' "$ipv6_rules" | /usr/bin/grep -c '2000::/3' || true)"
    route_2000="$(/usr/sbin/netstat -rn -f inet6 | /usr/bin/awk '!found && $1=="2000::/3" && $3!~/I/ { print $2, $4; found=1 }')"

    if [[ "$TAILSCALE_ROOT_ACTIVE" -eq 1 ]]; then
      if [[ "$rule_count" -eq 4 ]] && printf '%s\n' "$ipv6_rules" | /usr/bin/grep -q 'user = 0'; then
        pass "pf anchor com.local.ipv6-guard active (4 rules, Tailscale UID 0 coexistence mode)"
      else
        fail "pf anchor com.local.ipv6-guard expected 4 rules (user = 0 allow + block), found ${rule_count}"
      fi
      if [[ "$PHYS_IPV6_SCOPED" -eq 1 ]]; then
        if [[ -n "$route_2000" ]]; then
          pass "2000::/3 route active for Tailscale P2P (${route_2000})"
        else
          fail "Physical IPv6 default is scoped and Tailscale is active, but 2000::/3 route is missing"
        fi
      else
        pass "Physical IPv6 default is non-scoped (Clash Verge split-TUN); 2000::/3 route not needed"
      fi
    else
      if [[ "$rule_count" -eq 2 ]] && ! printf '%s\n' "$ipv6_rules" | /usr/bin/grep -q 'user = 0'; then
        pass "pf anchor com.local.ipv6-guard active (2 rules, pure anti-leak mode: all 2000::/3 blocked)"
      elif [[ "$rule_count" -gt 0 ]]; then
        warn "pf anchor com.local.ipv6-guard has ${rule_count} rules (expected 2 in pure anti-leak mode; re-run 'sudo bash install.sh' to update daemon)"
      else
        fail "pf anchor com.local.ipv6-guard is empty while VPN and IPv6 are active!"
      fi
      if [[ -z "$route_2000" ]]; then
        pass "No unneeded 2000::/3 route present (pure anti-leak mode)"
      else
        warn "Stale 2000::/3 route present (${route_2000}) without Tailscale (re-run 'sudo bash install.sh' to update daemon)"
      fi
    fi
  else
    skip "pf anchor com.local.ipv6-guard kernel check (run 'sudo ./scripts/verify.sh')"
  fi
fi

echo ""
echo "=== 3. 24/7 Claude / Anthropic Direct-Egress Guard ==="
if [[ ! -x /usr/local/bin/claude-guard ]]; then
  fail "/usr/local/bin/claude-guard not installed (run 'sudo bash install.sh')"
elif [[ -f /var/db/claude-guard.paused ]]; then
  warn "claude-guard is PAUSED (/var/db/claude-guard.paused exists; run 'sudo claude-guard on')"
else
  if /usr/bin/curl -4 -skI --interface "$PHYS_IF" --max-time 3 https://160.79.104.10 >/dev/null 2>&1; then
    fail "Direct IPv4 to Anthropic (160.79.104.10) via ${PHYS_IF} SUCCEEDED!"
  else
    pass "Direct IPv4 to Anthropic (160.79.104.10) via ${PHYS_IF} blocked"
  fi

  if [[ "$PHYS_HAS_IPV6" -eq 1 ]]; then
    if /usr/bin/curl -6 -g -skI --interface "$PHYS_IF" --max-time 3 'https://[2607:6bc0::10]/' >/dev/null 2>&1; then
      fail "Direct IPv6 to Anthropic (2607:6bc0::10) via ${PHYS_IF} SUCCEEDED!"
    else
      pass "Direct IPv6 to Anthropic (2607:6bc0::10) via ${PHYS_IF} blocked"
    fi
  else
    skip "Direct IPv6 Anthropic check (no global IPv6 on ${PHYS_IF})"
  fi

  if [[ "$ANY_VPN_ACTIVE" -eq 1 ]]; then
    http_code="$(/usr/bin/curl -s -o /dev/null -w '%{http_code}' --max-time 8 https://api.anthropic.com 2>/dev/null || echo '000')"
    if [[ "$http_code" != "000" ]]; then
      pass "https://api.anthropic.com reachable through proxy tunnel (HTTP ${http_code})"
    else
      warn "https://api.anthropic.com unreachable through proxy (check proxy node connectivity)"
    fi
  else
    skip "Proxied https://api.anthropic.com check (VPN disconnected)"
  fi

  if [[ "$EUID" -eq 0 ]]; then
    if /sbin/pfctl -s rules 2>/dev/null | /usr/bin/grep -Eq '^[[:space:]]*anchor "com\.local\.claude-guard"([[:space:]]|$)'; then
      table_cnt="$(/sbin/pfctl -a com.local.claude-guard -t claude_blocked -T show 2>/dev/null | /usr/bin/wc -l | /usr/bin/tr -d ' ')"
      if (( table_cnt >= 6 )); then
        pass "pf anchor com.local.claude-guard attached (<claude_blocked>: ${table_cnt} entries)"
      else
        fail "pf table <claude_blocked> has too few entries (${table_cnt})"
      fi
    else
      fail "pf anchor com.local.claude-guard is NOT attached in kernel (run 'sudo claude-guard sync')"
    fi
  else
    skip "pf anchor com.local.claude-guard kernel check (run 'sudo ./scripts/verify.sh')"
  fi
fi

echo ""
echo "=== 4. Shadowrocket Watchdog ==="
if [[ "$SR_CONNECTED" -eq 1 ]]; then
  if [[ -x /usr/local/bin/shadowrocket-watchdog ]]; then
    if [[ "$EUID" -eq 0 && -z "$NON_ROOT_USER" ]]; then
      skip "Cannot determine user session for shadowrocket-watchdog check"
    else
      target_uid="$(id -u "${NON_ROOT_USER:-$(id -un)}" 2>/dev/null || true)"
      if launchctl print "gui/${target_uid}/com.local.shadowrocket-watchdog" >/dev/null 2>&1; then
        pass "LaunchAgent com.local.shadowrocket-watchdog is loaded"
      else
        warn "LaunchAgent com.local.shadowrocket-watchdog is not loaded in gui/${target_uid}"
      fi
    fi
  else
    warn "/usr/local/bin/shadowrocket-watchdog not installed"
  fi
else
  skip "Shadowrocket not connected (watchdog stays idle automatically)"
fi

echo ""
echo "=== 5. Optional: Tailscale Coexistence ==="
if [[ "$TAILSCALE_SANDBOX_ACTIVE" -eq 1 ]]; then
  warn "Mac App Store sandboxed Tailscale detected (UID != 0). Replace with Standalone version from tailscale.com if you want native IPv6 coexistence."
elif [[ "$TAILSCALE_ROOT_ACTIVE" -eq 0 ]]; then
  skip "Tailscale is not active (optional; pure anti-leak mode active)"
else
  ts_route="$(/usr/sbin/netstat -rn -f inet | /usr/bin/awk '!found && $1 ~ /^100\.64/ { print $1, $3, $4; found=1 }')"
  if [[ -n "$ts_route" ]] && echo "$ts_route" | /usr/bin/awk '$2 !~ /I/ && $3 ~ /^utun[0-9]+$/ { ok=1 } END { exit !ok }'; then
    pass "Tailscale 100.64/10 route exclusively on utun* (${ts_route})"
  else
    fail "Tailscale 100.64/10 route invalid or demoted (${ts_route:-missing}); ensure 100.64.0.0/10 is NOT in TUN exclude list"
  fi

  if [[ -f /etc/resolver/ts.net ]] && /usr/bin/grep -q '100\.100\.100\.100' /etc/resolver/ts.net 2>/dev/null; then
    pass "/etc/resolver/ts.net configured -> 100.100.100.100"
  else
    warn "/etc/resolver/ts.net missing (run: sudo mkdir -p /etc/resolver && printf 'nameserver 100.100.100.100\n' | sudo tee /etc/resolver/ts.net)"
  fi

  TS_BIN="$(command -v tailscale 2>/dev/null || true)"
  if [[ -z "$TS_BIN" && -x /Applications/Tailscale.app/Contents/MacOS/Tailscale ]]; then
    TS_BIN="/Applications/Tailscale.app/Contents/MacOS/Tailscale"
  fi
  if [[ -n "$TS_BIN" ]]; then
    if "$TS_BIN" debug prefs 2>/dev/null | /usr/bin/grep -q '"CorpDNS": false'; then
      pass "Tailscale --accept-dns=false confirmed (zero global DNS conflict)"
    else
      warn "Tailscale AcceptDNS may still be enabled (recommended: tailscale set --accept-dns=false)"
    fi

    if [[ "$PHYS_HAS_IPV6" -eq 1 ]]; then
      if [[ "$EUID" -eq 0 ]]; then
        nc_out="$("$TS_BIN" netcheck 2>/dev/null || true)"
        ipv6_line="$(printf '%s\n' "$nc_out" | /usr/bin/awk '/IPv6:/ { sub(/^[[:space:]]*\*[[:space:]]*/, ""); print; exit }')"
        if printf '%s\n' "$ipv6_line" | /usr/bin/grep -Eq 'IPv6:[[:space:]]*(yes|true)'; then
          pass "Root Tailscale netcheck reports ${ipv6_line}"
        else
          warn "Root Tailscale netcheck did not report IPv6: yes (${ipv6_line:-no IPv6 line}; check router IPv6 or run 'sudo tailscale netcheck')"
        fi
      else
        skip "Root Tailscale IPv6 netcheck (run 'sudo ./scripts/verify.sh')"
      fi
    fi
  else
    skip "tailscale CLI not found in PATH (skipping prefs/netcheck)"
  fi
fi

echo ""
echo "=== Summary ==="
printf 'PASS: %d  |  WARN: %d  |  FAIL: %d  |  SKIP: %d\n' "$PASS_COUNT" "$WARN_COUNT" "$FAIL_COUNT" "$SKIP_COUNT"
echo ""
echo "Browser leak check links:"
echo "  - https://browserleaks.com/dns     (expect proxy-side Cloudflare DNS only)"
echo "  - https://browserleaks.com/webrtc  (expect proxy exit IP only, no ISP IPv4/IPv6)"
echo "  - https://ipleak.net               (expect proxy exit IP, no IPv6 or domestic DNS leak)"

if (( FAIL_COUNT > 0 )); then
  exit 1
fi
