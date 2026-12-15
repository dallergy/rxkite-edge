# RxKite's backup edge: Caddy with its Caddyfile, nothing else. Runs on Bunny Magic Containers beside
# ghcr.io/tailscale/tailscale (see README.md). Caddy 2.10 or later: reverse_proxy's network_proxy came in 2.10.
FROM caddy:2-alpine
COPY Caddyfile /etc/caddy/Caddyfile
# Caddy's own local certificate authority (for :8443) and its state live in memory-backed /tmp: nothing to keep.
ENV XDG_DATA_HOME=/tmp/caddy XDG_CONFIG_HOME=/tmp/caddy
USER 65534:65534
EXPOSE 8443 8080
CMD ["caddy", "run", "--config", "/etc/caddy/Caddyfile", "--adapter", "caddyfile"]
