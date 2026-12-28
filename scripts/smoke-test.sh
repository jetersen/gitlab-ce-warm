#!/usr/bin/env bash
# Starts an image and checks that the API accepts the documented root token.
set -euo pipefail

cd "$(dirname "$0")/.."
image=$1
name=gitlab-ce-warm-smoke
token=$(cat scripts/root-token)
trap 'docker rm --force "$name" >/dev/null 2>&1 || true' EXIT

start=$(date +%s)
docker run --detach --name "$name" --publish 127.0.0.1::8181 \
  --env GITLAB_ENABLED_SERVICES="${GITLAB_ENABLED_SERVICES:-}" \
  --env GITLAB_DISABLED_SERVICES="${GITLAB_DISABLED_SERVICES:-}" "$image" >/dev/null
until [ "$(docker inspect -f '{{.State.Health.Status}}' "$name")" = healthy ]; do
  if [ "$(docker inspect -f '{{.State.Running}}' "$name")" != true ] || [ $(( $(date +%s) - start )) -gt 600 ]; then
    docker logs --tail 200 "$name"
    exit 1
  fi
  sleep 1
done
echo "Healthy after $(( $(date +%s) - start ))s"

# The broad exercise merges a merge request, which needs Sidekiq.
if docker exec "$name" test -e /opt/gitlab/service/sidekiq; then
  scripts/api-exercise.sh "http://$(docker port "$name" 8181/tcp)" "$token"
fi

url="http://$(docker port "$name" 8181/tcp)/api/v4"
api() { curl --fail-with-body --silent --show-error --header "Private-Token: $token" --header 'Content-Type: application/json' "$@"; }
[ "$(api "$url/user" | jq -r .username)" = root ]
project=$(api --request POST "$url/projects" --data '{"name":"smoke","initialize_with_readme":true}' | jq -r .id)
api --request POST "$url/projects/$project/releases" --data '{"tag_name":"v1.0.0","ref":"main","name":"Smoke"}' | jq -e '.tag_name == "v1.0.0"' >/dev/null

# Verify Workhorse-accelerated Generic Package Registry uploads/downloads and release asset links.
work=$(mktemp -d)
trap 'rm -rf "$work"; docker rm --force "$name" >/dev/null 2>&1 || true' EXIT
printf '\x00\x01release-asset-payload\xff\n' > "$work/asset.bin"
put_status=$(curl --silent --show-error --output "$work/put.out" --write-out '%{http_code}' \
  --request PUT --header "Private-Token: $token" --data-binary "@$work/asset.bin" \
  "$url/projects/$project/packages/generic/release-assets/1.0.0/asset.bin")
[ "$put_status" = 201 ] || { echo "Generic package PUT failed ($put_status): $(cat "$work/put.out")" >&2; exit 1; }
curl --fail --silent --show-error --header "Private-Token: $token" --output "$work/downloaded.bin" \
  "$url/projects/$project/packages/generic/release-assets/1.0.0/asset.bin"
cmp "$work/asset.bin" "$work/downloaded.bin"
package_id=$(api "$url/projects/$project/packages?package_type=generic&package_name=release-assets&package_version=1.0.0" | jq -r '.[0].id')
[ -n "$package_id" ] && [ "$package_id" != null ]
package_file_id=$(api "$url/projects/$project/packages/$package_id/package_files" | jq -r '.[0].id')
[ -n "$package_file_id" ] && [ "$package_file_id" != null ]
link_id=$(api --request POST "$url/projects/$project/releases/v1.0.0/assets/links" \
  --data "$(jq -nc --arg url "http://localhost:8181/api/v4/projects/$project/packages/generic/release-assets/1.0.0/asset.bin" \
    '{name:"asset.bin",url:$url,direct_asset_path:"/binaries/asset.bin",link_type:"package"}')" | jq -r .id)
api "$url/projects/$project/releases/v1.0.0/assets/links" | jq -e --argjson id "$link_id" 'any(.[]; .id == $id and .link_type == "package" and (.direct_asset_url | endswith("/downloads/binaries/asset.bin")))' >/dev/null
api --request DELETE "$url/projects/$project/releases/v1.0.0/assets/links/$link_id" >/dev/null
api --request DELETE "$url/projects/$project/packages/$package_id/package_files/$package_file_id" >/dev/null
echo "API smoke test passed"
