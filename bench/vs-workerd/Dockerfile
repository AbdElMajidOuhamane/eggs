FROM debian:bookworm-slim

RUN apt-get update && apt-get install -y --no-install-recommends \
    ca-certificates \
    curl \
    nodejs \
    npm \
    procps \
    python3 \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /app

# Install latest Fairyfly (ff) from fairyfly.dev / GitHub release
RUN curl -fsSL https://raw.githubusercontent.com/AbdElMajidOuhamane/ff/main/install.sh | sh && \
    (command -v ff >/dev/null 2>&1 || ln -sf /root/.local/bin/ff /usr/local/bin/ff)

# Install workerd into /app/bench/vs-workerd/node_modules/.bin/workerd
RUN npm install --prefix /app/bench/vs-workerd --no-save workerd

# Copy eggs binary and runtime/example files.
# Build Linux binary first:
#   zig build -Dtarget=$(uname -m)-linux-musl -Doptimize=ReleaseFast
COPY zig-out/bin/eggs /usr/local/bin/eggs
COPY runtime /app/runtime
COPY examples /app/examples
COPY bench/vs-workerd /app/bench/vs-workerd

ENTRYPOINT ["python3", "/app/bench/vs-workerd/bench.py"]
