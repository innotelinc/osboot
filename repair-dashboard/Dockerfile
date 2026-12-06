# The bootloader is compiled in a first stage so the runtime image stays small
# and /ipxe.efi is served without anyone having to copy a binary around.
FROM debian:13-slim AS bootloader

ARG BOOT_DOMAIN=pxe.innotel.tech
ARG SCHEME=http
ARG IPXE_REF=v2.0.0

RUN apt-get update \
 && apt-get install -y --no-install-recommends ca-certificates curl git build-essential perl openssl \
 && rm -rf /var/lib/apt/lists/*

COPY scripts/build-ipxe.sh /tmp/build-ipxe.sh

RUN BOOT_DOMAIN="$BOOT_DOMAIN" SCHEME="$SCHEME" IPXE_REF="$IPXE_REF" \
    OUT=/tmp/ipxe.efi bash /tmp/build-ipxe.sh

FROM node:22-alpine

WORKDIR /app

ENV NODE_ENV=production \
    PORT=3000 \
    HOST=0.0.0.0 \
    DATA_DIR=/app/data

RUN addgroup -S repair \
 && adduser -S -G repair repair

COPY catalog.js render.js store.js server.js admin.html ./
COPY assets ./assets
COPY --from=bootloader /tmp/ipxe.efi ./assets/ipxe.efi

RUN mkdir -p /app/data \
 && chown -R repair:repair /app

USER repair

EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD wget -q -O /dev/null http://127.0.0.1:3000/healthz || exit 1

CMD ["node", "server.js"]
