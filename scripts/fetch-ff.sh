#!/bin/sh
# Download the latest (or specified) Fairyfly (ff) release binary with SHA-256 verification.
# Usage: sh scripts/fetch-ff.sh [platform] [out-path]
#   platform: macos-aarch64 | macos-x86_64 | linux-x86_64 | linux-aarch64 (default: auto)
#   out-path: destination file path (default: .zig-cache/ff-latest/ff-<platform>)
# Prints progress to stderr and only the resolved output path to stdout.
set -eu

REPO="${FF_REPO:-AbdElMajidOuhamane/ff}"
VERSION="${FF_VERSION:-latest}"

platform="${1:-}"
if [ -z "$platform" ]; then
    os=$(uname -s | tr '[:upper:]' '[:lower:]')
    case "$os" in
        darwin) os=macos ;;
        linux)  os=linux ;;
        *) echo "fetch-ff: unsupported OS: $(uname -s)" >&2; exit 1 ;;
    esac

    arch=$(uname -m)
    case "$arch" in
        x86_64|amd64)  arch=x86_64 ;;
        arm64|aarch64) arch=aarch64 ;;
        *) echo "fetch-ff: unsupported architecture: $(uname -m)" >&2; exit 1 ;;
    esac

    platform="${os}-${arch}"
fi

asset="ff-${platform}"
out_path="${2:-.zig-cache/ff-latest/${asset}}"

if [ "$VERSION" = "latest" ]; then
    effective_url=$(curl -fsSLI -o /dev/null -w '%{url_effective}' "https://github.com/${REPO}/releases/latest")
    resolved_tag=${effective_url##*/}
    case "$resolved_tag" in
        v*) ;;
        *) echo "fetch-ff: could not resolve latest release tag for ${REPO} (got '${effective_url}')" >&2; exit 1 ;;
    esac
else
    resolved_tag="$VERSION"
fi

if [ "${FF_ALLOW_OLD:-0}" != "1" ]; then
    ver_core="${resolved_tag#v}"
    ver_core="${ver_core%%[-+]*}"
    if ! awk -v v="$ver_core" 'BEGIN {
        n = split(v, p, ".")
        if (n < 2) exit 1
        maj = p[1] + 0
        min = p[2] + 0
        if (maj > 0 || (maj == 0 && min >= 6)) exit 0
        exit 1
    }'; then
        echo "fetch-ff: release ${resolved_tag} of ${REPO} is older than required v0.6.0; publish ff v0.6.0+ or use 'make build-standalone-local' / '-Dembed-ff=/path/to/ff'" >&2
        exit 2
    fi
fi

base="https://github.com/${REPO}/releases/download/${resolved_tag}"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

echo "Downloading ${asset} (${resolved_tag}) from ${REPO}..." >&2
curl -fsSL -o "${tmp}/${asset}" "${base}/${asset}"
curl -fsSL -o "${tmp}/sha256sums.txt" "${base}/sha256sums.txt"

echo "Verifying SHA-256 for ${asset}..." >&2
if command -v sha256sum >/dev/null 2>&1; then
    (cd "$tmp" && grep "  ${asset}\$" sha256sums.txt | sha256sum -c - >&2)
else
    (cd "$tmp" && grep "  ${asset}\$" sha256sums.txt | shasum -a 256 -c - >&2)
fi

out_dir=$(dirname "$out_path")
mkdir -p "$out_dir"
chmod 0755 "${tmp}/${asset}"
mv "${tmp}/${asset}" "$out_path"

echo "$out_path"
