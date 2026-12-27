#!/bin/sh
# Shared read-only check whether any of the given plugin ids is installed for
# this session and not disabled in settings.json / settings.local.json.
#
# An install entry counts only if:
#   - scope is "user", or absent (older installed_plugins.json format); or
#   - scope is "project" or "local" and projectPath resolves to the current
#     project ($CLAUDE_PROJECT_DIR if set, else cwd) or a parent of it.
#
# Callers that `cd /` should capture `tilori_project_cwd=${PWD:-}` first.
# Callers that restrict PATH should capture `orig_path=$PATH` first.

tilori_find_node() {
  _ti_old_ifs=$IFS; IFS=:
  for _ti_d in ${orig_path:-${PATH:-}}; do
    case "$_ti_d" in
      /*)
        if [ -x "$_ti_d/node" ] && [ ! -d "$_ti_d/node" ]; then
          IFS=$_ti_old_ifs
          echo "$_ti_d/node"
          return 0
        fi
        ;;
    esac
  done
  IFS=$_ti_old_ifs
  return 1
}

plugins_installed() {
  [ $# -gt 0 ] || return 1
  if [ -n "${CLAUDE_CONFIG_DIR:-}" ]; then
    _ti_cfg_dir=$CLAUDE_CONFIG_DIR
  elif [ -n "${HOME:-}" ]; then
    _ti_cfg_dir="$HOME/.claude"
  else
    return 1
  fi
  case "$_ti_cfg_dir" in /*) ;; *) return 1 ;; esac
  _ti_inst="$_ti_cfg_dir/plugins/installed_plugins.json"
  [ -f "$_ti_inst" ] && [ ! -L "$_ti_inst" ] && [ -r "$_ti_inst" ] || return 1

  _ti_proj_dir=${CLAUDE_PROJECT_DIR:-${tilori_project_cwd:-${PWD:-}}}
  case "$_ti_proj_dir" in /*) ;; *) _ti_proj_dir= ;; esac

  if [ -x /usr/bin/python3 ]; then
    (cd / && PATH=/usr/bin:/bin /usr/bin/python3 - "$_ti_inst" "$_ti_cfg_dir" "$_ti_proj_dir" "$@" <<'PY' 2>/dev/null
import json, os, sys

inst_path, cfg_dir, proj_raw, *targets = sys.argv[1:]

def resolve_path(p):
    if not isinstance(p, str) or not p.startswith("/"):
        return None
    try:
        return os.path.realpath(p)
    except Exception:
        return None

def path_applies(pp_raw, cur_real):
    if not cur_real:
        return False
    pp = resolve_path(pp_raw)
    if not pp:
        return False
    return pp == cur_real or pp == "/" or cur_real.startswith(pp + "/")

def read_json_obj(path):
    try:
        if os.path.islink(path) or not os.path.isfile(path):
            return None
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
        return data if isinstance(data, dict) else None
    except Exception:
        return None

inst = read_json_obj(inst_path)
if not inst:
    sys.exit(1)
plugins = inst.get("plugins")
if not isinstance(plugins, dict):
    sys.exit(1)

cur_real = resolve_path(proj_raw)

settings_files = [os.path.join(cfg_dir, "settings.json")]
if cur_real:
    settings_files.append(os.path.join(cur_real, ".claude", "settings.json"))
    settings_files.append(os.path.join(cur_real, ".claude", "settings.local.json"))

enabled = {}
for sf in settings_files:
    data = read_json_obj(sf)
    if not data:
        continue
    ep = data.get("enabledPlugins")
    if isinstance(ep, dict):
        for k, v in ep.items():
            if isinstance(v, bool):
                enabled[k] = v

for k, entries in plugins.items():
    if not any(k == t or k.startswith(t + "@") for t in targets):
        continue
    if enabled.get(k) is False:
        continue
    if not isinstance(entries, list):
        continue
    for entry in entries:
        if not isinstance(entry, dict):
            continue
        scope = entry.get("scope")
        if scope is None or scope == "user":
            sys.exit(0)
        if scope in ("project", "local") and path_applies(entry.get("projectPath"), cur_real):
            sys.exit(0)

sys.exit(1)
PY
    )
    return $?
  fi

  if _ti_nodebin=$(tilori_find_node); then
    (cd / && env -u NODE_OPTIONS -u NODE_PATH "$_ti_nodebin" -e '
const fs = require("fs"), path = require("path");
const [instPath, cfgDir, projRaw, ...targets] = process.argv.slice(1);

function resolvePath(p) {
  if (typeof p !== "string" || !p.startsWith("/")) return null;
  const abs = path.resolve(p);
  let cur = abs;
  const tail = [];
  while (true) {
    try {
      const real = fs.realpathSync(cur);
      return tail.length ? path.join(real, ...tail.reverse()) : real;
    } catch {
      const parent = path.dirname(cur);
      if (parent === cur) return abs;
      tail.push(path.basename(cur));
      cur = parent;
    }
  }
}

function pathApplies(ppRaw, curReal) {
  if (!curReal) return false;
  const pp = resolvePath(ppRaw);
  if (!pp) return false;
  return pp === curReal || pp === "/" || curReal.startsWith(pp + "/");
}

function readJsonObj(p) {
  try {
    if (fs.lstatSync(p).isSymbolicLink() || !fs.statSync(p).isFile()) return null;
    const d = JSON.parse(fs.readFileSync(p, "utf8"));
    return d && typeof d === "object" && !Array.isArray(d) ? d : null;
  } catch {
    return null;
  }
}

const inst = readJsonObj(instPath);
if (!inst || typeof inst.plugins !== "object" || inst.plugins === null || Array.isArray(inst.plugins)) {
  process.exit(1);
}

const curReal = resolvePath(projRaw);
const settingsFiles = [path.join(cfgDir, "settings.json")];
if (curReal) {
  settingsFiles.push(path.join(curReal, ".claude", "settings.json"));
  settingsFiles.push(path.join(curReal, ".claude", "settings.local.json"));
}

const enabled = Object.create(null);
for (const sf of settingsFiles) {
  const data = readJsonObj(sf);
  if (!data) continue;
  const ep = data.enabledPlugins;
  if (ep && typeof ep === "object" && !Array.isArray(ep)) {
    for (const [k, v] of Object.entries(ep)) {
      if (typeof v === "boolean") enabled[k] = v;
    }
  }
}

for (const [k, entries] of Object.entries(inst.plugins)) {
  if (!targets.some((t) => k === t || k.startsWith(t + "@"))) continue;
  if (enabled[k] === false) continue;
  if (!Array.isArray(entries)) continue;
  for (const entry of entries) {
    if (!entry || typeof entry !== "object" || Array.isArray(entry)) continue;
    const scope = entry.scope;
    if (scope === undefined || scope === null || scope === "user") process.exit(0);
    if ((scope === "project" || scope === "local") && pathApplies(entry.projectPath, curReal)) {
      process.exit(0);
    }
  }
}
process.exit(1);
' "$_ti_inst" "$_ti_cfg_dir" "$_ti_proj_dir" "$@" 2>/dev/null)
    return $?
  fi

  # Without python3 or node, treat unknown as not installed rather than
  # risk mis-parsing JSON in shell.
  return 1
}
