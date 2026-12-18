FROM astral/uv:python3.12-trixie-slim@sha256:fd279291e8bc9a27f105c097ecb4827625ef874b142a214bad13304dbeaaab91 AS python-builder

WORKDIR /app

# Default: CPU (no extra). GPU build: pass --build-arg TORCH_EXTRA=gpu
ARG TORCH_EXTRA=""
ENV UV_COMPILE_BYTECODE=false
ENV UV_PROJECT_ENVIRONMENT=/app/venv

# Install Python dependencies for RAG service in a virtual environment
COPY pyproject.toml uv.lock ./
RUN if [ -n "$TORCH_EXTRA" ]; then \
  uv sync --frozen --no-dev --extra "$TORCH_EXTRA"; \
  else \
  uv sync --frozen --no-dev; \
  fi && \
  find /app/venv -type d -name 'tests' -exec rm -rf {} + && \
  find /app/venv -type d -name 'test' -exec rm -rf {} +

FROM node:22.24.0-trixie-slim@sha256:8aab0e10f343ab58893adc2250a47ec2bd1d3bf0d255e2d971a3045abbaea4e1 AS node-builder

WORKDIR /app

# Install PM2 process manager globally
ARG PM2_VERSION="7.0.3"
RUN npm install -g "pm2@${PM2_VERSION}"

# Copy package files for dependency installation
COPY package*.json ./

# Install node dependencies with clean install
RUN npm ci --omit=dev && npm cache clean --force

FROM node:22.24.0-trixie-slim@sha256:8aab0e10f343ab58893adc2250a47ec2bd1d3bf0d255e2d971a3045abbaea4e1

WORKDIR /app

# Install system dependencies and clean up in single layer
RUN apt-get update && \
  apt-get install -y --no-install-recommends \
  curl \
  gosu \
  && apt-get clean \
  && rm -rf /var/lib/apt/lists/*

# Copy Python virtual environment from builder
COPY --chown=node:node --from=python-builder /app/venv /app/venv
COPY --from=python-builder /usr/local/bin /usr/local/bin
COPY --from=python-builder /usr/local/include/python3.12 /usr/local/include/python3.12
COPY --from=python-builder /usr/local/lib /usr/local/lib

# Copy Node.js dependencies from builder
COPY --chown=node:node --from=node-builder /app/node_modules ./node_modules
COPY --from=node-builder /usr/local/lib/node_modules /usr/local/lib/node_modules
COPY --from=node-builder /usr/local/bin /usr/local/bin

# Copy application source code
COPY --chown=node:node . .
COPY docker/paperless-ai-entrypoint.sh /usr/local/bin/paperless-ai-entrypoint

# Prepare writable runtime paths. The entrypoint fixes ownership on mounted data.
RUN chmod 0755 start-services.sh /usr/local/bin/paperless-ai-entrypoint && \
  install -d -o node -g node \
  /app/data \
  /app/logs \
  /app/public/images \
  /app/OPENAPI

# Configure persistent data volume
VOLUME ["/app/data"]

# Configure application port - aber der tatsächliche Port wird durch PAPERLESS_AI_PORT bestimmt
EXPOSE ${PAPERLESS_AI_PORT:-3000}

# Add health check with dynamic port. RAG model downloads may take time on an empty cache.
HEALTHCHECK --interval=30s --timeout=30s --start-period=2m --retries=3 \
  CMD curl -f http://localhost:${PAPERLESS_AI_PORT:-3000}/health || exit 1

# Set production environment
ENV NODE_ENV=production \
  HF_HUB_DISABLE_XET=1

# Start as root only long enough to prepare the mounted volume, then drop to PUID/PGID.
ENTRYPOINT ["/usr/local/bin/paperless-ai-entrypoint"]

# Start both Node.js and Python services using our script
CMD ["/app/start-services.sh"]
