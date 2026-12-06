#!/usr/bin/env bash
set -euo pipefail

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TARGET_BASE="${1:-/mnt/Media/Torrents}"
STATE_DIR="${TARGET_BASE}/.snorlaxd"
BIN_TARGET="/usr/local/bin/snorlaxd"
SERVICE_TARGET="/etc/systemd/system/snorlaxd.service"

echo "Installing Snorlaxd into ${TARGET_BASE}..."

# 1. Create runtime directories (preserves existing config.env and logs)
mkdir -p "${STATE_DIR}/modules" "${STATE_DIR}/backup"

# 2. Deploy main executable and modules
sudo install -m 0755 "${REPO_DIR}/bin/snorlaxd" "${BIN_TARGET}"
install -m 0755 "${REPO_DIR}/modules/"*.sh "${STATE_DIR}/modules/"
install -m 0755 "${REPO_DIR}/modules/"*.py "${STATE_DIR}/modules/"

# 3. Seed config.env only if missing
if [[ ! -f "${STATE_DIR}/config.env" ]]; then
  install -m 0600 "${REPO_DIR}/config.env.example" "${STATE_DIR}/config.env"
  echo "Created ${STATE_DIR}/config.env from template — update credentials before starting."
else
  echo "Preserved existing ${STATE_DIR}/config.env"
fi

# 4. Install and reload systemd unit
sudo install -m 0644 "${REPO_DIR}/systemd/snorlaxd.service" "${SERVICE_TARGET}"
sudo systemctl daemon-reload
sudo systemctl enable snorlaxd.service

echo "Done. Start or restart with: sudo systemctl restart snorlaxd.service"
