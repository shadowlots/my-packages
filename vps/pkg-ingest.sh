#!/usr/bin/env bash
set -euo pipefail

BASE_DIR="${BASE_DIR:-/srv/pkg-repo}"
INCOMING_DIR="${BASE_DIR}/incoming"
PUBLIC_DIR="${BASE_DIR}/public"
KEYS_DIR="${BASE_DIR}/keys"
STATE_DIR="${BASE_DIR}/state"
LOCK_FILE="${STATE_DIR}/.ingest.lock"
TRIGGER_FILE="${INCOMING_DIR}/.ingest-trigger"

OPENWRT_APK_IMAGE="${OPENWRT_APK_IMAGE:-alpine:3.23}"
ALPINE_APK_IMAGE="${ALPINE_APK_IMAGE:-alpine:3.22}"
REPO_ORIGIN="${REPO_ORIGIN:-personal-repo}"
REPO_LABEL="${REPO_LABEL:-personal-repo}"

# Optional guardrails
MAX_PKG_SIZE_MB="${MAX_PKG_SIZE_MB:-200}"
# Space-separated package filename prefixes (e.g. "tailscale mytool"); empty disables allowlist
ALLOWED_PACKAGES="${ALLOWED_PACKAGES:-}"

mkdir -p "${INCOMING_DIR}" "${PUBLIC_DIR}" "${STATE_DIR}"

# Serialize all ingest runs to prevent concurrent index corruption
exec 200>"${LOCK_FILE}"
flock -x 200

