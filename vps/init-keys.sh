#!/usr/bin/env bash
set -euo pipefail

BASE_DIR="${BASE_DIR:-/srv/pkg-repo}"
KEY_NAME="${KEY_NAME:-personal-repo}"
GPG_REAL_NAME="${GPG_REAL_NAME:-Personal Package Repo}"
GPG_EMAIL="${GPG_EMAIL:-repo@localhost}"

KEYS_DIR="${BASE_DIR}/keys"
PUBLIC_KEYS_DIR="${BASE_DIR}/public/keys"
GNUPG_HOME="${KEYS_DIR}/gnupg"

mkdir -p \
  "${BASE_DIR}/incoming" \
  "${BASE_DIR}/public" \
  "${PUBLIC_KEYS_DIR}" \
  "${KEYS_DIR}" \
  "${BASE_DIR}/state/apt"

chmod 700 "${KEYS_DIR}"

echo "==> [1/3] OpenWrt 25.12+ APK v3 signing key (ECDSA P-256)"
OPENWRT_PRIV="${KEYS_DIR}/openwrt-apk-v3.pem"
OPENWRT_PUB="${PUBLIC_KEYS_DIR}/${KEY_NAME}-openwrt.pem"
if [ ! -f "${OPENWRT_PRIV}" ]; then
  openssl ecparam -name prime256v1 -genkey -noout -out "${OPENWRT_PRIV}"
  chmod 600 "${OPENWRT_PRIV}"
  openssl pkey -in "${OPENWRT_PRIV}" -pubout -out "${OPENWRT_PUB}"
  chmod 644 "${OPENWRT_PUB}"
  echo "    Created ${OPENWRT_PRIV} -> ${OPENWRT_PUB}"
else
  echo "    Already exists: ${OPENWRT_PRIV} (skipped)"
fi

echo "==> [2/3] Alpine APK v2 signing key (RSA 2048)"
ALPINE_PRIV="${KEYS_DIR}/alpine-apk-v2.rsa"
ALPINE_PUB="${PUBLIC_KEYS_DIR}/${KEY_NAME}-alpine.rsa.pub"
if [ ! -f "${ALPINE_PRIV}" ]; then
  openssl genrsa -out "${ALPINE_PRIV}" 2048
  chmod 600 "${ALPINE_PRIV}"
  openssl rsa -in "${ALPINE_PRIV}" -pubout -out "${ALPINE_PUB}"
  chmod 644 "${ALPINE_PUB}"
  echo "    Created ${ALPINE_PRIV} -> ${ALPINE_PUB}"
else
  echo "    Already exists: ${ALPINE_PRIV} (skipped)"
fi

echo "==> [3/3] APT GPG signing key (RSA 4096, unattended)"
APT_PUB_ASC="${PUBLIC_KEYS_DIR}/${KEY_NAME}-apt.asc"
APT_PUB_GPG="${PUBLIC_KEYS_DIR}/${KEY_NAME}-apt.gpg"
if command -v gpg >/dev/null 2>&1; then
  mkdir -p "${GNUPG_HOME}"
  chmod 700 "${GNUPG_HOME}"
  if [ -z "$(GNUPGHOME="${GNUPG_HOME}" gpg --list-secret-keys --with-colons 2>/dev/null | grep '^sec:')" ]; then
    GNUPGHOME="${GNUPG_HOME}" gpg --batch --gen-key <<EOF
%no-protection
Key-Type: RSA
Key-Length: 4096
Name-Real: ${GPG_REAL_NAME}
Name-Email: ${GPG_EMAIL}
Expire-Date: 0
%commit
EOF
    GNUPGHOME="${GNUPG_HOME}" gpg --armor --export "${GPG_EMAIL}" > "${APT_PUB_ASC}"
    GNUPGHOME="${GNUPG_HOME}" gpg --export "${GPG_EMAIL}" > "${APT_PUB_GPG}"
    chmod 644 "${APT_PUB_ASC}" "${APT_PUB_GPG}"
    echo "    Created GPG key -> ${APT_PUB_ASC}, ${APT_PUB_GPG}"
  else
    echo "    GPG secret key already exists in ${GNUPG_HOME} (skipped)"
  fi
else
  echo "    WARNING: gpg not found on host; install gnupg and re-run if you need APT repos."
fi

echo ""
echo "==> Done! Public keys exported to ${PUBLIC_KEYS_DIR}:"
ls -lh "${PUBLIC_KEYS_DIR}"
