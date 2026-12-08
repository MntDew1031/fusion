FROM node:22-alpine AS deps
WORKDIR /app
RUN apk add --no-cache build-base linux-headers python3
COPY package.json package-lock.json ./
RUN npm ci --foreground-scripts

FROM node:22-alpine AS builder
WORKDIR /app
ENV NEXT_TELEMETRY_DISABLED=1
COPY --from=deps /app/node_modules ./node_modules
COPY . .
RUN npm run build

FROM node:22-alpine AS patched-npm-deps
WORKDIR /patch
RUN npm install --ignore-scripts "brace-expansion@5.0.9" "ip-address@10.3.1" "tar@7.5.21" "undici@6.29.1"

FROM node:22-alpine AS runner
WORKDIR /app
ARG VERSION=dev
ARG SOURCE_COMMIT=unknown
ARG NPM_VERSION=12.0.2
ENV NODE_ENV=production
ENV NEXT_TELEMETRY_DISABLED=1
ENV HOSTNAME=0.0.0.0
ENV PORT=3000
ENV SSL_CERT_FILE=/etc/ssl/certs/ca-certificates.crt
ENV CODEX_CA_CERTIFICATE=/etc/ssl/certs/ca-certificates.crt
ENV MASTRA_DB_URL=file:/data/mastra.db
ENV FUSION_RELEASE_VERSION=${VERSION}
ENV FUSION_SOURCE_COMMIT=${SOURCE_COMMIT}

LABEL org.opencontainers.image.title="Fusion AI Workspace" \
  org.opencontainers.image.description="Remote-capable Monaco and Mastra AI coding workspace" \
  org.opencontainers.image.version="${VERSION}" \
  org.opencontainers.image.revision="${SOURCE_COMMIT}"

RUN apk upgrade --no-cache \
  && apk add --no-cache bash ca-certificates curl git libgcc libstdc++ ripgrep \
  && npm install --global "npm@${NPM_VERSION}"

COPY --from=patched-npm-deps /patch/node_modules/brace-expansion /usr/local/lib/node_modules/npm/node_modules/brace-expansion
COPY --from=patched-npm-deps /patch/node_modules/ip-address /usr/local/lib/node_modules/npm/node_modules/ip-address
COPY --from=patched-npm-deps /patch/node_modules/tar /usr/local/lib/node_modules/npm/node_modules/tar
COPY --from=patched-npm-deps /patch/node_modules/undici /usr/local/lib/node_modules/npm/node_modules/undici

RUN npm cache clean --force \
  && addgroup --system --gid 1001 nodejs \
  && adduser --system --uid 1001 --ingroup nodejs nextjs \
  && mkdir -p /data/subscriptions /data/memory-vaults /workspace \
  && chown -R nextjs:nodejs /data /workspace

COPY --from=builder --chown=nextjs:nodejs /app/public ./public
COPY --from=builder --chown=nextjs:nodejs /app/.next/standalone ./
COPY --from=builder --chown=nextjs:nodejs /app/.next/static ./.next/static
COPY --from=builder --chown=nextjs:nodejs /app/dist/terminal-broker.cjs ./terminal-broker.cjs
COPY --from=builder --chown=nextjs:nodejs /app/dist/browser-broker.cjs ./browser-broker.cjs
COPY --from=builder --chown=nextjs:nodejs /app/scripts/preview-worker.mjs ./preview-worker.mjs
COPY --from=builder --chown=nextjs:nodejs /app/scripts/rewrap-encrypted.mjs ./scripts/rewrap-encrypted.mjs
COPY --from=builder --chown=nextjs:nodejs /app/dist/rewrap-keyring.cjs ./dist/rewrap-keyring.cjs
COPY --from=deps --chown=nextjs:nodejs /app/node_modules/node-pty ./node_modules/node-pty
COPY --from=deps --chown=nextjs:nodejs /app/node_modules/node-addon-api ./node_modules/node-addon-api
COPY --from=deps --chown=nextjs:nodejs /app/node_modules/ssh2 ./node_modules/ssh2
COPY --from=deps --chown=nextjs:nodejs /app/node_modules/asn1 ./node_modules/asn1
COPY --from=deps --chown=nextjs:nodejs /app/node_modules/bcrypt-pbkdf ./node_modules/bcrypt-pbkdf
COPY --from=deps --chown=nextjs:nodejs /app/node_modules/safer-buffer ./node_modules/safer-buffer
COPY --from=deps --chown=nextjs:nodejs /app/node_modules/tweetnacl ./node_modules/tweetnacl

RUN printf '%s\n' '#!/bin/sh' 'set -eu' 'node terminal-broker.cjs &' 'broker_pid=$!' 'node server.js &' 'web_pid=$!' 'trap '\''kill "$broker_pid" "$web_pid" 2>/dev/null || true; wait "$broker_pid" "$web_pid" 2>/dev/null || true'\'' TERM INT' 'while kill -0 "$broker_pid" 2>/dev/null && kill -0 "$web_pid" 2>/dev/null; do sleep 1; done' 'kill "$broker_pid" "$web_pid" 2>/dev/null || true' 'wait "$broker_pid" "$web_pid" 2>/dev/null || true' 'exit 1' > /app/start-fusion.sh \
  && chmod 0755 /app/start-fusion.sh \
  && chown nextjs:nodejs /app/start-fusion.sh

USER nextjs
EXPOSE 3000 3001
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD wget -qO- http://127.0.0.1:3000/icon.svg >/dev/null && wget -qO- http://127.0.0.1:3001/healthz >/dev/null || exit 1
CMD ["/app/start-fusion.sh"]
