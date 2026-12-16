# RxKite's backup edge: Caddy with its Caddyfile, nothing else. Runs on Bunny Magic Containers beside
# ghcr.io/tailscale/tailscale (see README.md).
#
# Held at Caddy 2.10: network_proxy came in 2.10, and in 2.11 the active health checks ignore it (they dial
# bom-1:3070 directly instead of through Tailscale's SOCKS5 proxy, so both servers count as down and every
# request gets 503). test/e2e.sh fails on 2.11.9 for that reason, so a Dependabot bump to 2.11 shows red until
# Caddy fixes it.
FROM caddy:2.11-alpine
COPY Caddyfile /etc/caddy/Caddyfile
# Caddy's own local certificate authority (for :8443) and its state live in memory-backed /tmp: nothing to keep.
ENV XDG_DATA_HOME=/tmp/caddy XDG_CONFIG_HOME=/tmp/caddy
USER 65534:65534
EXPOSE 8443 8080
CMD ["caddy", "run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
