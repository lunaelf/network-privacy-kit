#!/bin/bash
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash \"$0\""
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
MACOS_LIBEXEC_DIR="$SCRIPT_DIR/macos/libexec"
MACOS_LAUNCHD_DIR="$SCRIPT_DIR/macos/launchd"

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
IPV6_ANCHOR="com.local.ipv6-guard"
IPV6_ANCHOR_FILE="/etc/pf.anchors/${IPV6_ANCHOR}"

mkdir -p /etc/pf.anchors /usr/local/libexec /usr/local/bin /var/db

# Install scripts & LaunchDaemon plists
install -o root -g wheel -m 0755 "$MACOS_LIBEXEC_DIR/ensure-ipv6-route.sh" "$IPV6_SCRIPT"
install -o root -g wheel -m 0644 "$MACOS_LAUNCHD_DIR/com.local.ensure-ipv6-route.plist" "$IPV6_PLIST"
install -o root -g wheel -m 0755 "$MACOS_LIBEXEC_DIR/claude-pf-guard.sh" "$CLAUDE_SCRIPT"
install -o root -g wheel -m 0644 "$MACOS_LAUNCHD_DIR/com.local.claude-guard.plist" "$CLAUDE_PLIST"
install -o root -g wheel -m 0755 "$MACOS_LIBEXEC_DIR/shadowrocket-watchdog.sh" "$WATCHDOG_SCRIPT"
ln -sf "$CLAUDE_SCRIPT" "$CLAUDE_BIN"
ln -sf "$WATCHDOG_SCRIPT" "$WATCHDOG_BIN"

# Clear any quarantine / extended attributes inherited from AirDrop, Taildrop, or zip extraction
xattr -cr "$IPV6_SCRIPT" "$IPV6_PLIST" "$CLAUDE_SCRIPT" "$CLAUDE_PLIST" "$WATCHDOG_SCRIPT" 2>/dev/null || true

# Seed anchor files before editing/validating /etc/pf.conf
if [[ ! -f "$IPV6_ANCHOR_FILE" ]]; then
  : > "$IPV6_ANCHOR_FILE"
  chown root:wheel "$IPV6_ANCHOR_FILE"
  chmod 0644 "$IPV6_ANCHOR_FILE"
fi

# Generate initial Claude pf anchor + table files (without failing if offline)
rm -f /var/db/claude-guard.paused
"$CLAUDE_SCRIPT" sync --force-refresh || true
if [[ ! -f "$CLAUDE_ANCHOR_FILE" ]]; then
  : > "$CLAUDE_ANCHOR_FILE"
  chown root:wheel "$CLAUDE_ANCHOR_FILE"
  chmod 0644 "$CLAUDE_ANCHOR_FILE"
fi

# Configure /etc/pf.conf idempotently so com.local.claude-guard is evaluated BEFORE
# com.local.ipv6-guard (ensuring even root/UID 0 cannot bypass Claude direct-egress block).
tmp_pf="${PF_CONF}.tmp.$$"
grep -v -E "(# Local Claude/Anthropic direct-egress guard|# Local IPv6 leak guard|${CLAUDE_ANCHOR}|${IPV6_ANCHOR})" "$PF_CONF" \
  | awk '{ lines[NR] = $0 } END { n = NR; while (n > 0 && lines[n] ~ /^[[:space:]]*$/) n--; for (i = 1; i <= n; i++) print lines[i] }' > "$tmp_pf"

cat >> "$tmp_pf" <<EOF

# Local Claude/Anthropic direct-egress guard (always block non-tunnel traffic to Claude/Anthropic)
anchor "${CLAUDE_ANCHOR}"
load anchor "${CLAUDE_ANCHOR}" from "${CLAUDE_ANCHOR_FILE}"

# Local IPv6 leak guard (allow root/Tailscale only on physical en* when VPN active)
anchor "${IPV6_ANCHOR}"
load anchor "${IPV6_ANCHOR}" from "${IPV6_ANCHOR_FILE}"
EOF

pfctl -nvf "$tmp_pf" >/dev/null
if ! cmp -s "$PF_CONF" "$tmp_pf"; then
  cp -p "$PF_CONF" "${PF_CONF}.bak.$(date +%Y%m%d%H%M%S)"
  mv -f "$tmp_pf" "$PF_CONF"
  chown root:wheel "$PF_CONF"
  chmod 0644 "$PF_CONF"
  echo "Updated ${PF_CONF} with ${CLAUDE_ANCHOR} and ${IPV6_ANCHOR}."
else
  rm -f "$tmp_pf"
fi
pfctl -f "$PF_CONF" >/dev/null 2>&1

# Reload both LaunchDaemons cleanly
for label_plist in \
  "com.local.claude-guard:${CLAUDE_PLIST}" \
  "com.local.ensure-ipv6-route:${IPV6_PLIST}"; do
  label="${label_plist%%:*}"
  plist="${label_plist#*:}"
  launchctl bootout "system/${label}" 2>/dev/null || true
  launchctl bootout system "$plist" 2>/dev/null || true
done
sleep 1
for label_plist in \
  "com.local.claude-guard:${CLAUDE_PLIST}" \
  "com.local.ensure-ipv6-route:${IPV6_PLIST}"; do
  label="${label_plist%%:*}"
  plist="${label_plist#*:}"
  launchctl enable "system/${label}" 2>/dev/null || true
  launchctl bootstrap system "$plist"
  launchctl kickstart -k "system/${label}"
done

# Ensure fresh state and kill any pre-existing direct states to Anthropic CIDRs
"$CLAUDE_SCRIPT" on >/dev/null 2>&1 || true

