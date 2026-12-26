#!/usr/bin/env bash
# Deploy spin-letter (HTTP server + mail worker) to a Vultr dojo host via Podman Quadlet.
#
#   SSH_HOST=70.34.246.207 deploy/deploy.sh          # dojo-staging
#   SSH_HOST=64.176.71.143 deploy/deploy.sh          # dojo-production
#   SSH_HOST=64.176.71.143 deploy/deploy.sh --rollback
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

: "${SSH_HOST:?Set SSH_HOST (e.g. 70.34.246.207 for dojo-staging or 64.176.71.143 for dojo-production)}"
SSH_USER="${SSH_USER:-root}"
SSH_PORT="${SSH_PORT:-22}"
SSH_KEY="${SSH_KEY:-$HOME/.ssh/id_ed25519}"
APP_DIR="/root/app/spin-letter"
REMOTE="${SSH_USER}@${SSH_HOST}"
SSH_OPTS=(-i "$SSH_KEY" -p "$SSH_PORT" -o ConnectTimeout=10)

if [ "${1:-}" = "--rollback" ]; then
  ssh "${SSH_OPTS[@]}" "$REMOTE" "
    podman image exists localhost/spin-letter:previous && podman tag localhost/spin-letter:previous localhost/spin-letter:current
    systemctl restart spin-letter spin-letter-worker
    systemctl --no-pager --lines=0 status spin-letter spin-letter-worker
  "
  exit 0
fi

REV="$(git rev-parse --short HEAD 2>/dev/null || echo dev)"
IMAGE="localhost/spin-letter:${REV}"

podman build --platform linux/amd64 -f deploy/Dockerfile.native --build-arg REVISION="$REV" -t "$IMAGE" .
podman save "$IMAGE" | gzip -1 | ssh "${SSH_OPTS[@]}" "$REMOTE" "gunzip | podman load"

ssh "${SSH_OPTS[@]}" "$REMOTE" "mkdir -p $APP_DIR/data /root/backups/sqlite/spin-letter /etc/containers/systemd"
scp -i "$SSH_KEY" -P "$SSH_PORT" deploy/spin-letter.container deploy/spin-letter-worker.container "$REMOTE:/etc/containers/systemd/"

ssh "${SSH_OPTS[@]}" "$REMOTE" "
  if [ -f $APP_DIR/data/spin-letter.sqlite3 ]; then
    cp $APP_DIR/data/spin-letter.sqlite3 /root/backups/sqlite/spin-letter/spin-letter-\$(date -u +%Y%m%dT%H%M%SZ).sqlite3
    ls -1t /root/backups/sqlite/spin-letter/*.sqlite3 | tail -n +21 | xargs -r rm -f
  fi
  if podman image exists localhost/spin-letter:current; then
    podman tag localhost/spin-letter:current localhost/spin-letter:previous
  fi
  podman tag $IMAGE localhost/spin-letter:current
  if [ ! -f $APP_DIR/spin-letter.env ]; then
    echo 'Missing $APP_DIR/spin-letter.env (copy from .env.example first)' >&2
    exit 1
  fi
  podman run --rm --env-file $APP_DIR/spin-letter.env -v $APP_DIR/data:/data:Z localhost/spin-letter:current spin-letter migrate
  systemctl daemon-reload
  systemctl enable --now spin-letter spin-letter-worker
  systemctl restart spin-letter spin-letter-worker
  sleep 1
  curl -fsS http://127.0.0.1:4108/health
  echo ' deployed spin-letter ($REV)'
"
