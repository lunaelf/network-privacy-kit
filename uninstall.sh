#!/bin/bash
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash \"$0\""
  exit 1
fi

IPV6_SCRIPT="/usr/local/libexec/ensure-ipv6-route.sh"
IPV6_PLIST="/Library/LaunchDaemons/com.local.ensure-ipv6-route.plist"
CLAUDE_SCRIPT="/usr/local/libexec/claude-pf-guard.sh"
CLAUDE_PLIST="/Library/LaunchDaemons/com.local.claude-guard.plist"
CLAUDE_BIN="/usr/local/bin/claude-guard"

PF_CONF="/etc/pf.conf"
CLAUDE_ANCHOR="com.local.claude-guard"
CLAUDE_ANCHOR_FILE="/etc/pf.anchors/${CLAUDE_ANCHOR}"
CLAUDE_TABLE_FILE="/etc/pf.anchors/${CLAUDE_ANCHOR}.table"
CLAUDE_DYNAMIC_CACHE="/etc/pf.anchors/${CLAUDE_ANCHOR}.dynamic"
IPV6_ANCHOR="com.local.ipv6-guard"
IPV6_ANCHOR_FILE="/etc/pf.anchors/${IPV6_ANCHOR}"

launchctl bootout system/com.local.claude-guard 2>/dev/null || true
launchctl bootout system "$CLAUDE_PLIST" 2>/dev/null || true
launchctl bootout system/com.local.ensure-ipv6-route 2>/dev/null || true
launchctl bootout system "$IPV6_PLIST" 2>/dev/null || true

rm -f "$CLAUDE_PLIST" "$CLAUDE_SCRIPT" "$CLAUDE_BIN"
rm -f "$IPV6_PLIST" "$IPV6_SCRIPT"
rm -f /var/db/claude-guard.paused /var/db/claude-guard.last-refresh

route -n delete -inet6 2000::/3 >/dev/null 2>&1 || true

# Flush and remove both pf anchors
pfctl -a "$CLAUDE_ANCHOR" -F rules >/dev/null 2>&1 || true
pfctl -a "$CLAUDE_ANCHOR" -t claude_blocked -T flush >/dev/null 2>&1 || true
pfctl -a "$IPV6_ANCHOR" -F rules >/dev/null 2>&1 || true
rm -f "$CLAUDE_ANCHOR_FILE" "$CLAUDE_TABLE_FILE" "$CLAUDE_DYNAMIC_CACHE" "$IPV6_ANCHOR_FILE"

if grep -q -E "(${CLAUDE_ANCHOR}|${IPV6_ANCHOR})" "$PF_CONF"; then
  tmp_pf="${PF_CONF}.tmp.$$"
  grep -v -E "(# Local Claude/Anthropic direct-egress guard|# Local IPv6 leak guard|${CLAUDE_ANCHOR}|${IPV6_ANCHOR})" "$PF_CONF" \
    | awk '{ lines[NR] = $0 } END { n = NR; while (n > 0 && lines[n] ~ /^[[:space:]]*$/) n--; for (i = 1; i <= n; i++) print lines[i] }' > "$tmp_pf"
  pfctl -nvf "$tmp_pf" >/dev/null
  mv -f "$tmp_pf" "$PF_CONF"
  chown root:wheel "$PF_CONF"
  chmod 0644 "$PF_CONF"
  pfctl -f "$PF_CONF" >/dev/null 2>&1 || true
fi

echo "Uninstalled com.local.claude-guard and com.local.ensure-ipv6-route, removed 2000::/3 route, and cleaned up pf anchors."
