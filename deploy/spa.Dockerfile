# syntax=docker/dockerfile:1
# check=skip=SecretsUsedInArgOrEnv
# The skipped check flags VITE_RAZORPAY_KEY_ID, but VITE_* values are public (they ship in the
# browser bundle) and that is the publishable key id, not the secret.

# One Caddy image per SPA (M2-04): APP selects the workspace. Vite bakes VITE_* values into the
# bundle at build time, so build one image per app and environment. Build from the repository root:
#   docker build -f deploy/spa.Dockerfile --build-arg APP=store -t bookstore-store .
#   docker build -f deploy/spa.Dockerfile --build-arg APP=admin -t bookstore-admin .
ARG APP=store

FROM node:24-alpine AS build
# Any other APP fails the build at `COPY apps/${APP}` ("/apps/<name>": not found).
ARG APP
WORKDIR /app
ENV MONGOMS_DISABLE_POSTINSTALL=1

# npm ci checks the lockfile against every workspace, so all manifests are needed.
COPY package.json package-lock.json ./
COPY apps/api/package.json apps/api/
COPY apps/store/package.json apps/store/
COPY apps/admin/package.json apps/admin/
COPY packages/shared/package.json packages/shared/
COPY e2e/package.json e2e/
# Dev dependencies are needed to build (Vite, Tailwind).
RUN npm ci --workspace apps/${APP} --ignore-scripts --no-audit --no-fund

COPY apps/${APP} apps/${APP}

# After npm ci, so changing a URL does not reinstall packages. Each app reads only some of these.
ARG VITE_API_URL=http://localhost:4000/api/v1
# Admin only: the "View store" link.
ARG VITE_STORE_URL=http://localhost:8080
# Not read by the apps yet: Google sign-in (M5), Razorpay (M9, store), CDN (M7/M10).
ARG VITE_GOOGLE_CLIENT_ID=
ARG VITE_RAZORPAY_KEY_ID=
ARG VITE_CDN_URL=
ENV VITE_API_URL=$VITE_API_URL \
    VITE_STORE_URL=$VITE_STORE_URL \
    VITE_GOOGLE_CLIENT_ID=$VITE_GOOGLE_CLIENT_ID \
    VITE_RAZORPAY_KEY_ID=$VITE_RAZORPAY_KEY_ID \
    VITE_CDN_URL=$VITE_CDN_URL
RUN npm run build -w apps/${APP}

FROM caddy:2-alpine AS runtime
ARG APP
LABEL org.opencontainers.image.title="bookstore-${APP}"
COPY deploy/spa.Caddyfile /etc/caddy/Caddyfile
# A broken Caddyfile fails the build, not the deploy.
RUN caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
COPY --from=build /app/apps/${APP}/dist /srv
EXPOSE 8080
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
  CMD wget -q --spider http://127.0.0.1:8080/ || exit 1
