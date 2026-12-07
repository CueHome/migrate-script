#!/bin/sh
# CUE HA UPGRADE INVENTORY v2
# Run from MeshCentral: select ALL the hubs > Run Commands > Bash, and paste the one-liner from ha-2026-12-test\MESHCENTRAL-RUN.md.
# READ-ONLY: changes nothing on the hub. It keeps one result file, /tmp/cue-inventory-<hub id>.txt, and can send it
# to cue-ha-inventory-receiver.py (MeshCentral Run Commands shows no output).
# It reports what a hub runs today (HA version, EVERY integration in use, device models, services the
# automations call, custom drivers, YAML, Node-RED, host limits) and flags what will break or must be
# checked before a big Home Assistant update.
# The last line of the output, "CUE_INV_JSON {...}", is what cue-ha-inventory-summary.py reads.
# Optional overrides: CUE_INV_CFG=<host path of the HA config>  CUE_INV_PY=<python to use on the host>

export PATH="$PATH:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:/snap/bin"

tm() { # tm <seconds> <cmd...>: run with a time limit when `timeout` exists
  s=$1; shift
  if command -v timeout >/dev/null 2>&1; then timeout "$s" "$@"; else "$@"; fi
}
free_mb() { df -Pk "$1" 2>/dev/null | awk 'NR==2{print int($4/1024)}'; }
code() { c=$(curl -s -o /dev/null -m 6 -w '%{http_code}' "$1" 2>/dev/null); echo "${c:-000}"; }

D=""; command -v docker >/dev/null 2>&1 && D=docker

# ---- find the HA container and its config folder on the host
HA=""
if [ -n "$D" ]; then
  if tm 10 docker inspect --type container homeassistant >/dev/null 2>&1; then
    HA=homeassistant
  else
    HA=$(tm 10 docker ps -a --format '{{.Names}}|{{.Image}}' 2>/dev/null | awk -F'|' 'tolower($2) ~ /home-assistant/ {print $1; exit}')
  fi
fi
CFGH=""; HAIMG=""; HARUN=""
if [ -n "$HA" ]; then
  CFGH=$(tm 10 docker inspect -f '{{range .Mounts}}{{if eq .Destination "/config"}}{{.Source}}{{end}}{{end}}' "$HA" 2>/dev/null)
  HAIMG=$(tm 10 docker inspect -f '{{.Config.Image}}' "$HA" 2>/dev/null)
  HARUN=$(tm 10 docker inspect -f '{{.State.Running}}' "$HA" 2>/dev/null)
fi

# ---- host facts
DROOT=$(tm 10 docker info --format '{{.DockerRootDir}}' 2>/dev/null)
export H_NAME=$(hostname 2>/dev/null)
export H_IP=$(hostname -I 2>/dev/null | awk '{print $1}')
# hub id = the hub's serial number (the one in the cloud inventory): hostnames and 192.168.x.x addresses repeat
# across homes. Read it from the hub container (/app/serial_no) and from the agent's info.json; they should match.
INFO=""
for F in "$(dirname "${CFGH:-/srv/homeassistant/homeassistant}")/agent/.storage/info.json" /srv/homeassistant/agent/.storage/info.json; do
  [ -f "$F" ] && INFO=$F && break
