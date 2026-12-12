# relay/: the LAN side

A Tailscale container that joins the LAN with its own IP and MAC (`RELAY_LAN_IP` / `RELAY_LAN_MAC`, default `192.168.0.20`), via macvlan. Allow-listed devices that use it as their gateway have their traffic tunnelled to the exit node.

It runs as an ordinary Compose stack. It doesn't modify the host's routing, firewall or existing Docker networks.

## Deploy

Prerequisites: [tailnet setup](../docs/tailnet-setup.md) done, and the [exit node](../exit-node/README.md) running.

```bash
# 1. Clone (the boot service below assumes /opt/iris)
sudo git clone https://github.com/<you>/Iris.git /opt/iris
cd /opt/iris/relay

# 2. Settings: auth key, addresses, allow-list (leave LAN_IFACE blank)
sudo cp .env.example .env
sudo nano .env

# 3. Start: up.sh finds the LAN interface (the one holding LAN_GATEWAY), saves it, starts the stack
sudo ./up.sh
sudo docker logs -f iris-relay       # wait for: [relay] relay up: ...

# 4. Pull + restart on every boot
sudo cp iris-relay.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now iris-relay
```

### Why the boot service

Docker's `restart: unless-stopped` brings the container back after a reboot, but never pulls and never re-checks the LAN interface. The service runs `up.sh --pull` at boot: `git pull`, re-detect the interface (e.g. if the USB adapter moved ports), pull the newest image, start.

## Opt a device in

**Manual settings on the device** (Wii U: System Settings → Internet → Connect to the Internet → Connections → Change Settings):

| Setting | Value |
|---|---|
| IP address | a static IP in `RELAY_CLIENTS`, e.g. `192.168.0.21` (outside the DHCP pool) |
| Subnet mask | `255.255.255.0` |
| Gateway | **`RELAY_LAN_IP`** (e.g. `192.168.0.20`) |
| DNS | `1.1.1.1` / `8.8.8.8` |
| MTU (optional) | `1280` |

**Or keep the device on automatic settings** (recommended when the gateway runs dnsmasq): a DHCP reservation gives it a fixed IP and the relay as its gateway. See `dnsmasq-iris.conf.example`.

`RELAY_CLIENTS` accepts IPs/CIDRs **and MAC addresses**. Listing the MAC keeps the allow-list valid even if the device's IP changes.

**Undo:** set the device back to automatic, or remove the dnsmasq file.

To add a device: give it a fixed IP and the relay as gateway (reservation or manual), add its IP or MAC to `RELAY_CLIENTS`, then run `sudo ./up.sh`.

## Verify

```bash
docker ps --filter name=iris-relay                                # STATUS shows (healthy)
docker exec iris-relay tailscale --socket=/tmp/tailscaled.sock status | head
docker exec iris-relay wget -qO- https://ifconfig.me; echo        # prints the EXIT node's public IP
sudo ../tools/wiiu-capture.sh <lan-iface> <device-ip>             # sign in on the device: "TLS OK", no resets
```

## Updating

```bash
sudo /opt/iris/relay/up.sh --pull
```

Or reboot; the boot service does the same.

## Troubleshooting

| Symptom | Check |
|---|---|
| Logs stop at "waiting for Tailscale to log in" | Auth key wrong, already used, or its tag isn't in `tagOwners` |
| "exit node 'iris-exit' not usable yet" repeats | Exit node down or not approved; policy missing `autogroup:internet` for `tag:iris-relay` |
| `up.sh`: "no interface holds 192.168.0.1" | The LAN interface is down or `LAN_GATEWAY` is wrong. Check `ip -br addr` |
| Device has no internet at all | IP not in `RELAY_CLIENTS`, wrong gateway, or tunnel down (fails closed) |
| Works but sluggish | Probably relayed via DERP. See [tailnet-setup.md](../docs/tailnet-setup.md#direct-vs-relayed-connections) |

## How it works

`relay-entrypoint.sh` runs before Tailscale's normal `containerboot`:

1. Finds which interface holds `RELAY_LAN_IP` (macvlan side) and `RELAY_EGRESS_IP` (bridge side).
2. Sets the default route via the egress bridge. A macvlan child can't reach its own host, so the LAN side is a dead end for the relay's own traffic.
3. Adds policy rule `pref 5200: to LAN_SUBNET lookup main`, so replies to LAN devices never enter the tunnel. This is ahead of Tailscale's rules (5210-5270).
4. Firewall (`iptables-nft`; the image's plain `iptables` is legacy):
   - allow-list: anything from `LAN_SUBNET` not in `RELAY_CLIENTS` is dropped
   - `MASQUERADE` out `tailscale0` (the exit node only accepts this node's own tailnet IP)
   - TCP MSS clamp to 1240 both ways (tunnel MTU 1280)
   - drop LAN → egress forwarding, so it **fails closed**
5. Starts `containerboot`, waits for login, then `tailscale set --exit-node=$EXIT_NODE --exit-node-allow-lan-access`. Tailscale's routing table 52 then sends forwarded traffic into `tailscale0`.

Test changes with `sudo ../tests/netns-test.sh`.
