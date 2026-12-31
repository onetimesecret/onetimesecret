#
# ONETIME SECRET - LITE IMAGE
#
# The Onetime Secret application and a Valkey server in one container,
# supervised by s6-overlay.
#
# With the bundled Valkey it is ephemeral by design: all data is lost when the
# container stops. This is a security feature, not a bug.
#
# With your own REDIS_URL or VALKEY_URL the bundled Valkey stays off, and the
# web server and the scheduler use your datastore. With JOBS_ENABLED=true the
# container also runs the job worker.
#
# For more detailed documentation, see docker/variants/README.md. The services
# are defined in docker/s6/.
#
# BUILDING (via Bake — resolves the main image dependency automatically):
#
#     $ docker buildx bake -f docker/bake.hcl lite
#
# RUNNING:
#
#     $ docker run --rm -p 7143:3000 --name onetimesecret-lite onetimesecret-lite
#
# The application will be available at http://localhost:7143.
#

# The "main" context is provided by docker/bake.hcl via:
#   contexts = { main = "target:main" }
FROM main
ARG VERSION=0.0.0

LABEL Name=onetimesecret-lite Version=$VERSION
LABEL maintainer="Onetime Secret <docker-maint@onetimesecret.com>"
LABEL org.opencontainers.image.description="Onetime Secret (Lite) is a web application for sharing sensitive information via one-time use links. This image contains both the Onetime Secret application and Valkey, making it a self-contained solution for quick deployment and testing. Data in the bundled Valkey is lost when the container stops."

# The main image sets USER appuser — switch to root for package installation
USER root

# s6-overlay runs as PID 1, so the tarballs are verified against digests kept
# here, not against checksum files from the same download server. Update the
# version and all three digests together; they are the .sha256 files published
# with the release.
# curl discards a partial download before it retries.
ARG S6_OVERLAY_VERSION=3.2.0.2
ARG S6_OVERLAY_SHA256_NOARCH=6dbcde158a3e78b9bb141d7bcb5ccb421e563523babbe2c64470e76f4fd02dae
ARG S6_OVERLAY_SHA256_AMD64=59289456ab1761e277bd456a95e737c06b03ede99158beb24f12b165a904f478
ARG S6_OVERLAY_SHA256_ARM64=8b22a2eaca4bf0b27a43d36e65c89d2701738f628d1abd0cea5569619f66f785
RUN set -eux && \
    ARCH=$(dpkg --print-architecture) && \
    case "$ARCH" in \
        amd64) S6_ARCH=x86_64 S6_SHA256="${S6_OVERLAY_SHA256_AMD64}" ;; \
        arm64) S6_ARCH=aarch64 S6_SHA256="${S6_OVERLAY_SHA256_ARM64}" ;; \
        *) echo "Unsupported architecture for s6-overlay: ${ARCH}" >&2; exit 1 ;; \
    esac && \
    apt-get update && \
    apt-get install -y --no-install-recommends valkey-server valkey-tools xz-utils && \
    cd /tmp && \
    S6_BASE_URL="https://github.com/just-containers/s6-overlay/releases/download/v${S6_OVERLAY_VERSION}" && \
    curl -fsSL --retry 5 --retry-all-errors "${S6_BASE_URL}/s6-overlay-noarch.tar.xz" -o s6-noarch.tar.xz && \
    curl -fsSL --retry 5 --retry-all-errors "${S6_BASE_URL}/s6-overlay-${S6_ARCH}.tar.xz" -o s6-arch.tar.xz && \
    echo "${S6_OVERLAY_SHA256_NOARCH}  s6-noarch.tar.xz" | sha256sum -c - && \
    echo "${S6_SHA256}  s6-arch.tar.xz" | sha256sum -c - && \
    tar -C / -Jxpf s6-noarch.tar.xz && \
    tar -C / -Jxpf s6-arch.tar.xz && \
    rm -f s6-noarch.tar.xz s6-arch.tar.xz && \
    apt-get purge -y --auto-remove xz-utils && \
    rm -rf /var/lib/apt/lists/*

COPY docker/s6/services /etc/s6-overlay/s6-rc.d
COPY docker/s6/scripts /etc/s6-overlay/scripts

# s6 keeps its state in /run. Owned by the container's user, it needs no
# privilege at startup, so the image also runs with no-new-privileges.
RUN chown appuser:appuser /run

ENV HOST=127.0.0.1:3000 \
    PORT=3000 \
    STDOUT_SYNC=true \
    SSL=false \
    RACK_ENV=production
# The bundled Valkey. Any other value here or in VALKEY_URL turns it off.
ENV REDIS_URL=redis://localhost:6379/0
# With the bundled Valkey, docker/s6/scripts/init replaces this with a new
# SECRET at every start. This placeholder ensures the variable exists if that script is
# bypassed, but it must never be used as an actual secret. The value
# "CHANGEME" is specifically handled by OT::Config.raise_concerns to trigger
# a fast fail.
ENV SECRET=CHANGEME

# 2: stop the container when a startup step fails, instead of leaving it
# running with no services. 0: no time limit on startup as a whole.
ENV S6_BEHAVIOUR_IF_STAGE2_FAILS=2 \
    S6_CMD_WAIT_FOR_SERVICES_MAXTIME=0

# For `docker exec <container> with-contenv bin/ots ...`, which gives the
# command the settings made at startup, SECRET among them.
ENV PATH=$PATH:/command

EXPOSE 3000

USER appuser

# To run only the web server, without s6 and against your own datastore:
#   --entrypoint bin/entrypoint.sh
ENTRYPOINT ["/init"]
CMD []
