#!/usr/bin/env bash
set -euo pipefail

OUT_DIR="${1:-./public}"
DEB_DIR="${2:-./packages}"

mkdir -p "$OUT_DIR/debs"
cp -f "$DEB_DIR"/*.deb "$OUT_DIR/debs/"
cp -f "$(dirname "$0")/Release" "$OUT_DIR/Release"
cp -f "$(dirname "$0")/index.html" "$OUT_DIR/index.html"
cp -f "$(dirname "$0")/depiction.json" "$OUT_DIR/depiction.json"

cd "$OUT_DIR"
dpkg-scanpackages -m ./debs > Packages
bzip2 -f -k Packages
gzip -f -k Packages

echo "APT repo built at $OUT_DIR"
