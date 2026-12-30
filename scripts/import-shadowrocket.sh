#!/bin/bash
set -euo pipefail

# One-click Shadowrocket layered importer for macOS & iOS.
# Keeps the subscribed routing rules (.conf) and standalone privacy modules (.sgmodule) cleanly separated:
#   1. Subscribed routing config: defaults to lazy_group.conf (auto-updating upstream subscription,
#      skippable with --skip-routing / --modules-only if already installed).
#   2. Standalone .sgmodule modules:
#      - macOS: DNS-WebRTC-Protection-macOS.sgmodule (+ TUN-Bypass-Servers-macOS.sgmodule if TUN_BYPASS_IPS is set)
#      - iOS:   DNS-WebRTC-Protection-iOS.sgmodule (with IOS_TAILSCALE_HOSTS from .env, served via LAN QR code)
#
# Local rendered modules (containing personal IPs / Tailnet hosts) are served over an ephemeral
# allowlisted HTTP server (127.0.0.1 for macOS, LAN IP + native CoreImage QR code for iOS)
# so private .env values never leave your local network.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_RAW_BASE="https://raw.githubusercontent.com/lunaelf/network-privacy-kit/main/shadowrocket"
DEFAULT_ROUTING_URL="https://johnshall.github.io/Shadowrocket-ADBlock-Rules-Forever/lazy_group.conf"

PLATFORM="macos"
SKIP_ROUTING=0
ROUTING_ONLY=0
IOS_TAILSCALE_MODE="auto"
USE_REMOTE=0
NO_RECONNECT=0
DRY_RUN=0
ENV_FILE=""
ROUTING_URL="${SHADOWROCKET_ROUTING_URL:-}"
HOST_OVERRIDE=""
PORT_OVERRIDE=0

