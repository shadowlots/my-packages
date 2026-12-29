#!/bin/sh
set -e

if [ -d /run/systemd/system ]; then
  systemctl daemon-reload >/dev/null 2>&1 || true
  # Smoothly restart if already running (e.g. during unattended-upgrades)
  if systemctl is-active --quiet derper.service; then
    systemctl restart derper.service >/dev/null 2>&1 || true
  fi
fi
