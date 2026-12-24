#!/usr/bin/env bash
# Zaki Rose Archive: audit every archived project and clear Dropbox copies that Google Drive already holds.
# Run on zr-bridge (it has both the Dropbox and the Google Drive connections):
#   bash tidy-archive.sh          → look only: prints what it found and what it would clear (changes nothing)
#   bash tidy-archive.sh --go     → clears the Dropbox copies that pass every check below
# A Dropbox copy is cleared only when ALL of these hold:
#   • Google Drive passed the full fingerprint check for the project (cloud server or Mac check)
#   • the project was confirmed off LucidLink in the app
#   • Google Drive still holds every fingerprinted file, at the same size (read fresh from Google now)
#   • every file in the Dropbox copy is also in Google Drive at the same size (nothing exists only in Dropbox)
# Dropbox keeps cleared files in its Deleted files for a while, so a clear can be undone there.
# Google Drive and LucidLink are never changed. A summary is saved to Google "_Archive Reports/_tidy/".
set -u
GO=0; [ "${1:-}" = "--go" ] && GO=1
DBX="${ZR_DBX:-Dropbox:/ZR Team Folder/LucidLinkArchive}"
GD="${ZR_GD:-GoogleDrive:ZR Archive}"
RP="_Archive Reports"
EX=(--exclude ".DS_Store" --exclude "._*" --exclude "Thumbs.db" --exclude "desktop.ini" --exclude ".lucid*" --exclude "*.partial")
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
mkdir -p "$T/grep" "$T/drep" "$T/glist" "$T/dlist"
echo "› Reading reports…"
rclone lsf "$GD/$RP" --files-only --include "*.json" > "$T/g.txt" 2>/dev/null || true
rclone lsf "$DBX/$RP" --files-only --include "*.json" > "$T/d.txt" 2>/dev/null || true
while IFS= read -r f; do rclone cat "$GD/$RP/$f" > "$T/grep/$f" 2>/dev/null; done < "$T/g.txt"
while IFS= read -r f; do rclone cat "$DBX/$RP/$f" > "$T/drep/$f" 2>/dev/null; done < "$T/d.txt"
rclone lsf "$GD" --dirs-only | sed 's#/$##' | grep -vx "$RP" > "$T/gp.txt" || true
rclone lsf "$DBX" --dirs-only | sed 's#/$##' | grep -vx "$RP" > "$T/dp.txt" || true
echo "› Listing every project in Google Drive and Dropbox (takes a few minutes)…"
sort -u "$T/gp.txt" "$T/dp.txt" > "$T/all.txt"
while IFS= read -r P; do
  grep -Fxq "$P" "$T/gp.txt" && rclone lsjson "$GD/$P" -R --files-only "${EX[@]}" > "$T/glist/$P.json" 2>/dev/null
  grep -Fxq "$P" "$T/dp.txt" && rclone lsjson "$DBX/$P" -R --files-only "${EX[@]}" > "$T/dlist/$P.json" 2>/dev/null
done < "$T/all.txt"
python3 - "$T" "$GO" > "$T/plan.json" <<'PY'
import json, os, sys, unicodedata
T, go = sys.argv[1], sys.argv[2] == "1"
N = lambda x: unicodedata.normalize("NFC", x)  # Macs write accented names decomposed; Google stores them composed
def load(p):
    try: return json.load(open(p))
    except Exception: return None
projects = [l.strip() for l in open(f"{T}/all.txt") if l.strip()]
out = []
for p in projects:
    g = load(f"{T}/grep/{p}.json"); d = load(f"{T}/drep/{p}.json")
    gl = load(f"{T}/glist/{p}.json"); dl = load(f"{T}/dlist/{p}.json")
    gmap = {N(f["Path"]): f["Size"] for f in gl} if gl is not None else None
    dmap = {N(f["Path"]): f["Size"] for f in dl} if dl is not None else None
    rep = g if g and g.get("lane") == "gdrive" else (d or g)
    verified = bool((g and g.get("lane") == "gdrive" and g.get("status") == "passed") or
                    (d and ((d.get("gverify") or {}).get("status") == "passed" or d.get("dropboxClearedAt"))))
    confirmed = bool((g and g.get("confirmedAt")) or (d and d.get("confirmedAt")))
    ledger = {}
    for r in (g, d):
        if r and isinstance(r.get("files"), dict):
            for k, v in r["files"].items(): ledger[N(k)] = v[0] if isinstance(v, list) else v
    item = {"project": p, "report": "google" if (g and g.get("lane") == "gdrive") else ("dropbox" if d else ("google" if g else None)),
            "verifiedInGoogle": verified, "confirmedOffLucid": confirmed, "ledgerFiles": len(ledger),
            "google": None if gmap is None else {"files": len(gmap), "bytes": sum(gmap.values())},
            "dropbox": None if dmap is None else {"files": len(dmap), "bytes": sum(dmap.values())}, "notes": []}
    if gmap is not None and ledger:
        miss = [k for k, s in ledger.items() if gmap.get(k) != s]
        extra = [k for k in gmap if k not in ledger]
        item["googleMissingFromLedger"] = len(miss); item["googleExtraFiles"] = len(extra)
        if miss: item["notes"].append(f"{len(miss)} fingerprinted file(s) not in Google at the same size, e.g. {miss[:3]}")
        if extra: item["notes"].append(f"Google has {len(extra)} file(s) beyond the fingerprinted list, e.g. {extra[:3]}")
    elif gmap is not None and rep and rep.get("size"):
        s = rep["size"].get("source") or {}
        if len(gmap) < s.get("count", 0) or sum(gmap.values()) < s.get("bytes", 0): item["notes"].append("Google holds fewer files/bytes than the report")
    if not rep: item["notes"].append("NO REPORT for this project")
    clear = False
    if dmap is not None:
        only_dbx = [k for k, s in dmap.items() if gmap is None or gmap.get(k) != s]
        item["dropboxOnlyFiles"] = len(only_dbx)
        if only_dbx: item["notes"].append(f"{len(only_dbx)} Dropbox file(s) not in Google at the same size, e.g. {only_dbx[:3]}")
        clear = verified and confirmed and not only_dbx and gmap is not None and item.get("googleMissingFromLedger", 0) == 0 and \
                not any("fewer files" in n for n in item["notes"])
        if not clear and not only_dbx:
            why = [w for w, c in (("not verified in Google", not verified), ("not confirmed off LucidLink", not confirmed),
                                  ("Google is missing fingerprinted files", item.get("googleMissingFromLedger", 0) > 0)) if c]
            if why: item["notes"].append("Dropbox copy kept: " + ", ".join(why))
    item["clearDropbox"] = clear
    out.append(item)
