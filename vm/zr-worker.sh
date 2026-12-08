#!/usr/bin/env bash
# Zaki Rose Archive cloud worker.
# Every pass: copy the whole Dropbox archive into Google Drive, then fingerprint-check each
# project that Google now fully holds (Dropbox files are read back and MD5'd, then compared
# with the MD5 Google keeps). Results go to Dropbox "_Archive Reports/Cloud checks/<project>.json",
# where the Mac app reads them. Nothing is ever deleted here.
set -u
DBX="${ZR_DBX:-Dropbox:/ZR Team Folder/LucidLinkArchive}"
GD="${ZR_GD:-GoogleDrive:ZR Archive}"
RES="$DBX/_Archive Reports/Cloud checks"
HOMEDIR="$HOME/zr"; W="$HOMEDIR/work"; LOG="$HOMEDIR/worker.log"
mkdir -p "$W"
EX=(--exclude ".DS_Store" --exclude "._*" --exclude "Thumbs.db" --exclude "desktop.ini" --exclude ".lucid*" --exclude "*.partial")
say() { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }

while true; do
  say "Copying Dropbox → Google Drive"
  rclone copy "$DBX" "$GD" --exclude "/_Archive Reports/**" "${EX[@]}" \
    --transfers 8 --checkers 16 --drive-chunk-size 64M --drive-stop-on-upload-limit \
    --stats 10m --stats-one-line --log-file "$HOMEDIR/copy.log" --log-level INFO
  say "Copy pass finished (exit $?)"

  rclone lsf "$DBX" --dirs-only 2>>"$LOG" | sed 's#/$##' | grep -v '^_Archive Reports$' > "$W/projects.txt"
  while IFS= read -r P <&3; do
    [ -z "$P" ] && continue
    D=$(rclone size "$DBX/$P" --json "${EX[@]}" 2>>"$LOG") || continue
    G=$(rclone size "$GD/$P" --json "${EX[@]}" 2>/dev/null) || G='{"count":0,"bytes":0}'
    PREV=$(rclone cat "$RES/$P.json" 2>/dev/null || true)
    ACT=$(python3 - "$D" "$G" "$PREV" <<'PY'
import sys, json
d = json.loads(sys.argv[1]); g = json.loads(sys.argv[2] or "{}")
try: prev = json.loads(sys.argv[3]) if sys.argv[3].strip() else None
except Exception: prev = None
if d.get("count", 0) == 0: print("skip")
elif g.get("count", 0) < d["count"] or g.get("bytes", 0) < d["bytes"]: print("wait")
elif prev and prev.get("ok") and prev.get("dropbox") == {"count": d["count"], "bytes": d["bytes"]}: print("skip")
else: print("check")
PY
)
    [ "$ACT" = "wait" ] && say "$P: Google Drive doesn't have every file yet; next pass"
    [ "$ACT" != "check" ] && continue
    say "$P: fingerprint-checking Google Drive against Dropbox"
    rm -f "$W/sums.md5" "$W/combined.txt"
    rclone md5sum "$DBX/$P" --download --checkers 8 "${EX[@]}" --output-file "$W/sums.md5" 2>>"$LOG"
    rclone checksum md5 "$W/sums.md5" "$GD/$P" --one-way --combined "$W/combined.txt" "${EX[@]}" 2>>"$LOG"
    CK=$?
    python3 - "$P" "$D" "$W/sums.md5" "$W/combined.txt" "$CK" > "$W/result.json" <<'PY'
import sys, json, datetime
p, d, sums, comb, ck = sys.argv[1:6]
d = json.loads(d)
try: files = sum(1 for l in open(sums, encoding="utf-8", errors="replace") if l.strip())
except FileNotFoundError: files = 0
c = {"=": [], "-": [], "*": [], "!": []}
try:
    for l in open(comb, encoding="utf-8", errors="replace"):
        l = l.rstrip("\n")
        if len(l) > 2 and l[0] in c: c[l[0]].append(l[2:])
except FileNotFoundError: pass
ok = ck == "0" and files > 0 and files >= d["count"] and len(c["="]) == files and not (c["-"] or c["*"] or c["!"])
print(json.dumps({"project": p, "checkedAt": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z"),
  "by": "cloud server", "ok": ok, "files": files, "matched": len(c["="]), "dropbox": {"count": d["count"], "bytes": d["bytes"]},
  "counts": {"missing": len(c["-"]), "differ": len(c["*"]), "errors": len(c["!"])},
  "missing": c["-"][:50], "differ": c["*"][:50], "errors": c["!"][:50]}, indent=2))
PY
    rclone copyto "$W/result.json" "$RES/$P.json" 2>>"$LOG"
    say "$P: $(python3 -c 'import json,sys;r=json.load(open(sys.argv[1]));print(("PASSED " if r["ok"] else "DID NOT PASS ")+str(r["matched"])+"/"+str(r["files"])+" files match", r["counts"])' "$W/result.json")"
  done 3< "$W/projects.txt"
  say "Pass complete; next pass in 30 minutes"
  sleep 1800
done
