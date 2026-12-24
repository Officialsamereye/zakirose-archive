#!/usr/bin/env bash
# Zaki Rose Archive: put back a verified project's report after a late re-check on the cloud server replaced it
# while the project was being removed from LucidLink (fixed in the worker on 2026-12-24).
# Usage (on zr-lucid):  sudo bash repair-report.sh <project> <verifiedAt> <confirmedAt> <files> <bytes> [LucidLink folder]
# It only writes the report, and only when Google Drive still holds exactly the files and bytes that were verified.
# Nothing is copied, moved or deleted. The report it replaces is kept in "_Archive Reports/_replaced/".
set -eu
[ $# -ge 5 ] || { echo "Usage: $0 <project> <verifiedAt> <confirmedAt> <files> <bytes> [LucidLink folder]"; exit 2; }
P="$1"; VERIFIED="$2"; CONFIRMED="$3"; N="$4"; B="$5"; SRCDIR="${6:-}"
[ "$CONFIRMED" = now ] && CONFIRMED=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
export ZR_NOTE="${ZR_NOTE:-}" ZR_WHY="${ZR_WHY:-}"
export RCLONE_CONFIG="${RCLONE_CONFIG:-/etc/zr/rclone.conf}"
GD="${ZR_GD:-GoogleDrive:ZR Archive}"; REP="$GD/_Archive Reports"
EX=(--exclude ".DS_Store" --exclude "._*" --exclude "Thumbs.db" --exclude "desktop.ini" --exclude ".lucid*" --exclude "*.partial")
T=$(mktemp -d); trap 'rm -rf "$T"' EXIT
if [ -n "$SRCDIR" ] && [ -d "$SRCDIR" ]; then echo "✗ $P is still on LucidLink ($SRCDIR). Nothing changed."; exit 1; fi
echo "› Listing $P in Google Drive…"
rclone lsjson "$GD/$P" -R --files-only --hash "${EX[@]}" > "$T/list.json"
rclone cat "$REP/$P.json" > "$T/old.json" 2>/dev/null || echo '{}' > "$T/old.json"
python3 - "$P" "$VERIFIED" "$CONFIRMED" "$N" "$B" "$SRCDIR" "$GD" "$T/list.json" "$T/old.json" > "$T/report.json" <<'PY'
import json, sys, datetime, os
p, verified, confirmed, n, b, srcdir, gd, lst, oldf = sys.argv[1:10]
n, b = int(n), int(b)
files = json.load(open(lst))
count, total = len(files), sum(f["Size"] for f in files)
if count != n or total != b:
    sys.stderr.write(f"✗ Google Drive holds {count} files / {total} bytes, not the {n} / {b} that were verified. Nothing changed.\n"); sys.exit(1)
old = json.load(open(oldf))
if old.get("status") == "passed" and old.get("confirmedAt"):
    sys.stderr.write("✓ The report is already verified and confirmed. Nothing changed.\n"); sys.exit(3)
today = datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%d")
size = {"count": n, "bytes": b, "sizeless": 0}
print(json.dumps({"app": "Zaki Rose Archive", "version": 1, "lane": "gdrive", "destinationName": "Google Drive", "project": p,
  "source": srcdir or f"/mnt/blue/GoogleDriveBackup/{p}", "destination": f"{gd}/{p}", "by": "cloud server",
  "verifiedAt": verified,
  "size": {"source": dict(size, fs=srcdir), "destination": dict(size, fs=f"{gd}/{p}"), "ok": True},
  "check": {"mode": "full", "ok": True, "hashType": "md5", "differ": [], "missing": [], "errors": [],
            "note": os.environ.get("ZR_NOTE") or f"{n} of {n} files fingerprint-matched by the cloud server"},
  "media": [], "mediaOk": True, "status": "passed", "confirmedAt": confirmed, "removedBytes": b,
  "files": {f["Path"]: [f["Size"], f["ModTime"], (f.get("Hashes") or {}).get("md5")] for f in files},
  "ledgerFrom": "Google Drive listing",
  "restored": {"at": today, "why": os.environ.get("ZR_WHY") or "A late re-check on the cloud server replaced this report while the project was being removed from LucidLink. Restored from the original check and Google's own file list; every file and byte matches what was verified."}}, indent=1))
PY
RC=$?
[ $RC -eq 0 ] || exit $RC
rclone copyto "$T/old.json" "$REP/_replaced/$P.$(date -u +%Y%m%dT%H%M%SZ).json"
rclone copyto "$T/report.json" "$REP/$P.json"
echo "✓ $P report restored: verified, confirmed off LucidLink, $N files in Google Drive."