done
SER=""; [ -n "$INFO" ] && SER=$(sed -n 's/.*"serial_number"[^"]*"\([^"]*\)".*/\1/p' "$INFO" 2>/dev/null | head -1)
CU=""; [ -n "$D" ] && CU=$(tm 10 docker ps --format '{{.Names}}|{{.Image}}' 2>/dev/null | awk -F'|' 'tolower($2) ~ /cuehome-local/ {print $1; exit}')
HSER=""; [ -n "$D" ] && HSER=$(tm 10 docker exec "${CU:-cuehome}" cat /app/serial_no 2>/dev/null | tr -d ' \r\n\t' | cut -c1-40)
export H_SERIAL="$HSER" H_SERIAL_AGENT="$SER"
ID=$HSER; case "$ID" in ""|UNKNOWN|unknown) ID=$SER;; esac
[ -z "$ID" ] && ID=$(sha256sum /etc/machine-id 2>/dev/null | cut -c1-8)  # last resort: a short hash of the machine id
export H_ID="$ID"
export H_TIME=$(date -u '+%Y-%m-%d %H:%M UTC')
export H_OS=$( (. /etc/os-release 2>/dev/null && echo "$PRETTY_NAME") )
export H_KERNEL=$(uname -r)
export H_ARCH=$(uname -m)
export H_CPUS=$(nproc 2>/dev/null)
export H_MEM_MB=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
export H_MEMAVAIL_MB=$(awk '/MemAvailable/{print int($2/1024)}' /proc/meminfo)
export H_DOCKER=$(tm 10 docker version --format '{{.Server.Version}}' 2>/dev/null)
export H_DOCKER_ARCH=$(tm 10 docker version --format '{{.Server.Arch}}' 2>/dev/null)
export H_DISK_DOCKER_MB=$(free_mb "${DROOT:-/}")
export H_DISK_CFG_MB=$(free_mb "${CFGH:-/}")
export H_ROOT_OPTS=$(awk '$2=="/"{print $4; exit}' /proc/mounts)
export H_HA_CONTAINER="$HA"
export H_HA_IMAGE="$HAIMG"
if command -v curl >/dev/null 2>&1; then
  export H_NET="pypi=$(code https://pypi.org/simple/pip/) pyfiles=$(code https://files.pythonhosted.org/) ghcr=$(code https://ghcr.io/v2/) github=$(code https://github.com/)"
else
  export H_NET="nocurl"
fi
export H_CONTAINERS=$(tm 10 docker ps -a --format '{{.Names}}|{{.Image}}|{{.Status}}' 2>/dev/null)

# ---- Node-RED flows (they live on the host, outside the HA container)
NR=""
for N in $(tm 10 docker ps -a --format '{{.Names}}|{{.Image}}' 2>/dev/null | awk -F'|' 'tolower($2) ~ /node-?red/ {print $1}'); do
  SRC=$(tm 10 docker inspect -f '{{range .Mounts}}{{if eq .Destination "/data"}}{{.Source}}{{end}}{{end}}' "$N" 2>/dev/null)
  F="$SRC/flows.json"
  if [ -n "$SRC" ] && [ -f "$F" ]; then
    NR="$NR$N: tabs=$(grep -cE '"type": *"tab"' "$F") ha_admin_services=$(grep -cE '"service": *"(install|publish|dump)"' "$F") color_temp_refs=$(grep -cE 'color_temp([^_a-z]|$)' "$F"); "
  fi
done
export H_NODERED="$NR"

# ---- deprecation / failure lines from the live HA log (what the running HA already complains about)
export H_LOGWARN=""
if [ -n "$HA" ]; then
  H_LOGWARN=$(tm 25 docker logs --tail 6000 "$HA" 2>&1 \
    | grep -iE 'deprecat|will stop working|will be removed|will break|ImportError|Setup failed|Error setting up|custom integration' \
    | grep -ivE 'token|password|secret|authorization|bearer' \
    | sed -E 's/^[0-9-]+ [0-9:.]+ //' | cut -c1-260 | sort | uniq -c | sort -rn | head -25)
  export H_LOGWARN
fi

