# Caddy with the Gandi LiveDNS provider, for ACME DNS-01 challenges.
# Multi-arch: builds natively for linux/arm64 (Orange Pi) and linux/amd64.
ARG CADDY_VERSION=2.11.9

FROM caddy:${CADDY_VERSION}-builder AS builder
ARG GANDI_MODULE_VERSION=v1.2.1
RUN xcaddy build \
    --with github.com/caddy-dns/gandi@${GANDI_MODULE_VERSION}

FROM caddy:${CADDY_VERSION}
COPY --from=builder /usr/bin/caddy /usr/bin/caddy
