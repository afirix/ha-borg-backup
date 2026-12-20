# Pinned base image (Alpine + bashio). Dependabot proposes updates; bump version in config.yaml after merging.
FROM ghcr.io/home-assistant/amd64-base:3.22

ARG BUILD_VERSION=dev

RUN apk add --no-cache \
        borgbackup \
        openssh-client \
        openssh-keygen \
        tar \
        jq \
        curl

COPY run.sh /run.sh
RUN chmod a+x /run.sh

LABEL \
    io.hass.name="Borg Backup (home-ops)" \
    io.hass.version="${BUILD_VERSION}" \
    io.hass.type="addon" \
    io.hass.arch="amd64"

CMD ["/run.sh"]
