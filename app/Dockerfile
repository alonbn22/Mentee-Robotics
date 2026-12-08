# syntax=docker/dockerfile:1

# Distroless: no shell, no package manager, no coreutils - only the Python 3.13
# runtime. Almost nothing to exploit and almost nothing for a CVE scanner to find.
# Pinned by digest so a build is reproducible and the base cannot change under us;
# Dependabot bumps the digest (as a `fix:` commit, so it ships as a patch release).
FROM gcr.io/distroless/python3-debian13:nonroot@sha256:a776eb5b6be753e3b29c1c45ddb7c4f1c1f813c35089f9598686d2b3b2e984ec

ARG APP_VERSION=0.0.0-dev
ARG GIT_SHA=unknown

# The version is baked in at build time: the running image can always say what it is.
# No .pyc writes, so the container works with a read-only root filesystem.
ENV APP_VERSION=${APP_VERSION} \
    PYTHONUNBUFFERED=1 \
    PYTHONDONTWRITEBYTECODE=1

LABEL org.opencontainers.image.title="hello-world" \
      org.opencontainers.image.version="${APP_VERSION}" \
      org.opencontainers.image.revision="${GIT_SHA}" \
      org.opencontainers.image.source="https://github.com/alonbn22/Mentee-Robotics"

WORKDIR /app

# One file, no dependencies. Owned by root and read-only, so the runtime user
# cannot modify the code it runs.
COPY --chown=0:0 --chmod=0444 hello_world.py .

# Non-root, numeric so Kubernetes runAsNonRoot can verify it.
USER 65532:65532

EXPOSE 8080

# No shell in the image, so the probe is Python too (exec form). Kubernetes
# ignores HEALTHCHECK and uses its own probes; this covers plain `docker run`.
HEALTHCHECK --interval=30s --timeout=3s --start-period=5s --retries=3 \
  CMD ["/usr/bin/python3", "-c", "import os, urllib.request; urllib.request.urlopen('http://127.0.0.1:%s/healthz' % os.environ.get('PORT', '8080'), timeout=2)"]

# Exec form: Python is PID 1 and receives SIGTERM directly for graceful shutdown.
ENTRYPOINT ["/usr/bin/python3", "hello_world.py"]
