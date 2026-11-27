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

# Pre-create the user's config directories with correct ownership.
install -d -o workstation -g workstation -m 700 \
  /home/workstation/.config \
  /home/workstation/.cache \
  /home/workstation/.local \
  /home/workstation/.local/share

# The xRDP session inherits the GitHub runner's environment
# (XDG_CONFIG_HOME=/home/runner/.config, SSH/GPG agents, etc.), which breaks
# XFCE's D-Bus setup. Start the desktop with a completely clean environment.
cat > /home/workstation/.xsession <<'XS'
#!/bin/sh
exec env -i \
  HOME=/home/workstation \
  USER=workstation \
  LOGNAME=workstation \
  SHELL=/bin/bash \
  LANG=C.UTF-8 \
  PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin \
  DISPLAY="$DISPLAY" \
  XAUTHORITY="${XAUTHORITY:-/home/workstation/.Xauthority}" \
  XDG_CONFIG_DIRS=/etc/xdg \
  XDG_DATA_DIRS=/usr/share/xfce4:/usr/local/share:/usr/share \
  XDG_CURRENT_DESKTOP=XFCE \
  XDG_SESSION_DESKTOP=xfce \
  XDG_SESSION_TYPE=x11 \
  dbus-launch --exit-with-session startxfce4
XS
chmod 755 /home/workstation/.xsession
chown workstation:workstation /home/workstation/.xsession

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
