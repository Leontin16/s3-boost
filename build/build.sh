#!/bin/bash
# Build Xray with the s3-boost patch for one Xray version.
#   ./build/build.sh v26.11.9        # or v26.10.31, or main
# main means the upstream commit the main patch was tested on (MAIN_REF).
# Needs git and Docker. Clones Xray-core next to this repo, applies the patch
# for the version, runs the xdrive tests with -race and builds linux/amd64 and
# linux/arm64 into dist/ with sha256 sums.
set -euo pipefail

VERSION=${1:?usage: build.sh <v26.10.31|v26.11.9|main>}
REPO=$(cd "$(dirname "$0")/.." && pwd)
WORK=${WORK:-$REPO/.build}
# go1.27.4, pinned by digest: the same inputs give byte-identical binaries
GO_IMAGE=${GO_IMAGE:-golang:1.27.4@sha256:6c84d962396dfb090cedb41e7ec9e9f979888641bb159a317a2bcb11c4f99bd5}
MAIN_REF=${MAIN_REF:-ea4ba94dc7e678920fbd9ead8ce0b0194ff7a4e2}

case "$VERSION" in
  v26.10.31|v26.11.9) PATCH=$REPO/patches/xdrive-backpressure-v26.10.31-v26.11.9.patch ;;
  main)               PATCH=$REPO/patches/xdrive-probe-main.patch ;;
  *) echo "no patch for $VERSION: S3 in XDRIVE starts with v26.10.31" >&2; exit 2 ;;
esac

mkdir -p "$WORK" "$REPO/dist"
[ -d "$WORK/Xray-core" ] || git clone -q --filter=blob:none https://github.com/XTLS/Xray-core.git "$WORK/Xray-core"
git -C "$WORK/Xray-core" fetch -q --tags origin
REF=$VERSION; [ "$VERSION" = main ] && REF=$MAIN_REF
SRC=$WORK/src-$VERSION
rm -rf "$SRC"; git -C "$WORK/Xray-core" worktree prune
git -C "$WORK/Xray-core" worktree add -q -f --detach "$SRC" "$REF"
COMMIT=$(git -C "$SRC" rev-parse --short=7 HEAD)
git -C "$SRC" apply "$PATCH"
if [ "$VERSION" = main ]; then
  git -C "$SRC" apply "$REPO/patches/xdrive-latency-main.patch"
fi
sha() { sha256sum "$@" 2>/dev/null || shasum -a 256 "$@"; }
PATCH_ID=$(sha "$PATCH" | awk '{print $1}')

if [ "$VERSION" = main ]; then
    LATENCY_PATCH_ID=$(sha "$REPO/patches/xdrive-latency-main.patch" | awk '{print $1}')
    PATCH_ID="${PATCH_ID}-${LATENCY_PATCH_ID}"
fi
BUILD="${VERSION#v}-${COMMIT}-s3boost-${PATCH_ID}"

run() {
  docker run --rm -v "$SRC":/src -v "$WORK/gomod":/go/pkg/mod -v "$WORK/gocache":/root/.cache/go-build \
    -w /src "$@"
}

echo "== tests ($VERSION, $COMMIT)"
run "$GO_IMAGE" go test -race -count=1 ./transport/internet/xdrive/

for ARCH in amd64 arm64; do
  OUT=xray-$VERSION-s3boost-linux-$ARCH
  echo "== build $OUT"
  run -e CGO_ENABLED=0 -e GOOS=linux -e GOARCH=$ARCH "$GO_IMAGE" \
    go build -trimpath -buildvcs=false -ldflags "-s -w -buildid= -X github.com/xtls/xray-core/core.build=$BUILD" -o "/src/$OUT" ./main
  mv "$SRC/$OUT" "$REPO/dist/$OUT"
done
(cd "$REPO/dist" && sha xray-$VERSION-s3boost-linux-* > SHA256SUMS-$VERSION && cat SHA256SUMS-$VERSION)
