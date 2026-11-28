#!/bin/sh
set -eu

CONFIG="/config/current.ovpn"

# HTTP proxy for ARTEX. Stays up whether or not a tunnel is connected,
# so ARTEX always has a stable address to point at (artex-vpn:8888).
tinyproxy -d -c /etc/tinyproxy/tinyproxy.conf &
echo "[entrypoint] tinyproxy (HTTP proxy) listening on :8888"

if [ -f "$CONFIG" ]; then
  echo "[entrypoint] starting OpenVPN with $CONFIG"
  # container egress (incl. tinyproxy's outbound) now flows through the tunnel
  exec openvpn --config "$CONFIG"
else
  echo "[entrypoint] no $CONFIG yet - proxy is up, tunnel idle. Run ./rotate.sh"
  exec tail -f /dev/null
fi
