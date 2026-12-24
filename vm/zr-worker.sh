#!/usr/bin/env bash
# Zaki Rose Archive cloud worker.
# Every pass: copy the whole Dropbox archive into Google Drive, then fingerprint-check each
# project that Google now fully holds (Dropbox files are read back and MD5'd, then compared
# with the MD5 Google keeps). Results go to Dropbox "_Archive Reports/Cloud checks/<project>.json",
# where the Mac app reads them. Nothing is ever deleted here.
# A failed check is retried for the failed files only; extra identical copies in Google are noted, not failures.
# The worker updates itself from GitHub at the start of each pass.
set -u
SELF="$(readlink -f "$0")"
SRCURL="https://raw.githubusercontent.com/Officialsamereye/zakirose-archive/main/vm/zr-worker.sh"
DBX="${ZR_DBX:-Dropbox:/ZR Team Folder/LucidLinkArchive}"
GD="${ZR_GD:-GoogleDrive:ZR Archive}"
RES="$DBX/_Archive Reports/Cloud checks"
HOMEDIR="$HOME/zr"; W="$HOMEDIR/work"; LOG="$HOMEDIR/worker.log"
mkdir -p "$W"
EX=(--exclude ".DS_Store" --exclude "._*" --exclude "Thumbs.db" --exclude "desktop.ini" --exclude ".lucid*" --exclude "*.partial")
say() { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
HBDIR="$GD/_Archive Reports/Cloud status"; PRIO_DIR="$HBDIR"; PRIO_REP="$GD/_Archive Reports"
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

hb() { printf '{"server":"zr-bridge","phase":"%s","project":"%s","at":"%s"}' "$1" "${2:-}" "$(date -u '+%Y-%m-%dT%H:%M:%S.000Z')" > "$W/hb.json"; rclone copyto "$W/hb.json" "$HBDIR/_server-zr-bridge.json" 2>>"$LOG"; }

cat > "$W/zr_check.py" <<'PY'
import sys, json, datetime
mode = sys.argv[1]
now = lambda: datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z")
def load(p):
    try: return json.loads(p) if p.strip() else None
    except Exception: return None
def sums_paths(path):
    out = set()
    try:
        for l in open(path, encoding="utf-8", errors="replace"):
            l = l.rstrip("\n")
            if len(l) > 34 and l[32:34] == "  ": out.add(l[34:])
    except FileNotFoundError: pass
    return out
def combined(path):
    c = {"=": set(), "-": set(), "*": set(), "!": set()}
    try:
        for l in open(path, encoding="utf-8", errors="replace"):
            l = l.rstrip("\n")
            if len(l) > 2 and l[0] in c: c[l[0]].add(l[2:])
    except FileNotFoundError: pass
    return c
def result(p, d, matched, files, missing, differ, errors, unhashed, dups, note=""):
    failed = sorted(set(missing) | set(differ) | set(errors) | set(unhashed))
    ok = not failed and matched >= d["count"]
    return {"project": p, "checkedAt": now(), "by": "cloud server", "ok": ok, "files": files, "matched": matched,
            "dropbox": {"count": d["count"], "bytes": d["bytes"]},
            "counts": {"missing": len(missing), "differ": len(differ), "errors": len(errors) + len(unhashed), "duplicates": len(dups)},
            "missing": sorted(missing)[:50], "differ": sorted(differ)[:50], "errors": sorted(set(errors) | set(unhashed))[:50],
            "duplicates": sorted(dups)[:50], "failed": failed, "note": note}

if mode == "decide":
    d, g, prev = json.loads(sys.argv[2]), load(sys.argv[3]) or {}, load(sys.argv[4])
    same = prev and prev.get("dropbox") == {"count": d["count"], "bytes": d["bytes"]}
    c = (prev or {}).get("counts", {})
    if d.get("count", 0) == 0: print("skip")
    elif g.get("count", 0) < d["count"] or g.get("bytes", 0) < d["bytes"]: print("wait")
    elif same and prev.get("ok"): print("skip")
    # every file matched; the only "errors" were extra identical copies in Google
    elif same and prev.get("matched", 0) >= d["count"] and not c.get("missing") and not c.get("differ"): print("upgrade")
    elif same and isinstance(prev.get("failed"), list) and prev["failed"] and prev.get("matched", 0) + len(prev["failed"]) >= d["count"]: print("retry")
    else: print("check")
elif mode == "upgrade":
    p, d, prev = sys.argv[2], json.loads(sys.argv[3]), json.loads(sys.argv[4])
    r = result(p, d, prev["matched"], prev["files"], [], [], [], [], prev.get("errors", []), "every file matched; extra identical copies in Google Drive noted")
    print(json.dumps(r, indent=1))
elif mode == "full":  # p d sums combined dropbox-listing
    p, d = sys.argv[2], json.loads(sys.argv[3])
    hashed, c = sums_paths(sys.argv[4]), combined(sys.argv[5])
    try: listed = {l.rstrip("\n") for l in open(sys.argv[6], encoding="utf-8", errors="replace") if l.strip()}
    except FileNotFoundError: listed = set()
    matched = c["="]
    print(json.dumps(result(p, d, len(matched), len(hashed), c["-"] - matched, c["*"] - matched, c["!"] - matched,
                            listed - hashed, c["!"] & matched), indent=1))
elif mode == "retry":  # p d prev sums combined failed-list
    p, d, prev = sys.argv[2], json.loads(sys.argv[3]), json.loads(sys.argv[4])
    hashed, c = sums_paths(sys.argv[5]), combined(sys.argv[6])
    want = set(prev["failed"]); matched = c["="] & want
    print(json.dumps(result(p, d, prev["matched"] + len(matched), prev["matched"] + len(hashed),
                            c["-"] - matched, c["*"] - matched, c["!"] - matched, want - hashed, set(prev.get("duplicates", [])) | (c["!"] & matched),
                            f"re-checked only the {len(want)} file(s) that failed before"), indent=1))
elif mode == "say":
    r = json.load(open(sys.argv[2])); c = r["counts"]
    print(("PASSED " if r["ok"] else "DID NOT PASS ") + f'{r["matched"]}/{r["dropbox"]["count"]} files match'
          + (f' · {c["duplicates"]} extra identical copies in Google' if c.get("duplicates") else "")
          + ("" if r["ok"] else f' · missing {c["missing"]}, differ {c["differ"]}, unreadable {c["errors"]}'))
PY

CTRL_FILE="$HBDIR/_control.json"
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
selfupdate() {
  curl -fsSL "$SRCURL" -o "$W/new-worker.sh" 2>/dev/null || return 0
  if ! cmp -s "$W/new-worker.sh" "$SELF" && bash -n "$W/new-worker.sh"; then
    cp "$W/new-worker.sh" "$SELF"; chmod +x "$SELF"; say "Updated the worker; restarting it"; exec "$SELF"
  fi
}

while true; do
  [ -z "${ZR_NOUPDATE:-}" ] && selfupdate
  PRIO=$(prio_active | paste -sd, -)
  WORKED=0
  LOGSZ=$(stat -c %s "$HOMEDIR/copy.log" 2>/dev/null || echo 0)
  if [ -n "$PRIO" ]; then # Google priority: only send the priority projects' Dropbox parts; everything else waits
    say "Google priority: $PRIO. Holding other Dropbox → Google copies"; hb priority "$PRIO"
    FILT=(--exclude "/_Archive Reports/**"); IFS=',' read -ra PL <<< "$PRIO"; for PP in "${PL[@]}"; do FILT+=(--include "/$PP/**"); done; FILT+=(--exclude "*")
  else say "Copying Dropbox → Google Drive"; hb copying; FILT=(--exclude "/_Archive Reports/**"); fi
  rclone copy "$DBX" "$GD" "${FILT[@]}" "${EX[@]}" \
    --transfers 8 --checkers 16 --drive-chunk-size 64M --drive-stop-on-upload-limit \
    --stats 10m --stats-one-line --log-file "$HOMEDIR/copy.log" --log-level INFO &
  CP=$!
  while kill -0 $CP 2>/dev/null; do for i in $(seq 60); do kill -0 $CP 2>/dev/null || break; sleep 5; done; kill -0 $CP 2>/dev/null && { [ -n "$PRIO" ] && hb priority "$PRIO" || hb copying; }; done
  wait $CP; RC=$?
  if tail -c +$((LOGSZ+1)) "$HOMEDIR/copy.log" 2>/dev/null | grep -qiE 'uploadLimitExceeded|rate limit exceeded|upload limit'; then LIMITED=1; hb limit; else LIMITED=; fi
  say "Copy pass finished (exit $RC)${LIMITED:+ · Google daily upload limit reached}"

  rclone lsf "$DBX" --dirs-only 2>>"$LOG" | sed 's#/$##' | grep -v '^_Archive Reports$' > "$W/projects.txt"
  while IFS= read -r P <&3; do
    [ -z "$P" ] && continue
    D=$(rclone size "$DBX/$P" --json "${EX[@]}" 2>>"$LOG") || continue
    G=$(rclone size "$GD/$P" --json "${EX[@]}" 2>/dev/null) || G='{"count":0,"bytes":0}'
    PREV=$(rclone cat "$RES/$P.json" 2>/dev/null || true)
    ACT=$(python3 "$W/zr_check.py" decide "$D" "$G" "$PREV")
    [ "$ACT" != skip ] && WORKED=1
    case "$ACT" in
      wait) say "$P: Google Drive doesn't have every file yet; next pass"; continue ;;
      skip) continue ;;
      upgrade) python3 "$W/zr_check.py" upgrade "$P" "$D" "$PREV" > "$W/result.json" ;;
      retry)
        say "$P: re-checking only the files that failed last time"
        printf '%s' "$PREV" | python3 -c 'import json,sys;print("\n".join(json.load(sys.stdin)["failed"]))' > "$W/failed.txt"
        rm -f "$W/sums.md5" "$W/combined.txt"
        rclone md5sum "$DBX/$P" --download --checkers 8 --files-from-raw "$W/failed.txt" --output-file "$W/sums.md5" 2>>"$LOG"
        rclone checksum md5 "$W/sums.md5" "$GD/$P" --one-way --combined "$W/combined.txt" 2>>"$LOG"
        python3 "$W/zr_check.py" retry "$P" "$D" "$PREV" "$W/sums.md5" "$W/combined.txt" > "$W/result.json" ;;
      *)
        say "$P: fingerprint-checking Google Drive against Dropbox"; hb checking "$P"
        rm -f "$W/sums.md5" "$W/combined.txt" "$W/listing.txt"
        rclone lsf -R --files-only "$DBX/$P" "${EX[@]}" > "$W/listing.txt" 2>>"$LOG"
        rclone md5sum "$DBX/$P" --download --checkers 8 "${EX[@]}" --output-file "$W/sums.md5" 2>>"$LOG"
        rclone checksum md5 "$W/sums.md5" "$GD/$P" --one-way --combined "$W/combined.txt" "${EX[@]}" 2>>"$LOG"
        python3 "$W/zr_check.py" full "$P" "$D" "$W/sums.md5" "$W/combined.txt" "$W/listing.txt" > "$W/result.json" ;;
    esac
    rclone copyto "$W/result.json" "$RES/$P.json" 2>>"$LOG"
    say "$P: $(python3 "$W/zr_check.py" say "$W/result.json")"
  done 3< "$W/projects.txt"
  if [ -n "${LIMITED:-}" ]; then hb limit; elif [ -n "$PRIO" ]; then hb priority "$PRIO"; else hb idle; fi
  { [ -n "${LIMITED:-}" ] || [ -n "$PRIO" ]; } && WORKED=1
  power_off_if_idle "$WORKED" && continue
  say "Pass complete; next pass in 30 minutes"
  sleep "${ZR_SLEEP:-1800}"
done
