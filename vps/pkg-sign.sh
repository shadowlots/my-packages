#!/usr/bin/env bash
set -euo pipefail

# Runs as: pkg-signer (ONLY process with read access to /srv/pkg-repo/keys, NO network)
# NEVER parses untrusted .apk/.deb packages; ONLY signs staged index files.

umask 0002

BASE_DIR="${BASE_DIR:-/srv/pkg-repo}"
STAGING_DIR="${BASE_DIR}/staging"
PUBLIC_DIR="${BASE_DIR}/public"
KEYS_DIR="${BASE_DIR}/keys"
SIGNER_STATE_DIR="${BASE_DIR}/state-signer"
LOCK_FILE="${SIGNER_STATE_DIR}/.sign.lock"

OPENWRT_APK_IMAGE="${OPENWRT_APK_IMAGE:-docker.io/library/alpine:3.23}"
ALPINE_TOOLS_IMAGE="${ALPINE_TOOLS_IMAGE:-localhost/pkg-alpine-tools:3.22}"
APT_TOOLS_IMAGE="${APT_TOOLS_IMAGE:-localhost/pkg-apt-tools:bookworm}"

PODMAN_COMMON=(
  podman --cgroup-manager=cgroupfs run --rm
  --pull=never
  --network=none
  --read-only
  --cap-drop=ALL
  --security-opt=no-new-privileges
  --tmpfs /tmp:rw,noexec,nosuid,size=32m
)

mkdir -p "${SIGNER_STATE_DIR}"

exec 200>"${LOCK_FILE}"
flock -x 200

sign_openwrt() {
  # Stage dir: staging/openwrt/<release>/<arch>
  local rel="$1"
  local stage="${STAGING_DIR}/${rel}"
  local dst="${PUBLIC_DIR}/${rel}"
  local priv_key="${KEYS_DIR}/openwrt-apk-v3.pem"

  [ -f "${priv_key}" ] || { echo "ERROR: Missing OpenWrt key ${priv_key}" >&2; exit 1; }
  [ -f "${stage}/packages.adb" ] || return 0

  echo "==> [sign/openwrt] Signing ${rel}/packages.adb (offline rootless podman)"
  local work_dir
  work_dir="$(mktemp -d)"
  trap 'rm -rf "${work_dir}"' RETURN
  install -m 0644 "${stage}/packages.adb" "${work_dir}/packages.adb"

  "${PODMAN_COMMON[@]}" \
    -v "${work_dir}:/work:rw" \
    -v "${priv_key}:/keys/sign.pem:ro" \
    -v "${PUBLIC_DIR}/keys:/pubkeys:ro" \
    "${OPENWRT_APK_IMAGE}" \
    sh -eu -c '
      before_size="$(stat -c%s /work/packages.adb)"
      apk --allow-untrusted adbsign \
        --reset-signatures \
        --sign-key /keys/sign.pem \
        /work/packages.adb
      after_size="$(stat -c%s /work/packages.adb)"
      [ "${after_size}" -gt "${before_size}" ] || { echo "ERROR: signature not added"; exit 1; }
      apk --keys-dir /pubkeys adbdump /work/packages.adb >/dev/null
      chmod 644 /work/packages.adb
    '

  install -m 0644 "${work_dir}/packages.adb" "${dst}/packages.adb.tmp"
  mv -f "${dst}/packages.adb.tmp" "${dst}/packages.adb"

  rm -rf "${work_dir}"
  trap - RETURN
  rm -f "${stage}/packages.adb"
  echo "==> [sign/openwrt] Published signed ${dst}/packages.adb"
}