usage() {
  cat <<'USAGE'
Usage: ./scripts/import-shadowrocket.sh [OPTIONS]

Modes:
  --macos            Import routing config + standalone .sgmodule(s) on macOS (default)
  --ios              Display terminal QR codes to import routing config + iOS .sgmodule on iPhone

Selection:
  --modules-only     Skip routing .conf and only import standalone .sgmodule module(s)
  --skip-routing     Alias for --modules-only
  --routing-only     Only import the subscribed routing .conf (skip .sgmodule modules)
  --routing-url URL  Custom routing .conf subscription URL
                     (default: https://johnshall.github.io/Shadowrocket-ADBlock-Rules-Forever/lazy_group.conf)

Options:
  --with-tailscale   (iOS only) Force-include the 3 built-in TAILSCALE rules in the iOS module
  --no-tailscale     (iOS only) Force-strip the 3 built-in TAILSCALE rules from the iOS module
                     (default: auto-detect from .env IOS_TAILSCALE_HOSTS or local Tailscale)
  --remote           Use GitHub raw URL for DNS-WebRTC-Protection-macOS.sgmodule (enables auto-update;
                     personal .env modules still use local HTTP)
  --env FILE         Path to .env file (default: ./.env if it exists)
  --host IP          (iOS only) Override LAN IP advertised in the module QR code URL
  --port PORT        Override ephemeral HTTP server port (default: random free port)
  --no-reconnect     Skip VPN reconnect prompt after macOS import
  --dry-run          Print resolved items, URLs, and QR codes without opening Shadowrocket
  -h, --help         Show this help message

Examples:
  ./scripts/import-shadowrocket.sh                    # macOS: import lazy_group.conf + macOS .sgmodule(s)
  ./scripts/import-shadowrocket.sh --modules-only     # macOS: keep existing .conf, only import .sgmodule(s)
  ./scripts/import-shadowrocket.sh --remote           # macOS: import lazy_group.conf + GitHub raw DNS module
  ./scripts/import-shadowrocket.sh --ios              # iPhone: QR codes for lazy_group.conf + iOS .sgmodule
  ./scripts/import-shadowrocket.sh --ios --modules-only
  ./scripts/import-shadowrocket.sh --ios --no-tailscale
  ./scripts/import-shadowrocket.sh --ios --with-tailscale
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --macos)
      PLATFORM="macos"
      shift
      ;;
    --ios)
      PLATFORM="ios"
      shift
      ;;
    --modules-only|--skip-routing)
      SKIP_ROUTING=1
      shift
      ;;
    --routing-only)
      ROUTING_ONLY=1
      shift
      ;;
    --routing-url)
      [[ $# -ge 2 ]] || { echo "ERROR: --routing-url requires a URL" >&2; exit 2; }
      ROUTING_URL="$2"
      shift 2
      ;;
    --with-tailscale)
      IOS_TAILSCALE_MODE="on"
      shift
      ;;
    --no-tailscale)
      IOS_TAILSCALE_MODE="off"
      shift
      ;;
    --remote)
      USE_REMOTE=1
      shift
      ;;
    --no-reconnect)
      NO_RECONNECT=1
      shift
      ;;
    --dry-run)
      DRY_RUN=1
      shift
      ;;
    --env)
      [[ $# -ge 2 ]] || { echo "ERROR: --env requires a file path" >&2; exit 2; }
      ENV_FILE="$2"
      shift 2
      ;;
    --host)
      [[ $# -ge 2 ]] || { echo "ERROR: --host requires an IP address" >&2; exit 2; }
      HOST_OVERRIDE="$2"
      shift 2
      ;;
    --port)
      [[ $# -ge 2 ]] || { echo "ERROR: --port requires a port number" >&2; exit 2; }
      [[ "$2" =~ ^[0-9]+$ ]] || { echo "ERROR: Invalid port: $2" >&2; exit 2; }
      PORT_OVERRIDE="$2"
      shift 2
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "ERROR: Unknown option: $1" >&2
      echo "Run '$0 --help' for usage." >&2
      exit 2
      ;;
  esac
done

if [[ "$SKIP_ROUTING" -eq 1 && "$ROUTING_ONLY" -eq 1 ]]; then
  echo "ERROR: --modules-only/--skip-routing and --routing-only cannot be used together." >&2
  exit 2
fi

if [[ "$IOS_TAILSCALE_MODE" != "auto" && "$PLATFORM" != "ios" ]]; then
  echo "WARN: --with-tailscale / --no-tailscale only applies to --ios mode; ignoring." >&2
fi

# 1. Load optional SHADOWROCKET_ROUTING_URL / IOS_TAILSCALE_HOSTS and auto-render .sgmodule files from .env if present
if [[ -n "$ENV_FILE" ]]; then
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "ERROR: Specified env file not found: $ENV_FILE" >&2
    exit 1
  fi
elif [[ -f "$ROOT_DIR/.env" ]]; then
  ENV_FILE="$ROOT_DIR/.env"
fi

ENV_IOS_TAILSCALE_HOSTS=""
if [[ -n "$ENV_FILE" ]]; then
  ENV_IOS_TAILSCALE_HOSTS="$(
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE" 2>/dev/null || true
    printf '%s' "${IOS_TAILSCALE_HOSTS:-}"
  )"
  if [[ -z "$ROUTING_URL" ]]; then
    env_routing_url="$(
      set -a
      # shellcheck disable=SC1090
      source "$ENV_FILE" 2>/dev/null || true
      printf '%s' "${SHADOWROCKET_ROUTING_URL:-}"
    )"
    ROUTING_URL="$env_routing_url"
  fi
  if [[ "$ROUTING_ONLY" -eq 0 ]]; then
    "$SCRIPT_DIR/render-modules.sh" "$ENV_FILE"
  fi
elif [[ "$ROUTING_ONLY" -eq 0 ]]; then
  echo "INFO: No .env found — skipping personal TUN_BYPASS_IPS / IOS_TAILSCALE_HOSTS rendering."
fi

USE_IOS_TAILSCALE=0
if [[ "$PLATFORM" == "ios" ]]; then
  if [[ "$IOS_TAILSCALE_MODE" == "on" ]]; then
    USE_IOS_TAILSCALE=1
  elif [[ "$IOS_TAILSCALE_MODE" == "off" ]]; then
    USE_IOS_TAILSCALE=0
  else
    trimmed_ts_hosts="${ENV_IOS_TAILSCALE_HOSTS#"${ENV_IOS_TAILSCALE_HOSTS%%[![:space:]]*}"}"
    if [[ -n "$trimmed_ts_hosts" ]]; then
      USE_IOS_TAILSCALE=1
      echo "INFO: iOS Tailscale mode auto-enabled (IOS_TAILSCALE_HOSTS configured in .env; pass --no-tailscale to strip)."
    elif [[ -d "/Applications/Tailscale.app" ]] || ps -axo comm= 2>/dev/null | awk '/io\.tailscale\.ipn\.macsys\.network-extension|(^|\/)tailscaled$/ { found = 1 } END { exit !found }'; then
      USE_IOS_TAILSCALE=1
      echo "INFO: iOS Tailscale mode auto-enabled (Tailscale detected on this Mac; pass --no-tailscale if iPhone does not use Tailscale)."
    else
      USE_IOS_TAILSCALE=0
      echo "INFO: No Tailscale detected — auto-stripping built-in TAILSCALE rules from iOS module (pass --with-tailscale to include)."
    fi
  fi
fi

if [[ -z "$ROUTING_URL" ]]; then
  ROUTING_URL="$DEFAULT_ROUTING_URL"
fi

# 2. Prepare staging directory for local allowlisted HTTP serving (never expose repo root or .env)
STAGE_DIR="$(mktemp -d "${TMPDIR:-/tmp}/sr-import.XXXXXX")"
SERVER_PID=""
TAIL_PID=""
FETCH_LOG="${STAGE_DIR}/fetches.log"
PORT_FILE="${STAGE_DIR}/port"

cleanup() {
  if [[ -n "$TAIL_PID" ]] && kill -0 "$TAIL_PID" 2>/dev/null; then
    kill "$TAIL_PID" 2>/dev/null || true
    wait "$TAIL_PID" 2>/dev/null || true
  fi
  if [[ -n "$SERVER_PID" ]] && kill -0 "$SERVER_PID" 2>/dev/null; then
    kill "$SERVER_PID" 2>/dev/null || true
    wait "$SERVER_PID" 2>/dev/null || true
  fi
  rm -rf "$STAGE_DIR" 2>/dev/null || true
}
trap cleanup EXIT
trap 'exit 130' INT TERM

strip_ios_tailscale_module() {
  local src="$1"
  local dst="$2"
  grep -v -E '^(DOMAIN-SUFFIX,ts\.net,TAILSCALE|IP-CIDR,100\.64\.0\.0/10,TAILSCALE|IP-CIDR6,fd7a:115c:a1e0::/48,TAILSCALE|# Route Tailnet traffic via Shadowrocket)' "$src" > "$dst"
}

# Build ordered list of import items:
#   "kind|mode|label|serve_name_or_url|src_desc"
#   kind: conf | module
#   mode: remote | local
ITEMS=()
LOCAL_SERVE_NAMES=()

if [[ "$SKIP_ROUTING" -eq 0 ]]; then
  ITEMS+=("conf|remote|Routing Subscription (.conf)|${ROUTING_URL}|${ROUTING_URL}")
fi

if [[ "$ROUTING_ONLY" -eq 0 ]]; then
  if [[ "$PLATFORM" == "macos" ]]; then
    DNS_MOD="$ROOT_DIR/shadowrocket/DNS-WebRTC-Protection-macOS.sgmodule"
    BYPASS_MOD="$ROOT_DIR/shadowrocket/TUN-Bypass-Servers-macOS.sgmodule"

    if [[ "$USE_REMOTE" -eq 1 ]]; then
      ITEMS+=("module|remote|DNS & WebRTC Protection (macOS)|${REPO_RAW_BASE}/DNS-WebRTC-Protection-macOS.sgmodule|${REPO_RAW_BASE}/DNS-WebRTC-Protection-macOS.sgmodule")
    else
      cp "$DNS_MOD" "$STAGE_DIR/DNS-WebRTC-Protection-macOS.sgmodule"
      LOCAL_SERVE_NAMES+=("DNS-WebRTC-Protection-macOS.sgmodule")
      ITEMS+=("module|local|DNS & WebRTC Protection (macOS)|DNS-WebRTC-Protection-macOS.sgmodule|${DNS_MOD}")
    fi

    if [[ -f "$BYPASS_MOD" ]]; then
      cp "$BYPASS_MOD" "$STAGE_DIR/TUN-Bypass-Servers-macOS.sgmodule"
      LOCAL_SERVE_NAMES+=("TUN-Bypass-Servers-macOS.sgmodule")
      ITEMS+=("module|local|TUN Bypass Servers (macOS)|TUN-Bypass-Servers-macOS.sgmodule|${BYPASS_MOD}")
    fi
  else
    IOS_MOD="$ROOT_DIR/shadowrocket/DNS-WebRTC-Protection-iOS.sgmodule"
    IOS_MOD_TMPL="$ROOT_DIR/shadowrocket/DNS-WebRTC-Protection-iOS.sgmodule.template"
    if [[ -f "$IOS_MOD" ]]; then
      IOS_MOD_SRC="$IOS_MOD"
    else
      sed 's/{{IOS_TAILSCALE_HOST_LINES}}/# (No static Tailscale hosts configured)/' "$IOS_MOD_TMPL" > "$STAGE_DIR/_ios_mod_base.sgmodule"
      IOS_MOD_SRC="$STAGE_DIR/_ios_mod_base.sgmodule"
    fi

    if [[ "$USE_IOS_TAILSCALE" -eq 0 ]]; then
      strip_ios_tailscale_module "$IOS_MOD_SRC" "$STAGE_DIR/DNS-WebRTC-Protection-iOS.sgmodule"
      IOS_MOD_LABEL="DNS & WebRTC Protection (iOS, no-tailscale)"
    else
      cp "$IOS_MOD_SRC" "$STAGE_DIR/DNS-WebRTC-Protection-iOS.sgmodule"
      IOS_MOD_LABEL="DNS & WebRTC Protection (iOS, with-tailscale)"
    fi
    LOCAL_SERVE_NAMES+=("DNS-WebRTC-Protection-iOS.sgmodule")
    ITEMS+=("module|local|${IOS_MOD_LABEL}|DNS-WebRTC-Protection-iOS.sgmodule|${IOS_MOD_SRC}")
  fi
fi

# Helper: detect active physical LAN IPv4 (works even while Shadowrocket + Tailscale VPNs are connected)
detect_lan_ip() {
  if [[ -n "$HOST_OVERRIDE" ]]; then
    printf '%s' "$HOST_OVERRIDE"
    return 0
  fi

  local ip=""
  ip="$(scutil --nwi 2>/dev/null | awk '
    /^IPv4 network interface information/ { in_v4=1; next }
    /^IPv6 network interface information/ { in_v4=0 }
    in_v4 && /^[[:space:]]+en[0-9]+[[:space:]]*:/ { iface=$1; next }
    in_v4 && iface != "" && /^[[:space:]]+address[[:space:]]*:/ {
      print $3
      exit
    }
    in_v4 && /^[[:space:]]+[a-z]+[0-9]+[[:space:]]*:/ { iface="" }
  ')"

  if [[ -z "$ip" ]]; then
    local candidate
    for candidate in en0 en1 en2 en3 en4 en5; do
      ip="$(ipconfig getifaddr "$candidate" 2>/dev/null || true)"
      if [[ -n "$ip" && "$ip" != 169.254.* ]]; then
        break
      fi
      ip=""
    done
  fi

  printf '%s' "$ip"
}

# Helper: print crisp QR code in terminal using native macOS CoreImage (zero external dependencies)
print_qr() {
  local payload="$1"
  local use_ansi="0"
  if [[ -t 1 ]]; then
    use_ansi="1"
  fi

  if command -v osascript >/dev/null 2>&1; then
    QR_PAYLOAD="$payload" QR_ANSI="$use_ansi" osascript -l JavaScript -e '
      ObjC.import("CoreImage");
      ObjC.import("AppKit");
      ObjC.import("stdlib");
      var text = $.getenv("QR_PAYLOAD");
      var useAnsi = $.getenv("QR_ANSI") === "1";
      var data = $.NSString.stringWithString(text).dataUsingEncoding($.NSUTF8StringEncoding);
      var filter = $.CIFilter.filterWithName("CIQRCodeGenerator");
      filter.setValueForKey(data, "inputMessage");
      filter.setValueForKey("M", "inputCorrectionLevel");
      var img = filter.outputImage;
      var rep = $.NSBitmapImageRep.alloc.initWithCIImage(img);
      var w = parseInt(rep.pixelsWide, 10);
      var h = parseInt(rep.pixelsHigh, 10);
      var pad = 2;
      var grid = [];
      for (var y = -pad; y < h + pad; y++) {
        var row = [];
        for (var x = -pad; x < w + pad; x++) {
          if (x < 0 || y < 0 || x >= w || y >= h) {
            row.push(0);
          } else {
            var c = rep.colorAtXY(x, y);
            row.push(Number(c.redComponent) < 0.5 ? 1 : 0);
          }
        }
        grid.push(row);
      }
      var lines = [];
      for (var y = 0; y < grid.length; y += 2) {
        var line = "";
        for (var x = 0; x < grid[0].length; x++) {
          var top = grid[y][x];
          var bot = (y + 1 < grid.length) ? grid[y + 1][x] : 0;
          if (useAnsi) {
            line += (top && bot) ? "█" : (top && !bot) ? "▀" : (!top && bot) ? "▄" : " ";
          } else {
            line += (top && bot) ? " " : (top && !bot) ? "▄" : (!top && bot) ? "▀" : "█";
          }
        }
        if (useAnsi) {
          lines.push("\x1b[107;30m" + line + "\x1b[0m");
        } else {
          lines.push(line);
        }
      }
      lines.join("\n");
    ' 2>/dev/null && return 0
  fi

  if command -v qrencode >/dev/null 2>&1; then
    qrencode -t ANSIUTF8 "$payload" && return 0
  fi

  echo "(QR rendering unavailable; open the shadowrocket:// link directly on iPhone)"
}

# Helper: start ephemeral allowlisted HTTP server
start_http_server() {
  local bind_addr="$1"
  local port="$2"
  shift 2
  local allow_names=("$@")

  if ! command -v python3 >/dev/null 2>&1 || ! python3 --version >/dev/null 2>&1; then
    echo "ERROR: python3 is required for local HTTP serving. Install Xcode CLT / Python 3, or use --remote." >&2
    exit 1
  fi

  : > "$FETCH_LOG"
  python3 - "$bind_addr" "$port" "$STAGE_DIR" "$PORT_FILE" "$FETCH_LOG" "${allow_names[@]}" <<'PY' &
import http.server
import os
import socketserver
import sys
import time

bind_addr = sys.argv[1]
port = int(sys.argv[2])
stage_dir = sys.argv[3]
port_file = sys.argv[4]
fetch_log = sys.argv[5]
allowed = {}
for name in sys.argv[6:]:
    path = os.path.join(stage_dir, name)
    with open(path, "rb") as f:
        allowed["/" + name] = f.read()

class ReusableTCPServer(socketserver.TCPServer):
    allow_reuse_address = True

class Handler(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        clean_path = self.path.split("?", 1)[0]
        if clean_path not in allowed:
            self.send_response(404)
            self.end_headers()
            return
        body = allowed[clean_path]
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body)
        with open(fetch_log, "a", encoding="utf-8") as logf:
            logf.write(f"{time.strftime('%H:%M:%S')} {self.client_address[0]} {clean_path}\n")
            logf.flush()

    def do_HEAD(self):
        clean_path = self.path.split("?", 1)[0]
        if clean_path not in allowed:
            self.send_response(404)
            self.end_headers()
            return
        body = allowed[clean_path]
        self.send_response(200)
        self.send_header("Content-Type", "text/plain; charset=utf-8")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()

    def log_message(self, fmt, *args):
        return

with ReusableTCPServer((bind_addr, port), Handler) as httpd:
    actual_port = httpd.server_address[1]
    with open(port_file, "w", encoding="utf-8") as pf:
        pf.write(str(actual_port))
    httpd.serve_forever()
PY
  SERVER_PID=$!

  local waited=0
  while [[ ! -s "$PORT_FILE" ]]; do
    if ! kill -0 "$SERVER_PID" 2>/dev/null; then
      echo "ERROR: Failed to start temporary HTTP server on ${bind_addr}:${port}" >&2
      exit 1
    fi
    sleep 0.1
    waited=$((waited + 1))
    if (( waited > 50 )); then
      echo "ERROR: Timed out waiting for temporary HTTP server" >&2
      exit 1
    fi
  done
}

build_scheme_url() {
  local kind="$1"
  local target_url="$2"
  if [[ "$kind" == "conf" ]]; then
    printf 'shadowrocket://config/add/%s' "$target_url"
  else
    printf 'shadowrocket://install?module=%s' "$target_url"
  fi
}

wait_for_fetch() {
  local serve_name="$1"
  local timeout_sec="$2"
  local max_ticks=$((timeout_sec * 2))
  local tick=0
  while (( tick < max_ticks )); do
    if grep -q " /${serve_name}$" "$FETCH_LOG" 2>/dev/null; then
      return 0
    fi
    sleep 0.5
    tick=$((tick + 1))
  done
  return 1
}

reconnect_shadowrocket_vpn() {
  if command -v shadowrocket-watchdog >/dev/null 2>&1; then
    echo "Reconnecting Shadowrocket via shadowrocket-watchdog..."
    shadowrocket-watchdog reconnect || true
    return 0
  fi

  local svc="${SHADOWROCKET_VPN_SERVICE:-Shadowrocket}"
  local status
  status="$(scutil --nc status "$svc" 2>/dev/null | head -n 1 || true)"
  if [[ "$status" == "Connected" ]]; then
    echo "Cycling Shadowrocket VPN ($svc)..."
    scutil --nc stop "$svc" 2>/dev/null || true
    sleep 2
    status="$(scutil --nc status "$svc" 2>/dev/null | head -n 1 || true)"
    if [[ "$status" != "Connected" && "$status" != "Connecting" ]]; then
      scutil --nc start "$svc" 2>/dev/null || true
    fi
  else
    echo "Shadowrocket VPN is currently '${status:-Disconnected}'. Connect manually when ready."
  fi
}

# 3. Start ephemeral HTTP server if any local modules need serving
SERVE_HOST=""
SERVE_PORT="$PORT_OVERRIDE"
NEED_LOCAL_SERVER=0
if (( ${#LOCAL_SERVE_NAMES[@]} > 0 )); then
  NEED_LOCAL_SERVER=1
  if [[ "$PLATFORM" == "macos" ]]; then
    SERVE_HOST="127.0.0.1"
    BIND_ADDR="127.0.0.1"
  else
    SERVE_HOST="$(detect_lan_ip)"
    if [[ -z "$SERVE_HOST" ]]; then
      echo "ERROR: Could not detect active LAN IPv4 address. Pass --host <LAN_IP> explicitly." >&2
      exit 1
    fi
    BIND_ADDR="0.0.0.0"
  fi

  if [[ "$DRY_RUN" -eq 0 ]]; then
    start_http_server "$BIND_ADDR" "$PORT_OVERRIDE" "${LOCAL_SERVE_NAMES[@]}"
    SERVE_PORT="$(cat "$PORT_FILE")"
  else
    [[ "$SERVE_PORT" -eq 0 ]] && SERVE_PORT=54321
  fi
fi

# 4. Execute platform flow
total="${#ITEMS[@]}"
if [[ "$PLATFORM" == "macos" ]]; then
  if [[ "$DRY_RUN" -eq 0 && ! -d "/Applications/Shadowrocket.app" ]]; then
    echo "WARN: /Applications/Shadowrocket.app not found; attempting shadowrocket:// URL scheme anyway." >&2
  fi

  echo ""
  echo "=== Shadowrocket macOS Auto-Import (${total} item(s)) ==="
  idx=0
  for item in "${ITEMS[@]}"; do
    idx=$((idx + 1))
    IFS='|' read -r kind mode label ref src_desc <<< "$item"
    if [[ "$mode" == "remote" ]]; then
      target_url="$ref"
    else
      target_url="http://${SERVE_HOST}:${SERVE_PORT}/${ref}"
    fi
    scheme_url="$(build_scheme_url "$kind" "$target_url")"

    echo ""
    echo "[$idx/$total] ${label}"
    echo "        Source: ${src_desc}"
    echo "        URL:    ${scheme_url}"

    if [[ "$DRY_RUN" -eq 1 ]]; then
      continue
    fi

    open "$scheme_url"
    if [[ "$mode" == "local" ]]; then
      echo "        Shadowrocket opened — click Download/Install in Shadowrocket (waiting up to 120s)..."
      if wait_for_fetch "$ref" 120; then
        echo "        [OK] Shadowrocket fetched /${ref}!"
      else
        echo "        [WARN] Did not see Shadowrocket fetch /${ref} within 120s."
      fi
    else
      if [[ "$kind" == "conf" ]]; then
        echo "        Shadowrocket opened — click Download, then select the config -> 'Use Config' (使用配置)."
      else
        echo "        Shadowrocket opened — confirm Module install."
      fi
    fi

    if (( idx < total )) && [[ -t 0 ]]; then
      read -r -p "Press Enter after confirming [$idx/$total] in Shadowrocket to import the next item..." _
    fi
  done

  if [[ "$DRY_RUN" -eq 1 ]]; then
    echo ""
    echo "[dry-run] Would also run: open \"shadowrocket://route/config\""
    exit 0
  fi

  echo ""
  echo "Final checklist inside Shadowrocket (macOS):"
  if [[ "$SKIP_ROUTING" -eq 0 ]]; then
    echo "  1. Config (配置): ensure the subscribed routing config (e.g. lazy_group.conf) is active (✓)."
  fi
  if [[ "$ROUTING_ONLY" -eq 0 ]]; then
    echo "  2. Modules (配置 → 模块): ensure the imported .sgmodule switch(es) are ON."
    echo "     (If upgrading an older module: remove any duplicate old entry, then toggle the module OFF -> ON to recompile rule.db.)"
  fi

  if [[ "$NO_RECONNECT" -eq 0 && -t 0 ]]; then
    echo ""
    read -r -p "Press Enter after confirming in Shadowrocket to switch Global Routing -> Config and reconnect VPN (or Ctrl+C to skip): " _
    open "shadowrocket://route/config" 2>/dev/null || true
    sleep 1
    reconnect_shadowrocket_vpn
  else
    open "shadowrocket://route/config" 2>/dev/null || true
  fi

  echo "Done."

else
  # iOS QR code flow
  echo ""
  echo "=== Shadowrocket iOS QR Code Import (${total} item(s)) ==="
  if [[ "$NEED_LOCAL_SERVER" -eq 1 ]]; then
    echo "LAN Server: http://${SERVE_HOST}:${SERVE_PORT} (ensure iPhone is on the same Wi-Fi)"
  fi

  idx=0
  for item in "${ITEMS[@]}"; do
    idx=$((idx + 1))
    IFS='|' read -r kind mode label ref src_desc <<< "$item"
    if [[ "$mode" == "remote" ]]; then
      target_url="$ref"
    else
      target_url="http://${SERVE_HOST}:${SERVE_PORT}/${ref}"
    fi
    scheme_url="$(build_scheme_url "$kind" "$target_url")"

    echo ""
    echo "[$idx/$total] ${label}"
    echo "Source: ${src_desc}"
    echo "Link:   ${scheme_url}"
    echo ""
    print_qr "$scheme_url"

    if [[ "$kind" == "conf" ]]; then
      echo ""
      echo "  -> On iPhone: Shadowrocket Home -> top-left QR scanner -> Download -> tap config -> 'Use Config' (使用配置)."
    else
      echo ""
      echo "  -> On iPhone: Shadowrocket Home -> top-left QR scanner -> Save/Install -> verify Module is ON."
      if [[ "$USE_IOS_TAILSCALE" -eq 1 ]]; then
        echo "  -> Tailscale: Settings -> Tailscale -> paste Auth Key, enable, then reconnect Shadowrocket."
      fi
    fi

    # Pause between QR codes in interactive mode so iPhone camera only sees one QR at a time
    if [[ "$DRY_RUN" -eq 0 && -t 0 ]] && (( idx < total )); then
      echo ""
      read -r -p "Press Enter after scanning [$idx/$total] on iPhone to show the next QR code..." _
    fi
  done

  if [[ "$DRY_RUN" -eq 1 || "$NEED_LOCAL_SERVER" -eq 0 ]]; then
    exit 0
  fi

  echo ""
  echo "Temporary LAN server is running (auto-stops after 10 minutes or when you press Enter / Ctrl+C)..."
  (
    last_lines=0
    while true; do
      if [[ -f "$FETCH_LOG" ]]; then
        cur_lines="$(wc -l < "$FETCH_LOG" 2>/dev/null | tr -d ' ')"
        if (( cur_lines > last_lines )); then
          sed -n "$((last_lines + 1)),${cur_lines}p" "$FETCH_LOG" | while IFS= read -r entry; do
            echo "  [OK] iPhone fetched: $entry"
          done
          last_lines="$cur_lines"
        fi
      fi
      sleep 0.5
    done
  ) &
  TAIL_PID=$!

  if [[ -t 0 ]]; then
    read -r -t 600 _ || true
  else
    sleep 60 &
    wait $! 2>/dev/null || true
  fi
  kill "$TAIL_PID" 2>/dev/null || true
  wait "$TAIL_PID" 2>/dev/null || true
  echo "Temporary LAN server stopped."
fi
