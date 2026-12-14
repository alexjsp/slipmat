# syntax=docker/dockerfile:1

FROM node:24-bookworm-slim AS base
ENV PNPM_HOME=/pnpm
ENV PATH=$PNPM_HOME:$PATH
RUN corepack enable
WORKDIR /app

# ---- dependencies -----------------------------------------------------------
# better-sqlite3 and argon2 are native modules, so the build stage needs a
# toolchain. The runtime stage gets only the compiled output.
FROM base AS deps
RUN apt-get update \
  && apt-get install -y --no-install-recommends python3 make g++ \
  && rm -rf /var/lib/apt/lists/*
COPY pnpm-workspace.yaml pnpm-lock.yaml package.json ./
COPY packages/shared/package.json packages/shared/
COPY packages/server/package.json packages/server/
COPY packages/web/package.json packages/web/
RUN --mount=type=cache,id=pnpm,target=/pnpm/store pnpm install --frozen-lockfile

# ---- build ------------------------------------------------------------------
FROM deps AS build
COPY tsconfig.base.json ./
COPY packages ./packages
RUN pnpm --filter @slipmat/shared build \
  && pnpm --filter @slipmat/server build \
  && pnpm --filter @slipmat/web build

# Prune to production dependencies for the runtime image. --legacy because
# @slipmat/shared is a plain workspace link rather than an injected dependency;
# pnpm 10 otherwise refuses to deploy.
RUN pnpm --filter @slipmat/server --prod deploy --legacy /tmp/server

# ---- runtime ----------------------------------------------------------------
FROM node:24-bookworm-slim AS runtime
ARG SLIPMAT_VERSION=dev
ENV NODE_ENV=production
ENV SLIPMAT_DATA_DIR=/data
ENV SLIPMAT_VERSION=${SLIPMAT_VERSION}
WORKDIR /app

# Both ids are pinned, not left to useradd: they are the default PUID/PGID the
# entrypoint chowns /data to, so they cannot be allowed to drift. `useradd`
# alone would have picked the next free gid (999 on this base image), and a base
# image bump could silently change it.
RUN groupadd --system --gid 10001 slipmat \
  && useradd --system --uid 10001 --gid 10001 --create-home slipmat \
  && mkdir -p /data && chown slipmat:slipmat /data

COPY --from=build --chown=slipmat:slipmat /tmp/server/node_modules ./node_modules
COPY --from=build --chown=slipmat:slipmat /app/packages/server/dist ./dist
COPY --from=build --chown=slipmat:slipmat /app/packages/web/dist ./public

# No USER: the entrypoint starts as root only long enough to fix /data's
# ownership, then drops to PUID/PGID (default slipmat, 10001) before the server
# runs.
COPY --chmod=755 docker/entrypoint.sh /usr/local/bin/slipmat-entrypoint
VOLUME ["/data"]
# The UI and API, and the guest-only party port.
EXPOSE 5544 5545

# No curl in the image; use node's own fetch.
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:'+(process.env.SLIPMAT_PORT||5544)+'/api/health').then(r=>process.exit(r.ok?0:1)).catch(()=>process.exit(1))"

ENTRYPOINT ["/usr/local/bin/slipmat-entrypoint"]
CMD ["node", "dist/index.js"]
