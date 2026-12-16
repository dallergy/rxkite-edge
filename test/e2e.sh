#!/usr/bin/env bash
# End-to-end test of the backup edge, on one machine, with no Tailscale account: a local control server
# (Headscale) and relay (derper), two "app servers" (Tailscale in userspace mode serving a stand-in app on
# port 3070, as servers/compose.yml does), the edge's Tailscale with its SOCKS5 proxy (as on Magic Containers),
# and Caddy with edge/Caddyfile in front.
#
# Set CADDY_IMAGE to test a built image (needs Docker with host networking), or CADDY_BIN to a caddy binary
# (2.10; 2.11 fails, see edge/Dockerfile; default: caddy on the PATH). Needs Go, Python 3 and curl.
set -euo pipefail

TS_VERSION="${TS_VERSION:-1.106.6}"
HEADSCALE_VERSION="${HEADSCALE_VERSION:-v0.29.8}"
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/.." && pwd)"
WORK="${WORK:-$(mktemp -d)}"
cd "$WORK"
unset HTTP_PROXY HTTPS_PROXY http_proxy https_proxy ALL_PROXY all_proxy NO_PROXY no_proxy
export TS_DEBUG_USE_DERP_HTTP=1   # the local relay speaks plain HTTP

pids=()
cleanup() { for p in "${pids[@]}"; do kill "$p" 2>/dev/null || true; done; [ -n "${CADDY_IMAGE:-}" ] && docker rm -f rxkite-edge-test >/dev/null 2>&1 || true; }
trap cleanup EXIT
bg() { "$@" >"$WORK/$(basename "$1")-$RANDOM.log" 2>&1 & pids+=($!); }

echo "== tools"
arch="$(uname -m | sed 's/x86_64/amd64/; s/aarch64/arm64/')"
curl -fsSL "https://pkgs.tailscale.com/stable/tailscale_${TS_VERSION}_${arch}.tgz" | tar xz
TS="$WORK/tailscale_${TS_VERSION}_${arch}"
GOBIN="$WORK/bin" GOTOOLCHAIN=auto go install "github.com/juanfont/headscale/cmd/headscale@${HEADSCALE_VERSION}"
GOBIN="$WORK/bin" GOTOOLCHAIN=auto go install "tailscale.com/cmd/derper@v${TS_VERSION}"

echo "== control server and relay"
mkdir -p hs
cat >hs/config.yaml <<CONF
server_url: http://127.0.0.1:18080
listen_addr: 127.0.0.1:18080
metrics_listen_addr: 127.0.0.1:19090
grpc_listen_addr: 127.0.0.1:50443
noise: {private_key_path: $WORK/hs/noise.key}
prefixes: {v4: 100.64.0.0/10, v6: fd7a:115c:a1e0::/48}
derp: {server: {enabled: false}, urls: [], paths: [$WORK/hs/derp.yaml], auto_update_enabled: false}
disable_check_updates: true
database: {type: sqlite, sqlite: {path: $WORK/hs/db.sqlite}}
policy: {mode: file, path: $WORK/hs/policy.hujson}
dns: {magic_dns: true, base_domain: tail.test, override_local_dns: false, nameservers: {global: []}}
unix_socket: $WORK/hs/headscale.sock
CONF
cat >hs/derp.yaml <<CONF
regions:
  900: {regionid: 900, regioncode: local, regionname: Local, nodes: [{name: 900a, regionid: 900, hostname: 127.0.0.1, ipv4: 127.0.0.1, stunport: 3478, derpport: 3340}]}
CONF
# The same rule as tailnet/policy.hujson, in Headscale's form.
cat >hs/policy.hujson <<CONF
{"tagOwners": {"tag:rxkite-edge": ["test@"], "tag:rxkite-app": ["test@"]},
 "acls": [{"action": "accept", "src": ["tag:rxkite-edge"], "dst": ["tag:rxkite-app:3070"]}]}
CONF
HS="$WORK/bin/headscale -c $WORK/hs/config.yaml"
bg "$WORK/bin/derper" -dev
bg $HS serve
sleep 3
$HS users create test >/dev/null
appkey="$($HS preauthkeys create -u 1 --reusable --tags tag:rxkite-app 2>/dev/null | tail -1)"
edgekey="$($HS preauthkeys create -u 1 --reusable --ephemeral --tags tag:rxkite-edge 2>/dev/null | tail -1)"

