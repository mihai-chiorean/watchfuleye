# Dashboard image: a static Go binary plus the static page, on Alpine.
#
# The compile stage runs natively on the build host and cross-compiles with
# GOARCH, so building the arm64 image on an amd64 machine needs no emulated Go
# toolchain. Modules are downloaded at build time (not vendored).
FROM --platform=$BUILDPLATFORM golang:1.26-alpine AS builder
ARG TARGETOS
ARG TARGETARCH

WORKDIR /src
COPY go.mod go.sum ./
RUN go mod download
COPY *.go ./
RUN CGO_ENABLED=0 GOOS=$TARGETOS GOARCH=$TARGETARCH \
    go build -trimpath -ldflags="-s -w" -o /dashboard .

FROM alpine:3.20

# Zone editing runs a small shell compare-and-swap (sh, flock, sha256sum,
# awk, sed); BusyBox in the base image provides all of them.
RUN apk add --no-cache ca-certificates tzdata

# Runs as an unprivileged user. Its state directory is created here so a
# named volume mounted on it starts out owned by that user.
RUN addgroup -S -g 1000 dashboard \
    && adduser -S -D -H -u 1000 -G dashboard dashboard \
    && mkdir -p /data/dashboard \
    && chown 1000:1000 /data/dashboard

COPY --from=builder /dashboard /usr/local/bin/dashboard
COPY web/ /app/web/
# The Node tests and package.json are not part of the served page.
RUN rm -f /app/web/*.test.mjs /app/web/*.test.cjs /app/web/package.json

ENV STATIC_ROOT=/app/web \
    STATE_DIR=/data/dashboard \
    LISTEN_ADDR=0.0.0.0 \
    LISTEN_PORT=8080

USER 1000:1000
EXPOSE 8080
ENTRYPOINT ["/usr/local/bin/dashboard"]