sign_alpine() {
  # Stage dir: staging/alpine/<branch>/<arch>
  local rel="$1"
  local stage="${STAGING_DIR}/${rel}"
  local dst="${PUBLIC_DIR}/${rel}"
  local priv_key="${KEYS_DIR}/alpine-apk-v2.rsa"
  local pub_key_name
  pub_key_name="$(basename "$(ls "${PUBLIC_DIR}/keys/"*-alpine.rsa.pub 2>/dev/null | head -n1 || echo "personal-repo-alpine.rsa.pub")")"

  [ -f "${priv_key}" ] || { echo "ERROR: Missing Alpine key ${priv_key}" >&2; exit 1; }
  [ -f "${stage}/APKINDEX.tar.gz" ] || return 0

  echo "==> [sign/alpine] Signing ${rel}/APKINDEX.tar.gz (offline rootless podman)"
  local work_dir
  work_dir="$(mktemp -d)"
  trap 'rm -rf "${work_dir}"' RETURN
  install -m 0644 "${stage}/APKINDEX.tar.gz" "${work_dir}/APKINDEX.tar.gz"

  "${PODMAN_COMMON[@]}" \
    -v "${work_dir}:/work:rw" \
    -v "${priv_key}:/keys/${pub_key_name%.pub}:ro" \
    -e "SIGN_KEY=/keys/${pub_key_name%.pub}" \
    "${ALPINE_TOOLS_IMAGE}" \
    sh -eu -c '
      abuild-sign -k "${SIGN_KEY}" /work/APKINDEX.tar.gz
      chmod 644 /work/APKINDEX.tar.gz
    '

  install -m 0644 "${work_dir}/APKINDEX.tar.gz" "${dst}/APKINDEX.tar.gz.tmp"
  mv -f "${dst}/APKINDEX.tar.gz.tmp" "${dst}/APKINDEX.tar.gz"

  rm -rf "${work_dir}"
  trap - RETURN
  rm -f "${stage}/APKINDEX.tar.gz"
  echo "==> [sign/alpine] Published signed ${dst}/APKINDEX.tar.gz"
}

sign_apt() {
  # Stage dir: staging/apt/<distro>/<codename>
  local rel="$1"
  local stage="${STAGING_DIR}/${rel}"
  IFS='/' read -r _ distro codename <<< "${rel}"
  local dst="${PUBLIC_DIR}/apt/${distro}/dists/${codename}"
  local gnupg_home="${KEYS_DIR}/gnupg"

  [ -d "${gnupg_home}" ] || { echo "ERROR: Missing GPG dir ${gnupg_home}" >&2; exit 1; }
  [ -f "${stage}/Release" ] || return 0

  echo "==> [sign/apt] Signing ${distro}/${codename} Release -> InRelease & Release.gpg (offline rootless podman)"
  local work_dir
  work_dir="$(mktemp -d)"
  trap 'rm -rf "${work_dir}"' RETURN
  install -m 0644 "${stage}/Release" "${work_dir}/Release"

  "${PODMAN_COMMON[@]}" \
    -v "${work_dir}:/work:rw" \
    -v "${gnupg_home}:/keys/gnupg:ro" \
    "${APT_TOOLS_IMAGE}" \
    sh -eu -c '
      cp -a /keys/gnupg /tmp/gnupg
      chmod 700 /tmp/gnupg
      export GNUPGHOME=/tmp/gnupg
      gpg --batch --yes --digest-algo SHA256 --clearsign -o /work/InRelease /work/Release
      gpg --batch --yes --digest-algo SHA256 --armor --detach-sign -o /work/Release.gpg /work/Release
      chmod 644 /work/InRelease /work/Release.gpg
    '

  install -m 0644 "${work_dir}/InRelease" "${dst}/InRelease.tmp"
  install -m 0644 "${work_dir}/Release.gpg" "${dst}/Release.gpg.tmp"
  mv -f "${dst}/InRelease.tmp" "${dst}/InRelease"
  mv -f "${dst}/Release.gpg.tmp" "${dst}/Release.gpg"

  rm -rf "${work_dir}"
  trap - RETURN
  rm -f "${stage}/Release"
  echo "==> [sign/apt] Published signed ${dst}/InRelease & Release.gpg"
}

# Scan staging/ for all pending staged indexes
found=0

while IFS= read -r f; do
  found=1
  dir="${f%/*}"
  rel="${dir#"${STAGING_DIR}/"}"
  sign_openwrt "${rel}"
done < <(find "${STAGING_DIR}/openwrt" -type f -name 'packages.adb' 2>/dev/null | sort || true)

while IFS= read -r f; do
  found=1
  dir="${f%/*}"
  rel="${dir#"${STAGING_DIR}/"}"
  sign_alpine "${rel}"
done < <(find "${STAGING_DIR}/alpine" -type f -name 'APKINDEX.tar.gz' 2>/dev/null | sort || true)

while IFS= read -r f; do
  found=1
  dir="${f%/*}"
  rel="${dir#"${STAGING_DIR}/"}"
  sign_apt "${rel}"
done < <(find "${STAGING_DIR}/apt" -type f -name 'Release' 2>/dev/null | sort || true)

if [ "${found}" -eq 0 ]; then
  echo "==> [sign] No staged indexes pending signature in ${STAGING_DIR}"
fi
