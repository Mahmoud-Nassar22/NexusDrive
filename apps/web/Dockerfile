FROM node:22-alpine AS builder

WORKDIR /app

COPY package.json package-lock.json tsconfig.base.json      ./
COPY packages/common/package.json                           ./packages/common/
COPY services/chat-service/package.json                     ./services/chat-service/
COPY services/user-service/package.json                     ./services/user-service/
COPY services/file-service/package.json                     ./services/file-service/
COPY apps/web/package.json                                  ./apps/web/

RUN npm ci

COPY apps/web/ ./apps/web/

RUN npm run build -w @nexusdrive/web



FROM nginx/nginx-unprivileged:alpine AS runner

USER 0
RUN apk upgrade --no-cache
USER 101

COPY apps/web/docker/nginx.conf                             /etc/nginx/conf.d/default.conf
COPY --chmod=755 apps/web/docker/40-runtime-config.sh       /docker-entrypoint.d/40-runtime-config.sh
COPY --from=builder --chown=101:101 /app/apps/web/dist /usr/share/nginx/html

EXPOSE 8080

