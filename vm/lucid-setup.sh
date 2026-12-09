#!/usr/bin/env bash
# Sets up this cloud server to read a LucidLink filespace and archive its Google drop folder
# straight into Google Drive (no Dropbox, no home internet). Safe to run again.
#   curl -fsSL https://raw.githubusercontent.com/Officialsamereye/zakirose-archive/main/vm/lucid-setup.sh | bash -s -- gold.zakirose
#   a second filespace needs its own LucidLink instance number:  ... | bash -s -- blue.zakirose 1
set -euo pipefail
FS="${1:-gold.zakirose}"; NAME="${FS%%.*}"; INST="${2:-}"
IOPT=""; [ -n "$INST" ] && IOPT="--instance $INST"
MNT="/mnt/$NAME"; ROOT="/mnt/nvme/lucid-$NAME"; ENVF="/etc/zr/lucid-$NAME.env"
RAW="https://raw.githubusercontent.com/Officialsamereye/zakirose-archive/main/vm"
say() { printf '\033[1;38;2;216;103;63m›\033[0m %s\n' "$1"; }

# 1. LucidLink's cache goes on the server's local NVMe drive (fast, as LucidLink recommends)
[ -e /dev/disk/by-id/google-local-nvme-ssd-0 ] || { echo "No local NVMe SSD on this server. Create it with a local SSD (see the instructions)."; exit 1; }
say "Preparing the NVMe cache drive"
sudo tee /usr/local/sbin/zr-nvme >/dev/null <<'EOF'
#!/bin/sh
DEV=/dev/disk/by-id/google-local-nvme-ssd-0
blkid "$DEV" >/dev/null 2>&1 || mkfs.ext4 -F -q -L zrcache "$DEV"
mkdir -p /mnt/nvme; mountpoint -q /mnt/nvme || mount -o discard,defaults "$DEV" /mnt/nvme
EOF
sudo chmod +x /usr/local/sbin/zr-nvme
sudo tee /etc/systemd/system/zr-nvme.service >/dev/null <<'EOF'
[Unit]
Description=Zaki Rose: local NVMe cache drive
Before=local-fs.target
[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/zr-nvme
[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload; sudo systemctl enable --now zr-nvme >/dev/null 2>&1
df -h /mnt/nvme | tail -1

# 2. LucidLink client
if ! command -v lucid >/dev/null; then
  say "Installing LucidLink"
  wget -q https://www.lucidlink.com/download/new-ll-latest/linux-deb/stable/ -O /tmp/lucidinstaller.deb
  sudo apt-get update -qq; sudo apt-get install -y -qq /tmp/lucidinstaller.deb >/dev/null
fi
LUCID="$(command -v lucid)"

# 3. LucidLink sign-in: typed here, stored only on this server (root-only file)
sudo mkdir -p /etc/zr
if ! sudo test -s "$ENVF"; then
  read -rp "LucidLink username for $FS: " LLU </dev/tty
  read -rsp "LucidLink password (not shown): " LLP </dev/tty; echo
  sudo install -m 600 /dev/null "$ENVF"
  python3 -c 'import sys;q=lambda v:"\""+v.replace("\\","\\\\").replace("\"","\\\"")+"\"";print("LL_USER="+q(sys.argv[1]));print("LL_PASSWORD="+q(sys.argv[2]))' "$LLU" "$LLP" | sudo tee "$ENVF" >/dev/null
  unset LLP
fi

say "Starting LucidLink ($FS) as a service"
sudo tee "/etc/systemd/system/lucid-$NAME.service" >/dev/null <<EOF
[Unit]
Description=LucidLink $FS Daemon
After=network-online.target zr-nvme.service
Wants=network-online.target
Requires=zr-nvme.service
[Service]
EnvironmentFile=$ENVF
ExecStartPre=/bin/mkdir -p $MNT $ROOT
ExecStart=$LUCID daemon --fs $FS --user \${LL_USER} --password \${LL_PASSWORD} --mount-point $MNT --root-path $ROOT $IOPT
ExecStop=$LUCID $IOPT exit
Restart=on-failure
RestartSec=30
[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload; sudo systemctl enable "lucid-$NAME" >/dev/null 2>&1; sudo systemctl restart "lucid-$NAME"
for i in $(seq 1 60); do sudo ls "$MNT" >/dev/null 2>&1 && [ -n "$(sudo ls -A "$MNT" 2>/dev/null)" ] && break; sleep 3; done
if [ -z "$(sudo ls -A "$MNT" 2>/dev/null)" ]; then
  echo; echo "LucidLink didn't mount $FS. Recent log:"; sudo journalctl -u "lucid-$NAME" -n 20 --no-pager
  echo "If the username or password was wrong:  sudo rm $ENVF  and run this again."; exit 1
fi
say "$FS is mounted at $MNT"; sudo "$LUCID" $IOPT status 2>/dev/null | head -5 || true

# 4. rclone + the Google Drive connection (copied from your rclone settings on this server)
command -v rclone >/dev/null || { say "Installing rclone"; curl -fsSL https://rclone.org/install.sh | sudo bash >/dev/null; }
if ! sudo test -s /etc/zr/rclone.conf; then
  if [ -s "$HOME/.config/rclone/rclone.conf" ] && grep -q '^\[GoogleDrive\]' "$HOME/.config/rclone/rclone.conf"; then
    sudo install -m 600 "$HOME/.config/rclone/rclone.conf" /etc/zr/rclone.conf
  else
    echo; echo "This server doesn't have the Google Drive connection yet."
    echo "Copy it from zr-bridge (see the instructions), then run this again. LucidLink stays set up."; exit 2
  fi
fi
sudo env RCLONE_CONFIG=/etc/zr/rclone.conf rclone lsd "GoogleDrive:ZR Archive" --max-depth 1 >/dev/null || { echo "The Google Drive connection didn't work."; exit 1; }

# 5. the drop folder and the worker
if ! sudo test -d "$MNT/GoogleDriveBackup"; then
  sudo mkdir -p "$MNT/GoogleDriveBackup" 2>/dev/null || { echo "Create the folder $NAME → GoogleDriveBackup on your Mac (this server's LucidLink user can only read), then run this again."; exit 1; }
fi
sudo touch /etc/zr/drops.txt; sudo grep -qx "$MNT/GoogleDriveBackup" /etc/zr/drops.txt || echo "$MNT/GoogleDriveBackup" | sudo tee -a /etc/zr/drops.txt >/dev/null
sudo mkdir -p /opt/zr; sudo curl -fsSL "$RAW/zr-lucid-worker.sh" -o /opt/zr/zr-lucid-worker.sh; sudo chmod +x /opt/zr/zr-lucid-worker.sh
sudo tee /etc/systemd/system/zr-lucid-worker.service >/dev/null <<EOF
[Unit]
Description=Zaki Rose Archive: LucidLink → Google Drive worker
After=network-online.target lucid-gold.service lucid-blue.service
[Service]
Environment=RCLONE_CONFIG=/etc/zr/rclone.conf
ExecStart=/opt/zr/zr-lucid-worker.sh
Restart=always
RestartSec=60
[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload; sudo systemctl enable zr-lucid-worker >/dev/null 2>&1; sudo systemctl restart zr-lucid-worker
echo
say "Done. Drop folder: $NAME/GoogleDriveBackup  (anything you move in there goes to Google Drive)"
say "Watch it:  sudo tail -f /var/lib/zr/worker.log"