# ---- the analysis program (Python). Runs INSIDE the HA container so no host Python is needed.
prog() { cat <<'PY'
import os, sys, re, json
E = os.environ
CFG = E.get("CFG", "/config")

def P(s=""):
    print(str(s).encode("ascii", "replace").decode())

def rd(p):
    try:
        with open(p, encoding="utf-8", errors="replace") as f:
            return f.read()
    except Exception:
        return ""

def stor(name, key):
    try:
        return (json.loads(rd(os.path.join(CFG, ".storage", name))).get("data") or {}).get(key) or []
    except Exception:
        return []

def mb(p):
    try:
        return round(os.path.getsize(p) / 1048576)
    except OSError:
        return 0

def num(v):
    try:
        return int(v)
    except (TypeError, ValueError):
        return None

R = {"v": 2, "host": {}, "ha": {}, "flags": []}
def flag(level, code, msg):
    R["flags"].append({"level": level, "code": code, "msg": msg})

# ---- host (passed in by the shell part)
h = R["host"]
for k, v in E.items():
    if k.startswith("H_") and k not in ("H_CONTAINERS", "H_LOGWARN", "H_NODERED", "H_HA_CONTAINER", "H_HA_IMAGE"):
        h[k[2:].lower()] = v
R["containers"] = [dict(zip(("name", "image", "status"), l.split("|", 2))) for l in E.get("H_CONTAINERS", "").splitlines() if l.strip()]
R["nodered"] = E.get("H_NODERED", "").strip()
R["log_warnings"] = [l.strip() for l in E.get("H_LOGWARN", "").splitlines() if l.strip()][:15]
R["ha"] = {"version": rd(os.path.join(CFG, ".HA_VERSION")).strip(), "python": sys.version.split()[0],
           "image": E.get("H_HA_IMAGE", ""), "container": E.get("H_HA_CONTAINER", "")}

# ---- config entries = the integrations set up from the UI (titles and data are never read: they hold names and keys)
dom, dis, src, eid = {}, {}, {}, {}
for e in stor("core.config_entries", "entries"):
    d = e.get("domain", "?")
    eid[e.get("entry_id")] = d
    tgt = dis if e.get("disabled_by") else dom
    tgt[d] = tgt.get(d, 0) + 1
    s = src.setdefault(d, {})
    s[e.get("source") or "?"] = s.get(e.get("source") or "?", 0) + 1

# ---- entities per integration and domain, lights with colour temperature
by, ed, lights, edis = {}, {}, {"total": 0, "color_temp": 0}, 0
for e in stor("core.entity_registry", "entities"):
    if e.get("disabled_by"):
        edis += 1
        continue
    p, d = e.get("platform", "?"), e.get("entity_id", ".").split(".")[0]
    by.setdefault(p, {})
    by[p][d] = by[p].get(d, 0) + 1
    ed[d] = ed.get(d, 0) + 1
    if d == "light":
        lights["total"] += 1
        if "color_temp" in ((e.get("capabilities") or {}).get("supported_color_modes") or []):
            lights["color_temp"] += 1
R["lights"], R["entity_domains"] = lights, ed

# ---- devices per integration, and the device models (manufacturer / model only, never device names)
devs, models = {}, {}
for dv in stor("core.device_registry", "devices"):
    if dv.get("disabled_by"):
        continue
    ds = sorted({eid.get(i) for i in dv.get("config_entries") or []} - {None})
    for d in ds:
        devs[d] = devs.get(d, 0) + 1
    k = ("%s | %s / %s" % (ds[0] if ds else "-", dv.get("manufacturer") or "?", dv.get("model") or "?"))[:70]
    models[k] = models.get(k, 0) + 1
top = lambda d, n: dict(sorted(d.items(), key=lambda kv: (-kv[1], kv[0]))[:n])
R["device_models"] = top(models, 40)

# ---- YAML files of the config folder (no secrets are printed, only counts)
SKIP = {".storage", "custom_components", "deps", "www", ".cloud", "node_modules", ".git", "tts", "backups", "media", "blueprints", "__pycache__", "image"}
yaml = {}
for root, dirs, files in os.walk(CFG):
    dirs[:] = [d for d in dirs if d not in SKIP]
    for f in files:
        if f.endswith((".yaml", ".yml")):
            p = os.path.join(root, f)
            try:
                if os.path.getsize(p) < 3000000:
                    yaml[os.path.relpath(p, CFG).replace(os.sep, "/")] = rd(p)
            except OSError:
                pass
YP = {  # known HA 2026.x removals / changes, as written in YAML
    "old_template_syntax": r"^\s*-?\s*platform:\s*template\b",
    "mired_color_temp": r"^\s*-?\s*color_temp\s*:",
    "kelvin_param": r"^\s*-?\s*kelvin\s*:",
    "sun_trigger": r"(?:platform|trigger)\s*:\s*sun\b",
    "admin_only_services": r"\b(?:update\.install|mqtt\.publish|mqtt\.dump)\b",
    "color_temp_in_template": r"attributes\.color_temp\b|['\"]color_temp['\"]",
}
ym = {k: {} for k in list(YP) + ["mqtt_object_id"]}
for f, t in yaml.items():
    for k, rx in YP.items():
        c = len(re.findall(rx, t, re.M))
        if c:
            ym[k][f] = c
    if re.search(r"^\s*mqtt\s*:", t, re.M) or "mqtt" in f.lower():
        c = len(re.findall(r"^\s*-?\s*object_id\s*:", t, re.M))
        if c:
            ym["mqtt_object_id"][f] = c
R["yaml"] = ym
cfgtxt = yaml.get("configuration.yaml", "")
m = re.search(r"db_url\s*:\s*['\"]?([a-z0-9+]+)://", "\n".join(yaml.values()))
R["config"] = {"http_block": bool(re.search(r"^http\s*:", cfgtxt, re.M)), "trusted_networks": "trusted_networks" in cfgtxt,
               "x_forwarded": "use_x_forwarded_for" in cfgtxt, "db_scheme": m.group(1) if m else "sqlite (default)"}
cnt = lambda f, rx: len(re.findall(rx, yaml.get(f, ""), re.M))
R["counts"] = {"devices": len(stor("core.device_registry", "devices")), "areas": len(stor("core.area_registry", "areas")),
               "users": len([u for u in stor("auth", "users") if not u.get("system_generated")]),
               "entities": sum(sum(v.values()) for v in by.values()), "entities_disabled": edis,
               "automations": cnt("automations.yaml", r"^- (?:id|alias):"), "scenes": cnt("scenes.yaml", r"^- (?:id|name):"),
               "scripts": cnt("scripts.yaml", r"^[A-Za-z0-9_]+:\s*$")}
st = 0
for root, _, files in os.walk(os.path.join(CFG, ".storage")):
    for f in files:
        try:
            st += os.path.getsize(os.path.join(root, f))
        except OSError:
            pass
R["sizes"] = {"storage_mb": round(st / 1048576), "db_mb": mb(os.path.join(CFG, "home-assistant_v2.db"))}

# ---- custom drivers: what they are, whether used, and removed-API patterns in their code
PAT = {k: re.compile(v, re.M) for k, v in {
    "mired_names": r"min_mireds|max_mireds|_attr_color_temp\b|ATTR_COLOR_TEMP\b|ATTR_MIN_MIREDS|ATTR_MAX_MIREDS|\bmireds?\b",
    "legacy_light_support": r"\bSUPPORT_(?:BRIGHTNESS|COLOR_TEMP|COLOR|EFFECT|FLASH|TRANSITION|WHITE_VALUE)\b",
    "state_attr": r"\bstate_attr\b",
    "options_flow_config_entry": r"self\.config_entry\s*=(?!=)",
    "climate_old_names": r"def (?:temperature_unit|current_temperature|target_temperature)\b|_attr_(?:temperature_unit|current_temperature|target_temperature)\b",
    "color_temp_string": r"[\"']color_temp[\"']|\.color_temp\b",
    "voluptuous": r"^\s*(?:import|from)\s+voluptuous\b",
}.items()}
try:
    import homeassistant.components as _c
    core_dir = os.path.dirname(_c.__file__)
except Exception:
    core_dir = ""
cc, cust = os.path.join(CFG, "custom_components"), {}
if os.path.isdir(cc):
    for d in sorted(os.listdir(cc)):
        p = os.path.join(cc, d)
        if not os.path.isdir(p) or d.startswith("__"):
            continue
        try:
            man = json.loads(rd(os.path.join(p, "manifest.json")))
        except Exception:
            man = {}
        hits, n = {}, 0
        for root, _, files in os.walk(p):
            if "__pycache__" in root:
                continue
            for f in files:
                if not f.endswith(".py"):
                    continue
                n += 1
                t = rd(os.path.join(root, f))
                for k, rx in PAT.items():
                    if k == "climate_old_names" and "ClimateEntity" not in t:
                        continue
                    c = len(rx.findall(t))
                    if c:
                        hits[k] = hits.get(k, 0) + c
        used_yaml = any(re.search(r"(^%s\s*:)|(platform:\s*%s\b)" % (re.escape(d), re.escape(d)), t, re.M) for t in yaml.values())
        cust[d] = {"version": man.get("version"), "requirements": man.get("requirements") or [],
                   "core_override": (os.path.isdir(os.path.join(core_dir, d)) if core_dir else None),
                   "entries": dom.get(d, 0), "in_yaml": used_yaml, "hits": hits, "py_files": n}
        if d == "smartnode":
            cust[d]["new_dali_package"] = os.path.exists(os.path.join(p, "dali_lines.py"))
R["custom"] = cust

# ---- ALL integrations in use: UI config entries + entities + devices + YAML setups, whether built in or custom
core_ls = set(os.listdir(core_dir)) if core_dir and os.path.isdir(core_dir) else set()
known = (core_ls | set(cust)) if core_ls else (set(dom) | set(dis) | set(by) | set(cust))  # YAML words that are real integrations
SKIPF = re.compile(r"(^|/)(automations?|scripts?|scenes?)[^/]*\.ya?ml$|(^|/)secrets\.ya?ml$", re.I)  # trigger "platform:" and secret names are not integrations
yset, svc = set(), {}
for f, t in yaml.items():
    if re.search(r"(^|/)secrets\.ya?ml$", f, re.I):
        continue
    for a, b in re.findall(r"^\s*-?\s*(?:service|action)\s*:\s*['\"]?([a-z][a-z0-9_]*)\.([a-z][a-z0-9_]*)", t, re.M):
        svc[a + "." + b] = svc.get(a + "." + b, 0) + 1
    if SKIPF.search(f):
        continue
    for w in re.findall(r"^([a-z][a-z0-9_]*)(?:[ \t]+[^:#\n]+)?[ \t]*:", t, re.M) + re.findall(r"^\s*-?\s*platform\s*:\s*['\"]?([a-z][a-z0-9_]*)", t, re.M):
        if w in known:
            yset.add(w)
R["services_used"] = top(svc, 80)
I = {}
for d in set(dom) | set(dis) | set(by) | set(devs) | yset:
    c = cust.get(d)
    kind = ("custom+builtin" if c["core_override"] else "custom") if c else ("builtin" if d in core_ls else ("unknown" if core_ls else "?"))
    try:
        mf = json.loads(rd(os.path.join(core_dir, d, "manifest.json"))) if core_ls else {}
    except Exception:
        mf = {}
    if mf.get("integration_type") == "entity" and not (dom.get(d) or by.get(d) or devs.get(d)):
        continue  # "sensor:" / "light:" in YAML only holds platforms, which are listed on their own
    I[d] = {"kind": kind, "entries": dom.get(d, 0), "disabled": dis.get(d, 0), "sources": src.get(d, {}), "yaml": d in yset,
            "entities": sum(by.get(d, {}).values()), "types": by.get(d, {}), "devices": devs.get(d, 0),
            "iot": mf.get("iot_class"), "itype": mf.get("integration_type")}
R["integrations"] = I

# ---- flags: BLOCK = this hub cannot be upgraded as is, FIX = known to break on 2026.12, CHECK = verify, INFO = note
hs = R["host"]
net = dict(x.split("=", 1) for x in hs.get("net", "").split() if "=" in x)
if not R["ha"]["container"]:
    flag("BLOCK", "NO_HA_CONTAINER", "no HA container found: is this a hub?")
sa, sg = hs.get("serial") or "", hs.get("serial_agent") or ""
if not sa or sa.upper() == "UNKNOWN":
    flag("CHECK", "SERIAL_MISSING", "hub serial file (/app/serial_no) is empty or UNKNOWN (agent serial: %s)" % (sg or "none"))
elif sg and sa != sg:
    flag("CHECK", "SERIAL_MISMATCH", "hub serial %s differs from the agent's info.json serial %s (backup and restore use the agent one)" % (sa, sg))
if hs.get("docker_arch") not in (None, "", "amd64", "arm64"):
    flag("BLOCK", "ARCH_32BIT", "Docker arch is %s: the 2026.12 image needs 64-bit (amd64/arm64)" % hs.get("docker_arch"))
if net.get("pypi") == "000" or net.get("pyfiles") == "000":
    flag("BLOCK", "NO_PYPI", "pypi.org / files.pythonhosted.org not reachable: custom drivers cannot download their packages on the first start")
if num(hs.get("disk_docker_mb")) is not None and num(hs["disk_docker_mb"]) < 4000:
    flag("BLOCK", "LOW_DISK", "only %s MB free where Docker stores images (new image + old image kept for rollback)" % hs["disk_docker_mb"])
need = 2 * (R["sizes"]["db_mb"] + R["sizes"]["storage_mb"]) + 500
if num(hs.get("disk_cfg_mb")) is not None and num(hs["disk_cfg_mb"]) < need:
    flag("CHECK", "BACKUP_SPACE", "%s MB free next to the config; a backup copy of .storage + database needs about %s MB" % (hs["disk_cfg_mb"], need))
if R["sizes"]["db_mb"] > 500:
    flag("CHECK", "BIG_DB", "recorder database is %s MB: the first start may migrate it slowly" % R["sizes"]["db_mb"])
if re.search(r"commit=\d{3,}", hs.get("root_opts", "")):
    flag("INFO", "FS_COMMIT", "root filesystem mounted with %s: an unclean shutdown can corrupt files (seen once: a corrupt Python .pyc stopped mobile_app)" % re.search(r"commit=\d+", hs["root_opts"]).group(0))
Y = lambda k: sum(ym[k].values())
if Y("old_template_syntax"):
    flag("FIX", "OLD_TEMPLATE_YAML", "%d old 'platform: template' lines (removed in 2026.6): %s" % (Y("old_template_syntax"), ", ".join(ym["old_template_syntax"])))
if Y("mired_color_temp"):
    flag("FIX", "MIRED_IN_YAML", "%d 'color_temp:' (mired) lines, light.turn_on rejects them: %s" % (Y("mired_color_temp"), ", ".join("%s x%d" % kv for kv in ym["mired_color_temp"].items())))
if Y("kelvin_param"):
    flag("FIX", "KELVIN_PARAM", "%d old 'kelvin:' lines, use color_temp_kelvin: %s" % (Y("kelvin_param"), ", ".join(ym["kelvin_param"])))
if Y("mqtt_object_id"):
    flag("CHECK", "MQTT_OBJECT_ID", "'object_id' in MQTT YAML (removed in 2026.4): %s" % ", ".join(ym["mqtt_object_id"]))
if Y("sun_trigger"):
    flag("CHECK", "SUN_TRIGGER", "%d sun triggers: the default offset_type changed in 2026.11 (%s)" % (Y("sun_trigger"), ", ".join(ym["sun_trigger"])))
if Y("admin_only_services"):
    flag("CHECK", "ADMIN_SERVICES", "update.install / mqtt.publish / mqtt.dump are admin only now: %s" % ", ".join(ym["admin_only_services"]))
if Y("color_temp_in_template"):
    flag("CHECK", "COLOR_TEMP_TEMPLATE", "templates read the old color_temp attribute: %s" % ", ".join(ym["color_temp_in_template"]))
if re.search(r"ha_admin_services=[1-9]", R["nodered"]):
    flag("CHECK", "NODERED_ADMIN_SERVICES", "Node-RED calls update.install / mqtt.publish / mqtt.dump: " + R["nodered"])
if re.search(r"color_temp_refs=[1-9]", R["nodered"]):
    flag("CHECK", "NODERED_COLOR_TEMP", "Node-RED flows mention color_temp (mired?): " + R["nodered"])
for d, c in cust.items():
    hit, use = c["hits"], (c["entries"] or c["in_yaml"])
    if d == "hacs":
        flag("INFO", "HACS_FOLDER", "hacs folder present (HA 2026.11 has its own Marketplace); remove it")
        continue
    if not use:
        flag("INFO", "UNUSED_CUSTOM", "%s: in custom_components but not set up (no entry, no YAML)" % d)
    new = c.get("new_dali_package")
    for k, lvl, msg in (("mired_names", "FIX", "uses removed mired names"), ("legacy_light_support", "FIX", "uses removed SUPPORT_* light flags"),
                        ("state_attr", "FIX", "imports state_attr, driver will not load")):
        # the new smartnode package is already moved to Kelvin / ColorMode, so its mired / SUPPORT_* mentions are not flagged
        if hit.get(k) and not (new and k != "state_attr"):
            flag(lvl if use else "INFO", "CUSTOM_" + k.upper(), "%s: %s (%d hits)%s" % (d, msg, hit[k], "" if use else " - not in use"))
    if hit.get("options_flow_config_entry"):
        flag("CHECK", "CUSTOM_OPTIONS_FLOW", "%s: sets self.config_entry in an options flow (removed)" % d)
    if hit.get("climate_old_names"):
        flag("CHECK", "CUSTOM_CLIMATE_NAMES", "%s: old climate temperature names (warning now, stops 2027.11)" % d)
    if hit.get("color_temp_string") and not hit.get("mired_names"):
        flag("INFO", "CUSTOM_COLOR_TEMP_STRING", "%s: mentions 'color_temp' (%d): may be fine, may send mired" % (d, hit["color_temp_string"]))
    if c["core_override"]:
        flag("CHECK", "CUSTOM_OVERRIDES_CORE", "%s: our copy overrides the HA built-in one: keep and test, or remove" % d)
    if d == "smartnode" and not new:
        flag("FIX", "SMARTNODE_OLD", "smartnode is the old package (no dali_lines.py): install the new SmartNode DALI package first")
for d, v in I.items():
    if v["kind"] == "unknown" and (v["entries"] or v["entities"]):
        flag("CHECK", "UNKNOWN_INTEGRATION", "%s: %d entries / %d entities but no driver in HA or custom_components (removed or renamed?)" % (d, v["entries"], v["entities"]))
for c in R["containers"]:
    if c["status"] and not c["status"].startswith("Up") or "unhealthy" in c["status"]:
        flag("INFO", "CONTAINER_NOT_OK", "%s: %s" % (c["name"], c["status"]))

# ---- human summary
P("=" * 70)
P("CUE HA UPGRADE INVENTORY v2   %s   %s   serial %s   %s" % (hs.get("name"), hs.get("ip"), hs.get("id") or "?", hs.get("time")))
P("=" * 70)
P("SERIAL hub %s | agent info.json %s" % (hs.get("serial") or "none", hs.get("serial_agent") or "none"))
P("HOST   %s | kernel %s | %s | docker %s (%s) | %s cpu | %s MB ram (%s free)" % (hs.get("os"), hs.get("kernel"), hs.get("arch"), hs.get("docker"), hs.get("docker_arch"), hs.get("cpus"), hs.get("mem_mb"), hs.get("memavail_mb")))
P("DISK   free for docker %s MB | free next to config %s MB | root mount: %s" % (hs.get("disk_docker_mb"), hs.get("disk_cfg_mb"), hs.get("root_opts")))
P("NET    " + hs.get("net", "?") + "   (200/301/401/404 = reachable, 000 = not)")
P("HA     version %s | python %s | image %s" % (R["ha"]["version"] or "?", R["ha"]["python"], R["ha"]["image"] or "?"))
k = R["counts"]
P("USAGE  %d devices | %d entities (%d disabled) | lights %d (%d with colour temp) | %d users | %d automations | %d scenes | %d scripts" % (
    k["devices"], k["entities"], k["entities_disabled"], lights["total"], lights["color_temp"], k["users"], k["automations"], k["scenes"], k["scripts"]))
P("SIZE   .storage %d MB | database %d MB (%s) | http block %s | trusted_networks %s" % (R["sizes"]["storage_mb"], R["sizes"]["db_mb"], R["config"]["db_scheme"], R["config"]["http_block"], R["config"]["trusted_networks"]))
P("")
P("ALL INTEGRATIONS IN USE (%d): from UI setups, entities, devices and YAML. kind: builtin = ships with HA | custom = custom_components | unknown = no driver found" % len(I))
P("  %-24s %-14s %7s %8s %7s %5s  %-18s %s" % ("integration", "kind", "entries", "entities", "devices", "yaml", "connection", "entity types"))
for d, v in sorted(I.items(), key=lambda kv: (-kv[1]["entities"], -kv[1]["entries"], kv[0])):
    P("  %-24s %-14s %7s %8d %7d %5s  %-18s %s" % (d, v["kind"], str(v["entries"]) + ("+%doff" % v["disabled"] if v["disabled"] else ""), v["entities"], v["devices"],
                                               "yes" if v["yaml"] else "", v["iot"] or "-", ", ".join("%s %d" % kv for kv in sorted(v["types"].items(), key=lambda kv: -kv[1])[:4])))
P("ENTITY TYPES: " + ", ".join("%s %d" % kv for kv in sorted(ed.items(), key=lambda kv: -kv[1])))
P("")
P("DEVICE MODELS (integration | manufacturer / model, count; top 25):")
for k, n in list(R["device_models"].items())[:25]:
    P("  %4d  %s" % (n, k))
P("")
P("SERVICES CALLED from YAML automations / scripts / scenes (top 30; Node-RED flows are counted in the NODE-RED line):")
for k, n in list(R["services_used"].items())[:30]:
    P("  %4d  %s" % (n, k))
if not R["services_used"]:
    P("  none found")
P("")
P("CUSTOM DRIVERS (custom_components):")
for d, c in cust.items():
    P("  %-18s v%s | %s | %s%s" % (d, c["version"], "in use" if (c["entries"] or c["in_yaml"]) else "NOT USED", ("overrides HA built-in | " if c["core_override"] else ""),
                                 (", ".join("%s %d" % kv for kv in c["hits"].items()) or "no flagged patterns")))
reqs = sorted({r for c in cust.values() for r in c["requirements"]})
if reqs:
    P("  python packages the custom drivers download on first start: " + ", ".join(reqs))
P("")
P("CONTAINERS:")
for c in R["containers"]:
    P("  %-22s %-58s %s" % (c["name"], c["image"], c["status"]))
if R["nodered"]:
    P("NODE-RED: " + R["nodered"])
P("")
P("LIVE HA LOG: deprecation / failure lines (count, text):")
for l in R["log_warnings"][:15]:
    P("  " + l)
if not R["log_warnings"]:
    P("  none found")
P("")
P("FLAGS (BLOCK = cannot upgrade as is | FIX = known to break on 2026.12 | CHECK = verify | INFO)")
order = {"BLOCK": 0, "FIX": 1, "CHECK": 2, "INFO": 3}
for f in sorted(R["flags"], key=lambda f: order[f["level"]]):
    P("  [%-5s] %s: %s" % (f["level"], f["code"], f["msg"]))
if not R["flags"]:
    P("  none")
P("")
print("CUE_INV_JSON " + json.dumps(R, separators=(",", ":")))
PY
}

