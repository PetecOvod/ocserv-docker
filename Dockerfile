# === Stage 1: Build ocserv from source ===
# Base image pinned by tag and multi-arch index digest; bump both together.
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e AS builder

# To update: bump OCSERV_VERSION and put the sha256 of the new tarball into
# OCSERV_SHA256 (check the tarball's .sig against the maintainer's GPG key).
ENV OCSERV_VERSION=1.6.1
ARG OCSERV_SHA256=a4d9952852e6db7b2607af9187d34ce5559a4bf21873826a876a1c71ba6fa2af

RUN apk add --no-cache \
    build-base \
    meson \
    gnutls-dev \
    libev-dev \
    nettle-dev \
    readline-dev \
    libseccomp-dev \
    linux-headers \
    pkgconfig \
    curl

WORKDIR /tmp

# Optional features (PAM, RADIUS, GSSAPI, OTP, GeoIP, ...) are disabled and
# the ones we use are enabled explicitly, so the build does not change with
# whatever -dev packages happen to be installed: sock-diag (adaptive rate
# limiting) fails the build without linux-headers, and talloc/protobuf-c are
# always the bundled copies (the runtime stage ships no shared ones).
# ocserv-fw (restrict-user-to-routes/ports) uses iptables, which the image
# ships; the upstream default is nftables. musl has no glibc backtrace
# (assume-glibc), and the test suite is not built.
# Retries cover dropped connections to the download servers.
RUN curl -fLO --retry 5 --retry-all-errors https://www.infradead.org/ocserv/download/ocserv-${OCSERV_VERSION}.tar.xz && \
    echo "${OCSERV_SHA256}  ocserv-${OCSERV_VERSION}.tar.xz" | sha256sum -c - && \
    tar -xf ocserv-${OCSERV_VERSION}.tar.xz && \
    cd ocserv-${OCSERV_VERSION} && \
    meson setup build \
      --prefix=/usr --sysconfdir=/etc --buildtype=release \
      -Dpam=disabled -Dradius=disabled -Dgssapi=disabled -Dliboath=disabled \
      -Dlibnl=disabled -Dmaxmind=disabled -Dgeoip=disabled -Dlz4=disabled \
      -Dsystemd=disabled -Dutmp=disabled -Dlibwrap=disabled \
      -Dseccomp=enabled -Dsock-diag=enabled -Dlocal-talloc=true -Dlocal-protobuf=true \
      -Dassume-glibc=false -Dtests=false \
      -Dpager= -Dfirewall-script=iptables && \
    meson compile -C build && \
    DESTDIR=/tmp/build-output meson install -C build --no-rebuild

# === Stage 2: Final runtime image ===
FROM alpine:3.25.1@sha256:deacde40308b959536d03736c06b3d40e090189155a25fe244ec5c606cf9dc2e

LABEL maintainer="Yaroslav Minaev <mail@minaev.pro>"

# Runtime deps:
# - gnutls, nettle, libev, libseccomp, readline: shared libraries of ocserv,
#   ocserv-worker, occtl and ocpasswd (checked with ldd)
# - gnutls-utils: certtool (self-signed on first run)
# - iptables(+legacy) & iproute2: NAT rules and route detection
# - gettext-envsubst: envsubst for templating configs (alone, without the
#   rest of gettext and its libxml2)
# - curl/openssl/ca-certificates/tzdata/socat: acme.sh + TLS + logs
# - tini: init (PID 1) that forwards signals to start.sh and reaps orphans
# apk upgrade picks up fixes released after the base image was built.
RUN apk upgrade --no-cache \
 && apk add --no-cache \
    gnutls \
    nettle \
    libev \
    libseccomp \
    readline \
    gnutls-utils \
    iptables \
    iptables-legacy \
    iproute2 \
    gettext-envsubst \
    curl \
    openssl \
    socat \
    ca-certificates \
    tzdata \
    tini \
 && update-ca-certificates

# Install acme.sh from a pinned release (no cron, no profile).
# To update: bump ACME_VERSION and put the sha256 of the new acme.sh into ACME_SHA256.
# acme.sh cannot read the certificate's expiry date with BusyBox date, so it
# would schedule the renewal of a short-lived certificate after its expiry;
# the sed adds a BusyBox call to its parser (drop it when upstream has one).
# get-cert.sh fetches DNS plugins from the same release tag (ACME_VERSION), never from master.
ARG ACME_VERSION=3.1.8
ARG ACME_SHA256=b605e8d65db2002d4c54d1f065d67c3317b7758cf1fe2ebb61bbefc5635d2c7b
ENV ACME_VERSION=${ACME_VERSION}
# hadolint ignore=SC2016
RUN set -eux; \
    ACME_INSTALL=/usr/local/share; \
    ACME_CONFIG=/etc/acme; \
    mkdir -p "$ACME_INSTALL" "$ACME_CONFIG"; \
    curl -fsSLo /tmp/acme.sh --retry 5 --retry-all-errors "https://raw.githubusercontent.com/acmesh-official/acme.sh/${ACME_VERSION}/acme.sh"; \
    echo "${ACME_SHA256}  /tmp/acme.sh" | sha256sum -c -; \
    sed -i 's|^_ssldate2time() {$|&\n  date -u -D "%b %d %T %Y" -d "$1" +%s 2>/dev/null \&\& return|' /tmp/acme.sh; \
    grep -q '^  date -u -D "%b %d %T %Y" -d "$1" +%s 2>/dev/null && return$' /tmp/acme.sh; \
    chmod +x /tmp/acme.sh; \
    cd /tmp; \
    ./acme.sh --install --home "$ACME_INSTALL" --config-home "$ACME_CONFIG" --nocron --noprofile; \
    ln -sf "$ACME_INSTALL/acme.sh" /usr/local/bin/acme.sh;
    
# Create runtime directories (workers run as nobody, see run-as-user)
RUN mkdir -p /etc/ocserv/cert /etc/ocserv/auth

# Copy ocserv from builder
COPY --from=builder /tmp/build-output /

# Copy project files
COPY templates /etc/ocserv/templates
COPY scripts /scripts
RUN chmod +x /scripts/start.sh /scripts/ocs /scripts/healthcheck.sh \
 && ln -sf /scripts/ocs /usr/local/bin/ocs

# Healthy while ocserv's main process answers occtl.
HEALTHCHECK --interval=30s --timeout=10s --start-period=60s --retries=3 \
  CMD ["/scripts/healthcheck.sh"]

# -s: also reaps orphans under another init (docker run --init).
ENTRYPOINT ["/sbin/tini", "-s", "--"]
CMD ["sh", "/scripts/start.sh"]
