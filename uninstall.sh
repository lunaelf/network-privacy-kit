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
WATCHDOG_SCRIPT="/usr/local/libexec/shadowrocket-watchdog.sh"
WATCHDOG_BIN="/usr/local/bin/shadowrocket-watchdog"
WATCHDOG_LABEL="com.local.shadowrocket-watchdog"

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

# Unload and remove user-session Shadowrocket watchdog LaunchAgent
TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  console_user="$(stat -f '%Su' /dev/console 2>/dev/null || true)"
  if [[ -n "$console_user" && "$console_user" != "root" && "$console_user" != "loginwindow" ]]; then
    TARGET_USER="$console_user"
  fi
fi
if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
  TARGET_UID="$(id -u "$TARGET_USER" 2>/dev/null || true)"
  TARGET_HOME="$(dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)"
  if [[ -n "$TARGET_UID" && -n "$TARGET_HOME" ]]; then
    WATCHDOG_PLIST="${TARGET_HOME}/Library/LaunchAgents/${WATCHDOG_LABEL}.plist"
    launchctl bootout "gui/${TARGET_UID}/${WATCHDOG_LABEL}" 2>/dev/null || true
    launchctl bootout "gui/${TARGET_UID}" "$WATCHDOG_PLIST" 2>/dev/null || true
    rm -f "$WATCHDOG_PLIST"
    rm -rf "${TARGET_HOME}/Library/Application Support/network-privacy-kit/watchdog"
  fi
fi

rm -f "$CLAUDE_PLIST" "$CLAUDE_SCRIPT" "$CLAUDE_BIN"
rm -f "$IPV6_PLIST" "$IPV6_SCRIPT"
rm -f "$WATCHDOG_SCRIPT" "$WATCHDOG_BIN"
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

echo "Uninstalled com.local.claude-guard, com.local.ensure-ipv6-route, and ${WATCHDOG_LABEL}; removed 2000::/3 route and cleaned up pf anchors."
