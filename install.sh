#!/usr/bin/env bash
# Installs dependencies (rclone, kopia, sqlite3) and enables the daily systemd
# backup timer on UmbrelOS. Safe to re-run after an UmbrelOS OTA system update.

set -euo pipefail

if [[ "${EUID}" -ne 0 ]]; then
    echo "Please run as root: sudo $0" >&2
    exit 1
fi

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "==> Checking dependencies (sqlite3, rclone, kopia)..."

if ! command -v sqlite3 >/dev/null 2>&1; then
    apt-get update
    apt-get install -y sqlite3 curl gnupg ca-certificates
fi

if ! command -v rclone >/dev/null 2>&1; then
    echo "==> Installing official rclone..."
    curl -fsSL https://rclone.org/install.sh | bash
fi

if ! command -v kopia >/dev/null 2>&1; then
    echo "==> Installing official kopia Debian package..."
    curl -s https://kopia.io/signing-key | gpg --dearmor -o /etc/apt/keyrings/kopia-keyring.gpg
    echo "deb [signed-by=/etc/apt/keyrings/kopia-keyring.gpg] http://packages.kopia.io/apt/ stable main" \
        > /etc/apt/sources.list.d/kopia.list
    apt-get update
    apt-get install -y kopia
fi

echo "==> Setting executable permissions..."
chmod +x "${REPO_DIR}/scripts/umbrel-backup.sh"

echo "==> Installing systemd service and timer..."
sed "s|__REPO_DIR__|${REPO_DIR}|g" "${REPO_DIR}/systemd/umbrel-backup.service" \
    > /etc/systemd/system/umbrel-backup.service
cp "${REPO_DIR}/systemd/umbrel-backup.timer" /etc/systemd/system/umbrel-backup.timer

systemctl daemon-reload
systemctl enable --now umbrel-backup.timer

echo ""
echo "Installation complete! Active timer:"
systemctl list-timers umbrel-backup.timer --no-pager
