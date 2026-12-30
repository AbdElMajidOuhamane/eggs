#!/bin/sh
# eggs installer — https://github.com/AbdElMajidOuhamane/eggs
# Usage: curl -fsSL https://raw.githubusercontent.com/AbdElMajidOuhamane/eggs/main/install.sh | sh
# Optional env:
#   EGGS_INSTALL_DIR  Destination directory (default: $HOME/.local/bin)
#   EGGS_VERSION      Release tag to install (default: latest)
#   EGGS_BACKEND      auto | io_uring | epoll (default: auto; Linux only)
#   EGGS_REPO         GitHub owner/repo (default: AbdElMajidOuhamane/eggs)
set -eu

REPO="${EGGS_REPO:-AbdElMajidOuhamane/eggs}"
BIN_DIR="${EGGS_INSTALL_DIR:-$HOME/.local/bin}"
VERSION="${EGGS_VERSION:-latest}"
BACKEND="${EGGS_BACKEND:-auto}"

os=$(uname -s | tr '[:upper:]' '[:lower:]')
case "$os" in
    darwin) os=macos ;;
    linux)  os=linux ;;
    *) echo "eggs install: unsupported OS: $(uname -s)" >&2; exit 1 ;;
esac

arch=$(uname -m)
case "$arch" in
    x86_64|amd64)  arch=x86_64 ;;
    arm64|aarch64) arch=aarch64 ;;
    *) echo "eggs install: unsupported architecture: $(uname -m)" >&2; exit 1 ;;
esac

asset="eggs-${os}-${arch}"
case "$BACKEND" in
    auto|io_uring) ;;
    epoll)
        if [ "$os" = "linux" ]; then
            asset="${asset}-epoll"
        fi
        ;;
    *) echo "eggs install: invalid EGGS_BACKEND '${BACKEND}' (expected auto, io_uring, or epoll)" >&2; exit 1 ;;
esac

if [ "$VERSION" = "latest" ]; then
    base="https://github.com/${REPO}/releases/latest/download"
else
    base="https://github.com/${REPO}/releases/download/${VERSION}"
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "Downloading ${asset} (${VERSION}) from ${REPO}..."
curl -fsSL -o "${tmp}/${asset}" "${base}/${asset}"
curl -fsSL -o "${tmp}/sha256sums.txt" "${base}/sha256sums.txt"

echo "Verifying SHA-256..."
if command -v sha256sum >/dev/null 2>&1; then
    (cd "$tmp" && grep "  ${asset}\$" sha256sums.txt | sha256sum -c -)
else
    (cd "$tmp" && grep "  ${asset}\$" sha256sums.txt | shasum -a 256 -c -)
fi

mkdir -p "$BIN_DIR"
chmod 0755 "${tmp}/${asset}"
mv "${tmp}/${asset}" "${BIN_DIR}/eggs"

case ":${PATH}:" in
    *":${BIN_DIR}:"*) ;;
    *) echo "Note: add ${BIN_DIR} to your PATH:  export PATH=\"${BIN_DIR}:\$PATH\"" ;;
esac

echo "Installed:"
"${BIN_DIR}/eggs" --version
