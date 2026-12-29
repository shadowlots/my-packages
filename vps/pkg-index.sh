#!/usr/bin/env bash
set -euo pipefail

# Runs as: pkg-indexer (NO access to /srv/pkg-repo/keys, NO network)
# Parses untrusted incoming packages and writes unsigned/staged indexes to staging/.

umask 0002

BASE_DIR="${BASE_DIR:-/srv/pkg-repo}"
INCOMING_DIR="${BASE_DIR}/incoming"
STAGING_DIR="${BASE_DIR}/staging"
PUBLIC_DIR="${BASE_DIR}/public"
STATE_DIR="${BASE_DIR}/state"
LOCK_FILE="${STATE_DIR}/.index.lock"
TRIGGER_FILE="${INCOMING_DIR}/.ingest-trigger"

OPENWRT_APK_IMAGE="${OPENWRT_APK_IMAGE:-docker.io/library/alpine:3.23}"
ALPINE_TOOLS_IMAGE="${ALPINE_TOOLS_IMAGE:-localhost/pkg-alpine-tools:3.22}"
APT_TOOLS_IMAGE="${APT_TOOLS_IMAGE:-localhost/pkg-apt-tools:bookworm}"
REPO_ORIGIN="${REPO_ORIGIN:-personal-repo}"
REPO_LABEL="${REPO_LABEL:-personal-repo}"

MAX_PKG_SIZE_MB="${MAX_PKG_SIZE_MB:-200}"
ALLOWED_PACKAGES="${ALLOWED_PACKAGES:-}"

PODMAN_COMMON=(
  podman --cgroup-manager=cgroupfs run --rm
  --cgroups=disabled
  --pull=never
  --network=none
  --read-only
  --cap-drop=ALL
  --security-opt=no-new-privileges
  --tmpfs /tmp:rw,noexec,nosuid,size=64m
)

mkdir -p "${STAGING_DIR}" "${PUBLIC_DIR}" "${STATE_DIR}"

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

