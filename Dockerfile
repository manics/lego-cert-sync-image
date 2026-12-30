FROM docker.io/goacme/lego:v5.10.3 AS lego

FROM gcr.io/google.com/cloudsdktool/google-cloud-cli:596.0.2-alpine

# hadolint ignore=DL3018  # ignore pinning
RUN apk add --no-cache \
      bind-tools \
      ca-certificates \
      jq \
      openssl \
    && adduser -D -u 10001 certsync

COPY --from=lego /lego /usr/local/bin/lego
COPY sync-cert.sh /usr/local/bin/sync-cert.sh
RUN chmod 0755 /usr/local/bin/lego /usr/local/bin/sync-cert.sh

USER 10001
WORKDIR /tmp

ENTRYPOINT ["/usr/local/bin/sync-cert.sh"]
