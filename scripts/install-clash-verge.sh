#!/bin/bash
set -euo pipefail

# One-click Clash Verge Rev installer for network-privacy-kit (no GUI automation needed).
# Automatically:
#   1. Renders clash-verge/global-script.local.js from .env (if present) and installs profiles/Script.js
#   2. Gracefully quits Clash Verge (if running), backs up and updates:
#      - config.yaml: ipv6: false, tun.dns-mode: native, tun.dns-hijack: [any:53, tcp://any:53],
#                     tun.route-exclude-address (injects TUN_BYPASS_IPS, strips 100.64.0.0/10)
#      - verge.yaml:  enable_tun_mode: true, enable_dns_settings: false,
#                     profile_dns_settings.*.enabled: false
#   3. Relaunches Clash Verge if it was running before.

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
ROOT_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

ENV_FILE=""
DATA_DIR=""
USE_JSDELIVR=0
SCRIPT_ONLY=0
NO_RESTART=0
DRY_RUN=0

usage() {
  cat <<'USAGE'
Usage: ./scripts/install-clash-verge.sh [OPTIONS]

Default mode installs the Global Extend Script (`profiles/Script.js`) AND syncs
required Clash Verge settings (`config.yaml` + `verge.yaml`), restarting Clash
Verge cleanly if it is currently running.

Options:
  --script-only     Only install profiles/Script.js (do not modify config.yaml/verge.yaml or restart)
  --no-restart      Do not quit/relaunch Clash Verge (use only when Clash Verge is already stopped)
  --jsdelivr        Use jsDelivr CDN mirror instead of raw.githubusercontent.com for rule-providers
  --env FILE        Path to .env file (default: ./.env if it exists)
  --data-dir DIR    Clash Verge Rev data directory (auto-detected by default)
  --dry-run         Preview all changes without modifying Clash Verge files or restarting the app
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
    --script-only)
      SCRIPT_ONLY=1
      shift
      ;;
    --no-restart)
      NO_RESTART=1
      shift
      ;;
    --fix-ipv6)
      # Backward-compatible no-op: config.yaml/verge.yaml sync is enabled by default.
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
MERGE_YAML="$PROFILES_DIR/Merge.yaml"
PROFILES_YAML="$DATA_DIR/profiles.yaml"
CONFIG_YAML="$DATA_DIR/config.yaml"
VERGE_YAML="$DATA_DIR/verge.yaml"

# 2. Load .env (optional) and render local script
if [[ -n "$ENV_FILE" ]]; then
  if [[ ! -f "$ENV_FILE" ]]; then
    echo "ERROR: Specified env file not found: $ENV_FILE" >&2
    exit 1
  fi
elif [[ -f "$ROOT_DIR/.env" ]]; then
  ENV_FILE="$ROOT_DIR/.env"
fi

TUN_BYPASS_IPS_VALUE=""
SRC_SCRIPT="$ROOT_DIR/clash-verge/global-script.js"
if [[ -n "$ENV_FILE" ]]; then
  TUN_BYPASS_IPS_VALUE="$(
    set -a
    # shellcheck disable=SC1090
    source "$ENV_FILE" 2>/dev/null || true
    printf '%s' "${TUN_BYPASS_IPS:-}"
  )"
  if [[ "$DRY_RUN" -eq 0 ]]; then
    "$SCRIPT_DIR/render-modules.sh" "$ENV_FILE"
    if [[ -f "$ROOT_DIR/clash-verge/global-script.local.js" ]]; then
      SRC_SCRIPT="$ROOT_DIR/clash-verge/global-script.local.js"
    fi
  elif [[ -f "$ROOT_DIR/clash-verge/global-script.local.js" ]]; then
    SRC_SCRIPT="$ROOT_DIR/clash-verge/global-script.local.js"
  fi
fi

if [[ ! -f "$SRC_SCRIPT" ]]; then
  echo "ERROR: Source script not found: $SRC_SCRIPT" >&2
  exit 1
fi

echo "Data dir      : $DATA_DIR"
echo "Source script : $SRC_SCRIPT"
echo "Target script : $TARGET_SCRIPT"
if [[ "$USE_JSDELIVR" -eq 1 ]]; then
  echo "Rule mirror   : jsDelivr CDN (cdn.jsdelivr.net)"
