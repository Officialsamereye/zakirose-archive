#!/usr/bin/env bash
# Zaki Rose Archive: LucidLink → Google Drive from the cloud server (no Dropbox, no home internet).
# Each pass, for every project folder in the Google drop folders on the mounted LucidLink filespaces:
#   1. copy it into Google Drive (stops at Google's daily upload limit and continues next pass)
#   2. once Google holds every file, fingerprint-check every file against LucidLink (MD5, read from LucidLink)
#   3. write the app's report to Google Drive "_Archive Reports/<project>.json"
# The Mac app shows "Ready to confirm"; only you remove anything from LucidLink, from the app. Nothing is deleted here.
set -u
GD="${ZR_GD:-GoogleDrive:ZR Archive}"
REP="$GD/_Archive Reports"; STAT="$REP/Cloud status"
DROPS_FILE="${ZR_DROPS:-/etc/zr/drops.txt}"
W="${ZR_WORK:-/var/lib/zr}"; LOG="$W/worker.log"; mkdir -p "$W"
EX=(--exclude ".DS_Store" --exclude "._*" --exclude "Thumbs.db" --exclude "desktop.ini" --exclude ".lucid*" --exclude "*.partial")
say() { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
status() { # project phase srcSizeJson dstSizeJson
  python3 -c 'import json,sys,datetime;p,ph,s,d=sys.argv[1:5];print(json.dumps({"project":p,"phase":ph,"total":json.loads(s or "{}"),"sent":json.loads(d or "{}"),"at":datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")}))' "$1" "$2" "$3" "$4" > "$W/status.json"
  rclone copyto "$W/status.json" "$STAT/$1.json" 2>>"$LOG"
}
now() { date -u '+%Y-%m-%dT%H:%M:%S.000Z'; }
hb() { # heartbeat the Mac app shows: phase [project]
  printf '{"server":"zr-lucid","phase":"%s","project":"%s","at":"%s"}' "$1" "${2:-}" "$(now)" > "$W/hb.json"
  rclone copyto "$W/hb.json" "$STAT/_server-zr-lucid.json" 2>>"$LOG"
}
LIMIT_RE='uploadLimitExceeded|rate limit exceeded|upload limit'
PRIO_DIR="$STAT"; PRIO_REP="$REP"
prio_active() { # prints the Google-priority projects that aren't verified in Google yet, one per line
  local C; C=$(rclone cat "$PRIO_DIR/_control.json" 2>/dev/null || true)
  [ -z "$C" ] && return 0
  printf '%s' "$C" | python3 -c 'import json,sys
try: print("\n".join(json.load(sys.stdin).get("googlePriority", [])))
except Exception: pass' | while IFS= read -r PP; do
    [ -z "$PP" ] && continue
    rclone cat "$PRIO_REP/$PP.json" 2>/dev/null | python3 -c 'import json,sys
try: sys.exit(0 if json.load(sys.stdin).get("status") == "passed" else 1)
except Exception: sys.exit(1)' || echo "$PP"
  done
}


CTRL_FILE="$STAT/_control.json"
# ---- power: turn this server off after an idle hour (the Mac app turns it on when it's needed) ----
POWER_ENV="${ZR_POWER_ENV:-/etc/zr/power.env}"; IDLE_SECS="${ZR_IDLE:-3600}"; LASTWORK=$(date +%s); ME="${ZR_NAME:-$(hostname -s)}"
power_off_if_idle() { # $1: 1 if this pass did any work. Returns 0 only if the server is being turned off.
  [ "${1:-0}" = 1 ] && { LASTWORK=$(date +%s); return 1; }
  local cfg; cfg=$(cat "$POWER_ENV" 2>/dev/null || sudo -n cat "$POWER_ENV" 2>/dev/null || true)
  [ -n "$cfg" ] || return 1
  [ $(( $(date +%s) - LASTWORK )) -ge "$IDLE_SECS" ] || return 1
  # stay on while asked to: _control.json "awake": {"<server>": "<until, ISO time>"} (the app's On button, MediaVault)
  if rclone cat "$CTRL_FILE" 2>/dev/null | python3 -c 'import json,sys,datetime
try: u = json.load(sys.stdin).get("awake", {}).get(sys.argv[1], "")
except Exception: u = ""
try: sys.exit(0 if u and datetime.datetime.fromisoformat(u.replace("Z", "+00:00")) > datetime.datetime.now(datetime.timezone.utc) else 1)
except Exception: sys.exit(1)' "$ME"; then return 1; fi
  local POWER_URL="" POWER_TOKEN=""; eval "$(printf '%s\n' "$cfg" | grep -E '^POWER_(URL|TOKEN)="[^"`$]*"$')"
  [ -n "$POWER_URL" ] && [ -n "$POWER_TOKEN" ] || return 1
  say "Nothing to do for $((IDLE_SECS / 60)) minutes: turning this server off. It turns back on when projects are waiting or you press On in the app."
  hb off
  if curl -fsS -m 60 -X POST -H "X-ZR-Token: $POWER_TOKEN" "$POWER_URL?action=stop&vm=$ME" >>"$LOG" 2>&1; then sleep 900; return 0; fi
  say "Couldn't turn off; staying on"; LASTWORK=$(date +%s); return 1
}
SELF="$(readlink -f "$0")"
selfupdate() {
  curl -fsSL "https://raw.githubusercontent.com/Officialsamereye/zakirose-archive/main/vm/zr-lucid-worker.sh" -o "$W/new-worker.sh" 2>/dev/null || return 0
  if ! cmp -s "$W/new-worker.sh" "$SELF" && bash -n "$W/new-worker.sh"; then cp "$W/new-worker.sh" "$SELF"; chmod +x "$SELF"; say "Updated the worker; restarting it"; exec "$SELF"; fi
}
while true; do
  [ -z "${ZR_NOUPDATE:-}" ] && selfupdate
  PRIO=$(prio_active); [ -n "$PRIO" ] && say "Google priority: $(echo "$PRIO" | paste -sd, -)"
  WORKED=0
  while IFS= read -r DROP <&4; do
    [ -z "$DROP" ] || [ "${DROP:0:1}" = "#" ] && continue
    [ -d "$DROP" ] || { say "Drop folder not found (is the filespace mounted?): $DROP"; continue; }
    find "$DROP" -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%f\n' | sort > "$W/all.txt"
    { grep -Fxf <(printf '%s\n' "$PRIO") "$W/all.txt"; grep -vFxf <(printf '%s\n' "$PRIO") "$W/all.txt"; } > "$W/projects.txt" 2>/dev/null || cp "$W/all.txt" "$W/projects.txt"
    while IFS= read -r P <&3; do
      SRC="$DROP/$P"; DST="$GD/$P"
      S=$(rclone size "$SRC" --json "${EX[@]}" 2>>"$LOG") || { say "$P: couldn't measure on LucidLink"; continue; }
      PREV=$(rclone cat "$REP/$P.json" 2>/dev/null || true)
      printf '%s' "$PREV" > "$W/prev.json"
      rm -f "$W/src-now.json"
      if python3 -c 'import json,sys;sys.exit(0 if json.load(open(sys.argv[1])).get("status")=="passed" else 1)' "$W/prev.json" 2>/dev/null; then
        rclone lsjson "$SRC" -R --files-only "${EX[@]}" > "$W/src-now.json" 2>>"$LOG" || rm -f "$W/src-now.json"
      fi
      ACT=$(python3 - "$S" "$W/prev.json" "$W/src-now.json" <<'PY'
import sys, json
s = json.loads(sys.argv[1])
try: prev = json.load(open(sys.argv[2]))
except Exception: prev = None
try: now = json.load(open(sys.argv[3]))
except Exception: now = None
if s.get("count", 0) == 0: print("skip")
elif prev and prev.get("confirmedAt"): print("skip")
elif prev and prev.get("status") == "passed":
    # Already verified. Only new or changed files are a reason to send again. Files disappearing means the
    # project is being removed from LucidLink (or was trimmed): there is nothing to send, and the passed
    # report must stay as it is.
    led = prev.get("files") or {}
    if now is None or not led:
        same = {k: prev["size"]["source"].get(k) for k in ("count", "bytes")} == {"count": s["count"], "bytes": s["bytes"]}
        shrunk = s["count"] <= prev["size"]["source"].get("count", 0) and s["bytes"] <= prev["size"]["source"].get("bytes", 0)
        print("skip" if same or shrunk else "work")
    else:
        fresh = [f for f in now if f["Path"] not in led or (led[f["Path"]][0] if isinstance(led[f["Path"]], list) else led[f["Path"]]) != f["Size"]]
        print("work" if fresh else "skip")
else: print("work")
PY
)
      if [ "$ACT" != "work" ]; then
        python3 -c 'import json,sys;sys.exit(0 if json.loads(sys.argv[1]).get("count",0)==0 else 1)' "$S" 2>/dev/null && \
          { rclone cat "$STAT/$P.json" 2>/dev/null | grep -q '"empty"' || status "$P" empty "$S" '{}'; }
        continue
      fi
      if [ -n "$PRIO" ] && ! printf '%s\n' "$PRIO" | grep -Fxq "$P"; then # waits its turn behind the Google-priority project(s)
        WORKED=1; status "$P" held "$S" "$(rclone size "$DST" --json "${EX[@]}" 2>/dev/null || echo '{}')"; continue
      fi
      WORKED=1
      G=$(rclone size "$DST" --json "${EX[@]}" 2>/dev/null || echo '{"count":0,"bytes":0}')
      status "$P" sending "$S" "$G"; hb sending "$P"
      say "$P: sending to Google Drive"
      T0=$(now); LOGSZ=$(stat -c %s "$W/copy.log" 2>/dev/null || echo 0)
      rclone copy "$SRC" "$DST" "${EX[@]}" --transfers 4 --checkers 8 --drive-chunk-size 64M --drive-stop-on-upload-limit \
        --stats 10m --stats-one-line --log-file "$W/copy.log" --log-level INFO &
      CP=$!
      while kill -0 $CP 2>/dev/null; do  # live progress for the Mac app every 5 minutes
        for i in $(seq 60); do kill -0 $CP 2>/dev/null || break; sleep 5; done
        kill -0 $CP 2>/dev/null || break
        G=$(rclone size "$DST" --json "${EX[@]}" 2>/dev/null) && status "$P" sending "$S" "$G"; hb sending "$P"
      done
      wait $CP
      T1=$(now)
      G=$(rclone size "$DST" --json "${EX[@]}" 2>/dev/null || echo '{"count":0,"bytes":0}')
      if ! python3 -c 'import json,sys;s,g=json.loads(sys.argv[1]),json.loads(sys.argv[2]);sys.exit(0 if g["count"]>=s["count"] and g["bytes"]>=s["bytes"] else 1)' "$S" "$G"; then
        if tail -c +$((LOGSZ+1)) "$W/copy.log" 2>/dev/null | grep -qiE "$LIMIT_RE"; then
          status "$P" limit "$S" "$G"; hb limit "$P"; say "$P: Google's daily upload limit reached; continues next pass"
        else status "$P" waiting "$S" "$G"; say "$P: Google doesn't have every file yet; continues next pass"; fi
        continue
      fi
      status "$P" checking "$S" "$G"; hb checking "$P"
      say "$P: fingerprint-checking every file against LucidLink"
      rm -f "$W/combined.txt" "$W/list.json"
      rclone check "$SRC" "$DST" --one-way --combined "$W/combined.txt" "${EX[@]}" --checkers 8 2>>"$LOG"; CK=$?
      rclone lsjson "$SRC" -R --files-only "${EX[@]}" > "$W/list.json" 2>>"$LOG"
      python3 - "$P" "$SRC" "$DST" "$S" "$G" "$CK" "$T0" "$T1" "$W/combined.txt" "$W/list.json" > "$W/report.json" <<'PY'
import sys, json, datetime
p, src, dst, s, g, ck, t0, t1, comb, lst = sys.argv[1:11]
s, g = json.loads(s), json.loads(g)
c = {"=": [], "-": [], "*": [], "!": []}
try:
    for l in open(comb, encoding="utf-8", errors="replace"):
        l = l.rstrip("\n")
        if len(l) > 2 and l[0] in c: c[l[0]].append(l[2:])
except FileNotFoundError: pass
try: listing = {f["Path"]: [f["Size"], f["ModTime"]] for f in json.load(open(lst))}
except Exception: listing = {}
m = set(c["="]); dups = [x for x in c["!"] if x in m]; c["!"] = [x for x in c["!"] if x not in m]  # extra identical copies in Google aren't failures
ok = len(m) >= s["count"] and not (c["-"] or c["*"] or c["!"])
size_ok = g["count"] >= s["count"] and g["bytes"] >= s["bytes"]
now = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
print(json.dumps({"app": "Zaki Rose Archive", "version": 1, "lane": "gdrive", "destinationName": "Google Drive", "project": p,
  "source": src, "destination": dst, "by": "cloud server", "transferStarted": t0, "transferFinished": t1, "verifiedAt": now,
  "size": {"source": s, "destination": g, "ok": size_ok},
  "check": {"mode": "full", "ok": ok, "hashType": "md5", "differ": c["*"][:200], "missing": c["-"][:200], "errors": c["!"][:200],
            "note": f'{len(m)} of {s["count"]} files fingerprint-matched by the cloud server' + (f' ({len(dups)} extra identical copies in Google)' if dups else "")},
  "media": [], "mediaOk": True, "status": "passed" if ok and size_ok else "failed", "confirmedAt": None,
  "files": {k: v for k, v in listing.items() if k in set(c["="])}, "ledgerFrom": "cloud server check"}, indent=1))
PY
      # Never let a late or interrupted check replace a verified (or confirmed) report: if the project vanished or
      # shrank on LucidLink while we worked, it is being removed and the earlier passed report is the record.
      LATEST=$(rclone cat "$REP/$P.json" 2>/dev/null || true); printf '%s' "$LATEST" > "$W/latest.json"
      if python3 - "$W/report.json" "$W/latest.json" "$SRC" <<'PY'
import json, os, sys
new = json.load(open(sys.argv[1]))
try: old = json.load(open(sys.argv[2]))
except Exception: old = None
gone = not os.path.isdir(sys.argv[3])
shrunk = False
if old and old.get("status") == "passed":
    try: shrunk = new["size"]["source"]["count"] < old["size"]["source"]["count"] or new["size"]["source"]["bytes"] < old["size"]["source"]["bytes"]
    except Exception: pass
keep = old and (old.get("confirmedAt") or (old.get("status") == "passed" and new["status"] != "passed" and (gone or shrunk)))
sys.exit(0 if keep else 1)
PY
      then say "$P: left the verified report as it is (the project changed on LucidLink during the check; it is probably being removed)"; continue; fi
      rclone copyto "$W/report.json" "$REP/$P.json" 2>>"$LOG"
      ST=$(python3 -c 'import json,sys;r=json.load(open(sys.argv[1]));print(r["status"].upper(), r["check"]["note"], "| differ", len(r["check"]["differ"]), "missing", len(r["check"]["missing"]), "errors", len(r["check"]["errors"]))' "$W/report.json")
      status "$P" "$( [ "${ST%% *}" = PASSED ] && echo done || echo failed )" "$S" "$G"
      say "$P: $ST"
    done 3< "$W/projects.txt"
  done 4< "$DROPS_FILE"
  [ "$(python3 -c 'import json;print(json.load(open("'"$W"'/hb.json")).get("phase",""))' 2>/dev/null)" = limit ] || hb idle
  power_off_if_idle "$WORKED" && continue
  say "Pass complete; next pass in $(( ${ZR_SLEEP:-1800} / 60 )) minutes"
  sleep "${ZR_SLEEP:-1800}"
done
