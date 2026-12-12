# Iris

Route selected devices on a LAN through a Tailscale exit node on another network, without changing the LAN's gateway.

Built for older consoles such as the **Wii U**, whose system services only support **TLS 1.0**. On networks that don't allow TLS 1.0, those services fail. For the Wii U that's error **102-2135** (`HTTP_SSL_CONNECT_ERROR`) at sign-in, in Miiverse-style apps and in YouTube. Iris sends the device's traffic through a WireGuard tunnel to a network where it works.

```text
device (e.g. Wii U, gateway set to the relay)
   │ LAN
   ▼
relay/       Tailscale container with its own LAN IP and MAC (macvlan), opt-in per device
   │ WireGuard (Tailscale)
   ▼
exit-node/   Tailscale exit-node container on another network
   │
   ▼
internet
```

## Features

- **Opt-in per device.** Only devices that use the relay as their gateway *and* are on its allow-list are routed.
- **No changes to the host's routing or firewall.** The relay is a normal Compose stack with its own LAN address.
- **Fails closed.** If the tunnel is down, opted-in devices get no internet rather than silently using the local uplink.
- **Git-driven updates.** `pull_policy: always`, a boot service on the relay host, and a TrueNAS include wrapper for the exit node.

## Setup order

1. [docs/tailnet-setup.md](docs/tailnet-setup.md): access policy + two auth keys
2. [exit-node/README.md](exit-node/README.md): deploy the exit node
3. [relay/README.md](relay/README.md): deploy the relay on the LAN
4. Point the device at the relay (relay README → *Opt a device in*)
5. Verify with `tools/wiiu-capture.sh`: TLS handshakes should complete

## Repo layout

| Path | What |
|---|---|
| `relay/` | `up.sh` (detects LAN interface, starts stack), `compose.yaml`, `relay-entrypoint.sh`, `.env.example`, `iris-relay.service` (boot), dnsmasq reservation example |
| `exit-node/` | `compose.yaml`, `.env.example`, `truenas-app.yaml` (TrueNAS include wrapper) |
| `tools/wiiu-capture.sh` | Packet capture on a Linux gateway with per-connection TLS verdicts |
| `tests/netns-test.sh` | Functional test of the relay logic in network namespaces (no Docker or Tailscale needed) |
| `docs/tailnet-setup.md` | Tailnet policy, tags and auth keys |

Secrets (`.env`) and Tailscale state (`state/`) are git-ignored.

## Requirements

- Relay host: Linux with Docker + Compose v2, on the same LAN as the devices; `/dev/net/tun`
- Exit node: any Docker host (or TrueNAS SCALE) on a network where the devices' services work
- A Tailscale account

## Testing

```bash
sudo tests/netns-test.sh
```

This simulates an allow-listed device, a second LAN device, the tunnel and the local uplink. It checks routing, NAT, the allow-list, the MSS clamp, fail-closed behaviour and idempotent re-runs.

## Status

Relay logic tested in simulation; compose files validated. First real deployment pending. Untested so far: macvlan on every USB NIC and the TrueNAS include wrapper on every TrueNAS version.
