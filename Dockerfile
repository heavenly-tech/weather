# syntax=docker/dockerfile:1

# Production image. Build it on omarchibald or the Mac mini (linux/amd64).
# Do not build it on the heavenly VPS. deploy.sh only loads a prebuilt image.
# The image is the static musl binary, the Vite dist, CA certificates, and /app/data.

FROM node:22-alpine AS client
WORKDIR /src
COPY package.json package-lock.json ./
RUN --mount=type=cache,target=/root/.npm \
    npm ci --ignore-scripts
COPY index.html vite.config.ts tsconfig.json ./
COPY src ./src
RUN mkdir -p public && npm run build:client

FROM rust:1.100.1-alpine AS chef
WORKDIR /src
RUN apk add --no-cache musl-dev file
# Do not set RUSTFLAGS=-C target-feature=+crt-static here. On the musl host
# that flag also applies to proc-macros, which cannot be static dylibs.
# The musl target still links the weather binary statically by default.
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/usr/local/cargo/git \
    cargo install cargo-chef --locked

FROM chef AS planner
COPY Cargo.toml Cargo.lock ./
COPY server-rs ./server-rs
RUN cargo chef prepare --recipe-path recipe.json

FROM chef AS builder
COPY --from=planner /src/recipe.json recipe.json
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/usr/local/cargo/git \
    cargo chef cook --release --recipe-path recipe.json
COPY Cargo.toml Cargo.lock ./
COPY server-rs ./server-rs
RUN --mount=type=cache,target=/usr/local/cargo/registry \
    --mount=type=cache,target=/usr/local/cargo/git \
    cargo build --release --locked --bin weather \
    && file target/release/weather | grep -E 'statically linked|static-pie linked'

FROM alpine:3 AS certs
RUN apk add --no-cache ca-certificates \
    && mkdir -p /out/etc/ssl /out/app/data \
    && cp -a /etc/ssl/certs /out/etc/ssl/certs \
    && cp -a /etc/ssl/cert.pem /out/etc/ssl/cert.pem \
    && chown 65534:65534 /out/app/data
COPY --from=client /src/dist /out/app/dist
COPY data/andes-fine-elevation.json /out/app/data/andes-fine-elevation.json
RUN chown -R 65534:65534 /out/app

FROM scratch
COPY --from=certs /out/etc/ssl /etc/ssl
COPY --from=certs --chown=65534:65534 /out/app /app
COPY --from=builder /src/target/release/weather /weather
ENV PORT=4310 \
    SSL_CERT_FILE=/etc/ssl/cert.pem \
    WEATHER_DIST=/app/dist \
    WEATHER_ELEVATION=/app/data/andes-fine-elevation.json \
    PRODUCT_LOG_PATH=/app/data/product-log.jsonl \
    PRODUCT_LOG_ENABLED=0
USER 65534:65534
EXPOSE 4310
HEALTHCHECK --interval=30s --timeout=5s --start-period=20s --retries=3 \
    CMD ["/weather", "healthcheck"]
CMD ["/weather"]
