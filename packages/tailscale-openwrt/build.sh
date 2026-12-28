#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

VERSION="${VERSION:?VERSION is required (e.g. 1.92.3)}"
VERSION="${VERSION#v}"
PKG_RELEASE="${PKG_RELEASE:-1}"
OPENWRT_ARCH="${OPENWRT_ARCH:-aarch64_cortex-a53}"
TARGET_GOARCH="${TARGET_GOARCH:-${GOARCH:-arm64}}"
TS_FEATURES="${TS_FEATURES:-osrouter,cli,health,gro,listenrawdisco,advertiseroutes,useroutes,nattraversal,tailnetlock,advertiseexitnode}"
APK_TOOLS_IMAGE="${APK_TOOLS_IMAGE:-alpine:3.23}"
SRC_DIR="${SRC_DIR:?SRC_DIR (path to tailscale source) is required}"
OUT_DIR="${OUT_DIR:-$(pwd)/dist}"

WORK_DIR="$(mktemp -d)"
trap 'rm -rf "$WORK_DIR"' EXIT

STAGE_DIR="${WORK_DIR}/stage"
mkdir -p "${STAGE_DIR}/usr/sbin" "${STAGE_DIR}/etc/init.d" "${STAGE_DIR}/etc/config" "${OUT_DIR}"

echo "==> Resolving Tailscale feature tags (--min --add=${TS_FEATURES})"
pushd "${SRC_DIR}" >/dev/null

TAGS="$(env -u GOOS -u GOARCH ./tool/go run ./cmd/featuretags --min --add="${TS_FEATURES}")"
case ",${TAGS}," in
  *,ts_include_cli,*) ;;
  *) TAGS="${TAGS},ts_include_cli" ;;
esac
echo "==> Build tags: ${TAGS}"

LONG_STAMP="${VERSION}-r${PKG_RELEASE} (OpenWrt ${OPENWRT_ARCH})"
SHORT_STAMP="${VERSION}"

echo "==> Building tailscale multicall binary (GOOS=linux GOARCH=${TARGET_GOARCH}, no UPX)"
CGO_ENABLED=0 GOOS=linux GOARCH="${TARGET_GOARCH}" ./tool/go build \
  -trimpath \
  -tags "${TAGS}" \
  -ldflags="-s -w -X 'tailscale.com/version.longStamp=${LONG_STAMP}' -X 'tailscale.com/version.shortStamp=${SHORT_STAMP}'" \
  -o "${STAGE_DIR}/usr/sbin/tailscaled" \
  ./cmd/tailscaled

popd >/dev/null

ls -lh "${STAGE_DIR}/usr/sbin/tailscaled"

echo "==> Staging OpenWrt files"
ln -s tailscaled "${STAGE_DIR}/usr/sbin/tailscale"
install -m 0755 "${SCRIPT_DIR}/files/tailscale.init" "${STAGE_DIR}/etc/init.d/tailscale"
install -m 0644 "${SCRIPT_DIR}/files/tailscale.conf" "${STAGE_DIR}/etc/config/tailscale"

PKG_FILENAME="tailscale-${VERSION}-r${PKG_RELEASE}.apk"

echo "==> Packing APK v3 via ${APK_TOOLS_IMAGE}: ${PKG_FILENAME}"
docker run --rm \
  -v "${STAGE_DIR}:/stage:ro" \
  -v "${OUT_DIR}:/out" \
  -e "PKG_VERSION=${VERSION}-r${PKG_RELEASE}" \
  -e "OPENWRT_ARCH=${OPENWRT_ARCH}" \
  -e "PKG_FILENAME=${PKG_FILENAME}" \
  "${APK_TOOLS_IMAGE}" \
  sh -eu -c '
    apk --version
    cp -a /stage /tmp/pkgroot
    chown -R 0:0 /tmp/pkgroot
    apk mkpkg \
      --info "name:tailscale" \
      --info "version:${PKG_VERSION}" \
      --info "description:Zero config VPN (custom multicall minimal build)" \
      --info "arch:${OPENWRT_ARCH}" \
      --info "license:BSD-3-Clause" \
      --info "url:https://tailscale.com" \
      --info "depends:ca-bundle kmod-tun" \
      --info "provides:tailscaled=${PKG_VERSION}" \
      --files /tmp/pkgroot \
      --output "/out/${PKG_FILENAME}"
  '

echo "==> Done:"
ls -lh "${OUT_DIR}/${PKG_FILENAME}"
