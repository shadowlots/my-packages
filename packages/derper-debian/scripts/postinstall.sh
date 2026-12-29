#!/bin/sh
set -e

# Create dedicated unprivileged system user/group for derper
if ! getent group derper >/dev/null 2>&1; then
  addgroup --system derper >/dev/null 2>&1 || groupadd -r derper
fi
if ! getent passwd derper >/dev/null 2>&1; then
  adduser --system --ingroup derper --no-create-home --home /nonexistent --shell /usr/sbin/nologin derper >/dev/null 2>&1 \
    || useradd -r -g derper -M -d /nonexistent -s /usr/sbin/nologin derper
fi

# Ensure derper can read /etc/derper/certs (root:derper, 0750; keys 0640)
if [ -d /etc/derper ]; then
  chown root:derper /etc/derper
  chmod 0750 /etc/derper
fi
if [ -d /etc/derper/certs ]; then
  chown root:derper /etc/derper/certs
  chmod 0750 /etc/derper/certs
  find /etc/derper/certs -maxdepth 1 -type f -name '*.key' -exec chown root:derper {} + -exec chmod 0640 {} +
  find /etc/derper/certs -maxdepth 1 -type f \( -name '*.crt' -o -name '*.pem' \) -exec chown root:derper {} + -exec chmod 0644 {} +
fi

# Migrate existing state dir ownership if upgrading from root-run derper
if [ -d /var/lib/derper ]; then
  chown -R derper:derper /var/lib/derper
  chmod 0750 /var/lib/derper
fi

if [ -d /run/systemd/system ]; then
  systemctl daemon-reload >/dev/null 2>&1 || true
  # Smoothly restart if already running (e.g. during unattended-upgrades)
  if systemctl is-active --quiet derper.service; then
    systemctl restart derper.service >/dev/null 2>&1 || true
  fi
fi
