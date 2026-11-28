#!/usr/bin/env bash
# Pulls the VPNGate public relay list, picks a node, points the sidecar tunnel at it,
# and verify the exit IP changed. Re-run any time an IP gets blocked. Your agent will say it tho.
set -euo pipefail

# Config
COMPOSE_DIR="$(cd "$(dirname "$0")" && pwd)"
COMPOSE_FILE="$COMPOSE_DIR/docker-compose.yml"
CONFIG_FILE="$COMPOSE_DIR/config/current.ovpn"
SERVICE="vpn"
PROXY="http://127.0.0.1:8888"
VERIFY_URL="https://api.ipify.org"
CSV_URL="https://www.vpngate.net/api/iphone/"
CANDIDATES=15          # how many of the fastest nodes to shuffle through per run
COUNTRY="${1:-}"       # opt: ./rotate.sh JP   (empty = any country)
# Config end

# Your real, blockable egress IP (host default route is NOT touched by the tunnel).
VPS_IP="$(curl -s --max-time 8 "$VERIFY_URL" || true)"
echo "[rotate] Your CURRENT (blockable) IP: ${VPS_IP:-unknown}"

tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
echo "[rotate] fetching VPNGate list..."
curl -fsSL --max-time 30 "$CSV_URL" -o "$tmp"

# CSV columns: 1=HostName 5=Speed(bps) 7=CountryShort 15=OpenVPN_ConfigData_Base64
# Keep data rows that carry a real config, sort fastest first.
mapfile -t ROWS < <(
  awk -F',' -v cc="$COUNTRY" '
    NF>=15 && $1 !~ /^[*#]/ && length($15)>100 {
      if (cc=="" || $7==cc) print $5"\t"$7"\t"$15
    }' "$tmp" | sort -t"$(printf '\t')" -k1 -nr
)

[ "${#ROWS[@]}" -gt 0 ] || { echo "[rotate] no candidates (try without a country filter)"; exit 1; }

# Take the fastest N, shuffle so we don't hammer the same node every run.
mapfile -t PICK < <(printf '%s\n' "${ROWS[@]}" | head -n "$CANDIDATES" | shuf)

try_node() {
  local b64="$1"
  printf '%s' "$b64" | base64 -d > "$CONFIG_FILE"
  # idempotent client hardening: fail fast on dead nodes instead of hanging
  {
    printf '\n'
    echo "auth-nocache"
    echo "connect-timeout 15"
    echo "connect-retry-max 2"
    echo "ping 10"
    echo "ping-exit 60"
  } >> "$CONFIG_FILE"

  docker compose -f "$COMPOSE_FILE" restart "$SERVICE" >/dev/null 2>&1

  for _ in $(seq 1 20); do
    sleep 3
    newip="$(curl -s --max-time 8 --proxy "$PROXY" "$VERIFY_URL" || true)"
    if [ -n "$newip" ] && [ "$newip" != "$VPS_IP" ]; then
      echo "[rotate] yo yo yo! - ARTEX now exits via: $newip"
      return 0
    fi
  done
  return 1
}

i=0
for row in "${PICK[@]}"; do
  i=$((i+1))
  speed="$(cut -f1 <<<"$row")"; ccode="$(cut -f2 <<<"$row")"; b64="$(cut -f3 <<<"$row")"
  mbps=$(( speed / 1000000 ))
  echo "[rotate] try $i/${#PICK[@]} — ${ccode} ~${mbps} Mbps"
  if try_node "$b64"; then exit 0; fi
  echo "[rotate] node failed, trying next..."
done

echo "[rotate] no working node in this batch - just run ./rotate.sh again."
exit 1
