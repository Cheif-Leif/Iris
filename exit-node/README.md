# exit-node/: the remote side

A Tailscale exit node in its own container, independent of any other Tailscale install on the host. The relay's traffic reaches the internet from here.

Put it on a network where the devices' services work. For TLS 1.0 devices, check from the host first:

```bash
OPENSSL_CONF=/dev/null openssl s_client -connect <service-host>:443 -servername <service-host> \
  -tls1 -cipher 'ECDHE-RSA-AES128-SHA:@SECLEVEL=0' </dev/null | grep -E 'CONNECTED|Cipher is|errno'
```

(`OPENSSL_CONF=/dev/null` bypasses distro crypto policies that disable TLS 1.0.)

## Deploy on TrueNAS SCALE

Prerequisite: [tailnet setup](../docs/tailnet-setup.md) done (policy + a `tag:iris-exit` auth key).

```bash
# 1. TrueNAS shell (System > Shell)
cd /mnt/POOL/apps                  # any dataset you keep app configs on
git clone https://github.com/<you>/Iris.git iris
cd iris/exit-node
cp .env.example .env && nano .env    # paste the tag:iris-exit auth key
```

No git on the box? Clone on another machine into an SMB share that maps to the same dataset.

2. **Apps → Discover Apps → ⋮ → Install via YAML**. Name it `iris-exit` and paste [`truenas-app.yaml`](truenas-app.yaml), with `/mnt/POOL/apps/iris` replaced by your path. The wrapper `include`s `compose.yaml` and `.env` from the clone, so git stays the source of truth.

3. Check the app logs for a successful login, and that `iris-exit` shows as an approved **Exit node** in the Tailscale admin console.

### Image pulls

`compose.yaml` sets `pull_policy: always`, so a newer `tailscale/tailscale:stable` is pulled whenever TrueNAS starts the app through Compose. That covers starting it from the Apps UI and should cover boot too. Confirm after a reboot with `docker image inspect tailscale/tailscale:stable --format '{{.Created}}'`.

### Pulling config changes

```bash
cd /mnt/POOL/apps/iris && git pull
```

Then **Stop → Start** the app (or Edit → Save) so TrueNAS re-reads the included files.

## Any other Docker host

```bash
git clone https://github.com/<you>/Iris.git iris && cd iris/exit-node
cp .env.example .env && nano .env
docker compose up -d      # pull_policy: always -> pulls on every `up`
```

## Moving it to another host

1. Deploy this folder on the new host with the **same `TS_HOSTNAME`** (`iris-exit`) and a new `tag:iris-exit` key.
2. Remove the old machine in the admin console, so the name doesn't become `iris-exit-1`.
3. The relay finds it by name; nothing to change on the LAN side. Otherwise update `EXIT_NODE` in `relay/.env`.

## Notes

- All traffic from opted-in devices uses this host's internet connection, video included.
- Peer-to-peer online play will sit behind this network's NAT.
- `state/` (git-ignored) holds the node identity. Deleting it means re-authenticating with a new key.
