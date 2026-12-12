# syntax=docker/dockerfile:1
# One image for the API (default command) and the background worker (`node src/worker.js`).
# Build from the repository root, which is the build context:
#   docker build -f apps/api/Dockerfile -t bookstore-api .

# --- Production dependencies -------------------------------------------------------------------
FROM node:24-alpine AS deps
WORKDIR /app
# mongodb-memory-server is a dev dependency; never download its MongoDB binary here.
ENV MONGOMS_DISABLE_POSTINSTALL=1
# Manifests first, so this layer is reused when only source files change. npm ci checks the
# lockfile against every workspace, so all workspace package.json files are copied.
COPY package.json package-lock.json ./
COPY apps/api/package.json apps/api/
COPY apps/store/package.json apps/store/
COPY apps/admin/package.json apps/admin/
COPY packages/shared/package.json packages/shared/
COPY e2e/package.json e2e/
RUN npm ci --omit=dev --workspace apps/api --ignore-scripts --no-audit --no-fund

# --- Runtime ---------------------------------------------------------------------------------
FROM node:24-alpine AS runtime
ENV NODE_ENV=production
WORKDIR /app
COPY --from=deps --chown=node:node /app/node_modules ./node_modules
# node_modules/@bookstore/shared is a link to ../packages/shared, so it is copied to that path.
COPY --chown=node:node packages/shared/package.json packages/shared/
COPY --chown=node:node packages/shared/src packages/shared/src
COPY --chown=node:node apps/api/package.json apps/api/
COPY --chown=node:node apps/api/src apps/api/src
WORKDIR /app/apps/api
USER node
EXPOSE 4000
# Healthy only when /health reports MongoDB and Redis up (alpine has no curl, so Node's fetch).
# The worker serves no HTTP: run it with --no-healthcheck (in Compose, disable the healthcheck).
HEALTHCHECK --interval=30s --timeout=5s --start-period=30s --retries=3 \
  CMD node -e "fetch('http://127.0.0.1:'+(process.env.API_PORT||4000)+'/api/v1/health').then(r=>process.exit(r.ok?0:1),()=>process.exit(1))"
# Config comes from the environment (-e / --env-file); no .env file is copied into the image.
CMD ["node", "src/server.js"]
