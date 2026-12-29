#!/usr/bin/env bash
set -euo pipefail

# Pre-pull / build offline container images into BOTH pkg-indexer and pkg-signer
# rootless Podman stores. Run as root (uses sudo -u) during initial VPS setup
# or whenever you want to refresh base images.
#
# Usage:
#   sudo vps/prepare-images.sh            # OpenWrt 25.12 only (alpine:3.23)
#   sudo vps/prepare-images.sh --all      # Also build Alpine v2 & APT tools images

BUILD_ALL=0
if [ "${1:-}" = "--all" ]; then
  BUILD_ALL=1
fi

run_as_user() {
  local user="$1"
  shift
  local uid
  uid="$(id -u "${user}")"
  local rt="/tmp/podman-prep-${uid}"
  mkdir -p "${rt}"
  chown "${user}:${user}" "${rt}"
  chmod 700 "${rt}"
  (
    cd /tmp
    sudo -u "${user}" env XDG_RUNTIME_DIR="${rt}" HOME="$(eval echo "~${user}")" "$@"
  )
}

for u in pkg-indexer pkg-signer; do
  echo "==> [${u}] Pulling docker.io/library/alpine:3.23 (OpenWrt 25.12 APK v3)"
  run_as_user "${u}" podman --cgroup-manager=cgroupfs pull docker.io/library/alpine:3.23

  if [ "${BUILD_ALL}" -eq 1 ]; then
    echo "==> [${u}] Building localhost/pkg-alpine-tools:3.22"
    run_as_user "${u}" podman --cgroup-manager=cgroupfs build --isolation=chroot -t localhost/pkg-alpine-tools:3.22 - <<'EOF'
FROM docker.io/library/alpine:3.22
RUN apk add --no-cache abuild
EOF

    echo "==> [${u}] Building localhost/pkg-apt-tools:bookworm"
    run_as_user "${u}" podman --cgroup-manager=cgroupfs build --isolation=chroot -t localhost/pkg-apt-tools:bookworm - <<'EOF'
FROM docker.io/library/debian:bookworm-slim
RUN apt-get update && apt-get install -y --no-install-recommends reprepro gnupg && rm -rf /var/lib/apt/lists/*
EOF
  fi
done

echo "==> Done! Images are cached locally for offline (--pull=never --network=none) execution."
