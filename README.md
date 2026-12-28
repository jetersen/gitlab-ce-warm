# gitlab-ce-warm

Fast-starting disposable GitLab CE images for automated API and CI integration
tests. They are not meant for production or interactive web UI use.

## Images

- **`ghcr.io/jetersen/gitlab-ce-warm:<version>` / `:latest`** — clean, unseeded
  instance with a prebuilt Bootsnap cache covering common REST, GraphQL, CI
  pipeline, commit status, fork, and merge request endpoints. Sidekiq is
  disabled by default; pass `GITLAB_ENABLED_SERVICES=sidekiq` when tests need
  background workers (such as MR pipeline creation, `UpdateHeadPipelineWorker`,
  or merging MRs).
- **`ghcr.io/jetersen/gitlab-ce-warm:<version>-release-drafter` / `:release-drafter`** —
  preseeded instance for
  [Release Drafter](https://github.com/release-drafter/release-drafter)'s forge
  conformance tests. The seed's generated commit SHAs, merge request number,
  and timestamps are in `/etc/gitlab-ce-warm/seed.json`.

```sh
# Clean unseeded instance (add -e GITLAB_ENABLED_SERVICES=sidekiq for MR pipelines/merges)
docker run --detach --publish 8181:8181 ghcr.io/jetersen/gitlab-ce-warm:19.7.0-ce.0
curl --header 'Private-Token: glpat-gitlab-ce-warm-root-token' http://localhost:8181/api/v4/user
```

Pin the image by digest. The `root` user's access token above is public.

### Service toggles

`gitlab-warm-start` supports two space-separated runit service lists:

- `GITLAB_ENABLED_SERVICES` — re-enables services stopped at build time (for
  example `GITLAB_ENABLED_SERVICES=sidekiq`).
- `GITLAB_DISABLED_SERVICES` — leaves services stopped at container start.

## How it is fast

- Omnibus reconfigure, database setup, and (for preseeded variants) test seed
  creation run at build time. The container starts the runit services directly.
- Rails loads classes on demand, preloads Bootsnap before Puma's config runs,
  reuses a prebuilt Bootsnap cache, reads a prebuilt schema cache, lazy-loads
  unused gems, and skips partition sync and metrics setup at boot.
- Puma and Sidekiq never run garbage collection. Puma uses about 2 GB.
- `patches/lazy_api_mount.rb` loads and compiles only the Grape API modules
  matching each request's URL prefix (indexed at state-capture time) instead of
  loading all ~240 API classes at boot and compiling all ~1,600 routes on the
  first API request.
- Sidekiq does not start by default; opt in with `GITLAB_ENABLED_SERVICES=sidekiq`.
- Workhorse stays in front of Puma on port 8181 so Generic Package Registry
  uploads and downloads work alongside JSON API endpoints.
- The Bootsnap cache only holds what the warmup exercise or seed workload loads.
- Files the API does not open are removed, including the frontend, docs,
  migrations, image upload tooling, SSH, and debug symbols. The web UI, image
  uploads, and project templates do not work.
- Layers are zstd compressed and split for parallel pulls, and seeded files
  are not stored twice.

## Building

```sh
scripts/capture-state.sh
docker buildx build --load --target warm-base --tag gitlab-ce-warm:warm-base .
scripts/capture-warm-bootsnap.sh gitlab-ce-warm:warm-base
docker buildx build --load --target warm --tag gitlab-ce-warm:test .
scripts/smoke-test.sh gitlab-ce-warm:test
GITLAB_ENABLED_SERVICES=sidekiq scripts/smoke-test.sh gitlab-ce-warm:test
scripts/capture-seed.sh release-drafter gitlab-ce-warm:warm-base
docker buildx build --load --target release-drafter --tag gitlab-ce-warm:release-drafter-test .
```

`capture-state.sh` boots the base image named in the `Dockerfile` and saves the
configured state. `capture-warm-bootsnap.sh` runs `scripts/api-exercise.sh`
against `warm-base` and saves only the resulting Bootsnap cache.
`capture-seed.sh` runs `seeds/release-drafter.sh` against `warm-base` and saves
what it changed. `smoke-test.sh` checks the API (and runs `scripts/api-exercise.sh`
when Sidekiq is enabled), which also guided which files could be removed.

The Build workflow builds `linux/amd64` and `linux/arm64` natively, runs the
smoke tests, and publishes from `main`. Renovate updates the base image.

## Mirrors

The Mirror workflow copies images listed in `mirrors/*/Dockerfile` to GHCR
without changes, keeping the upstream digest, because GitHub-hosted runners pull
from GHCR faster.

| Mirror | Upstream |
| --- | --- |
| `ghcr.io/jetersen/forgejo` | `data.forgejo.org/forgejo/forgejo` |

GitLab CE is distributed under the MIT License by GitLab Inc. This repository
is not affiliated with GitLab Inc.