validate_relpath() {
  local p="$1"
  if [[ "$p" == *".."* ]] || [[ "$p" == /* ]] || [[ ! "$p" =~ ^[a-zA-Z0-9._/-]+$ ]]; then
    echo "ERROR: Invalid target path: ${p}" >&2
    exit 1
  fi
}

validate_package_file() {
  local f="$1"
  local base size_bytes max_bytes
  base="$(basename "$f")"
  size_bytes="$(stat -c%s "$f")"
  max_bytes="$((MAX_PKG_SIZE_MB * 1024 * 1024))"

  if [ "${size_bytes}" -gt "${max_bytes}" ]; then
    echo "ERROR: Package ${base} exceeds MAX_PKG_SIZE_MB (${MAX_PKG_SIZE_MB} MB)" >&2
    exit 1
  fi

  if [ -n "${ALLOWED_PACKAGES}" ]; then
    local matched=0
    local prefix
    for prefix in ${ALLOWED_PACKAGES}; do
      if [[ "${base}" == "${prefix}-"* ]] || [[ "${base}" == "${prefix}_"* ]]; then
        matched=1
        break
      fi
    done
    if [ "${matched}" -ne 1 ]; then
      echo "ERROR: Package ${base} is not in ALLOWED_PACKAGES (${ALLOWED_PACKAGES})" >&2
      exit 1
    fi
  fi
}

ingest_openwrt() {
  # Expected target-path: openwrt/<release>/<arch>
  local rel="$1"
  local src="${INCOMING_DIR}/${rel}"
  local dst="${PUBLIC_DIR}/${rel}"
  local priv_key="${KEYS_DIR}/openwrt-apk-v3.pem"

  [ -f "${priv_key}" ] || { echo "ERROR: Missing OpenWrt key ${priv_key} (run init-keys.sh first)" >&2; exit 1; }

  shopt -s nullglob
  local pkgs=("${src}"/*.apk)
  shopt -u nullglob
  if [ "${#pkgs[@]}" -eq 0 ]; then
    echo "==> [openwrt] No .apk files in ${src}, skipping."
    return 0
  fi

  mkdir -p "${dst}"
  echo "==> [openwrt] Ingesting ${#pkgs[@]} package(s) into ${dst}"

  local staged_names=()
  for f in "${pkgs[@]}"; do
    validate_package_file "$f"
    local base
    base="$(basename "$f")"
    install -m 0644 "$f" "${dst}/${base}"
    staged_names+=("${base}")
  done

  # Sign newly uploaded .apk files and atomically rebuild packages.adb with apk-tools v3
  docker run --rm \
    -v "${dst}:/repo" \
    -v "${priv_key}:/keys/sign.pem:ro" \
    "${OPENWRT_APK_IMAGE}" \
    sh -eu -c '
      cd /repo
      for f in "$@"; do
        echo "    adbsign: $f"
        apk adbsign --reset-signatures --sign-key /keys/sign.pem "$f"
        chmod 644 "$f"
      done
      echo "    mkndx: packages.adb"
      apk mkndx \
        --allow-untrusted \
        --sign-key /keys/sign.pem \
        --output packages.adb.tmp \
        *.apk
      chmod 644 packages.adb.tmp
      mv -f packages.adb.tmp packages.adb
    ' -- "${staged_names[@]}"

  rm -f "${pkgs[@]}"
  echo "==> [openwrt] Published ${dst}/packages.adb"
}

ingest_alpine() {
  # Expected target-path: alpine/<branch>/<arch>
  local rel="$1"
  local src="${INCOMING_DIR}/${rel}"
  local dst="${PUBLIC_DIR}/${rel}"
  local priv_key="${KEYS_DIR}/alpine-apk-v2.rsa"
  local pub_key_name
  pub_key_name="$(basename "$(ls "${PUBLIC_DIR}/keys/"*-alpine.rsa.pub 2>/dev/null | head -n1 || echo "personal-repo-alpine.rsa.pub")")"

  [ -f "${priv_key}" ] || { echo "ERROR: Missing Alpine key ${priv_key} (run init-keys.sh first)" >&2; exit 1; }

  shopt -s nullglob
  local pkgs=("${src}"/*.apk)
  shopt -u nullglob
  if [ "${#pkgs[@]}" -eq 0 ]; then
    echo "==> [alpine] No .apk files in ${src}, skipping."
    return 0
  fi

  mkdir -p "${dst}"
  echo "==> [alpine] Ingesting ${#pkgs[@]} package(s) into ${dst}"
  for f in "${pkgs[@]}"; do
    validate_package_file "$f"
    install -m 0644 "$f" "${dst}/$(basename "$f")"
  done

  docker run --rm \
    -v "${dst}:/repo" \
    -v "${priv_key}:/keys/${pub_key_name%.pub}:ro" \
    -e "SIGN_KEY=/keys/${pub_key_name%.pub}" \
    "${ALPINE_APK_IMAGE}" \
    sh -eu -c '
      apk add --no-cache abuild >/dev/null
      cd /repo
      apk index --allow-untrusted --rewrite-arch "$(basename /repo)" -o APKINDEX.tar.gz.tmp *.apk
      abuild-sign -k "${SIGN_KEY}" APKINDEX.tar.gz.tmp
      chmod 644 APKINDEX.tar.gz.tmp
      mv -f APKINDEX.tar.gz.tmp APKINDEX.tar.gz
    '

  rm -f "${pkgs[@]}"
  echo "==> [alpine] Published ${dst}/APKINDEX.tar.gz"
}

ingest_apt() {
  # Expected target-path: apt/<distro>/<codename>/<arch>
  local rel="$1"
  local src="${INCOMING_DIR}/${rel}"

  IFS='/' read -r _ distro codename _arch <<< "${rel}"
  if [ -z "${distro:-}" ] || [ -z "${codename:-}" ]; then
    echo "ERROR: Invalid apt target-path '${rel}', expected apt/<distro>/<codename>/<arch>" >&2
    exit 1
  fi

  command -v reprepro >/dev/null 2>&1 || { echo "ERROR: reprepro not installed on host" >&2; exit 1; }
  command -v gpg >/dev/null 2>&1 || { echo "ERROR: gpg not installed on host" >&2; exit 1; }

  shopt -s nullglob
  local pkgs=("${src}"/*.deb)
  shopt -u nullglob
  if [ "${#pkgs[@]}" -eq 0 ]; then
    echo "==> [apt] No .deb files in ${src}, skipping."
    return 0
  fi

  local gnupg_home="${KEYS_DIR}/gnupg"
  local key_id
  key_id="$(GNUPGHOME="${gnupg_home}" gpg --list-secret-keys --with-colons | awk -F: '/^fpr:/ {print $10; exit}')"
  [ -n "${key_id}" ] || { echo "ERROR: No GPG secret key found in ${gnupg_home}" >&2; exit 1; }

  local repo_base="${STATE_DIR}/apt/${distro}"
  local repo_out="${PUBLIC_DIR}/apt/${distro}"
  mkdir -p "${repo_base}/conf" "${repo_out}"

  if ! grep -qx "Codename: ${codename}" "${repo_base}/conf/distributions" 2>/dev/null; then
    cat >> "${repo_base}/conf/distributions" <<EOF

Origin: ${REPO_ORIGIN}
Label: ${REPO_LABEL}
Suite: ${codename}
Codename: ${codename}
Architectures: amd64 arm64
Components: main
Description: Personal APT repository (${distro}/${codename})
SignWith: ${key_id}
EOF
  fi

  echo "==> [apt] Ingesting ${#pkgs[@]} package(s) into ${distro}/${codename}"
  for deb in "${pkgs[@]}"; do
    validate_package_file "${deb}"
    GNUPGHOME="${gnupg_home}" reprepro \
      -b "${repo_base}" \
      --outdir "${repo_out}" \
      includedeb "${codename}" "${deb}"
  done

  rm -f "${pkgs[@]}"
  echo "==> [apt] Published ${repo_out}/dists/${codename}"
}

dispatch_target() {
  local rel="${1#/}"
  rel="${rel%/}"
  validate_relpath "${rel}"

  local kind="${rel%%/*}"
  case "${kind}" in
    openwrt) ingest_openwrt "${rel}" ;;
    alpine)  ingest_alpine "${rel}" ;;
    apt)     ingest_apt "${rel}" ;;
    *)
      echo "ERROR: Unsupported target kind '${kind}' in '${rel}'" >&2
      exit 1
      ;;
  esac
}

if [ "$#" -gt 0 ]; then
  for target in "$@"; do
    dispatch_target "${target}"
  done
else
  # Auto-discover all subdirectories under incoming/ that contain package files
  mapfile -t dirs < <(find "${INCOMING_DIR}" -type f \( -name '*.apk' -o -name '*.deb' \) ! -name '.*' -printf '%h\n' | sort -u)
  if [ "${#dirs[@]}" -eq 0 ]; then
    echo "==> No pending packages in ${INCOMING_DIR}"
  else
    for d in "${dirs[@]}"; do
      rel="${d#"${INCOMING_DIR}/"}"
      dispatch_target "${rel}"
    done
  fi
fi

# Clean up trigger file if present
rm -f "${TRIGGER_FILE}"