print(json.dumps(out, indent=1))
PY
python3 - "$T/plan.json" <<'PY'
import json, sys
items = json.load(open(sys.argv[1]))
gb = lambda b: f"{b/1e9:,.0f} GB" if b is not None else "—"
print()
print(f"{'PROJECT':40} {'REPORT':8} {'GOOGLE':>16} {'DROPBOX':>16}  ACTION")
for i in items:
    g = i["google"]; d = i["dropbox"]
    act = "clear Dropbox copy" if i["clearDropbox"] else ("keep Dropbox copy" if d else "")
    print(f"{i['project'][:40]:40} {str(i['report'] or 'NONE'):8} {(str(g['files'])+' / '+gb(g['bytes'])) if g else '—':>16} {(str(d['files'])+' / '+gb(d['bytes'])) if d else '—':>16}  {act}")
    for n in i["notes"]: print(f"   · {n}")
c = [i for i in items if i["clearDropbox"]]
print(f"\n{len(c)} Dropbox copies can be cleared ({sum(i['dropbox']['bytes'] for i in c)/1e12:.2f} TB).")
PY
STAMP=$(date -u +%Y%m%dT%H%M%SZ)
if [ "$GO" = 1 ]; then
  echo; echo "› Pausing the Dropbox→Google worker while clearing…"
  sudo systemctl stop zr-worker 2>/dev/null || true
  python3 -c 'import json,sys;[print(i["project"]) for i in json.load(open(sys.argv[1])) if i["clearDropbox"]]' "$T/plan.json" > "$T/clear.txt"
  while IFS= read -r P; do
    [ -z "$P" ] || [ "$P" = "$RP" ] && continue
    # re-check right before clearing: Dropbox must still be a subset of Google
    rclone lsjson "$DBX/$P" -R --files-only "${EX[@]}" > "$T/d2.json" 2>/dev/null || continue
    if ! python3 - "$T/d2.json" "$T/glist/$P.json" <<'PY'
import json, sys, unicodedata
N = lambda x: unicodedata.normalize("NFC", x)
d = {N(f["Path"]): f["Size"] for f in json.load(open(sys.argv[1]))}
g = {N(f["Path"]): f["Size"] for f in json.load(open(sys.argv[2]))}
sys.exit(0 if all(g.get(k) == s for k, s in d.items()) else 1)
PY
    then echo "  ✗ $P changed in Dropbox; skipped"; continue; fi
    BYTES=$(python3 -c 'import json,sys;print(sum(f["Size"] for f in json.load(open(sys.argv[1]))))' "$T/d2.json")
    if rclone purge "$DBX/$P" 2>>"$T/err.log"; then
      echo "  ✓ $P cleared from Dropbox"
      echo "$P" >> "$T/cleared.txt"
      if [ -s "$T/drep/$P.json" ]; then # a Mac (Dropbox-lane) report: record the clear the way the app does
        python3 - "$T/drep/$P.json" "$BYTES" > "$T/rep.json" <<'PY'
import json, sys, datetime
r = json.load(open(sys.argv[1]))
r["dropboxClearedAt"] = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.000Z"); r["dropboxClearedBytes"] = int(sys.argv[2])
print(json.dumps(r, indent=2))
PY
        rclone copyto "$T/rep.json" "$DBX/$RP/$P.json"
      fi
    else echo "  ✗ $P: Dropbox refused the clear (see below)"; fi
  done < "$T/clear.txt"
  [ -s "$T/err.log" ] && tail -5 "$T/err.log"
  sudo systemctl start zr-worker 2>/dev/null || true
  echo "› Dropbox→Google worker resumed."
fi
python3 - "$T/plan.json" "$T/cleared.txt" "$GO" > "$T/summary.json" <<'PY'
import json, sys, os, datetime
items = json.load(open(sys.argv[1]))
cleared = [l.strip() for l in open(sys.argv[2])] if os.path.exists(sys.argv[2]) else []
print(json.dumps({"at": datetime.datetime.now(datetime.timezone.utc).isoformat(), "mode": "go" if sys.argv[3] == "1" else "look", "cleared": cleared, "projects": items}, indent=1))
PY
rclone copyto "$T/summary.json" "$GD/$RP/_tidy/tidy-$STAMP.json" 2>/dev/null && echo "› Summary saved to Google Drive: $RP/_tidy/tidy-$STAMP.json"
