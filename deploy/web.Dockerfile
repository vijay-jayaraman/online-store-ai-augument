# syntax=docker/dockerfile:1
# check=skip=SecretsUsedInArgOrEnv
# The skipped check flags VITE_RAZORPAY_KEY_ID, but VITE_* values are public (they ship in the
# browser bundle) and that is the publishable key id, not the secret.
# Store and admin SPAs served by Caddy (M2-02). Vite bakes VITE_* values into the bundle at build
# time, so build one image per environment. Build from the repository root:
#   docker build -f deploy/web.Dockerfile -t bookstore-web .
#   docker build -f deploy/web.Dockerfile --build-arg VITE_API_URL=https://api.example.com/api/v1 ...

FROM node:24-alpine AS build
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
RUN npm ci --workspace apps/store --workspace apps/admin --ignore-scripts --no-audit --no-fund

COPY apps/store apps/store
COPY apps/admin apps/admin

# After npm ci, so changing a URL does not reinstall packages.
ARG VITE_API_URL=http://localhost:4000/api/v1
ARG VITE_STORE_URL=http://localhost:8080
# Not read by the apps yet: Google sign-in (M5), Razorpay (M9), CDN (M7/M10).
ARG VITE_GOOGLE_CLIENT_ID=
ARG VITE_RAZORPAY_KEY_ID=
ARG VITE_CDN_URL=
ENV VITE_API_URL=$VITE_API_URL \
    VITE_STORE_URL=$VITE_STORE_URL \
    VITE_GOOGLE_CLIENT_ID=$VITE_GOOGLE_CLIENT_ID \
    VITE_RAZORPAY_KEY_ID=$VITE_RAZORPAY_KEY_ID \
    VITE_CDN_URL=$VITE_CDN_URL
RUN npm run build -w apps/store -w apps/admin

FROM caddy:2-alpine AS runtime
COPY deploy/Caddyfile /etc/caddy/Caddyfile
# A broken Caddyfile fails the build, not the deploy.
RUN caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
COPY --from=build /app/apps/store/dist /srv/store
COPY --from=build /app/apps/admin/dist /srv/admin
EXPOSE 8080 8081
HEALTHCHECK --interval=30s --timeout=5s --start-period=5s --retries=3 \
  CMD wget -q --spider http://127.0.0.1:8080/ && wget -q --spider http://127.0.0.1:8081/ || exit 1
