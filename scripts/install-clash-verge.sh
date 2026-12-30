#!/bin/bash
set -euo pipefail

# Install network-privacy-kit's Clash Verge Rev Global Extend Script (`Script.js`).
# If `.env` exists, automatically renders `clash-verge/global-script.local.js` (with TUN_BYPASS_IPS)
# first and installs the rendered copy; otherwise installs `clash-verge/global-script.js`.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

ENV_FILE=""
DATA_DIR=""
USE_JSDELIVR=0
FIX_IPV6=0
DRY_RUN=0

usage() {
  cat <<'USAGE'
Usage: ./scripts/install-clash-verge.sh [OPTIONS]

Options:
  --env FILE        Path to .env file (default: ./.env if it exists)
  --data-dir DIR    Clash Verge Rev data directory (auto-detected by default)
  --jsdelivr        Use jsDelivr CDN mirror instead of raw.githubusercontent.com for rule-providers
  --fix-ipv6        Also set `ipv6: false` in Clash Verge's config.yaml (matches Shadowrocket ipv6 = false)
  --dry-run         Show what would be done without modifying Clash Verge files
  -h, --help        Show this help message
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --env)
      [[ $# -ge 2 ]] || { echo "ERROR: --env requires a file path" >&2; exit 2; }
      ENV_FILE="$2"
      shift 2
      ;;
    --data-dir)
      [[ $# -ge 2 ]] || { echo "ERROR: --data-dir requires a directory path" >&2; exit 2; }
      DATA_DIR="$2"
      shift 2
      ;;
    --jsdelivr)
      USE_JSDELIVR=1
      shift
      ;;
    --fix-ipv6)
      FIX_IPV6=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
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

# 1. Detect Clash Verge Rev data directory
if [[ -z "$DATA_DIR" ]]; then
  for candidate in \
    "$HOME/Library/Application Support/io.github.clash-verge-rev.clash-verge-rev" \
    "$HOME/.local/share/io.github.clash-verge-rev.clash-verge-rev" \
    "$HOME/.config/clash-verge"; do
    if [[ -d "$candidate" ]]; then
      DATA_DIR="$candidate"
      break
    fi
  done
fi

if [[ -z "$DATA_DIR" || ! -d "$DATA_DIR" ]]; then
  echo "ERROR: Clash Verge Rev data directory not found. Launch Clash Verge once or pass --data-dir DIR." >&2
  exit 1
fi

PROFILES_DIR="$DATA_DIR/profiles"
TARGET_SCRIPT="$PROFILES_DIR/Script.js"

# 2. Render local script if .env exists
if [[ -n "$ENV_FILE" ]]; then
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "ERROR: Specified env file not found: $ENV_FILE" >&2
    exit 1
  fi
elif [[ -f "$ROOT_DIR/.env" ]]; then
  ENV_FILE="$ROOT_DIR/.env"
fi

SRC_SCRIPT="$ROOT_DIR/clash-verge/global-script.js"
if [[ -n "$ENV_FILE" ]]; then
  "$SCRIPT_DIR/render-modules.sh" "$ENV_FILE"
  if [[ -f "$ROOT_DIR/clash-verge/global-script.local.js" ]]; then
    SRC_SCRIPT="$ROOT_DIR/clash-verge/global-script.local.js"
  fi
fi

if [[ ! -f "$SRC_SCRIPT" ]]; then
  echo "ERROR: Source script not found: $SRC_SCRIPT" >&2
  exit 1
fi

echo "Source script : $SRC_SCRIPT"
echo "Target script : $TARGET_SCRIPT"
if [[ "$USE_JSDELIVR" -eq 1 ]]; then
  echo "Rule mirror   : jsDelivr CDN (cdn.jsdelivr.net)"
else
  echo "Rule mirror   : GitHub Raw (raw.githubusercontent.com via PROXY)"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
  echo "[dry-run] Would back up $TARGET_SCRIPT (if present) and install $SRC_SCRIPT"
  exit 0
fi

mkdir -p "$PROFILES_DIR"

if [[ -f "$TARGET_SCRIPT" ]] && ! cmp -s "$SRC_SCRIPT" "$TARGET_SCRIPT"; then
  BACKUP="${TARGET_SCRIPT}.bak.$(date '+%Y%m%d%H%M%S')"
  cp -p "$TARGET_SCRIPT" "$BACKUP"
  echo "Backed up old : $BACKUP"
fi

TMP_OUT="${TARGET_SCRIPT}.tmp.$$"
if [[ "$USE_JSDELIVR" -eq 1 ]]; then
  sed 's|https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo|https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo|g' "$SRC_SCRIPT" > "$TMP_OUT"
else
  cp "$SRC_SCRIPT" "$TMP_OUT"
fi
mv -f "$TMP_OUT" "$TARGET_SCRIPT"
echo "Installed     : $TARGET_SCRIPT"

# 3. Check Clash Verge GUI settings that can override Global Script
CONFIG_YAML="$DATA_DIR/config.yaml"
VERGE_YAML="$DATA_DIR/verge.yaml"

if [[ -f "$CONFIG_YAML" ]] && grep -qE '^ipv6:[[:space:]]*true' "$CONFIG_YAML"; then
  if [[ "$FIX_IPV6" -eq 1 ]]; then
    cp -p "$CONFIG_YAML" "${CONFIG_YAML}.bak.$(date '+%Y%m%d%H%M%S')"
    sed -i '' -E 's/^ipv6:[[:space:]]*true/ipv6: false/' "$CONFIG_YAML"
    echo "Updated       : $CONFIG_YAML (ipv6: false)"
  else
    echo ""
    echo "NOTICE: $CONFIG_YAML currently has 'ipv6: true'."
    echo "        Clash Verge Rev's top-level Clash Settings can re-apply ipv6: true after Script.js."
    echo "        Turn OFF 'IPv6' in Clash Verge -> Settings -> Clash Settings (or re-run with --fix-ipv6)."
  fi
fi

if [[ -f "$VERGE_YAML" ]] && grep -qE '^enable_dns_settings:[[:space:]]*true' "$VERGE_YAML"; then
  echo ""
  echo "NOTICE: $VERGE_YAML has 'enable_dns_settings: true'."
  echo "        Disable Clash Verge's GUI DNS Override so Script.js's anti-leak Split DoH is not overwritten."
fi

echo ""
echo "Next steps in Clash Verge Rev:"
echo "  1. Open Clash Verge -> Profiles -> Reactivate Profiles (or restart Clash Verge)."
echo "  2. In Settings -> System Setting -> Tun Mode: turn ON and set DNS Mode = Native (critical on macOS to prevent en* DNS/IPv6 leaks)."
echo "  3. In Settings -> Clash Setting: keep DNS Overwrite OFF and IPv6 OFF."
echo "  4. If using TUN_BYPASS_IPS, add those CIDRs to Tun Mode -> Route Exclude Address (NEVER add 100.64.0.0/10)."
