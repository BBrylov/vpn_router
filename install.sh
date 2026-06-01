#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

[[ $EUID -eq 0 ]] || { echo "Error: run as root (sudo bash install.sh)" >&2; exit 1; }

echo "==> Checking dependencies..."
missing=()
for cmd in yq bgpq4 jq; do
    command -v "$cmd" &>/dev/null || missing+=("$cmd")
done
if [[ ${#missing[@]} -gt 0 ]]; then
    echo "Error: missing commands: ${missing[*]}" >&2
    echo "  yq:    sudo pacman -S yq" >&2
    echo "  bgpq4: yay -S bgpq4" >&2
    echo "  jq:    sudo pacman -S jq" >&2
    exit 1
fi

echo "==> Creating directories..."
mkdir -p /etc/vpn-bypass /var/cache/vpn-bypass

echo "==> Installing vpn-bypass..."
install -m 755 "$SCRIPT_DIR/src/vpn-bypass" /usr/local/bin/vpn-bypass

echo "==> Installing NM dispatcher hook..."
install -m 755 "$SCRIPT_DIR/src/50-vpn-bypass" \
    /etc/NetworkManager/dispatcher.d/50-vpn-bypass

echo "==> Installing config..."
if [[ ! -f /etc/vpn-bypass/config.yaml ]]; then
    install -m 644 "$SCRIPT_DIR/config/config.yaml.example" \
        /etc/vpn-bypass/config.yaml
    echo "    Config installed. Edit /etc/vpn-bypass/config.yaml to set your AS list."
else
    echo "    Config already exists — skipping (not overwritten)."
fi

echo "==> Installing systemd units..."
interval=$(yq -r '.update_interval_hours // 24' /etc/vpn-bypass/config.yaml)
sed "s|__INTERVAL__|$interval|" "$SCRIPT_DIR/systemd/vpn-bypass-update.timer" \
    > /etc/systemd/system/vpn-bypass-update.timer
install -m 644 "$SCRIPT_DIR/systemd/vpn-bypass-update.service" \
    /etc/systemd/system/vpn-bypass-update.service

echo "==> Enabling systemd timer..."
systemctl daemon-reload
systemctl enable --now vpn-bypass-update.timer

echo "==> Running initial prefix update..."
/usr/local/bin/vpn-bypass update

echo ""
/usr/local/bin/vpn-bypass status
echo ""
echo "Installation complete."