else
  echo "Rule mirror   : GitHub Raw (raw.githubusercontent.com via PROXY)"
fi
if [[ "$SCRIPT_ONLY" -eq 1 ]]; then
  echo "Mode          : script-only (config.yaml and verge.yaml untouched)"
else
  echo "Mode          : full sync (Script.js + config.yaml + verge.yaml)"
  if [[ -n "$TUN_BYPASS_IPS_VALUE" ]]; then
    echo "TUN bypass IPs: $TUN_BYPASS_IPS_VALUE"
  fi
fi

# Helper: patch config.yaml & verge.yaml with stdlib-only Python 3
patch_yaml_files() {
  local mode="$1" # "apply" or "dry-run"
  if ! command -v python3 >/dev/null 2>&1; then
    echo "ERROR: python3 is required to update config.yaml and verge.yaml." >&2
    exit 1
  fi

  python3 - "$CONFIG_YAML" "$VERGE_YAML" "$TUN_BYPASS_IPS_VALUE" "$mode" <<'PY'
import datetime
import difflib
import os
import re
import shutil
import sys

config_path, verge_path, raw_bypass, mode = sys.argv[1:5]
dry_run = (mode == "dry-run")
stamp = datetime.datetime.now().strftime("%Y%m%d%H%M%S")

def normalize_cidr(raw_item):
    s = raw_item.strip()
    if not s:
        return ""
    if "/" not in s:
        s = s + ("/128" if ":" in s else "/32")
    return s

def parse_bypass_cidrs(raw):
    out = []
    seen = set()
    for part in raw.split(","):
        s = normalize_cidr(part)
        if not s or s == "100.64.0.0/10":
            continue
        if s not in seen:
            seen.add(s)
            out.append(s)
    return out

def format_yaml_list(key, items, indent="  "):
    if not items:
        return [f"{indent}{key}: []\n"]
    lines = [f"{indent}{key}:\n"]
    for item in items:
        lines.append(f"{indent}- {item}\n")
    return lines

def extract_yaml_list(block_lines, key):
    """Extract existing list values for `key` inside an indented YAML block."""
    items = []
    i = 0
    pat = re.compile(r"^(\s+)" + re.escape(key) + r":\s*(.*)$")
    while i < len(block_lines):
        m = pat.match(block_lines[i])
        if not m:
            i += 1
            continue
        key_indent = len(m.group(1))
        rest = m.group(2).strip()
        if rest.startswith("[") and rest.endswith("]"):
            inner = rest[1:-1].strip()
            if inner:
                for p in inner.split(","):
                    v = p.strip().strip("'\"")
                    if v:
                        items.append(v)
            return items
        j = i + 1
        while j < len(block_lines):
            ln = block_lines[j]
            if not ln.strip():
                j += 1
                continue
            cur_indent = len(ln) - len(ln.lstrip(" "))
            if cur_indent < key_indent:
                break
            m_item = re.match(r"^\s*-\s*(.+?)\s*$", ln)
            if cur_indent >= key_indent and m_item:
                v = m_item.group(1).strip().strip("'\"")
                if v:
                    items.append(v)
                j += 1
            elif cur_indent == key_indent and not ln.lstrip().startswith("-"):
                break
            else:
                j += 1
        return items
    return items

def set_block_entry(block_lines, key, replacement_lines, indent="  "):
    """Replace `key` (scalar or list) inside an indented YAML block, or append it."""
    pat = re.compile(r"^(\s+)" + re.escape(key) + r":\s*(.*)$")
    out = []
    replaced = False
    i = 0
    while i < len(block_lines):
        m = pat.match(block_lines[i])
        if m and not replaced:
            key_indent = len(m.group(1))
            rest = m.group(2).strip()
            out.extend(replacement_lines)
            replaced = True
            i += 1
            # Skip continuation list/block lines belonging to this key
            if not rest:
                while i < len(block_lines):
                    ln = block_lines[i]
                    if not ln.strip():
                        break
                    cur_indent = len(ln) - len(ln.lstrip(" "))
                    if cur_indent < key_indent:
                        break
                    if cur_indent == key_indent and not ln.lstrip().startswith("-"):
                        break
                    i += 1
            continue
        out.append(block_lines[i])
        i += 1
    if not replaced:
        out.extend(replacement_lines)
    return out

def set_top_scalar(lines, key, value):
    pat = re.compile(r"^" + re.escape(key) + r":\s*.*$")
    out = []
    replaced = False
    for ln in lines:
        if pat.match(ln) and not replaced:
            out.append(f"{key}: {value}\n")
            replaced = True
        else:
            out.append(ln)
    if not replaced:
        if out and not out[-1].endswith("\n"):
            out[-1] = out[-1] + "\n"
        out.append(f"{key}: {value}\n")
    return out

def patch_config_yaml(text, bypass_cidrs):
    lines = text.splitlines(keepends=True) if text else ["# Generated by Clash Verge\n", "\n"]
    lines = set_top_scalar(lines, "ipv6", "false")

    # Find top-level `tun:` section
    tun_start = None
    tun_end = None
    for idx, ln in enumerate(lines):
        if re.match(r"^tun:\s*(#.*)?$", ln):
            tun_start = idx
            j = idx + 1
            while j < len(lines):
                if lines[j].strip() and not lines[j].startswith(" ") and not lines[j].startswith("#"):
                    break
                j += 1
            tun_end = j
            break

    if tun_start is None:
        tun_block = [
            "  auto-detect-interface: true\n",
            "  auto-route: true\n",
            "  device: utun1024\n",
            "  dns-hijack:\n",
            "  - any:53\n",
            "  - tcp://any:53\n",
            "  dns-mode: native\n",
            "  mtu: 1500\n",
        ] + format_yaml_list("route-exclude-address", bypass_cidrs) + [
            "  stack: gvisor\n",
            "  strict-route: false\n",
        ]
        if lines and not lines[-1].endswith("\n"):
            lines[-1] += "\n"
        lines.append("tun:\n")
        lines.extend(tun_block)
    else:
        header = lines[tun_start]
        body = lines[tun_start + 1:tun_end]
        # Preserve trailing blank lines outside the block
        trailing = []
        while body and not body[-1].strip():
            trailing.insert(0, body.pop())

        existing_excludes = extract_yaml_list(body, "route-exclude-address")
        merged_excludes = []
        seen = set()
        for item in existing_excludes + bypass_cidrs:
            norm = normalize_cidr(item)
            if not norm or norm == "100.64.0.0/10":
                continue
            if norm not in seen:
                seen.add(norm)
                merged_excludes.append(norm)

        body = set_block_entry(body, "dns-mode", ["  dns-mode: native\n"])
        body = set_block_entry(body, "dns-hijack", format_yaml_list("dns-hijack", ["any:53", "tcp://any:53"]))
        body = set_block_entry(body, "route-exclude-address", format_yaml_list("route-exclude-address", merged_excludes))

        lines = lines[:tun_start] + [header] + body + trailing + lines[tun_end:]

    return "".join(lines)

def patch_verge_yaml(text):
    lines = text.splitlines(keepends=True) if text else ["# Clash Verge Config\n", "\n"]
    lines = set_top_scalar(lines, "enable_tun_mode", "true")
    lines = set_top_scalar(lines, "enable_dns_settings", "false")

    # Disable any per-profile DNS overrides under `profile_dns_settings:`
    in_profile_dns = False
    out = []
    for ln in lines:
        if re.match(r"^profile_dns_settings:\s*", ln):
            in_profile_dns = True
            out.append(ln)
            continue
        if in_profile_dns:
            if ln.strip() and not ln.startswith(" ") and not ln.startswith("#"):
                in_profile_dns = False
            else:
                ln = re.sub(r"^(\s+)enabled:\s*true\s*$", r"\1enabled: false\n", ln)
        out.append(ln)
    return "".join(out)

def apply_file(path, new_text, label):
    old_text = ""
    existed = os.path.exists(path)
    if existed:
        with open(path, "r", encoding="utf-8") as f:
            old_text = f.read()
    if old_text == new_text:
        if mode != "check":
            print(f"Unchanged     : {path} ({label} already matches)")
        return False
    if mode == "check":
        return True
    if dry_run:
        print(f"[dry-run] Would update {path}:")
        diff = difflib.unified_diff(
            old_text.splitlines(keepends=True),
            new_text.splitlines(keepends=True),
            fromfile=path + " (before)",
            tofile=path + " (after)",
            n=2,
        )
        for line in diff:
            sys.stdout.write("  " + line)
        return True
    if existed:
        backup = f"{path}.bak.{stamp}"
        shutil.copy2(path, backup)
        print(f"Backed up old : {backup}")
    tmp = f"{path}.tmp.{os.getpid()}"
    with open(tmp, "w", encoding="utf-8") as f:
        f.write(new_text)
    os.replace(tmp, path)
    print(f"Updated       : {path}")
    return True

bypass_cidrs = parse_bypass_cidrs(raw_bypass)

changed = False
cfg_old = open(config_path, "r", encoding="utf-8").read() if os.path.exists(config_path) else ""
cfg_new = patch_config_yaml(cfg_old, bypass_cidrs)
if apply_file(config_path, cfg_new, "config.yaml"):
    changed = True

if os.path.exists(verge_path):
    verge_old = open(verge_path, "r", encoding="utf-8").read()
    verge_new = patch_verge_yaml(verge_old)
    if apply_file(verge_path, verge_new, "verge.yaml"):
        changed = True
elif mode != "check":
    print(f"Skipped       : {verge_path} (not found; launch Clash Verge once first)")

if mode == "check":
    sys.exit(0 if changed else 10)
PY
}

