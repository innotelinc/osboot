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

RUN mkdir -p /app/data \
 && chown -R repair:repair /app

USER repair

EXPOSE 3000

HEALTHCHECK --interval=30s --timeout=5s --start-period=10s --retries=3 \
  CMD wget -q -O /dev/null http://127.0.0.1:3000/healthz || exit 1

CMD ["node", "server.js"]
