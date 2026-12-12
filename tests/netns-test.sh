#!/usr/bin/env bash
# Functional test for relay/relay-entrypoint.sh, using Linux network namespaces.
# No Docker or Tailscale needed: containerboot and the tailscale CLI are stubbed,
# and a veth named "tailscale0" stands in for the tunnel.
#
# Simulated topology:
#   wiiu (.21, allow-listed) ─┐                  ┌─ gw (.1, the host) ─ macvlan child ─ relay (.20) ── tailscale0 ── inet (1.1.1.1)
#   other (.22, not listed)  ─┴─ lan (bridge) ──┘
#                                                   └── egress ── uplink (9.9.9.9)
#
# Usage: sudo tests/netns-test.sh
# Needs: iproute2, iptables-nft, ping (iputils). Fedora: dnf install iproute iptables-nft iputils
set -u
[[ $EUID -eq 0 ]] || { echo "run as root"; exit 1; }
HERE=$(cd "$(dirname "$0")/.." && pwd)
NS=(relay wiiu other inet uplink lan gw)
STUB=$(mktemp -d)
FAILS=0

# shellcheck disable=SC2329 # invoked via trap
cleanup() {
  pkill -f "$STUB/containerboot" 2>/dev/null
  for n in "${NS[@]}"; do ip netns del "t-$n" 2>/dev/null; done
  rm -rf "$STUB"
}
trap cleanup EXIT

check() { # description expected(yes|no) command...
  local desc=$1 want=$2; shift 2
  local got=no; "$@" >/dev/null 2>&1 && got=yes
  if [[ $got == "$want" ]]; then echo "PASS  $desc"; else echo "FAIL  $desc (got $got, want $want)"; FAILS=$((FAILS+1)); fi
}
x() { ip netns exec "t-$1" "${@:2}"; }

# --- topology ---
for n in "${NS[@]}"; do ip netns add "t-$n"; ip -n "t-$n" link set lo up; done
ip -n t-lan link add br0 type bridge; ip -n t-lan link set br0 up
ip link add w0 netns t-wiiu type veth peer name wb netns t-lan
ip link add o0 netns t-other type veth peer name ob netns t-lan
# The gateway host's LAN NIC (like enp0s20u3c2); it forwards too, so a relay that
# doesn't receive the devices' frames shows up as traffic missing the tunnel.
ip link add gwlan netns t-gw type veth peer name gb netns t-lan
for i in wb ob gb; do ip -n t-lan link set "$i" master br0 up; done
ip -n t-gw addr add 192.168.0.1/24 dev gwlan; ip -n t-gw link set gwlan up
x gw sysctl -qw net.ipv4.ip_forward=1
# Relay's LAN side = macvlan child of the gateway NIC, as Docker creates it
ip -n t-gw link add lanif link gwlan type macvlan mode bridge
ip -n t-gw link set lanif netns t-relay
ip -n t-relay addr add 192.168.0.20/24 dev lanif; ip -n t-relay link set lanif up
ip -n t-wiiu addr add 192.168.0.21/24 dev w0;  ip -n t-wiiu link set w0 up;  ip -n t-wiiu route add default via 192.168.0.20
ip -n t-other addr add 192.168.0.22/24 dev o0; ip -n t-other link set o0 up; ip -n t-other route add default via 192.168.0.20
ip link add egif netns t-relay type veth peer name cg netns t-uplink
ip -n t-relay addr add 172.30.209.2/29 dev egif; ip -n t-relay link set egif up
ip -n t-uplink addr add 172.30.209.1/29 dev cg; ip -n t-uplink link set cg up
ip -n t-uplink addr add 9.9.9.9/32 dev lo; ip -n t-uplink route add default dev cg
ip -n t-relay route add default via 192.168.0.1 dev lanif   # wrong default, as Docker may set it
ip link add tailscale0 netns t-relay type veth peer name t0 netns t-inet
ip -n t-relay addr add 100.64.0.5/32 dev tailscale0; ip -n t-relay link set tailscale0 up mtu 1280
ip -n t-inet addr add 100.64.0.1/32 dev t0; ip -n t-inet link set t0 up
# The "internet" can only answer the relay's tunnel IP, so a reply proves the Wii U was NATed.
ip -n t-inet addr add 1.1.1.1/32 dev lo; ip -n t-inet route add 100.64.0.5/32 dev t0
x relay sysctl -qw net.ipv4.ip_forward=1

