# Tailnet setup (one-time)

Both halves join your tailnet as **tagged** devices. The relay often runs on hardware other people can reach, so this policy lets it **only** use the exit node. It can't reach anything else on your tailnet.

## 1. Access policy

Admin console → **Access controls**. Merge these into your existing policy:

```jsonc
"tagOwners": {
  "tag:iris-relay": ["autogroup:admin"],
  "tag:iris-exit":  ["autogroup:admin"],
},
"autoApprovers": {
  "exitNode": ["tag:iris-exit"],
},
"acls": [
  // Your own (non-tagged) devices.
  {"action": "accept", "src": ["autogroup:member"], "dst": ["*:*"]},
  // The relay may only use exit nodes to reach the internet.
  {"action": "accept", "src": ["tag:iris-relay"], "dst": ["autogroup:internet:*"]},
],
```

**Important:** if an existing rule says `"src": ["*"]`, the `*` also matches the tagged relay and gives it access to everything. Scope that rule to `autogroup:member` as above.

Other tagged devices you already have are not `autogroup:member`. After narrowing, they can still *answer* connections but can't *start* them. Add an explicit rule for any tag that needs to.

## 2. Auth keys

Admin console → **Settings → Keys → Generate auth key**. Make both keys **non-ephemeral** and **single-use**:

| For | Tag | Put it in |
|---|---|---|
| Exit node | `tag:iris-exit` | `exit-node/.env` → `TS_AUTHKEY` |
| Relay | `tag:iris-relay` | `relay/.env` → `TS_AUTHKEY` |

Tagged devices don't have key expiry. The auth key is only used for the first login; after that the identity lives in each side's state volume.

## 3. Check

The admin console → **Machines** should show:

- `iris-exit`: tag `iris-exit`, **Exit node** (approved automatically)
- `iris-relay`: tag `iris-relay`, using exit node `iris-exit`

## Direct vs relayed connections

If the two ends can't connect directly, Tailscale falls back to its DERP relays. That works, just with more latency. To check, run:

```bash
docker exec iris-relay tailscale --socket=/tmp/tailscaled.sock ping iris-exit
```

If it keeps saying "via DERP", enable UPnP on the exit node's router, or pin its port with `TS_TAILSCALED_EXTRA_ARGS=--port=41641` and forward UDP 41641 to it.