# Install & load user-session LaunchAgent for Shadowrocket auto-recovery watchdog
TARGET_USER="${SUDO_USER:-}"
if [[ -z "$TARGET_USER" || "$TARGET_USER" == "root" ]]; then
  console_user="$(stat -f '%Su' /dev/console 2>/dev/null || true)"
  if [[ -n "$console_user" && "$console_user" != "root" && "$console_user" != "loginwindow" ]]; then
    TARGET_USER="$console_user"
  fi
fi

WATCHDOG_INSTALLED=0
if [[ -n "$TARGET_USER" && "$TARGET_USER" != "root" ]]; then
  TARGET_UID="$(id -u "$TARGET_USER" 2>/dev/null || true)"
  TARGET_GROUP="$(id -gn "$TARGET_USER" 2>/dev/null || echo staff)"
  TARGET_HOME="$(dscl . -read "/Users/${TARGET_USER}" NFSHomeDirectory 2>/dev/null | awk '{print $2}' || true)"
  if [[ -n "$TARGET_UID" && -n "$TARGET_HOME" && -d "$TARGET_HOME" ]]; then
    USER_AGENTS_DIR="${TARGET_HOME}/Library/LaunchAgents"
    USER_LOGS_DIR="${TARGET_HOME}/Library/Logs"
    WATCHDOG_PLIST="${USER_AGENTS_DIR}/${WATCHDOG_LABEL}.plist"
    WATCHDOG_LOG="${USER_LOGS_DIR}/shadowrocket-watchdog.log"

    mkdir -p "$USER_AGENTS_DIR" "$USER_LOGS_DIR"
    chown "${TARGET_USER}:${TARGET_GROUP}" "$USER_AGENTS_DIR" "$USER_LOGS_DIR"

    sed "s|__WATCHDOG_LOG_PATH__|${WATCHDOG_LOG}|g" \
      "$MACOS_LAUNCHD_DIR/com.local.shadowrocket-watchdog.plist" > "$WATCHDOG_PLIST"
    chown "${TARGET_USER}:${TARGET_GROUP}" "$WATCHDOG_PLIST"
    chmod 0644 "$WATCHDOG_PLIST"
    xattr -cr "$WATCHDOG_PLIST" 2>/dev/null || true

    launchctl bootout "gui/${TARGET_UID}/${WATCHDOG_LABEL}" 2>/dev/null || true
    launchctl bootout "gui/${TARGET_UID}" "$WATCHDOG_PLIST" 2>/dev/null || true
    sleep 1
    launchctl enable "gui/${TARGET_UID}/${WATCHDOG_LABEL}" 2>/dev/null || true
    if launchctl bootstrap "gui/${TARGET_UID}" "$WATCHDOG_PLIST" 2>/dev/null; then
      launchctl kickstart -k "gui/${TARGET_UID}/${WATCHDOG_LABEL}" 2>/dev/null || true
      WATCHDOG_INSTALLED=1
    else
      echo "WARN: Could not bootstrap ${WATCHDOG_LABEL} into gui/${TARGET_UID} (user GUI session inactive?)."
      echo "      It will load automatically on next login, or run: launchctl bootstrap gui/\$(id -u) \"$WATCHDOG_PLIST\""
    fi
  fi
fi

echo ""
echo "Installed and started com.local.claude-guard, com.local.ensure-ipv6-route, and ${WATCHDOG_LABEL}."
echo "CLI shortcuts available:"
echo "  claude-guard [status|test|on|off|sync]"
echo "  shadowrocket-watchdog [status|check|reconnect|on|off]"
echo ""
echo "=== PF Status ==="
pfctl -s info 2>/dev/null | grep '^Status:' || true
echo "Main anchors:"
pfctl -s rules 2>/dev/null | grep -E '^[[:space:]]*anchor "com\.local\.' || echo "(none)"
echo ""
echo "=== Active ${CLAUDE_ANCHOR} rules ==="
pfctl -a "$CLAUDE_ANCHOR" -s rules 2>/dev/null | grep -E '^(block|pass out quick on lo0|pass out quick on utun7)' || pfctl -a "$CLAUDE_ANCHOR" -s rules 2>/dev/null || echo "(empty)"
echo ""
echo "=== <claude_blocked> table entries ==="
pfctl -a "$CLAUDE_ANCHOR" -t claude_blocked -T show 2>/dev/null || echo "(empty)"
echo ""
echo "=== IPv6 Guard Mode ==="
if ps -axo uid=,comm= 2>/dev/null | awk '$1 == 0 && ($2 ~ /io\.tailscale\.ipn\.macsys\.network-extension/ || $2 ~ /(^|\/)tailscaled$/) { found = 1 } END { exit !found }'; then
  echo "Mode: Tailscale coexistence (root/UID 0 allowed on 2000::/3; 2000::/3 route managed when VPN scopes en*)"
  echo "Current 2000::/3 route:"
  netstat -rn -f inet6 | grep '^2000::/3' || echo "  (not needed right now — e.g. Clash Verge split-TUN, VPN off, or no global IPv6)"
else
  echo "Mode: Pure anti-leak (no root Tailscale detected; 2000::/3 route not added, all 2000::/3 blocked while VPN active)"
fi
echo ""
echo "=== Active ${IPV6_ANCHOR} rules ==="
pfctl -a "$IPV6_ANCHOR" -s rules 2>/dev/null || echo "(empty — activates automatically whenever Shadowrocket or Clash Verge TUN is active with IPv6)"
if [[ "$WATCHDOG_INSTALLED" -eq 1 ]]; then
  echo ""
  echo "=== Shadowrocket Watchdog (${TARGET_USER}) ==="
  sudo -u "$TARGET_USER" "$WATCHDOG_BIN" status 2>/dev/null || true
fi
echo ""
echo "Tip: After connecting Shadowrocket or Clash Verge Rev, run './scripts/verify.sh' to verify anti-leak protection."