# Helper: inspect existing Script.js, Merge.yaml, and profiles.yaml for user customizations
inspect_existing_clash_setup() {
  local desired_script="$1"
  if ! command -v python3 >/dev/null 2>&1; then
    return 0
  fi

  python3 - "$TARGET_SCRIPT" "$desired_script" "$MERGE_YAML" "$PROFILES_YAML" "$PROFILES_DIR" "$DRY_RUN" <<'PY'
import os
import re
import sys

target_script, desired_script, merge_yaml, profiles_yaml, profiles_dir, dry_run_arg = sys.argv[1:7]
dry_run = (dry_run_arg == "1")

def strip_js_comments(src):
    src = re.sub(r"/\*.*?\*/", "", src, flags=re.S)
    src = re.sub(r"//.*", "", src)
    return re.sub(r"\s+", " ", src).strip()

def is_default_js_stub(src):
    compact = strip_js_comments(src)
    return compact in (
        "",
        "function main(config, profileName) { return config; }",
        "function main(config) { return config; }",
        "const main = (config, profileName) => config;",
        "const main = (config) => config;",
    )

def non_default_merge_lines(path):
    if not os.path.exists(path):
        return []
    with open(path, "r", encoding="utf-8", errors="replace") as f:
        active = [ln.strip() for ln in f if ln.strip() and not ln.lstrip().startswith("#")]
    # Ignore Clash Verge Rev's default Merge.yaml template (`profile:\n  store-selected: true`)
    if active == ["profile:", "store-selected: true"]:
        return []
    return active

if not os.path.exists(target_script):
    if dry_run:
        print(f"[dry-run] Would create {target_script} (not present yet)")
else:
    with open(target_script, "r", encoding="utf-8", errors="replace") as f:
        existing = f.read()
    with open(desired_script, "r", encoding="utf-8", errors="replace") as f:
        desired = f.read()

    if existing == desired:
        if dry_run:
            print(f"Unchanged     : {target_script} (already matches latest network-privacy-kit)")
    else:
        is_kit_script = ("Reference: network-privacy-kit" in existing) or ("network-privacy-kit" in existing and "DOMESTIC_DOH" in existing)
        line_count = len(existing.splitlines())

        if is_kit_script:
            if dry_run:
                print(f"[dry-run] Would upgrade existing network-privacy-kit script {target_script} ({line_count} lines, auto-backed up)")
            else:
                print(f"Existing      : {target_script} (older network-privacy-kit script, upgrading with backup)")
        elif is_default_js_stub(existing):
            if dry_run:
                print(f"[dry-run] Would replace default Clash Verge stub {target_script} (auto-backed up)")
        else:
            print(f"WARN: Existing CUSTOM {target_script} detected ({line_count} lines, not from network-privacy-kit)!")
            print("      Installing network-privacy-kit will replace proxy-groups/rules/dns/sniffer (old file will be backed up as Script.js.bak.<timestamp>).")
            print("      If you want to keep custom rules/groups, inspect or merge them before applying.")
            if dry_run:
                print(f"[dry-run] Would replace CUSTOM {target_script} (auto-backed up)")

# Check global Merge.yaml for user-added overrides (ignoring default stub)
merge_lines = non_default_merge_lines(merge_yaml)
if merge_lines:
    print(f"WARN: Custom global {merge_yaml} detected ({len(merge_lines)} active line(s)).")
    print("      Check that it does not conflict with Script.js DNS/rules/proxy-groups.")

# Check profiles.yaml for non-default per-profile merge/script overrides
if os.path.exists(profiles_yaml):
    with open(profiles_yaml, "r", encoding="utf-8", errors="replace") as f:
        lines = f.readlines()
    overrides = []
    cur_name = None
    for ln in lines:
        if re.match(r"^\s*-\s+uid:", ln):
            cur_name = None
            continue
        m_name = re.match(r"^\s*name:\s*(.+?)\s*$", ln)
        if m_name:
            cur_name = m_name.group(1).strip().strip("'\"")
        m_ov = re.match(r"^\s*(merge|script):\s*(.+?)\s*$", ln)
        if m_ov:
            kind = m_ov.group(1)
            val = m_ov.group(2).strip().strip("'\"")
            if not val or val.lower() in ("null", "~", "none", '""', "''"):
                continue
            ext = ".yaml" if kind == "merge" else ".js"
            ov_path = os.path.join(profiles_dir, val if val.endswith(ext) else (val + ext))
            if kind == "merge":
                if non_default_merge_lines(ov_path):
                    overrides.append(f"{cur_name or '(profile)'} -> merge: {os.path.basename(ov_path)}")
            else:
                if os.path.exists(ov_path):
                    with open(ov_path, "r", encoding="utf-8", errors="replace") as f:
                        sc = f.read()
                    if not is_default_js_stub(sc):
                        overrides.append(f"{cur_name or '(profile)'} -> script: {os.path.basename(ov_path)}")
    if overrides:
        print("WARN: Custom per-profile Merge/Script override(s) found in profiles.yaml:")
        for ov in overrides:
            print(f"      - {ov}")
        print("      Verify they do not override Script.js DNS or routing rules.")
PY
}

