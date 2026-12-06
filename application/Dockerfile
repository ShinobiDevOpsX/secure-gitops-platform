# syntax=docker/dockerfile:1.7
#
# SecureGitOps API image.
#  * Base image pinned by digest (tag kept for readability). Written out in
#    both FROM lines so Dependabot can bump tag and digest together.
#  * Dependencies installed with --require-hashes: a tampered or substituted
#    wheel fails the build.
#  * Build tooling stays in the builder stage; the runtime image has no pip,
#    no compiler and no shell history of the build.
#  * Runs as an unprivileged numeric UID so Kubernetes can enforce
#    runAsNonRoot without guessing, and works with a read-only root filesystem.

# ---------------------------------------------------------------- builder ----
FROM python:3.15-slim-trixie@sha256:08a4c22c92b79ec821a7ad49768480039ee5b7accac3955228e75366e30abc8e AS builder
ENV PIP_NO_CACHE_DIR=1 PIP_DISABLE_PIP_VERSION_CHECK=1 PYTHONDONTWRITEBYTECODE=1
WORKDIR /build
RUN python -m venv /opt/venv
COPY requirements.txt .
# Optional: builds behind a TLS-intercepting corporate proxy can supply its CA
# with `--secret id=ca_bundle,src=/path/ca.crt`. It is mounted only for this
# step and never stored in an image layer. Without the secret this is a no-op.
RUN --mount=type=secret,id=ca_bundle,required=false \
    if [ -s /run/secrets/ca_bundle ]; then export PIP_CERT=/run/secrets/ca_bundle; fi; \
    /opt/venv/bin/pip install --require-hashes --no-deps -r requirements.txt \
 && /opt/venv/bin/pip uninstall -y pip

# ---------------------------------------------------------------- runtime ----
FROM python:3.15-slim-trixie@sha256:08a4c22c92b79ec821a7ad49768480039ee5b7accac3955228e75366e30abc8e AS runtime

ARG VERSION=0.0.0-dev
ARG GIT_SHA=unknown
ARG BUILD_DATE=unknown

LABEL org.opencontainers.image.title="securegitops-api" \
      org.opencontainers.image.description="Reference workload for the SecureGitOps Platform" \
      org.opencontainers.image.source="https://github.com/ShinobiDevOpsX/secure-gitops-platform" \
      org.opencontainers.image.licenses="Apache-2.0" \
      org.opencontainers.image.version="${VERSION}" \
      org.opencontainers.image.revision="${GIT_SHA}" \
      org.opencontainers.image.created="${BUILD_DATE}"

ENV PATH="/opt/venv/bin:${PATH}" \
    PYTHONDONTWRITEBYTECODE=1 \
    PYTHONUNBUFFERED=1 \
    APP_VERSION="${VERSION}" \
    APP_GIT_SHA="${GIT_SHA}"

# Apply pending Debian security updates (the base image can lag behind
# published fixes; Trivy blocks the build on fixable HIGH/CRITICAL CVEs),
# fetch packages over HTTPS, then remove pip: nothing installs at runtime.
RUN --mount=type=secret,id=ca_bundle,required=false \
    set -eu; \
    sed -i 's|http://deb.debian.org|https://deb.debian.org|g' /etc/apt/sources.list.d/debian.sources; \
    ca=""; if [ -s /run/secrets/ca_bundle ]; then ca="-o Acquire::https::CAInfo=/run/secrets/ca_bundle"; fi; \
    apt-get $ca update; \
    DEBIAN_FRONTEND=noninteractive apt-get $ca upgrade -y --no-install-recommends; \
    apt-get clean; rm -rf /var/lib/apt/lists/*; \
    python -m pip uninstall -y pip; \
    groupadd --system --gid 10001 app \
 && useradd --system --uid 10001 --gid app --no-create-home --shell /usr/sbin/nologin app

COPY --from=builder /opt/venv /opt/venv
WORKDIR /srv
COPY --chown=root:root app ./app

USER 10001:10001
EXPOSE 8000

HEALTHCHECK --interval=30s --timeout=3s --start-period=10s --retries=3 \
  CMD ["python", "-c", "import urllib.request,sys; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:8000/health/live', timeout=2).status == 200 else 1)"]

ENTRYPOINT ["uvicorn", "app.main:create_app", "--factory", "--host", "0.0.0.0", "--port", "8000", "--no-server-header", "--timeout-graceful-shutdown", "20"]
