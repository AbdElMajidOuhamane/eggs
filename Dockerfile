# syntax=docker/dockerfile:1
FROM debian:bookworm AS build
ARG ZIG_VERSION=0.17.1
ARG FF_REPO=AbdElMajidOuhamane/ff
ARG FF_COMMIT=26655d71a050a2b3fc47c9429a82aae2841a1f52
ARG IO_URING=true
ARG TARGETARCH
WORKDIR /app
RUN apt-get update && apt-get install -y --no-install-recommends curl ca-certificates xz-utils unzip git && rm -rf /var/lib/apt/lists/*
RUN ARCH=$(uname -m) && \
    curl -fsSL -o /tmp/zig.tar.xz "https://ziglang.org/download/${ZIG_VERSION}/zig-${ARCH}-linux-${ZIG_VERSION}.tar.xz" && \
    mkdir -p /opt/zig && \
    tar -xJf /tmp/zig.tar.xz --strip-components=1 -C /opt/zig && \
    rm /tmp/zig.tar.xz
ENV PATH="/opt/zig:$PATH"
COPY . .
# Built with io_uring enabled by default; on hosts where Docker's default seccomp
# profile blocks io_uring, run with --security-opt seccomp=seccomp-iouring.json
# (or rebuild with --build-arg IO_URING=false for the epoll backend).
RUN set -eu; \
    ARCH_VAL="${TARGETARCH:-$(uname -m)}"; \
    case "${ARCH_VAL}" in \
      arm64|aarch64) ZT=aarch64-linux-musl; FF_PLATFORM=linux-aarch64 ;; \
      *)             ZT=x86_64-linux-musl;  FF_PLATFORM=linux-x86_64 ;; \
    esac; \
    if ! sh scripts/fetch-ff.sh "${FF_PLATFORM}" /tmp/ff >/dev/null 2>&1; then \
      echo "Fetching pinned Fairyfly commit ${FF_COMMIT}..."; \
      mkdir -p /tmp/ff-src; \
      curl -fsSL "https://github.com/${FF_REPO}/archive/${FF_COMMIT}.tar.gz" | tar -xz --strip-components=1 -C /tmp/ff-src; \
      (cd /tmp/ff-src && sh scripts/fetch-vendors.sh && zig build -Doptimize=ReleaseFast -Dstrip=true -Dtarget="${ZT}" -Dffi=false -Dio_uring="${IO_URING}"); \
      cp /tmp/ff-src/zig-out/bin/ff /tmp/ff; \
      chmod 0755 /tmp/ff; \
      rm -rf /tmp/ff-src; \
    fi; \
    zig build -Doptimize=ReleaseFast -Dstrip=true -Dtarget="${ZT}" -Dio_uring="${IO_URING}" -Dembed-ff=/tmp/ff; \
    rm -f /tmp/ff

FROM alpine:3.24
RUN apk add --no-cache ca-certificates
RUN adduser -D -u 1000 app && mkdir -p /app /data && chown -R app:app /app /data
WORKDIR /app
COPY --from=build /app/zig-out/bin/eggs /usr/local/bin/eggs
USER app
EXPOSE 8787
ENTRYPOINT ["eggs"]
