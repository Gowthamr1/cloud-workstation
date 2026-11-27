
#!/usr/bin/env bash
set -euo pipefail

if [[ "$EUID" -ne 0 ]]; then
  echo "Run this script using sudo."
  exit 1
fi

if [[ -z "${WORKSTATION_PASSWORD:-}" ]]; then
  echo "WORKSTATION_PASSWORD secret is missing."
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

echo "Updating package lists..."
apt-get update

echo "Installing desktop and development tools..."

# Prevent xRDP from starting before Tailscale is connected.
POLICY_RC="/usr/sbin/policy-rc.d"

if [[ -e "$POLICY_RC" ]]; then
  echo "Existing policy-rc.d found. Refusing to overwrite it."
  exit 1
fi

cat > "$POLICY_RC" <<'POLICY'
#!/bin/sh
case "${1:-}" in
  xrdp|xrdp-sesman) exit 101 ;;
  *) exit 0 ;;
esac
POLICY

chmod 755 "$POLICY_RC"

cleanup() {
  rm -f "$POLICY_RC"
}
trap cleanup EXIT

apt-get install -y \
  xfce4 xfce4-goodies \
  xrdp dbus-x11 \
  git curl wget unzip zip jq \
  python3 python3-pip python3-venv \
  nodejs npm zsh tmux \
  ca-certificates openssl

cleanup
trap - EXIT

echo "Creating workstation user..."

if ! id workstation >/dev/null 2>&1; then
  useradd --create-home --shell /bin/bash workstation
fi

printf '%s:%s\n' "workstation" "$WORKSTATION_PASSWORD" | chpasswd
unset WORKSTATION_PASSWORD

echo "Configuring XFCE..."
LAST=""
for i in $(seq 1 300); do
  sleep 60
  CUR="$(sudo md5sum /home/workstation/.xsession-errors 2>/dev/null || true)"
  if [[ -n "$CUR" && "$CUR" != "$LAST" ]]; then
    echo "----- .xsession-errors -----"
    sudo tail -n 60 /home/workstation/.xsession-errors
    LAST="$CUR"
  fi
done

adduser xrdp ssl-cert || true

# Ensure xRDP is installed but not running yet.
systemctl stop xrdp xrdp-sesman 2>/dev/null || true
systemctl enable xrdp

echo "Checking installations..."
git --version
python3 --version
node --version
npm --version

echo "Workstation installation completed."
echo "xRDP will start only after Tailscale is connected."