WAS_RUNNING=0
if pgrep -x "clash-verge" >/dev/null 2>&1; then
  WAS_RUNNING=1
fi

# 3. Prepare desired Script.js in a temp file (used for both --dry-run and apply)
TMP_SCRIPT="$(mktemp "${TMPDIR:-/tmp}/clash-verge-script.XXXXXX")"
trap 'rm -f "$TMP_SCRIPT" 2>/dev/null || true' EXIT

if [[ "$DRY_RUN" -eq 1 && -n "$ENV_FILE" ]]; then
  # Render TUN_BYPASS_IPS in memory/temp without modifying tracked/local repo files during --dry-run
  python3 - "$ROOT_DIR/clash-verge/global-script.js" "$TMP_SCRIPT" "$TUN_BYPASS_IPS_VALUE" <<'PY'
import json
import sys

src_path, dst_path, raw_bypass = sys.argv[1:4]
cidrs = []
seen = set()
for part in raw_bypass.split(","):
    s = part.strip()
    if not s:
        continue
    if "/" not in s:
        s = s + ("/128" if ":" in s else "/32")
    if s == "100.64.0.0/10" or s in seen:
        continue
    seen.add(s)
    cidrs.append(s)

with open(src_path, "r", encoding="utf-8") as f:
    content = f.read()

