FROM node:22.23.2-bookworm-slim@sha256:d649c27dae7ba0137b3cef5dd75baa422c08dc3d9e3fc0c23dfb172dc3cc6436 AS patched-node

FROM mcr.microsoft.com/playwright/mcp:v0.0.78@sha256:3d871c22ea2d4cca0966e2cfb1860e1cb03eb7353725a3d6cffd133296fb04eb

USER root

# The upstream MCP image is immutable but its Bookworm snapshot and bundled
# package-manager toolchain age independently of Playwright MCP. Refresh the
# runtime libraries, replace Node with the current patched 22.x binary, and
# remove npm/corepack: Fusion starts /app/cli.js directly and never installs
# packages in the browser worker.
RUN apt-get update \
  && DEBIAN_FRONTEND=noninteractive apt-get upgrade --with-new-pkgs -y \
  && apt-get clean \
  && rm -rf /var/lib/apt/lists/*
COPY --from=patched-node /usr/local/bin/node /usr/local/bin/node
RUN rm -rf /usr/local/lib/node_modules/npm \
  /usr/local/lib/node_modules/corepack \
  /usr/local/bin/npm \
  /usr/local/bin/npx \
  /usr/local/bin/corepack \
  /usr/local/bin/yarn \
  /usr/local/bin/yarnpkg \
  /root/.npm

WORKDIR /opt/fusion
COPY --chown=1001:1001 dist/browser-broker.cjs /opt/fusion/browser-broker.cjs
COPY --chown=1001:1001 dist/browser-proxy.cjs /opt/fusion/browser-proxy.cjs
COPY --chown=1001:1001 browser-broker/chromium-network.mjs /opt/fusion/chromium-network.mjs
COPY --chown=1001:1001 browser-broker/start-shared-runtime.mjs /opt/fusion/start-shared-runtime.mjs

USER 1001:1001
EXPOSE 8932
ENTRYPOINT []
CMD ["node", "/opt/fusion/start-shared-runtime.mjs"]