node() { # name port [socks]
  mkdir -p "$1"
  local extra=(); [ -n "${3:-}" ] && extra=(--socks5-server="$3" --state=mem:)
  bg "$TS/tailscaled" --tun=userspace-networking --statedir="$WORK/$1" --socket="$WORK/$1/sock" --port="$2" "${extra[@]}"
}
up() { "$TS/tailscale" --socket="$WORK/$1/sock" up --login-server=http://127.0.0.1:18080 --authkey="$2" --hostname="$1" --accept-dns=false >/dev/null; }

echo "== two app servers, each serving its stand-in app on tailnet port 3070"
bg python3 "$HERE/echo.py" 13071 bom-1
bg python3 "$HERE/echo.py" 13072 bom-2
node bom-1 41641; node bom-2 41642; node edge 41643 127.0.0.1:11055
sleep 3
up bom-1 "$appkey"; up bom-2 "$appkey"; up edge "$edgekey"
"$TS/tailscale" --socket="$WORK/bom-1/sock" serve --bg --tcp=3070 tcp://127.0.0.1:13071 >/dev/null
"$TS/tailscale" --socket="$WORK/bom-2/sock" serve --bg --tcp=3070 tcp://127.0.0.1:13072 >/dev/null

echo "== the edge's Caddy"
env_args=(HTTP_PORT=18088 HTTPS_PORT=18443 UPSTREAMS="bom-1:3070 bom-2:3070" EDGE_SECRET=test-secret BACKUP_HOST=rxkite.in TS_SOCKS5=127.0.0.1:11055)
if [ -n "${CADDY_IMAGE:-}" ]; then
  docker_env=(); for e in "${env_args[@]}"; do docker_env+=(-e "$e"); done
  docker run -d --name rxkite-edge-test --network host "${docker_env[@]}" "$CADDY_IMAGE" >/dev/null
else
  bg env "${env_args[@]}" XDG_DATA_HOME="$WORK/caddy" XDG_CONFIG_HOME="$WORK/caddy" "${CADDY_BIN:-caddy}" run --config "$ROOT/edge/Caddyfile" --adapter caddyfile
fi
sleep 8

fail=0
check() { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got '$2', want '$3'"; fail=1; fi; }
field() { python3 -c "import json,sys; d=json.load(sys.stdin); print(eval(sys.argv[1]))" "$1"; }
edge=(-H "X-RxKite-Edge: test-secret" -H "X-Real-IP: 203.0.113.7" -H "X-Forwarded-For: 6.6.6.6" -H "CF-Connecting-IP: 6.6.6.6" -H "True-Client-IP: 6.6.6.6")
https=(--resolve anything.b-cdn.net:18443:127.0.0.1 -k https://anything.b-cdn.net:18443)

echo "== checks"
r="$(curl -s "${edge[@]}" "${https[@]}/app/patients?q=1")"
check "HTTPS to the edge reaches BOM-1"            "$(field 'd["server"]' <<<"$r")" bom-1
check "the path and query are kept"               "$(field 'd["path"]' <<<"$r")" "/app/patients?q=1"
check "the app sees Host rxkite.in"               "$(field 'd["headers"]["host"]' <<<"$r")" rxkite.in
check "the visitor's address is Bunny's X-Real-IP" "$(field 'd["headers"]["x-forwarded-for"]' <<<"$r")" 203.0.113.7
check "X-Forwarded-Proto is https"                "$(field 'd["headers"]["x-forwarded-proto"]' <<<"$r")" https
check "no Cloudflare or secret header reaches it" "$(field '[k for k in ("cf-connecting-ip","true-client-ip","x-rxkite-edge") if k in d["headers"]]' <<<"$r")" "[]"
r="$(curl -s "${edge[@]}" -X POST -d 'a=1' http://127.0.0.1:18088/api/x)"
check "plain HTTP port, POST body passes"         "$(field 'd["body"]' <<<"$r")" "a=1"
check "no secret header: 404"                     "$(curl -s -o /dev/null -w '%{http_code}' "${https[@]}/app")" 404
check "wrong secret header: 404"                  "$(curl -s -o /dev/null -w '%{http_code}' -H 'X-RxKite-Edge: nope' "${https[@]}/app")" 404
check "health check is open"                      "$(curl -s "${https[@]}/api/health" | field 'd["path"]')" /api/health
# 13072 is open on the machine's loopback (BOM-2's stand-in app): only the policy keeps the edge from it.
check "the policy keeps the edge off other ports" "$(curl -s -m 8 -o /dev/null -w '%{http_code}' --socks5-hostname 127.0.0.1:11055 http://bom-1:13072/ || true)" 000

echo "== BOM-1's app stops (a redeploy): BOM-2 takes over, a POST included"
kill "${pids[2]}"   # bom-1's stand-in app
check "a GET goes to BOM-2"  "$(curl -s "${edge[@]}" "${https[@]}/app" | field 'd["server"]')" bom-2
check "a POST goes to BOM-2" "$(curl -s "${edge[@]}" -X POST -d b=2 "${https[@]}/api/x" | field 'd["server"]')" bom-2

[ "$fail" = 0 ] && echo "All checks passed." || { echo "Some checks failed (logs in $WORK)."; exit 1; }
