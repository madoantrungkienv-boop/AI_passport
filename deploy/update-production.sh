#!/usr/bin/env bash
set -euo pipefail
umask 077

read -r image actor extra <<< "${1:-}"
[[ ${image:-} =~ ^ghcr\.io/madoantrungkienv-boop/ai_passport@sha256:[0-9a-f]{64}$ ]]
[[ ${actor:-} =~ ^[a-zA-Z0-9-]+$ && -z ${extra:-} ]]

cd /opt/goclaw
exec 9>/run/lock/ai-passport-deploy.lock
flock -n 9

compose() {
  docker compose -p goclaw \
    -f docker-compose.yml -f docker-compose.postgres.yml \
    -f docker-compose.prod.yml -f docker-compose.loopback.yml \
    -f docker-compose.origins.yml "$@"
}

temp=$(mktemp -d)
trap 'rm -rf -- "$temp"' EXIT
docker --config "$temp" login ghcr.io --username "$actor" --password-stdin
docker --config "$temp" pull "$image"
rm -f -- "$temp/config.json"

container=$(compose ps -q goclaw)
postgres=$(compose ps -q postgres)
previous=$(docker inspect --format '{{.Image}}' "$container")
stamp=$(date +%Y%m%d-%H%M%S)
backups="/var/backups/goclaw/$stamp-release"
install -d -m 700 "$backups"
docker tag "$previous" "ai-passport-rollback:$stamp"
live_override=docker-compose.image.yml
if [[ -f $live_override ]]; then
  cp -a "$live_override" "$backups/previous-image.yml"
fi
cp -a .env "$backups/"
docker exec "$postgres" sh -ec 'pg_dump -Fc -U "$POSTGRES_USER" -d "$POSTGRES_DB"' > "$backups/postgres.dump"
test -s "$backups/postgres.dump"
docker exec -i "$postgres" pg_restore --list < "$backups/postgres.dump" > "$backups/postgres.list"

candidate="$temp/image.yml"
printf 'services:\n  goclaw:\n    image: %s\n' "$image" > "$candidate"
compose -f "$candidate" config --quiet
status=$(compose -f "$candidate" run --rm --no-deps goclaw upgrade --status)
printf '%s\n' "$status"
if ! grep -Eq 'Status:[[:space:]]+UP TO DATE' <<< "$status"; then
  echo 'Schema changes require a separately reviewed migration and recovery plan.' >&2
  exit 1
fi

rollback() {
  printf 'services:\n  goclaw:\n    image: ai-passport-rollback:%s\n' "$stamp" > "$live_override"
  compose -f "$live_override" up -d --no-deps --no-build --pull never --wait --wait-timeout 120 goclaw
  curl -fsS https://mkstudio.io.vn/health
}

install -m 600 "$candidate" "$live_override"
if ! compose -f "$live_override" up -d --no-deps --no-build --pull never --wait --wait-timeout 120 goclaw ||
   ! curl -fsS https://mkstudio.io.vn/health; then
  rollback
  exit 1
fi
printf '\nDeployed %s\n' "$image"
