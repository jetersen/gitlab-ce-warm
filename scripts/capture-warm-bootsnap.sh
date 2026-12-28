#!/usr/bin/env bash
# Boots the unseeded warm-base image with Bootsnap writable and Sidekiq enabled,
# runs scripts/api-exercise.sh to compile common REST/GraphQL/CI/fork/MR paths
# into Bootsnap, and saves ONLY the Bootsnap cache to build/warm-bootsnap.tar so
# the published warm image starts fast while keeping its database and Gitaly
# state completely clean.
# Usage: capture-warm-bootsnap.sh <warm-base-image>
set -euo pipefail

cd "$(dirname "$0")/.."
image=$1
name=gitlab-ce-warm-bootsnap
token=$(cat scripts/root-token)

cleanup() { docker rm --force "$name" >/dev/null 2>&1 || true; }
trap cleanup EXIT
cleanup
mkdir -p build
rm -f build/warm-bootsnap.tar

docker create --name "$name" --publish 127.0.0.1::8181 \
  --env GITLAB_ENABLED_SERVICES=sidekiq "$image" >/dev/null
printf 0 > build/BOOTSNAP_READONLY
docker cp build/BOOTSNAP_READONLY "$name:/opt/gitlab/etc/gitlab-rails/env/BOOTSNAP_READONLY"
rm -f build/BOOTSNAP_READONLY
docker start "$name" >/dev/null

start=$(date +%s)
until [ "$(docker inspect -f '{{.State.Health.Status}}' "$name")" = healthy ]; do
  if [ "$(docker inspect -f '{{.State.Running}}' "$name")" != true ] || [ $(( $(date +%s) - start )) -gt 600 ]; then
    docker logs --tail 200 "$name"
    exit 1
  fi
  sleep 1
done
echo "Warmup container healthy after $(( $(date +%s) - start ))s"

scripts/api-exercise.sh "http://$(docker port "$name" 8181/tcp)" "$token"

docker exec "$name" bash -euo pipefail -c '
  gitlab-ctl stop puma sidekiq gitlab-workhorse || gitlab-ctl kill puma sidekiq gitlab-workhorse || true
  tar --create --file /tmp/warm-bootsnap.tar /var/opt/gitlab/gitlab-rails/tmp/cache/bootsnap
'
docker cp "$name:/tmp/warm-bootsnap.tar" build/warm-bootsnap.tar
ls -lh build/warm-bootsnap.tar