# ---- run it
run() {
if [ "$HARUN" = "true" ]; then
  prog | tm 120 docker exec -i -e CFG=/config \
    -e H_ID -e H_SERIAL -e H_SERIAL_AGENT -e H_NAME -e H_IP -e H_TIME -e H_OS -e H_KERNEL -e H_ARCH -e H_CPUS -e H_MEM_MB -e H_MEMAVAIL_MB -e H_DOCKER -e H_DOCKER_ARCH \
    -e H_DISK_DOCKER_MB -e H_DISK_CFG_MB -e H_ROOT_OPTS -e H_NET -e H_CONTAINERS -e H_NODERED -e H_LOGWARN -e H_HA_CONTAINER -e H_HA_IMAGE \
    "$HA" python3 -
else
  PY=${CUE_INV_PY:-$(command -v python3 || command -v python)}
  CFGX=${CUE_INV_CFG:-${CFGH:-/srv/homeassistant/homeassistant}}
  if [ -n "$PY" ] && [ -d "$CFGX" ]; then
    echo "NOTE: HA container is not running (or not found); reading the config folder $CFGX with host python"
    prog | CFG="$CFGX" "$PY" -
  else
    echo "CUE HA UPGRADE INVENTORY: HA container not running and no config folder or python on the host."
    echo "host=$H_NAME ip=$H_IP arch=$H_ARCH docker=$H_DOCKER ($H_DOCKER_ARCH) net=$H_NET"
    echo "containers:"; echo "$H_CONTAINERS"
  fi
fi
}

# ---- keep the result: MeshCentral's Run Commands shows no output, so the hub saves it and can send it to the receiver
# (cue-ha-inventory-receiver.py). To send: CUE_INV_URL=https://<server>:<port>/upload CUE_INV_KEY=<secret> sh cue-ha-inventory.sh
OUT=$(run 2>&1)
printf '%s\n' "$OUT"
umask 077
RF="/tmp/cue-inventory-${H_ID:-unknown}.txt"
printf '%s\n' "$OUT" > "$RF" 2>/dev/null && echo "SAVED $RF (delete it when done)"
if [ -n "$CUE_INV_URL" ]; then
  U="$CUE_INV_URL?id=${H_ID:-$H_NAME}"
  if command -v curl >/dev/null 2>&1; then
    R=$(curl -sS -m 40 -o /dev/null -w '%{http_code}' -X POST -H "X-Cue-Key: $CUE_INV_KEY" --data-binary "@$RF" "$U" 2>&1)
  else
    R=$(wget -q -T 40 -O /dev/null --header="X-Cue-Key: $CUE_INV_KEY" --post-file="$RF" "$U" 2>&1 && echo 200 || echo failed)
  fi
  echo "UPLOAD to $CUE_INV_URL: $R (200 = received)"
fi
