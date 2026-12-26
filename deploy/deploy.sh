#!/usr/bin/env bash
# Builds spin-letter and releases it, as a web server and a mail worker, to a dojo host.
#
#   deploy/deploy.sh staging               # settings from .env.deploy-staging
#   deploy/deploy.sh production            # settings from .env.deploy-production
#   deploy/deploy.sh staging --rollback    # back to the release before
#
# Settings (a file Git ignores, or the environment):
#   SSH_HOST, SSH_USER (root), SSH_PORT (22), SSH_KEY (~/.ssh/id_ed25519)
#   PUBLIC_HOST          the name visitors use, such as subscribe.rubyspins.org
#   EDGE_CERT, EDGE_KEY  its TLS pair, as paths inside the host's edge-nginx container
#   IMAGE                an image built before, to release it again without a build
#
# The host's own bin/deploy releases each unit: it waits for the unit and puts the old image
# back when that fails. The app's settings and DKIM key stay on the host.
set -euo pipefail

TARGET=${1:?usage: deploy/deploy.sh staging|production [--rollback]}
cd "$(dirname "$0")/.."
SETTINGS=".env.deploy-$TARGET"
# shellcheck disable=SC1090
if [ -f "$SETTINGS" ]; then set -a; . "./$SETTINGS"; set +a; fi
: "${SSH_HOST:?Set SSH_HOST or create $SETTINGS}"
REMOTE="${SSH_USER:-root}@$SSH_HOST"
SSH_OPTS=(-i "${SSH_KEY:-$HOME/.ssh/id_ed25519}" -p "${SSH_PORT:-22}" -o ConnectTimeout=10)
APP=/root/app/spin-letter
EDGE=/root/edge/bin

if [ "${2:-}" = "--rollback" ]; then
  ssh "${SSH_OPTS[@]}" "$REMOTE" "$EDGE/deploy spin-letter --rollback && $EDGE/deploy spin-letter-worker --rollback"
  exit 0
fi

: "${PUBLIC_HOST:?Set PUBLIC_HOST}" "${EDGE_CERT:?Set EDGE_CERT}" "${EDGE_KEY:?Set EDGE_KEY}"
[ -z "$(git status --porcelain)" ] || { echo "Uncommitted changes; deploy a commit." >&2; exit 1; }
REV=$(git rev-parse --short HEAD)
BUILT=${IMAGE:-}
IMAGE=${BUILT:-localhost/spin-letter:$REV}

ssh "${SSH_OPTS[@]}" "$REMOTE" "test -f $APP/spin-letter.env" ||
  { echo "No $APP/spin-letter.env on the host yet: see README.md." >&2; exit 1; }

[ -n "$BUILT" ] || podman build --platform linux/amd64 -f deploy/Dockerfile.native --build-arg REVISION="$REV" -t "$IMAGE" .
podman save "$IMAGE" | gzip -1 | ssh "${SSH_OPTS[@]}" "$REMOTE" "gunzip | podman load"

STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE"' EXIT
cp deploy/spin-letter.container deploy/spin-letter-worker.container "$STAGE/"
sed -e "s#@HOST@#$PUBLIC_HOST#g" -e "s#@CERT@#$EDGE_CERT#g" -e "s#@KEY@#$EDGE_KEY#g" \
  deploy/nginx.site.conf.template > "$STAGE/nginx.site.conf"
COPYFILE_DISABLE=1 tar --no-xattrs -C "$STAGE" -cf - . | ssh "${SSH_OPTS[@]}" "$REMOTE" "mkdir -p $APP/incoming && tar -C $APP/incoming -xf -"

ssh "${SSH_OPTS[@]}" "$REMOTE" bash -s -- "$IMAGE" "$APP" "$EDGE" <<'REMOTE_SCRIPT'
set -euo pipefail
image=$1 app=$2 edge=$3
db=$app/data/spin-letter.sqlite3
install -d -o 1000 -g 1000 -m 700 "$app/data"
if [ -f "$db" ]; then
  install -d -m 700 "$app/backups"
  sqlite3 "$db" ".backup '$app/backups/spin-letter-$(date -u +%Y%m%dT%H%M%SZ).sqlite3'"
  find "$app/backups" -name '*.sqlite3' | sort -r | tail -n +11 | xargs -r rm -f
fi
# This script is read from stdin, so its commands must not read it.
podman run --rm --env-file "$app/spin-letter.env" -v "$app/data:/data:z" "$image" spin-letter migrate < /dev/null
"$edge/deploy" spin-letter "$image" "$app/incoming/spin-letter.container" < /dev/null
"$edge/deploy" spin-letter-worker "$image" "$app/incoming/spin-letter-worker.container" < /dev/null
"$edge/site" install spin-letter "$app/incoming/nginx.site.conf" < /dev/null
rm -rf "$app/incoming"
REMOTE_SCRIPT

# Another site may answer for the name, so the body counts too.
health=$(curl -fsS --retry 5 --retry-delay 2 --retry-all-errors "https://$PUBLIC_HOST/health")
[ "$health" = ok ] || { echo "https://$PUBLIC_HOST/health is not spin-letter's." >&2; exit 1; }
echo "$IMAGE answers at https://$PUBLIC_HOST"