replacement = "const TUN_BYPASS_IPS = " + json.dumps(cidrs) + ";"
content = content.replace("const TUN_BYPASS_IPS = [];", replacement, 1)
with open(dst_path, "w", encoding="utf-8") as f:
    f.write(content)
PY
else
  cp "$SRC_SCRIPT" "$TMP_SCRIPT"
fi

if [[ "$USE_JSDELIVR" -eq 1 ]]; then
  TMP_MIRROR="${TMP_SCRIPT}.mirror"
  sed 's|https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/meta/geo|https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo|g' "$TMP_SCRIPT" > "$TMP_MIRROR"
  mv -f "$TMP_MIRROR" "$TMP_SCRIPT"
fi

# Inspect existing Clash Verge script & override files before making changes
inspect_existing_clash_setup "$TMP_SCRIPT"

# Dry-run preview
if [[ "$DRY_RUN" -eq 1 ]]; then
  if [[ "$SCRIPT_ONLY" -eq 0 ]]; then
    if [[ "$WAS_RUNNING" -eq 1 && "$NO_RESTART" -eq 0 ]]; then
      echo "[dry-run] Would gracefully quit Clash Verge before editing config.yaml / verge.yaml (if changed) and relaunch afterward"
    fi
    patch_yaml_files "dry-run"
  fi
  exit 0
