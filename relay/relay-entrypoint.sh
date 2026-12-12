#!/bin/sh
# Iris relay entrypoint: sets up routing/NAT, then runs Tailscale's
# containerboot and points it at the exit node.
#
# Path of an opted-in device's packet:
#   device -> RELAY_LAN_IP (macvlan) -> tailscale0 (NAT) -> EXIT_NODE -> internet
set -eu

: "${EXIT_NODE:?EXIT_NODE must be set}"
: "${LAN_SUBNET:?LAN_SUBNET must be set}"
: "${RELAY_LAN_IP:?RELAY_LAN_IP must be set}"
: "${RELAY_CLIENTS:?RELAY_CLIENTS must be set}"
: "${RELAY_EGRESS_IP:?RELAY_EGRESS_IP must be set}"
: "${EGRESS_GW:?EGRESS_GW must be set}"

SOCK="${TS_SOCKET:-/tmp/tailscaled.sock}"
MSS="${RELAY_MSS:-1240}"   # tailscale0 MTU 1280 minus 40 bytes of IPv4+TCP headers
IPT=iptables-nft           # the image's plain "iptables" is legacy; Fedora wants nft
CONTAINERBOOT="${CONTAINERBOOT:-/usr/local/bin/containerboot}"   # overridable for tests

log() { echo "[relay] $*"; }
die() { echo "[relay] ERROR: $*" >&2; exit 1; }
ts()  { tailscale --socket="$SOCK" "$@"; }

# Interface that holds IPv4 address $1 (Docker names them eth0/eth1 in no fixed order).
ifname_for() {
  ip -4 -o addr show | awk -v ip="$1" '{ split($4, a, "/"); if (a[1] == ip) { print $2; exit } }'
}

LAN_IF=$(ifname_for "$RELAY_LAN_IP")
EGRESS_IF=$(ifname_for "$RELAY_EGRESS_IP")
[ -n "$LAN_IF" ]    || die "no interface has $RELAY_LAN_IP (is the lan network attached?)"
[ -n "$EGRESS_IF" ] || die "no interface has $RELAY_EGRESS_IP (is the egress network attached?)"
log "LAN side: $LAN_IF ($RELAY_LAN_IP)   egress: $EGRESS_IF ($RELAY_EGRESS_IP)"

# --- Routing -----------------------------------------------------------------
# The relay's own traffic (Tailscale control, DERP, WireGuard) must leave via the
# egress bridge: a macvlan child can't reach its parent host, so a default route
# via the LAN gateway would be a dead end.
ip route replace default via "$EGRESS_GW" dev "$EGRESS_IF"

# Replies to LAN devices go straight back out the LAN side, never into the
# tunnel. Priority 5200 sits ahead of Tailscale's own rules (5210-5270).
while ip rule del pref 5200 2>/dev/null; do :; done
ip rule add pref 5200 to "$LAN_SUBNET" lookup main

# --- Firewall ----------------------------------------------------------------
# Only allow-listed devices (by IP/CIDR or MAC) may use the relay.
$IPT -t mangle -N RELAY_CLIENTS 2>/dev/null || $IPT -t mangle -F RELAY_CLIENTS
for client in $RELAY_CLIENTS; do
  case "$client" in
    *:*:*:*:*:*) $IPT -t mangle -A RELAY_CLIENTS -m mac --mac-source "$client" -j RETURN ;;  # MAC
    *)           $IPT -t mangle -A RELAY_CLIENTS -s "$client" -j RETURN ;;                     # IP/CIDR
  esac
done
$IPT -t mangle -A RELAY_CLIENTS -j DROP
# Matched on source subnet rather than interface, so it holds however a LAN packet arrives.
$IPT -t mangle -C PREROUTING -s "$LAN_SUBNET" -j RELAY_CLIENTS 2>/dev/null \
  || $IPT -t mangle -A PREROUTING -s "$LAN_SUBNET" -j RELAY_CLIENTS

# NAT devices' traffic to the relay's tailnet address (the exit node only accepts
# packets sourced from this node's own Tailscale IP).
$IPT -t nat -C POSTROUTING -o tailscale0 -j MASQUERADE 2>/dev/null \
  || $IPT -t nat -A POSTROUTING -o tailscale0 -j MASQUERADE

# Clamp TCP MSS in both directions so 1500-byte LAN packets fit the 1280-byte tunnel.
for dir in "-o tailscale0" "-i tailscale0"; do
  # shellcheck disable=SC2086 # $dir is intentionally two words
  $IPT -t mangle -C FORWARD $dir -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS" 2>/dev/null \
    || $IPT -t mangle -A FORWARD $dir -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS"
done

# Fail closed: if the tunnel is down, devices get no internet instead of silently
# falling back to the local uplink.
$IPT -C FORWARD -i "$LAN_IF" -o "$EGRESS_IF" -j DROP 2>/dev/null \
  || $IPT -A FORWARD -i "$LAN_IF" -o "$EGRESS_IF" -j DROP

# --- Tailscale ---------------------------------------------------------------
log "starting Tailscale as ${TS_HOSTNAME:-iris-relay}"
"$CONTAINERBOOT" &
CB=$!
trap 'kill -TERM "$CB" 2>/dev/null' TERM INT

n=0
until ts status --json 2>/dev/null | grep -q '"BackendState": "Running"'; do
  kill -0 "$CB" 2>/dev/null || die "containerboot exited; check TS_AUTHKEY and the logs above"
  n=$((n + 1))
  [ $((n % 15)) -eq 0 ] && log "still waiting for Tailscale to log in..."
  sleep 2
done

# Selected after login (not via TS_EXTRA_ARGS) because the exit node's name is only
# resolvable once the netmap has arrived. The choice persists in the state volume.
until ts set --exit-node="$EXIT_NODE" --exit-node-allow-lan-access=true 2>/tmp/exit-node.err; do
  log "exit node '$EXIT_NODE' not usable yet: $(tr '\n' ' ' </tmp/exit-node.err)"
  kill -0 "$CB" 2>/dev/null || die "containerboot exited"
  sleep 10
done
log "relay up: [$RELAY_CLIENTS] -> $RELAY_LAN_IP -> tailscale0 -> $EXIT_NODE"

wait "$CB" || true
wait "$CB" 2>/dev/null || true