# --- stubs ---
printf '#!/bin/sh\nexec sleep 600\n' > "$STUB/containerboot"
cat > "$STUB/tailscale" <<'EOF'
#!/bin/sh
case "$*" in
  *"status --json"*) echo '  "BackendState": "Running",' ;;
  *"set --exit-node="*)  # mimic tailscaled's Linux policy routing with an exit node
     ip rule add pref 5210 fwmark 0x80000/0xff0000 lookup main 2>/dev/null
     ip rule add pref 5270 lookup 52 2>/dev/null
     ip route replace default dev tailscale0 table 52 ;;
esac
EOF
chmod +x "$STUB/containerboot" "$STUB/tailscale"

run_entrypoint() {
  x relay env PATH="$STUB:$PATH" CONTAINERBOOT="$STUB/containerboot" \
    EXIT_NODE=test-exit LAN_SUBNET=192.168.0.0/24 RELAY_LAN_IP=192.168.0.20 \
    RELAY_CLIENTS=192.168.0.21 RELAY_EGRESS_IP=172.30.209.2 EGRESS_GW=172.30.209.1 \
    sh "$HERE/relay/relay-entrypoint.sh"
}
run_entrypoint > "$STUB/log" 2>&1 &
for _ in $(seq 20); do grep -q 'relay up' "$STUB/log" && break; sleep 0.5; done
cat "$STUB/log"; echo

# --- tests ---
check "relay reports up"                                  yes grep -q 'relay up' "$STUB/log"
check "default route fixed to egress"                     yes sh -c "ip -n t-relay route show default | grep -q 'via 172.30.209.1 dev egif'"
check "allow-listed Wii U reaches internet via tunnel (NATed)" yes x wiiu ping -c2 -W1 1.1.1.1
check "non-allow-listed device is dropped"                no  x other ping -c2 -W1 1.1.1.1
check "relay's own (tailscaled-marked) traffic uses the local uplink" yes x relay ping -c2 -W1 -m 524288 9.9.9.9
check "TCP MSS clamp rules present (2)"                   yes sh -c "[ \$(ip netns exec t-relay iptables-nft -t mangle -S FORWARD | grep -c 'set-mss 1240') -eq 2 ]"
ip -n t-relay route del default dev tailscale0 table 52   # simulate tunnel down
check "tunnel down: no fallback to the uplink (fails closed)" no  x wiiu ping -c2 -W1 9.9.9.9
check "tunnel down: relay itself still reachable"         yes x wiiu ping -c2 -W1 192.168.0.20
pkill -f "$STUB/containerboot"; sleep 0.5
timeout 5 bash -c "$(declare -f x run_entrypoint); STUB=$STUB HERE=$HERE; run_entrypoint" >/dev/null 2>&1
check "re-run adds no duplicate rules"                    yes sh -c "e() { ip netns exec t-relay \"\$@\"; }; \
  [ \$(e iptables-nft -t nat -S | grep -c MASQUERADE) -eq 1 ] && [ \$(e iptables-nft -t mangle -S FORWARD | grep -c TCPMSS) -eq 2 ] && \
  [ \$(e iptables-nft -S FORWARD | grep -c DROP) -eq 1 ] && [ \$(ip -n t-relay rule | grep -c '^5200') -eq 1 ]"

# MAC allow-list: switch the allow-list to the *other* device's MAC (and not the Wii U's IP)
ip -n t-relay route replace default dev tailscale0 table 52   # tunnel back up
OTHER_MAC=$(ip -n t-other -br link show o0 | awk '{print $3}')
pkill -f "$STUB/containerboot"; sleep 0.5
timeout 5 bash -c "$(declare -f x run_entrypoint); STUB=$STUB HERE=$HERE; \
  run_entrypoint() { x relay env PATH=\"$STUB:\$PATH\" CONTAINERBOOT=\"$STUB/containerboot\" EXIT_NODE=test-exit LAN_SUBNET=192.168.0.0/24 \
  RELAY_LAN_IP=192.168.0.20 RELAY_CLIENTS=$OTHER_MAC RELAY_EGRESS_IP=172.30.209.2 EGRESS_GW=172.30.209.1 sh \"$HERE/relay/relay-entrypoint.sh\"; }; run_entrypoint" >/dev/null 2>&1
check "MAC allow-list: listed device ($OTHER_MAC) allowed"  yes x other ping -c2 -W1 1.1.1.1
check "MAC allow-list: unlisted Wii U now dropped"           no  x wiiu ping -c2 -W1 1.1.1.1

echo; [[ $FAILS -eq 0 ]] && echo "ALL TESTS PASSED" || echo "$FAILS TEST(S) FAILED"
exit "$FAILS"