fi

mkdir -p "$PROFILES_DIR"

SCRIPT_CHANGED=1
if [[ -f "$TARGET_SCRIPT" ]] && cmp -s "$TMP_SCRIPT" "$TARGET_SCRIPT"; then
  SCRIPT_CHANGED=0
fi

YAML_CHANGED=0
if [[ "$SCRIPT_ONLY" -eq 0 ]]; then
  set +e
  patch_yaml_files "check"
  check_rc=$?
  set -e
  if [[ "$check_rc" -eq 0 ]]; then
    YAML_CHANGED=1
  elif [[ "$check_rc" -ne 10 ]]; then
    exit "$check_rc"
  fi
fi

if [[ "$SCRIPT_CHANGED" -eq 0 && "$YAML_CHANGED" -eq 0 ]]; then
  rm -f "$TMP_SCRIPT"
  echo "Already up to date (Script.js, config.yaml, and verge.yaml require no changes)."
  exit 0
fi

# 4. Stop Clash Verge before editing config.yaml/verge.yaml so in-memory state won't overwrite disk edits
STOPPED_APP=0
if [[ "$SCRIPT_ONLY" -eq 0 && "$WAS_RUNNING" -eq 1 ]]; then
  if [[ "$NO_RESTART" -eq 1 ]]; then
    echo "WARN: Clash Verge is currently running and --no-restart was passed." >&2
    echo "      Restart Clash Verge manually so config.yaml/verge.yaml changes take effect." >&2
  else
    echo "Stopping Clash Verge cleanly before updating configuration..."
    if [[ "$(uname -s)" == "Darwin" ]] && command -v osascript >/dev/null 2>&1; then
      osascript -e 'tell application "Clash Verge" to quit' >/dev/null 2>&1 || true
    else
      pkill -TERM -x "clash-verge" 2>/dev/null || true
    fi

    waited=0
    while pgrep -x "clash-verge" >/dev/null 2>&1; do
      sleep 0.5
      waited=$((waited + 1))
      if (( waited == 12 )); then
        pkill -TERM -x "clash-verge" 2>/dev/null || true
      elif (( waited >= 20 )); then
        echo "ERROR: Clash Verge did not exit within 10s; quit it manually and re-run." >&2
        exit 1
      fi
    done
    STOPPED_APP=1
  fi
fi

# 5. Install Global Extend Script (`profiles/Script.js`)
if [[ "$SCRIPT_CHANGED" -eq 0 ]]; then
  rm -f "$TMP_SCRIPT"
  echo "Unchanged     : $TARGET_SCRIPT (already up to date)"
else
  if [[ -f "$TARGET_SCRIPT" ]]; then
    BACKUP="${TARGET_SCRIPT}.bak.$(date '+%Y%m%d%H%M%S')"
    cp -p "$TARGET_SCRIPT" "$BACKUP"
    echo "Backed up old : $BACKUP"
  fi
  install -m 0644 "$TMP_SCRIPT" "$TARGET_SCRIPT"
  rm -f "$TMP_SCRIPT"
  echo "Installed     : $TARGET_SCRIPT"
fi

# 6. Sync config.yaml & verge.yaml (unless --script-only)
if [[ "$SCRIPT_ONLY" -eq 0 ]]; then
  patch_yaml_files "apply"
fi

# 7. Relaunch Clash Verge if we stopped it
if [[ "$STOPPED_APP" -eq 1 ]]; then
  echo "Relaunching Clash Verge..."
  if [[ "$(uname -s)" == "Darwin" ]]; then
    open -a "Clash Verge" >/dev/null 2>&1 || true
  fi
fi

echo ""
echo "Done."
if [[ "$SCRIPT_ONLY" -eq 1 ]]; then
  echo "Re-select or Reactivate your profile in Clash Verge -> Profiles to load the updated Script.js."
elif [[ "$STOPPED_APP" -eq 1 ]]; then
  echo "Clash Verge has been restarted with Script.js, ipv6: false, tun.dns-mode: native, and TUN enabled."
else
  echo "Start Clash Verge to apply Script.js, ipv6: false, tun.dns-mode: native, and TUN mode."
fi
