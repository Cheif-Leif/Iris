#!/usr/bin/env bash
# Start (or restart) the Iris relay. Works out which host interface is on the LAN
# and saves it as LAN_IFACE in .env (so plain `docker compose ...` commands work too).
# If the saved interface disappears (e.g. USB adapter moved), it re-detects.
#
# Usage: sudo ./up.sh [--pull]     --pull: git pull the repo first (used at boot)
set -euo pipefail
cd "$(dirname "$(readlink -f "$0")")"

[[ $EUID -eq 0 ]] || { echo "run with sudo" >&2; exit 1; }
[[ -f .env ]] || { echo "no .env here: cp .env.example .env and fill it in" >&2; exit 1; }

if [[ ${1:-} == --pull ]]; then
  git -C .. pull --ff-only || echo "[up] git pull failed; continuing with current files" >&2
fi

# Read a value from .env without executing it.
envval() { grep -E "^$1=" .env | tail -n1 | cut -d= -f2- | tr -d '\r"'"'" || true; }

LAN_GATEWAY=$(envval LAN_GATEWAY); LAN_GATEWAY=${LAN_GATEWAY:-192.168.0.1}
IFACE=$(envval LAN_IFACE)

# The LAN interface is the one holding the gateway's LAN IP (e.g. 192.168.0.1).
detect() {
  ip -o -4 addr show | awk -v gw="$LAN_GATEWAY" '{ split($4, a, "/"); if (a[1] == gw) { print $2; exit } }'
}

if [[ -n $IFACE ]] && ip link show "$IFACE" >/dev/null 2>&1; then
  echo "[up] LAN interface: $IFACE (from .env)"
else
  [[ -n $IFACE ]] && echo "[up] LAN_IFACE=$IFACE from .env doesn't exist; auto-detecting" >&2
  IFACE=$(detect)
  [[ -n $IFACE ]] || { echo "[up] no interface holds $LAN_GATEWAY; is the LAN up?" >&2; exit 1; }
  echo "[up] LAN interface: $IFACE (detected: holds $LAN_GATEWAY)"
fi
export LAN_IFACE=$IFACE
if grep -qE '^LAN_IFACE=' .env; then
  sed -i "s|^LAN_IFACE=.*|LAN_IFACE=$IFACE|" .env
else
  printf '\nLAN_IFACE=%s\n' "$IFACE" >> .env
fi

# Docker fixes a network's driver and parent when it's created. If the adapter's
# name changed (e.g. moved USB port) or the driver changed, recreate the networks.
NET=$(docker compose config --format json 2>/dev/null | python3 -c \
  'import json,sys; print(json.load(sys.stdin)["networks"]["lan"]["name"])' 2>/dev/null || echo relay_lan)
CURRENT=$(docker network inspect "$NET" --format '{{index .Options "parent"}}' 2>/dev/null || true)
DRIVER=$(docker network inspect "$NET" --format '{{.Driver}}' 2>/dev/null || true)
if [[ -n $CURRENT && ( $CURRENT != "$IFACE" || $DRIVER != macvlan ) ]]; then
  echo "[up] LAN network was $DRIVER on $CURRENT; recreating as macvlan on $IFACE"
  docker compose down
fi

docker compose up -d --pull always --remove-orphans
echo "[up] started; follow with: sudo docker logs -f iris-relay"
