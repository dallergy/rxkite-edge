# rxkite-edge

RxKite's backup edge. When Cloudflare's proxy or tunnel is down, doctors can open **rxkite.in**, which reaches the same app servers through Bunny instead of Cloudflare. No port is open on any server.

```
doctor ──HTTPS──▶ Bunny CDN (rxkite.in, Bunny DNS)
                     │  HTTPS + secret header X-RxKite-Edge
                     ▼
        Bunny Magic Containers (one pod, two containers sharing localhost)
          ├─ caddy      edge/Caddyfile: checks the secret, sets Host and the visitor's IP, picks a server
          └─ tailscale  ghcr.io/tailscale/tailscale, userspace, SOCKS5 proxy on localhost:1055
                     │  WireGuard (direct, or through Tailscale's Mumbai relay)
                     ▼
        BOM-1 / BOM-2: Tailscale only dials out (like cloudflared) and offers 127.0.0.1:3070 as tailnet port 3070
                     ▼
                 the app, exactly as the tunnel reaches it
```

It behaves like the Cloudflare Tunnel:

- **The servers only dial out.** Tailscale on each server connects outward and offers the app's port, as cloudflared does. Nothing listens on the internet.
- **Either server takes any request.** Caddy sends traffic to BOM-1 while it answers and to BOM-2 when it doesn't. It checks both every 5 seconds.
- **The app sees what it sees through the tunnel.** Requests arrive at `127.0.0.1:3070`, with `Host: rxkite.in` and the visitor's IP in `X-Forwarded-For`. That IP is the one Bunny saw, taken from Bunny's `X-Real-IP`. The app reads it on the backup address (prescribe, `src/lib/server/backup-address.ts`). `CF-Connecting-IP` and `True-Client-IP` from a visitor are dropped.

In prescribe, the app decides when rxkite.in serves the app and when it shows a link to rxkite.com. See prescribe's `docs/backup-access.md`.

## What's here

| Path | What it is |
|---|---|
| `edge/Caddyfile`, `edge/Dockerfile` | The Caddy image, published as `ghcr.io/dallergy/rxkite-edge` |
| `servers/compose.yml` | Portainer stack for BOM-1 and BOM-2: Tailscale offering port 3070 |
| `tailnet/policy.hujson` | The tailnet rules: the edge may reach the app servers on TCP 3070, nothing else |
| `test/e2e.sh` | The whole path on one machine with a local Tailscale control server (Headscale), no account needed |
| `.github/workflows/image.yml` | Runs the test and publishes the image (main and weekly) |

## Setup

Nothing here touches rxkite.com or Cloudflare. Each step can be checked before the next.

**1. Tailscale (Standard plan: the free Personal plan is for non-commercial use only)**

1. Merge `tailnet/policy.hujson` into Access controls. If the policy still has the default allow-everything rule, change its `"*"` source to `autogroup:member` first. Otherwise the edge containers could reach every device you have. The file's tests make the save fail if the edge can reach the servers on any other port.
2. Settings → OAuth clients → create a client with scope **Auth Keys: write** and tag `tag:rxkite-edge`. Its secret (`tskey-client-…`) goes to Bunny in step 3. It doesn't expire the way auth keys do (90 days at most), and each container that starts with it becomes an ephemeral node that is removed when it stops.
3. Settings → Keys → create two one-off auth keys, one for each server: not reusable, pre-approved, tag `tag:rxkite-app`.

**2. The app servers (Portainer, BOM-1 and BOM-2)**

1. Add a stack from `servers/compose.yml`. Set `TS_HOSTNAME` to `bom-1` or `bom-2` and `TS_AUTHKEY` to that server's key. No port opens, and the app's stack is untouched.
2. Check: both show as connected in Tailscale's Machines page, tagged `tag:rxkite-app`.

**Before step 3: the app.** Set `BACKUP_URL: "https://rxkite.in"` on both servers' app stacks and redeploy, with the other app steps in prescribe's `docs/backup-access.md` (checklist, step 2). Without it the app would answer rxkite.in as an ordinary address, with no note and no noindex.

**3. Bunny Magic Containers**

