#!/usr/bin/env bash
# Exercises write, release, and Generic Package Registry conformance paths to
# populate the Bootsnap cache without polluting the captured database/Gitaly
# snapshot. Usage: release-drafter-warmup.sh <api-url> <token> <seed-json-file>
set -euo pipefail

api_url=$1
token=$2
seed_file=$3

api() {
  local method=$1 path=$2 body=${3:-}
  curl --fail-with-body --silent --show-error --retry 10 --retry-connrefused \
    --request "$method" --header "Private-Token: $token" \
    --header 'Content-Type: application/json' \
    ${body:+--data "$body"} "$api_url$path"
}

mr_iid=$(jq -r .mergeRequestNumber "$seed_file")
path=release-drafter-tests%2Fnested-fixtures%2Fforge-conformance
project=$(api GET "/projects/$path" | jq -r .id)

# Warm MR detail/diffs, tag lookup, and release create/update/delete paths.
api GET "/projects/$path/repository/tags/v1.0.0" >/dev/null
api GET "/projects/$path/merge_requests/$mr_iid" >/dev/null
api GET "/projects/$path/merge_requests/$mr_iid/diffs" >/dev/null

api POST "/projects/$path/releases" \
  '{"name":"Warmup","tag_name":"v2.0.0-warmup","ref":"main","description":"warmup"}' >/dev/null
api PUT "/projects/$path/releases/v2.0.0-warmup" \
  '{"name":"Warmup Updated","description":"warmup updated"}' >/dev/null

# Warm Generic Package upload, download, list, release asset link, and delete.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
printf 'warmup-asset\n' > "$work/hello.txt"
curl --fail-with-body --silent --show-error --request PUT \
  --header "Private-Token: $token" --data-binary "@$work/hello.txt" \
  "$api_url/projects/$project/packages/generic/release-assets/v2.0.0-warmup/hello.txt" >/dev/null
curl --fail --silent --show-error --header "Private-Token: $token" --output /dev/null \
  "$api_url/projects/$project/packages/generic/release-assets/v2.0.0-warmup/hello.txt"
pkg_id=$(api GET "/projects/$project/packages?package_type=generic&package_name=release-assets&package_version=v2.0.0-warmup" | jq -r '.[0].id')
file_id=$(api GET "/projects/$project/packages/$pkg_id/package_files" | jq -r '.[0].id')
link_id=$(api POST "/projects/$path/releases/v2.0.0-warmup/assets/links" \
  "$(jq -nc --arg url "http://localhost:8181/api/v4/projects/$project/packages/generic/release-assets/v2.0.0-warmup/hello.txt" \
    '{name:"hello.txt",url:$url,direct_asset_path:"/hello.txt",link_type:"package"}')" | jq -r .id)
api GET "/projects/$path/releases/v2.0.0-warmup/assets/links" >/dev/null
api DELETE "/projects/$path/releases/v2.0.0-warmup/assets/links/$link_id" >/dev/null
api DELETE "/projects/$project/packages/$pkg_id/package_files/$file_id" >/dev/null
api DELETE "/projects/$path/releases/v2.0.0-warmup" >/dev/null