index_openwrt() {
  # Expected target-path: openwrt/<release>/<arch>
  local rel="$1"
  local src="${INCOMING_DIR}/${rel}"
  local dst="${PUBLIC_DIR}/${rel}"
  local stage="${STAGING_DIR}/${rel}"

  shopt -s nullglob
  local pkgs=("${src}"/*.apk)
  shopt -u nullglob
  if [ "${#pkgs[@]}" -eq 0 ]; then
    echo "==> [index/openwrt] No .apk files in ${src}, skipping."
    return 0
  fi

  mkdir -p "${dst}" "${stage}"
  chmod 2775 "${dst}"
  chmod 2770 "${stage}"

  echo "==> [index/openwrt] Staging ${#pkgs[@]} package(s) into ${dst}"
  for f in "${pkgs[@]}"; do
    validate_package_file "$f"
    install -m 0644 "$f" "${dst}/$(basename "$f")"
  done

  # Generate an ephemeral throwaway staging keypair (NOT the production key) so
  # apk adbsign in pkg-signer can strictly verify the handoff before re-signing.
  local tmp_key_dir
  tmp_key_dir="$(mktemp -d)"
  trap 'rm -rf "${tmp_key_dir}"' RETURN
  openssl ecparam -name prime256v1 -genkey -noout -out "${tmp_key_dir}/staging.pem"
  chmod 600 "${tmp_key_dir}/staging.pem"
  openssl pkey -in "${tmp_key_dir}/staging.pem" -pubout -out "${stage}/staging.pub"
  chmod 640 "${stage}/staging.pub"

  "${PODMAN_COMMON[@]}" \
    -v "${dst}:/repo:ro" \
    -v "${stage}:/stage:rw" \
    -v "${tmp_key_dir}/staging.pem:/tmp-key/staging.pem:ro" \
    "${OPENWRT_APK_IMAGE}" \
    sh -eu -c '
      cd /repo
      apk mkndx \
        --allow-untrusted \
        --sign-key /tmp-key/staging.pem \
        --output /stage/packages.adb.tmp \
        *.apk
      chmod 660 /stage/packages.adb.tmp
      mv -f /stage/packages.adb.tmp /stage/packages.adb
    '

  rm -rf "${tmp_key_dir}"
  trap - RETURN
  rm -f "${pkgs[@]}"
  echo "==> [index/openwrt] Staged ${stage}/packages.adb for signing"
}

index_alpine() {
  # Expected target-path: alpine/<branch>/<arch>
  local rel="$1"
  local src="${INCOMING_DIR}/${rel}"
  local dst="${PUBLIC_DIR}/${rel}"
  local stage="${STAGING_DIR}/${rel}"
  local arch="${rel##*/}"

  shopt -s nullglob
  local pkgs=("${src}"/*.apk)
  shopt -u nullglob
  if [ "${#pkgs[@]}" -eq 0 ]; then
    echo "==> [index/alpine] No .apk files in ${src}, skipping."
    return 0
  fi

  mkdir -p "${dst}" "${stage}"
  chmod 2775 "${dst}"
  chmod 2770 "${stage}"

  echo "==> [index/alpine] Staging ${#pkgs[@]} package(s) into ${dst}"
  for f in "${pkgs[@]}"; do
    validate_package_file "$f"
    install -m 0644 "$f" "${dst}/$(basename "$f")"
  done

  "${PODMAN_COMMON[@]}" \
    -v "${dst}:/repo:ro" \
    -v "${stage}:/stage:rw" \
    -e "ARCH=${arch}" \
    "${ALPINE_TOOLS_IMAGE}" \
    sh -eu -c '
      cd /repo
      apk index --allow-untrusted --rewrite-arch "${ARCH}" -o /stage/APKINDEX.tar.gz.tmp *.apk
      chmod 660 /stage/APKINDEX.tar.gz.tmp
      mv -f /stage/APKINDEX.tar.gz.tmp /stage/APKINDEX.tar.gz
    '

  rm -f "${pkgs[@]}"
  echo "==> [index/alpine] Staged ${stage}/APKINDEX.tar.gz for signing"
}

index_apt() {
  # Expected target-path: apt/<distro>/<codename>/<arch>
  local rel="$1"
  local src="${INCOMING_DIR}/${rel}"

  IFS='/' read -r _ distro codename _arch <<< "${rel}"
  if [ -z "${distro:-}" ] || [ -z "${codename:-}" ]; then
    echo "ERROR: Invalid apt target-path '${rel}', expected apt/<distro>/<codename>/<arch>" >&2
    exit 1
  fi

  shopt -s nullglob
  local pkgs=("${src}"/*.deb)
  shopt -u nullglob
  if [ "${#pkgs[@]}" -eq 0 ]; then
    echo "==> [index/apt] No .deb files in ${src}, skipping."
    return 0
  fi

  local repo_base="${STATE_DIR}/apt/${distro}"
  local repo_out="${PUBLIC_DIR}/apt/${distro}"
  local stage="${STAGING_DIR}/apt/${distro}/${codename}"
  mkdir -p "${repo_base}/conf" "${repo_out}" "${stage}"
  chmod 2775 "${repo_out}"
  chmod 2770 "${stage}"

  # Notice: NO SignWith here! pkg-indexer generates unsigned Release only.
  if ! grep -qx "Codename: ${codename}" "${repo_base}/conf/distributions" 2>/dev/null; then
    cat >> "${repo_base}/conf/distributions" <<EOF

Origin: ${REPO_ORIGIN}
Label: ${REPO_LABEL}
Suite: ${codename}
Codename: ${codename}
Architectures: amd64 arm64
Components: main
Description: Personal APT repository (${distro}/${codename})
EOF
  fi

  local deb_names=()
  for deb in "${pkgs[@]}"; do
    validate_package_file "${deb}"
    deb_names+=("$(basename "${deb}")")
  done

  echo "==> [index/apt] Indexing ${#pkgs[@]} package(s) into ${distro}/${codename} (unsigned)"
  "${PODMAN_COMMON[@]}" \
    -v "${src}:/incoming:ro" \
    -v "${repo_base}:/state:rw" \
    -v "${repo_out}:/public:rw" \
    -e "CODENAME=${codename}" \
    "${APT_TOOLS_IMAGE}" \
    sh -eu -c '
      for name in "$@"; do
        reprepro -b /state --outdir /public includedeb "${CODENAME}" "/incoming/${name}"
      done
    ' -- "${deb_names[@]}"

  install -m 0660 "${repo_out}/dists/${codename}/Release" "${stage}/Release"
  rm -f "${pkgs[@]}"
  echo "==> [index/apt] Staged ${stage}/Release for signing"
}

dispatch_target() {
  local rel="${1#/}"
  rel="${rel%/}"
  validate_relpath "${rel}"

  local kind="${rel%%/*}"
  case "${kind}" in
    openwrt) index_openwrt "${rel}" ;;
    alpine)  index_alpine "${rel}" ;;
    apt)     index_apt "${rel}" ;;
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
  mapfile -t dirs < <(find "${INCOMING_DIR}" -type f \( -name '*.apk' -o -name '*.deb' \) ! -name '.*' -printf '%h\n' | sort -u)
  if [ "${#dirs[@]}" -eq 0 ]; then
    echo "==> [index] No pending packages in ${INCOMING_DIR}"
  else
    for d in "${dirs[@]}"; do
      rel="${d#"${INCOMING_DIR}/"}"
      dispatch_target "${rel}"
    done
  fi
fi

rm -f "${TRIGGER_FILE}"