1. Create an app in **Singapore**, the closest region to India (Bunny has no Magic Containers region in India). Use one instance with the smallest size.
2. Container `tailscale`, image `ghcr.io/tailscale/tailscale:stable`, with these environment variables:
   - `TS_AUTHKEY` = the OAuth client secret, with `?preauthorized=true` added at the end
   - `TS_EXTRA_ARGS` = `--advertise-tags=tag:rxkite-edge`
   - `TS_HOSTNAME` = `rxkite-edge`
   - `TS_USERSPACE` = `true`
   - `TS_SOCKS5_SERVER` = `127.0.0.1:1055`
   - `TS_ACCEPT_DNS` = `false`
   - `TS_ENABLE_HEALTH_CHECK` = `true`
   - `TS_LOCAL_ADDR_PORT` = `127.0.0.1:9002`
3. Container `caddy`, image `ghcr.io/dallergy/rxkite-edge:latest`, with these environment variables:
   - `UPSTREAMS` = `bom-1:3070 bom-2:3070`
   - `EDGE_SECRET` = the output of `openssl rand -hex 32`
   - `BACKUP_HOST` = `rxkite.in`
4. Endpoint: **CDN**, container port **8443**, **SSL for origin** on. This keeps the hop from Bunny's edge to the container encrypted. Caddy answers any server name there with a certificate from its own local authority. Use port 8080 without SSL only if Bunny can't connect on 8443.
5. Both images come from GitHub's registry, not Docker Hub, whose downloads go through Cloudflare. A container that restarts during a Cloudflare outage can still pull them.

**4. The pull zone (made by the endpoint) and DNS**

1. Add the hostname `rxkite.in`, turn on its free certificate and Force SSL.
2. Add an edge rule: Set Request Header `X-RxKite-Edge` to the same `EDGE_SECRET`, for all requests.
3. Caching: cache nothing (an edge rule Override Cache Time = 0 for `*`, or the cache expiration time set to not cache). Turn **Disable cookies off**, so the app's sign-in cookie passes. Optimizer, Origin Shield, Perma-Cache, token authentication and Block POST all off.
4. Origin: origin response timeout as high as Bunny allows (the app's longest requests take about a minute; Cloudflare allows 100 s), origin retries 0 (Caddy already retries on the other server, and never sends a POST twice).
5. In Bunny DNS for `rxkite.in`, point the apex at this pull zone.
6. Check: `https://rxkite.in/api/health` answers `{"ok":true,…}`. That proves the whole path, from Bunny through Tailscale to the app. `https://rxkite.in/app` shows the "RxKite is working normally on rxkite.com" note while Cloudflare works. For a drill, follow prescribe's `docs/backup-access.md`.

## Costs and speed

- **Magic Containers:** about $1–3 a month for one instance at idle. RAM is $0.005 a GB-hour, CPU $0.02 an hour of CPU actually used, and the two containers need about 256 MB together. Traffic is billed as CDN traffic, at $0.03 a GB in Asia.
- **Tailscale:** the Standard plan, $8 a month for one user. Tagged devices (the servers and this container) are included, 50 a month. The free Personal plan is for non-commercial use only.
- **Speed:** a request goes India → Bunny's Indian edge → Singapore → Mumbai, which adds roughly 100–150 ms compared with Cloudflare. That's fine for a backup, not as fast as the main path.

## Limits

- **A server that vanishes mid-request.** If a server disappears abruptly (machine or network gone, not a redeploy), requests already on their way to it can wait up to 110 s before failing. After that, Caddy's health checks send everything to the other server within about 5 s. The Cloudflare Tunnel also fails requests that are in flight to a vanished connector. In a redeploy (the app stopping while Tailscale stays up), new requests go to the other server with no error, tested in `test/e2e.sh`. A request still running when the app stops can fail if it outlasts the app's shutdown (about 20 s), as it can through the tunnel.
- **Tailscale's control plane** is needed only when a container starts and joins. Connections already up keep working without it. Its servers aren't behind Cloudflare.
- **Bunny is a single provider.** An outage of Bunny and Cloudflare at the same time is the one case this can't cover.

## Testing

```
CADDY_BIN=$(which caddy) test/e2e.sh           # or CADDY_IMAGE=rxkite-edge:test after docker build -t rxkite-edge:test edge
```

It needs Go, Python 3 and curl, and builds Headscale and Tailscale's relay the first time it runs. It checks:

- the secret header
- Host and the visitor's IP
- dropped Cloudflare headers
- the tailnet rule keeping the edge off other ports
- BOM-2 taking over GETs and POSTs when BOM-1's app stops
