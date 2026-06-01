#!/usr/bin/env bash
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "Error: run as root (sudo bash uninstall.sh)" >&2; exit 1; }

echo "==> Stopping systemd timer..."
systemctl disable --now vpn-bypass-update.timer vpn-bypass-update.service 2>/dev/null || true

echo "==> Removing systemd units..."
rm -f /etc/systemd/system/vpn-bypass-update.service \
      /etc/systemd/system/vpn-bypass-update.timer
systemctl daemon-reload

echo "==> Removing NM dispatcher hook..."
rm -f /etc/NetworkManager/dispatcher.d/50-vpn-bypass

echo "==> Removing bypass routes..."
if [[ -f /var/cache/vpn-bypass/prefixes.txt ]]; then
    /usr/local/bin/vpn-bypass remove
fi

echo "==> Removing vpn-bypass binary..."
rm -f /usr/local/bin/vpn-bypass

echo "==> Removing cache..."
rm -rf /var/cache/vpn-bypass/

read -rp "Delete config /etc/vpn-bypass/? [y/N] " answer
if [[ "${answer,,}" == "y" ]]; then
    rm -rf /etc/vpn-bypass/
    echo "    Config deleted."
else
    echo "    Config preserved at /etc/vpn-bypass/"
fi

echo "Uninstallation complete."
