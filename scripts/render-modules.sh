#!/bin/bash
set -euo pipefail

# Render local Shadowrocket .sgmodule files from *.sgmodule.template using values in .env.
# Generated files are gitignored so personal Tailscale hostnames/IPs and server IPs never enter git.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
ENV_FILE="${1:-$ROOT_DIR/.env}"

if [[ ! -f "$ENV_FILE" ]]; then
  echo "ERROR: Environment file not found: $ENV_FILE" >&2
  echo "Copy .env.example to .env and fill in your values first:" >&2
  echo "  cp \"$ROOT_DIR/.env.example\" \"$ROOT_DIR/.env\"" >&2
  exit 1
fi

trim() {
  local s="$1"
  s="${s#"${s%%[![:space:]]*}"}"
  s="${s%"${s##*[![:space:]]}"}"
  printf '%s' "$s"
}

# Load variables from .env
set -a
# shellcheck disable=SC1090
source "$ENV_FILE"
set +a

IOS_TMPL="$ROOT_DIR/shadowrocket/DNS-WebRTC-Protection-iOS.sgmodule.template"
IOS_OUT="$ROOT_DIR/shadowrocket/DNS-WebRTC-Protection-iOS.sgmodule"
BYPASS_TMPL="$ROOT_DIR/shadowrocket/TUN-Bypass-Servers-macOS.sgmodule.template"
BYPASS_OUT="$ROOT_DIR/shadowrocket/TUN-Bypass-Servers-macOS.sgmodule"
CLASH_SRC="$ROOT_DIR/clash-verge/global-script.js"
CLASH_OUT="$ROOT_DIR/clash-verge/global-script.local.js"

# 1. Render iOS Shadowrocket module
host_lines=""
raw_hosts="${IOS_TAILSCALE_HOSTS:-}"
if [[ -n "$(trim "$raw_hosts")" ]]; then
  IFS=',' read -r -a host_entries <<< "$raw_hosts"
  for raw_entry in "${host_entries[@]}"; do
    entry="$(trim "$raw_entry")"
    [[ -z "$entry" ]] && continue
    if [[ "$entry" != *=* ]]; then
      echo "ERROR: Invalid IOS_TAILSCALE_HOSTS entry (expected host=ip): $entry" >&2
      exit 1
    fi
    host="$(trim "${entry%%=*}")"
    ip="$(trim "${entry#*=}")"
    if [[ -z "$host" || -z "$ip" ]]; then
      echo "ERROR: Invalid IOS_TAILSCALE_HOSTS entry (empty host or ip): $entry" >&2
      exit 1
    fi
    line="${host} = ${ip}"
    if [[ -z "$host_lines" ]]; then
      host_lines="$line"
    else
      host_lines="${host_lines}"$'\n'"${line}"
    fi
  done
fi
if [[ -z "$host_lines" ]]; then
  host_lines="# (No static Tailscale hosts configured in .env)"
fi

tmp_ios="${IOS_OUT}.tmp.$$"
while IFS= read -r line || [[ -n "$line" ]]; do
  if [[ "$line" == "{{IOS_TAILSCALE_HOST_LINES}}" ]]; then
    printf '%s\n' "$host_lines"
  else
    printf '%s\n' "$line"
  fi
done < "$IOS_TMPL" > "$tmp_ios"
mv -f "$tmp_ios" "$IOS_OUT"
echo "Rendered: $IOS_OUT"

# 2. Render macOS TUN Bypass Servers module
raw_ips="${TUN_BYPASS_IPS:-}"
tun_excluded_routes=""
tun_skip_proxy=""
tun_bypass_rules=""

if [[ -n "$(trim "$raw_ips")" ]]; then
  IFS=',' read -r -a ip_entries <<< "$raw_ips"
  for raw_ip in "${ip_entries[@]}"; do
    ip="$(trim "$raw_ip")"
    [[ -z "$ip" ]] && continue
    if [[ "$ip" == */* ]]; then
      cidr="$ip"
      skip="$ip"
    else
      cidr="${ip}/32"
      skip="$ip"
    fi

    if [[ -z "$tun_excluded_routes" ]]; then
      tun_excluded_routes="$cidr"
      tun_skip_proxy="$skip"
      tun_bypass_rules="IP-CIDR,${cidr},DIRECT,no-resolve"
    else
      tun_excluded_routes="${tun_excluded_routes}, ${cidr}"
      tun_skip_proxy="${tun_skip_proxy}, ${skip}"
      tun_bypass_rules="${tun_bypass_rules}"$'\n'"IP-CIDR,${cidr},DIRECT,no-resolve"
    fi
  done
fi

if [[ -n "$tun_excluded_routes" ]]; then
  tmp_bypass="${BYPASS_OUT}.tmp.$$"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == "{{TUN_BYPASS_RULES}}" ]]; then
      printf '%s\n' "$tun_bypass_rules"
    else
      line="${line//\{\{TUN_EXCLUDED_ROUTES\}\}/$tun_excluded_routes}"
      line="${line//\{\{TUN_SKIP_PROXY\}\}/$tun_skip_proxy}"
      printf '%s\n' "$line"
    fi
  done < "$BYPASS_TMPL" > "$tmp_bypass"
  mv -f "$tmp_bypass" "$BYPASS_OUT"
  echo "Rendered: $BYPASS_OUT"
else
  if [[ -f "$BYPASS_OUT" ]]; then
    rm -f "$BYPASS_OUT"
    echo "Removed stale: $BYPASS_OUT (TUN_BYPASS_IPS is empty in $ENV_FILE)"
  else
    echo "Skipped: $BYPASS_OUT (TUN_BYPASS_IPS is empty in $ENV_FILE)"
  fi
fi

# 3. Render local Clash Verge global script (injects TUN_BYPASS_IPS from .env)
if [[ -f "$CLASH_SRC" ]]; then
  clash_bypass_js="[]"
  if [[ -n "$tun_excluded_routes" ]]; then
    clash_bypass_js="["
    first_cidr=1
    IFS=',' read -r -a cidr_items <<< "$tun_excluded_routes"
    for raw_cidr in "${cidr_items[@]}"; do
      c="$(trim "$raw_cidr")"
      [[ -z "$c" ]] && continue
      if [[ "$first_cidr" -eq 1 ]]; then
        clash_bypass_js="${clash_bypass_js}\"${c}\""
        first_cidr=0
      else
        clash_bypass_js="${clash_bypass_js}, \"${c}\""
      fi
    done
    clash_bypass_js="${clash_bypass_js}]"
  fi

  tmp_clash="${CLASH_OUT}.tmp.$$"
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == "const TUN_BYPASS_IPS = [];" ]]; then
      printf 'const TUN_BYPASS_IPS = %s;\n' "$clash_bypass_js"
    else
      printf '%s\n' "$line"
    fi
  done < "$CLASH_SRC" > "$tmp_clash"
  mv -f "$tmp_clash" "$CLASH_OUT"
  echo "Rendered: $CLASH_OUT"
fi
