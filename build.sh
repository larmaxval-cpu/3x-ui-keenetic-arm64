#!/bin/sh
set -eu

ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)

VERSION=v3.13.0
EXPECTED_COMMIT=522ad1e4b1da642e3acb3c22af0e920b585ca5ce

TOOLCHAIN=${TOOLCHAIN:?Set TOOLCHAIN to ARM64 musl toolchain directory}
TOOLCHAIN=$(CDPATH= cd -- "$TOOLCHAIN" && pwd)

OUT="$ROOT/release"

test -x "$TOOLCHAIN/bin/aarch64-buildroot-linux-musl-gcc"

WORK=$(mktemp -d)

trap 'rm -rf "$WORK"' EXIT
trap 'exit 1' HUP INT TERM

mkdir -p "$OUT"

echo "========== DOWNLOAD UPSTREAM SOURCE =========="

docker run --rm \
    -v "$WORK:/work" \
    alpine/git clone \
    --depth 1 \
    --branch "$VERSION" \
    https://github.com/MHSanaei/3x-ui.git \
    /work/source

SRC="$WORK/source"

echo "========== VERIFY SOURCE COMMIT =========="

ACTUAL_COMMIT=$(docker run --rm \
    -v "$SRC:/src:ro" \
    alpine/git -C /src rev-parse HEAD)

test "$ACTUAL_COMMIT" = "$EXPECTED_COMMIT"

echo "Commit: $ACTUAL_COMMIT"

echo "========== APPLY KEENETIC PATCH =========="

docker run --rm \
    -v "$SRC:/src" \
    -v "$ROOT/patches:/patches:ro" \
    -w /src \
    --entrypoint sh alpine/git -c '
        set -eu

        git apply --check /patches/keenetic-disk.patch
        git apply /patches/keenetic-disk.patch

        git diff --check
        git diff --stat
    '

echo "========== BUILD FRONTEND =========="

docker run --rm \
    -v "$SRC:/src" \
    -w /src/frontend \
    -e NODE_OPTIONS=--max-old-space-size=3072 \
    --entrypoint sh node:26-bookworm -c '
        set -eu

        node --version
        npm --version

        npm ci --no-audit --no-fund
        npm run build

        test -s /src/internal/web/dist/index.html
    '

echo "========== BUILD ARM64 STATIC BINARY =========="

docker run --rm \
    -v "$SRC:/src" \
    -v "$TOOLCHAIN:/toolchain:ro" \
    -v "$OUT:/out" \
    -w /src \
    --entrypoint sh golang:1.27.5-bookworm -c '
        set -eu

        export PATH=/toolchain/bin:$PATH
        export CC=aarch64-buildroot-linux-musl-gcc

        export CGO_ENABLED=1
        export CGO_CFLAGS=-D_LARGEFILE64_SOURCE

        export GOOS=linux
        export GOARCH=arm64
        export GOARM64=v8.0

        export GOMAXPROCS=4
        export GOMEMLIMIT=3GiB
        export GOTOOLCHAIN=local

        go version
        "$CC" --version | head -1

        go build \
            -p 3 \
            -trimpath \
            -ldflags="-w -s -linkmode external -extldflags=-static" \
            -o /out/xui-linux-arm64-rebuilt.tmp .

        mv /out/xui-linux-arm64-rebuilt.tmp \
           /out/xui-linux-arm64-rebuilt
    '

echo "========== VERIFY ELF BINARY =========="

docker run --rm \
    --network none \
    -v "$OUT:/out:ro" \
    --entrypoint sh golang:1.27.5-bookworm -c '
        set -eu

        BIN=/out/xui-linux-arm64-rebuilt

        readelf -h "$BIN"

        readelf -h "$BIN" | grep -q AArch64

        if readelf -l "$BIN" | grep -q INTERP; then
            echo "ERROR: Dynamic interpreter detected"
            exit 1
        fi

        if readelf -d "$BIN" | grep -q NEEDED; then
            echo "ERROR: Dynamic libraries detected"
            exit 1
        fi

        go version -m "$BIN"

        echo "ARM64 STATIC LINKING: OK"
    '

echo "========== CHECKSUM =========="

cd "$OUT"

sha256sum xui-linux-arm64-rebuilt \
    > SHA256SUMS.rebuilt

sha256sum -c SHA256SUMS.rebuilt

echo "========== BUILD SUCCESS =========="
