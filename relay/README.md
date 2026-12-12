# relay/: the LAN side

A Tailscale container that joins the LAN with its own IP (`RELAY_LAN_IP`, default `192.168.0.20`). Allow-listed devices that use it as their gateway have their traffic tunnelled to the exit node.

It runs as an ordinary Compose stack. It doesn't modify the host's routing, firewall or existing Docker networks.

## Deploy

Prerequisites: [tailnet setup](../docs/tailnet-setup.md) done, and the [exit node](../exit-node/README.md) running.

```bash
# 1. Clone (the boot service below assumes /opt/iris)
sudo git clone https://github.com/<you>/Iris.git /opt/iris
cd /opt/iris/relay

# 2. Settings: auth key, LAN_IFACE (`ip -br addr`), addresses, allow-list
sudo cp .env.example .env
sudo nano .env

# 3. Start
sudo docker compose up -d
sudo docker logs -f iris-relay       # wait for: [relay] relay up: ...

# 4. Pull + restart on every boot
sudo cp iris-relay.service /etc/systemd/system/
sudo systemctl daemon-reload && sudo systemctl enable --now iris-relay
```

### Why the boot service

`pull_policy: always` makes **every `docker compose up`** check for a newer Tailscale image. Docker's `restart: unless-stopped` also brings the container back after a reboot, but that path **never pulls**. The service runs `git pull`, then `docker compose up -d --pull always` at boot.

## Opt a device in

**Manual settings on the device** (Wii U: System Settings → Internet → Connect to the Internet → Connections → Change Settings):

| Setting | Value |
|---|---|
| IP address | a static IP in `RELAY_CLIENTS`, e.g. `192.168.0.21` (outside the DHCP pool) |
| Subnet mask | `255.255.255.0` |
| Gateway | **`RELAY_LAN_IP`** (e.g. `192.168.0.20`) |
| DNS | `1.1.1.1` / `8.8.8.8` |
| MTU (optional) | `1280` |

**Or keep the device on automatic settings**, if the gateway runs dnsmasq: see `dnsmasq-iris.conf.example`.

**Undo:** set the device back to automatic, or remove the dnsmasq file.

To add a device: give it a static IP, point its gateway at the relay, add the IP to `RELAY_CLIENTS`, then run `sudo docker compose up -d`.

## Verify

```bash
docker ps --filter name=iris-relay                                # STATUS shows (healthy)
docker exec iris-relay tailscale --socket=/tmp/tailscaled.sock status | head
docker exec iris-relay wget -qO- https://ifconfig.me; echo        # prints the EXIT node's public IP
sudo ../tools/wiiu-capture.sh <lan-iface> <device-ip>             # sign in on the device: "TLS OK", no resets
```

## Updating

```bash
cd /opt/iris && sudo git pull && cd relay && sudo docker compose up -d
```

Or reboot; the boot service does the same.

## Troubleshooting

| Symptom | Check |
|---|---|
| Logs stop at "waiting for Tailscale to log in" | Auth key wrong, already used, or its tag isn't in `tagOwners` |
| "exit node 'iris-exit' not usable yet" repeats | Exit node down or not approved; policy missing `autogroup:internet` for `tag:iris-relay` |
| Compose error about ipvlan / parent | `LAN_IFACE` wrong (USB NICs can be renamed). Check `ip -br link` |
| Device has no internet at all | IP not in `RELAY_CLIENTS`, wrong gateway, or tunnel down (fails closed) |
| Works but sluggish | Probably relayed via DERP. See [tailnet-setup.md](../docs/tailnet-setup.md#direct-vs-relayed-connections) |

## How it works

`relay-entrypoint.sh` runs before Tailscale's normal `containerboot`:

1. Finds which interface holds `RELAY_LAN_IP` (ipvlan side) and `RELAY_EGRESS_IP` (bridge side).
2. Sets the default route via the egress bridge. An ipvlan child can't reach its own host, so the LAN side is a dead end for the relay's own traffic.
3. Adds policy rule `pref 5200: to LAN_SUBNET lookup main`, so replies to LAN devices never enter the tunnel. This is ahead of Tailscale's rules (5210-5270).
4. Firewall (`iptables-nft`; the image's plain `iptables` is legacy):
   - allow-list: anything from `LAN_SUBNET` not in `RELAY_CLIENTS` is dropped
   - `MASQUERADE` out `tailscale0` (the exit node only accepts this node's own tailnet IP)
   - TCP MSS clamp to 1240 both ways (tunnel MTU 1280)
   - drop LAN → egress forwarding, so it **fails closed**
5. Starts `containerboot`, waits for login, then `tailscale set --exit-node=$EXIT_NODE --exit-node-allow-lan-access`. Tailscale's routing table 52 then sends forwarded traffic into `tailscale0`.

Test changes with `sudo ../tests/netns-test.sh`.
