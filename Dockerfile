# syntax=docker/dockerfile:1.7

# automaint: nightly backup -> build -> update -> scan orchestrator.
# Base images default to Docker Hardened Images (dhi.io). Community
# contributors without dhi.io credentials can override them, e.g.:
#   docker build --build-arg ALPINE_RUNTIME=alpine:3.23 \
#     --build-arg ALPINE_BUILD=alpine:3.23 .
ARG ALPINE_RUNTIME=dhi.io/alpine-base:3.23
ARG ALPINE_BUILD=dhi.io/alpine-base:3.23-dev
ARG DOCKER_CLI_IMAGE=docker:cli

FROM ${ALPINE_RUNTIME} AS runtime

# --- Build stage ----------------------------------------------------------
FROM ${ALPINE_BUILD} AS build
USER root

ARG PACKAGES="bash coreutils findutils grep sed gawk rsync ncurses curl python3 tzdata docker-cli docker-cli-buildx"

COPY --from=runtime /lib/apk/db/installed /runtime-installed

# Retry apk add on transient HTTP 5xx from the package CDN.
RUN for try in 1 2 3; do \
        rm -rf /r && apk add --no-cache --root /r --initdb --keys-dir /etc/apk/keys \
            --repositories-file /etc/apk/repositories --no-scripts ${PACKAGES} && break; \
        [ "$try" -lt 3 ] && sleep 5 || exit 1; \
    done \
 && sed -n 's/^P://p' /runtime-installed | sort > /have \
 && awk 'NR==FNR { have[$0]; next } \
         FNR==1  { RS = ""; ORS = "\n\n" } \
         { match($0, /(^|\n)P:[^\n]*/); p = substr($0, RSTART, RLENGTH); \
           sub(/^\n?P:/, "", p); if (!(p in have)) print }' \
        /have /r/lib/apk/db/installed > /extra-installed \
 && awk '/^F:/ { d = substr($0, 3) } /^R:/ { print d "/" substr($0, 3) }' \
        /extra-installed > /files \
 && mkdir -p /out/lib/apk/db \
 && tar -C /r -cf - -T /files | tar -C /out -xf - \
 && cat /runtime-installed /extra-installed > /out/lib/apk/db/installed

# Compose plugin from docker:cli so its Go module version is visible to grype.
FROM ${DOCKER_CLI_IMAGE} AS docker-cli

# --- Runtime stage --------------------------------------------------------
FROM ${ALPINE_RUNTIME}

COPY --from=build /out/ /
COPY --from=docker-cli /usr/local/libexec/docker/cli-plugins/docker-compose /usr/libexec/docker/cli-plugins/docker-compose
COPY cc.sh /usr/local/lib/automaint/cc.sh
COPY automaint /usr/local/bin/automaint
# Refuses docker push on PUSH=0 nodes.
COPY docker-push-guard /usr/local/bin/docker

LABEL org.opencontainers.image.title="automaint" \
      org.opencontainers.image.description="Nightly backup, rebuild, update, and vulnerability scan orchestrator for Docker Compose stacks" \
      org.opencontainers.image.source="https://github.com/morellonet/automaint" \
      org.opencontainers.image.licenses="MIT"

ENTRYPOINT ["/usr/local/bin/automaint"]
CMD ["schedule"]
