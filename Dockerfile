# ---------- builder ----------
# Chainguard/Wolfi glibc base. We use :latest deliberately: Chainguard rolling-
# patches these images and the free tier garbage-collects pinned digests (a
# digest pin would break future pulls). Language runtimes are pinned (nodejs-24,
# python-3.13) for stability; rebuild picks up upstream CVE patches automatically.
#
# INSTALL_RAG (default "true" = upstream behaviour): build with --build-arg INSTALL_RAG=false to leave out the
# Python venv (torch, chromadb, ...) and the Python runtime. The image then cannot run the RAG service:
# RAG_SERVICE_ENABLED defaults to "false" and start-services.sh refuses RAG_SERVICE_ENABLED=true without a venv.
ARG INSTALL_RAG=true

FROM cgr.dev/chainguard/wolfi-base:latest AS builder
ARG INSTALL_RAG
WORKDIR /app

# Build toolchain (this stage is discarded; none of it ships in runtime). Python stays here even with
# INSTALL_RAG=false: node-gyp needs it if better-sqlite3 has to compile.
RUN apk add --no-cache nodejs-24 npm python-3.13 python-3.13-dev py3.13-pip build-base bash

# Python deps in a venv; upgrade pip+setuptools first (patches setuptools CVEs)
COPY requirements.txt ./
ENV PATH="/app/venv/bin:$PATH"
RUN if [ "$INSTALL_RAG" = "true" ]; then \
      python3 -m venv /app/venv && \
      pip install --no-cache-dir --upgrade pip setuptools && \
      pip install --no-cache-dir -r requirements.txt; \
    else echo "INSTALL_RAG=$INSTALL_RAG: skipping Python venv"; fi

# Node deps (compiles better-sqlite3 native module)
COPY package*.json ./
RUN npm ci --omit=dev && npm cache clean --force

# App source
COPY . .
RUN chmod +x start-services.sh

# ---------- runtime ----------
FROM cgr.dev/chainguard/wolfi-base:latest AS runtime
ARG INSTALL_RAG
WORKDIR /app

# Runtime only: node + python + torch shared libs + tini + bash. NO npm / build
# tools -> keeps npm-core CVEs (tar/brace-expansion/ip-address/undici) out.
# (python-3.13 + libgomp only when INSTALL_RAG=true.)
RUN PKGS="nodejs-24 libstdc++ libgcc bash tini shadow"; \
    if [ "$INSTALL_RAG" = "true" ]; then PKGS="$PKGS python-3.13 libgomp"; fi; \
    apk add --no-cache $PKGS && \
    useradd -u 1000 -m -d /home/appuser appuser

COPY --from=builder --chown=1000:1000 /app /app
RUN mkdir -p /app/data && chown -R appuser:appuser /app

ENV PATH="/app/venv/bin:$PATH" \
    HOME=/home/appuser \
    NODE_ENV=production \
    RAG_SERVICE_URL="http://localhost:8000" \
    RAG_SERVICE_ENABLED="${INSTALL_RAG}"

USER appuser
EXPOSE ${PAPERLESS_AI_PORT:-3000}

HEALTHCHECK --interval=30s --timeout=30s --start-period=10s --retries=3 \
    CMD node -e "require(\"http\").get(\"http://localhost:\"+(process.env.PAPERLESS_AI_PORT||3000)+\"/health\",r=>process.exit(r.statusCode===200?0:1)).on(\"error\",()=>process.exit(1))"

# tini as PID 1 (signal forwarding + zombie reaping); crash recovery via docker restart policy
ENTRYPOINT ["/usr/bin/tini", "--"]
CMD ["./start-services.sh"]
