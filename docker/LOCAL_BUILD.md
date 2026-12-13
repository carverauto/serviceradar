# Local Docker Build and Push

This guide shows how to build and publish ServiceRadar Docker images locally for
the Docker Compose stack now that images are hosted in Harbor at
`registry.carverauto.dev`.

## Quick Start

### 1. Authenticate to Harbor

Use a Harbor robot account or a Harbor user with push access:

```bash
export HARBOR_ROBOT_USERNAME='robot$serviceradar-ci'
export HARBOR_ROBOT_SECRET='<harbor-secret>'
./scripts/docker-login.sh
```

You can also pass credentials directly:

```bash
./scripts/docker-login.sh \
  --username 'robot$serviceradar-ci' \
  --token '<harbor-secret>'
```

### 2. Build Images Locally

Build all supported compose images for your current platform:

```bash
./scripts/build-images.sh --local --tag local
```

Build a subset:

```bash
./scripts/build-images.sh --local --tag local core web agent-gateway agent
```

The datasvc, log-collector, trapd, config-updater, and cert-generator images
use shell-free Debian 13 distroless runtimes as UID `10001` in both Dockerfile
and Bazel builds. Use `serviceradar-tools` for troubleshooting that requires
a shell. The image build script uses the checked-in
`docker/compose/Dockerfile.cert-generator`.

The standalone cert-generator image writes to `/certs`. If the volume already
contains certificate material, restore the original `root.pem` and
`root-key.pem` together. The generator requires a valid CA pair before it
repairs missing or invalid service certificates and restricts private keys
to mode `0600`. Set `FORCE_CERT_REGEN=true` to replace service certificates
while retaining the CA.

The default Compose stack uses separate Alpine bootstrap jobs named
`cert-generator` and `config-updater`. Follow the
[Compose setup guide](../docs/docs/docker-setup.md) when operating those jobs.

### 3. Push Images to Harbor

Push a tagged build:

```bash
./scripts/build-images.sh --push --tag sha-$(git rev-parse HEAD)
```

### 4. Run the Compose Stack Against a Published Tag

Use a tag published by the [Bazel build](#bazel-alternative) for the default
stack. Its Core healthcheck requires the compiled release launcher's
`pid --require-file` command. The local Core Dockerfile builds a Mix release
with the stock launcher.

```bash
export APP_TAG='<published-bazel-tag>'
export ARANCINI_TAG=latest
docker compose pull
docker compose up -d --force-recreate
```

## Common Commands

Show script help:

```bash
./scripts/build-images.sh --help
```

Build all images for amd64:

```bash
./scripts/build-images.sh --platform-amd64 --push --tag sha-$(git rev-parse HEAD)
```

Build all images for arm64:

```bash
./scripts/build-images.sh --platform-arm64 --push --tag sha-$(git rev-parse HEAD)
```

Build a named group:

```bash
./scripts/build-images.sh --group core --local --tag local
```

Build without cache:

```bash
./scripts/build-images.sh --local --no-cache --tag local
```

## Image Naming

Compose pulls ServiceRadar images from:

- `registry.carverauto.dev/serviceradar/serviceradar-core-elx:<tag>`
- `registry.carverauto.dev/serviceradar/serviceradar-web-ng:<tag>`
- `registry.carverauto.dev/serviceradar/serviceradar-agent-gateway:<tag>`
- `registry.carverauto.dev/serviceradar/arancini:<tag>`

Typical tags are:

- `latest`
- `sha-<git-sha>`
- release tags published by the release workflow

## Verification

Verify Harbor authentication:

```bash
docker login registry.carverauto.dev
docker manifest inspect registry.carverauto.dev/serviceradar/serviceradar-core-elx:latest
```

Verify your compose tag resolves:

```bash
docker manifest inspect registry.carverauto.dev/serviceradar/serviceradar-core-elx:${APP_TAG:-latest}
docker manifest inspect registry.carverauto.dev/serviceradar/arancini:${ARANCINI_TAG:-latest}
```

## Troubleshooting

If login fails:

```bash
echo "$HARBOR_ROBOT_SECRET" | \
  docker login registry.carverauto.dev -u "$HARBOR_ROBOT_USERNAME" --password-stdin
```

If a push fails, confirm the target tag and repository:

```bash
./scripts/build-images.sh --help
```

If Compose still uses an older image:

```bash
docker compose pull
docker compose up -d --force-recreate
docker compose ps
```

## Bazel Alternative

If you want to publish the official OCI images through the supported cross-platform entry point:

```bash
make push_all
```

That publishes the Harbor-hosted images used by the default Compose stack. On macOS it uses the
Darwin-safe launcher path; the raw aggregate CI target is Linux-only.
