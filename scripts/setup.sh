
#!/usr/bin/env bash
set -euo pipefail

if [[ $EUID -ne 0 ]]; then
  echo "Run this script using sudo."
  exit 1
fi

if [[ -z "${WORKSTATION_PASSWORD:-}" ]]; then
  echo "WORKSTATION_PASSWORD secret is missing."
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "Updating Ubuntu..."
apt-get update
apt-get upgrade -y

echo "Installing desktop and development tools..."
apt-get install -y \
  xfce4 xfce4-goodies \
  xrdp dbus-x11 \
  git curl wget unzip zip jq \
  python3 python3-pip python3-venv \
  nodejs npm zsh tmux \
  ca-certificates openssl

echo "Creating workstation user..."
if ! id workstation >/dev/null 2>&1; then
  useradd --create-home --shell /bin/bash workstation
fi

echo "workstation:${WORKSTATION_PASSWORD}" | chpasswd
unset WORKSTATION_PASSWORD

echo "Configuring XFCE..."
echo "xfce4-session" > /home/workstation/.xsession
chown workstation:workstation /home/workstation/.xsession

echo "Configuring xRDP..."
adduser xrdp ssl-cert || true
systemctl enable xrdp

echo "Checking installations..."
git --version
python3 --version
node --version
npm --version

echo "Ubuntu workstation setup completed."

