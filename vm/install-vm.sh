#!/usr/bin/env bash
# Installs the Zaki Rose Archive cloud worker as a service that keeps running after you close SSH.
set -euo pipefail
say() { printf '\033[1;38;2;216;103;63m›\033[0m %s\n' "$1"; }
command -v rclone >/dev/null || { echo "rclone isn't installed on this server."; exit 1; }
R=$(rclone listremotes)
echo "$R" | grep -qx "Dropbox:" && echo "$R" | grep -qx "GoogleDrive:" || { echo "rclone needs remotes named Dropbox and GoogleDrive (found: $R)"; exit 1; }
command -v python3 >/dev/null || { say "Installing python3"; sudo apt-get install -y python3; }
if pgrep -f "rclone copy Dropbox:" >/dev/null && ! systemctl is-active --quiet zr-worker 2>/dev/null; then
  echo; echo "An older copy loop is still running. Press Ctrl+C in the window running it (or close that window), then run this again."; exit 1
fi
mkdir -p "$HOME/zr"
say "Downloading the worker"
curl -fsSL "https://raw.githubusercontent.com/Officialsamereye/zakirose-archive/main/vm/zr-worker.sh" -o "$HOME/zr/zr-worker.sh"
chmod +x "$HOME/zr/zr-worker.sh"
say "Setting it up as a service"
sudo tee /etc/systemd/system/zr-worker.service >/dev/null <<EOF
[Unit]
Description=Zaki Rose Archive cloud worker
After=network-online.target
Wants=network-online.target
[Service]
User=$USER
Environment=HOME=$HOME
ExecStart=$HOME/zr/zr-worker.sh
Restart=always
RestartSec=60
[Install]
WantedBy=multi-user.target
EOF
sudo systemctl daemon-reload
sudo systemctl enable zr-worker >/dev/null 2>&1
sudo systemctl restart zr-worker
sleep 3
say "Running. Watch it with:  tail -f ~/zr/worker.log"
tail -n 5 "$HOME/zr/worker.log" 2>/dev/null || true
