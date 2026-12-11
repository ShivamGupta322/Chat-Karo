# syntax=docker/dockerfile:1
# Production web client (ADR-035): the static build, served by Caddy, which also proxies /api/ and /ws-xmpp.
FROM node:24-alpine AS build
WORKDIR /app
COPY package.json package-lock.json ./
RUN npm ci --no-audit --no-fund
COPY . .
# Public values only: they end up in the bundle. Vite reads VITE_* from the environment (there is no .env here).
ARG VITE_API_URL=/api
ARG VITE_XMPP_WS_URL
ARG VITE_XMPP_DOMAIN
ARG VITE_XMPP_MUC_DOMAIN
ENV VITE_API_URL=$VITE_API_URL \
    VITE_XMPP_WS_URL=$VITE_XMPP_WS_URL \
    VITE_XMPP_DOMAIN=$VITE_XMPP_DOMAIN \
    VITE_XMPP_MUC_DOMAIN=$VITE_XMPP_MUC_DOMAIN \
    VITE_MAP_TILE_URL=
RUN test -n "$VITE_XMPP_WS_URL" && test -n "$VITE_XMPP_DOMAIN" && npm run build

FROM caddy:2.10-alpine
COPY --from=build /app/dist /srv
