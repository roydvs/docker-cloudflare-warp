FROM cloudflare/mesh:latest

RUN apk add --no-cache bash curl socat \
  && command -v bash curl socat warp-cli warp-svc >/dev/null

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]