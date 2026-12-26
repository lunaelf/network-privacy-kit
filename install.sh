#!/bin/bash
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "Please run with sudo: sudo bash \"$0\""
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

IPV6_SCRIPT="/usr/local/libexec/ensure-ipv6-route.sh"
IPV6_PLIST="/Library/LaunchDaemons/com.local.ensure-ipv6-route.plist"
CLAUDE_SCRIPT="/usr/local/libexec/claude-pf-guard.sh"
CLAUDE_PLIST="/Library/LaunchDaemons/com.local.claude-guard.plist"
CLAUDE_BIN="/usr/local/bin/claude-guard"

PF_CONF="/etc/pf.conf"
CLAUDE_ANCHOR="com.local.claude-guard"
CLAUDE_ANCHOR_FILE="/etc/pf.anchors/${CLAUDE_ANCHOR}"
CLAUDE_TABLE_FILE="/etc/pf.anchors/${CLAUDE_ANCHOR}.table"
IPV6_ANCHOR="com.local.ipv6-guard"
IPV6_ANCHOR_FILE="/etc/pf.anchors/${IPV6_ANCHOR}"

mkdir -p /etc/pf.anchors /usr/local/libexec /usr/local/bin /var/db

# Install scripts & LaunchDaemon plists
install -o root -g wheel -m 0755 "$SCRIPT_DIR/ensure-ipv6-route.sh" "$IPV6_SCRIPT"
install -o root -g wheel -m 0644 "$SCRIPT_DIR/com.local.ensure-ipv6-route.plist" "$IPV6_PLIST"
install -o root -g wheel -m 0755 "$SCRIPT_DIR/claude-pf-guard.sh" "$CLAUDE_SCRIPT"
install -o root -g wheel -m 0644 "$SCRIPT_DIR/com.local.claude-guard.plist" "$CLAUDE_PLIST"
ln -sf "$CLAUDE_SCRIPT" "$CLAUDE_BIN"

# Clear any quarantine / extended attributes inherited from AirDrop, Taildrop, or zip extraction
xattr -cr "$IPV6_SCRIPT" "$IPV6_PLIST" "$CLAUDE_SCRIPT" "$CLAUDE_PLIST" 2>/dev/null || true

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

echo ""
echo "Installed and started com.local.claude-guard and com.local.ensure-ipv6-route."
echo "CLI shortcut available: claude-guard [status|test|on|off|sync]"
echo ""
echo "=== PF Status ==="
pfctl -s info 2>/dev/null | grep '^Status:' || true
echo ""
echo "=== Active ${CLAUDE_ANCHOR} rules ==="
pfctl -a "$CLAUDE_ANCHOR" -s rules 2>/dev/null | grep -E '^(block|pass out quick on lo0|pass out quick on utun7)' || pfctl -a "$CLAUDE_ANCHOR" -s rules 2>/dev/null || echo "(empty)"
echo ""
echo "=== <claude_blocked> table entries ==="
pfctl -a "$CLAUDE_ANCHOR" -t claude_blocked -T show 2>/dev/null || echo "(empty)"
echo ""
echo "=== Current 2000::/3 route ==="
netstat -rn -f inet6 | grep '^2000::/3' || echo "(not present - check /var/log/ensure-ipv6-route.log)"
echo ""
echo "=== Active ${IPV6_ANCHOR} rules ==="
pfctl -a "$IPV6_ANCHOR" -s rules 2>/dev/null || echo "(empty)"
