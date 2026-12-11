# One Bombadil instance driving the Zulip desktop app (Electron) instead of
# Chromium.
#
# The Bombadil image is a Nix layered image with no package manager, and an
# Electron app needs GTK, NSS, an X server and friends, so this goes the other
# way round from docker/bombadil/Dockerfile: a Debian base with Zulip desktop
# installed from its release package, and the Bombadil binary carried over from
# the same BOMBADIL_IMAGE the Chromium client is built from, so the two clients
# always run the same Bombadil.
#
# linux/amd64 only: Zulip publishes no arm64 Linux build of the desktop app,
# and the published Bombadil image is amd64 too. compose.yaml pins the platform
# for this service, so on an arm64 host it runs under emulation.
#
# Classic-builder compatible, like the other Dockerfiles here (no RUN --mount,
# no heredocs, no COPY --link).
ARG BOMBADIL_IMAGE=antithesishq/bombadil:0.7.2
FROM ${BOMBADIL_IMAGE} AS bombadil

# ---------------------------------------------------------------------------
# Bombadil and only the Nix store paths it references. See nix-closure.sh.
# ---------------------------------------------------------------------------
FROM debian:bookworm-slim AS bombadil-closure
COPY --from=bombadil /nix/store /nix/store
COPY docker/zulip-desktop/nix-closure.sh /nix-closure.sh
RUN sh /nix-closure.sh /nix/store /closure

# ---------------------------------------------------------------------------
FROM debian:bookworm-slim

# Pinned by version *and* checksum: the package is fetched from GitHub at build
# time, and the Antithesis phase wants the same bytes on every build. To move
# to a new release, change both (the checksum is `sha256sum` of the .deb).
ARG ZULIP_DESKTOP_VERSION=5.14.3
ARG ZULIP_DESKTOP_SHA256=dd479af721ee38936695a7b09c19d9a37612ce97bf644df05d383b029d9d5a98

# - xvfb: Electron has no headless mode, so it gets a virtual display.
# - libgbm1 / libasound2: needed by Electron but not declared by the package.
# - python3-websockets: for cdp-proxy.py.
# - x11vnc, novnc, websockify: only used when DESKTOP_VIEW_PORT is set, to
#   let a person watch the display in a browser (compose.watch.yaml).
# - fonts: only so the screenshots in the trace are legible.
RUN set -eu; \
    apt-get update; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
        ca-certificates curl \
        xvfb \
        libgbm1 libasound2 \
        python3 python3-websockets \
        x11vnc novnc websockify \
        fonts-liberation fonts-dejavu-core; \
    curl -fsSL -o /tmp/zulip-desktop.deb \
        "https://github.com/zulip/zulip-desktop/releases/download/v${ZULIP_DESKTOP_VERSION}/Zulip-${ZULIP_DESKTOP_VERSION}-amd64.deb"; \
    echo "${ZULIP_DESKTOP_SHA256}  /tmp/zulip-desktop.deb" | sha256sum -c -; \
    DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends /tmp/zulip-desktop.deb; \
    rm -f /tmp/zulip-desktop.deb; \
    # The package registers Zulip's APT repository so the app can be upgraded
    # in place. This image is pinned; nothing here should reach for it.
    rm -f /etc/apt/sources.list.d/zulip-desktop.sources; \
    rm -rf /var/lib/apt/lists/*; \
    test -x /opt/Zulip/zulip

COPY --from=bombadil-closure /closure/nix /nix
COPY --from=bombadil-closure /closure/usr/local/bin/bombadil /usr/local/bin/bombadil

COPY spec/ /spec/
# The launcher is shared with the Chromium client; CLIENT below selects the
# desktop branch of it.
COPY docker/bombadil/run.sh /run.sh
COPY docker/zulip-desktop/cdp-proxy.py /cdp-proxy.py

# compose runs this container under the host's uid so the trace lands with sane
# ownership, and that uid owns nothing in the image. Two places must be
# writable by whoever we turn out to be:
# - /tmp/.X11-unix, where Xvfb creates its socket;
# - /etc/zulip-desktop-config, where run.sh writes the enterprise configuration
#   that tells Zulip desktop which organisation to open (the origin is only
#   known at run time).
RUN set -eu; \
    chmod -R a+rX /spec; \
    chmod 755 /run.sh /cdp-proxy.py; \
    mkdir -p /tmp/.X11-unix /etc/zulip-desktop-config; \
    chmod 1777 /tmp/.X11-unix /etc/zulip-desktop-config; \
    bombadil --version

# Same reason as in docker/bombadil/Dockerfile: Bombadil's HTTP client loads
# the system CA store even for the plain-http request to the debugging port.
ENV SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt

ENV CLIENT=desktop
# Not writable by an arbitrary uid; run.sh falls back to a temporary directory,
# which is also what gives every run a fresh Zulip desktop profile.
ENV HOME=/nonexistent

USER 1000:1000

ENTRYPOINT ["/bin/bash", "/run.sh"]
