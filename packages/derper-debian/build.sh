#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

VERSION="${VERSION:?VERSION is required (e.g. 1.106.7)}"
VERSION="${VERSION#v}"
PKG_RELEASE="${PKG_RELEASE:-1}"
TARGET_GOARCH="${TARGET_GOARCH:-amd64}"
SRC_DIR="${SRC_DIR:?SRC_DIR (path to tailscale source) is required}"
OUT_DIR="${OUT_DIR:-$(pwd)/dist}"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

mkdir -p "${OUT_DIR}"

LONG_STAMP="${VERSION}-${PKG_RELEASE} (Debian ${TARGET_GOARCH})"
SHORT_STAMP="${VERSION}"
BIN_PATH="${WORK_DIR}/derper"

echo "==> Building tailscale derper (GOOS=linux GOARCH=${TARGET_GOARCH}, static, no UPX)"
pushd "${SRC_DIR}" >/dev/null
CGO_ENABLED=0 GOOS=linux GOARCH="${TARGET_GOARCH}" ./tool/go build \
  -trimpath \
  -ldflags="-s -w -X 'tailscale.com/version.longStamp=${LONG_STAMP}' -X 'tailscale.com/version.shortStamp=${SHORT_STAMP}'" \
  -o "${BIN_PATH}" \
  ./cmd/derper
popd >/dev/null

ls -lh "${BIN_PATH}"

PKG_FILENAME="tailscale-derper_${VERSION}-${PKG_RELEASE}_${TARGET_GOARCH}.deb"
echo "==> Packing Debian package via nfpm: ${PKG_FILENAME}"

export VERSION PKG_RELEASE BIN_PATH SCRIPT_DIR
envsubst '${VERSION} ${PKG_RELEASE} ${BIN_PATH} ${SCRIPT_DIR}' \
  < "${SCRIPT_DIR}/nfpm.yaml" \
  > "${WORK_DIR}/nfpm.yaml"

nfpm package \
  --config "${WORK_DIR}/nfpm.yaml" \
  --packager deb \
  --target "${OUT_DIR}/${PKG_FILENAME}"

echo "==> Done:"
ls -lh "${OUT_DIR}/${PKG_FILENAME}"
dpkg-deb -I "${OUT_DIR}/${PKG_FILENAME}"
dpkg-deb -c "${OUT_DIR}/${PKG_FILENAME}"
