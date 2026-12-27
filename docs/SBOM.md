# Software Bill of Materials (SBOM)

ServiceRadar generates SBOMs and vulnerability reports in GitHub Actions using:

- **Syft** for SPDX SBOM generation
- **OSV-Scanner** for vulnerability detection
- **GitHub Actions** for automation
- **GitHub Container Registry** (`ghcr.io/carverauto`) for published container images

Trivy is intentionally not part of this workflow.

## Workflows

### 1. Source Security Scan
**Workflow:** `.github/workflows/source-security.yml`

This workflow scans the repository itself and generates:

- `serviceradar-source.spdx.json`
- `serviceradar-source.sbom.txt`
- `serviceradar-source.osv.json`

It runs on:

- pushes to `main`
- pushes to `staging`
- tagged releases (`v*`)
- manual dispatch

For tagged releases, it uploads a bundled archive named:

- `serviceradar-source-security.tar.gz`

### 2. Image Security Scan
**Workflow:** `.github/workflows/image-security.yml`

This workflow scans the released container images for a given tag and generates, for each publishable image:

- SPDX JSON SBOM
- human-readable text SBOM
- OSV JSON vulnerability report

It runs on:

- dispatch by release publication once the images and draft release exist
- manual dispatch with a tag for retrying a failed scan without re-tagging

For releases, it uploads a bundled archive named:

- `serviceradar-image-security-<tag>.tar.gz`

## Registry Paths

Released container images are available from GitHub Container Registry:

```text
ghcr.io/carverauto/<image>:<tag>
```

The workflow scans these images at the registry the release workflow pushes
to. The copies on `ghcr.io/carverauto` have the same digests, so the reports
apply to them.

The image list is derived from:

- `PUBLISHABLE_IMAGES` in `docker/images/image_inventory.bzl`

The scan reads that list from the scanned tag's own tree, but runs the scanner
and upload tooling from the commit the workflow was dispatched on. A manual
rescan of an older tag therefore uses the current scanners against only the
images that tag published.

## Local Verification

### Install Tools
```bash
./scripts/install-syft.sh
./scripts/install-osv-scanner.sh
```

### Generate a Source SBOM
```bash
syft scan dir:. \
  -c .syft.yaml \
  -o spdx-json=serviceradar-source.spdx.json \
  -o syft-text=serviceradar-source.sbom.txt
```

### Scan the Source Tree for Vulnerabilities
```bash
osv-scanner scan source -r . \
  --format json \
  --output-file serviceradar-source.osv.json
```

### Scan a Released Image
```bash
IMAGE="ghcr.io/carverauto/serviceradar-core-elx:v1.2.10"

syft scan "registry:${IMAGE}" \
  -o spdx-json=serviceradar-core-elx.spdx.json \
  -o syft-text=serviceradar-core-elx.sbom.txt

osv-scanner scan image "${IMAGE}" \
  --format json \
  --output-file serviceradar-core-elx.osv.json
```

## Output Files

### Source scan outputs
- `serviceradar-source.spdx.json`
- `serviceradar-source.sbom.txt`
- `serviceradar-source.osv.json`

### Image scan outputs
Per image:
- `<image>.spdx.json`
- `<image>.sbom.txt`
- `<image>.osv.json`

## Release Assets

For tagged releases, the workflows upload bundles to the GitHub release:

- `serviceradar-source-security.tar.gz`
- `serviceradar-image-security-<tag>.tar.gz`

## Exclusions

Source SBOM generation excludes the paths listed in:

- `.syft.yaml`

These exclusions remove bulky or generated trees such as:

- `node_modules/`
- `vendor/`
- `target/`
- `.git/`
- `build/`
- `dist/`
- `.cache/`
- Bazel output trees

## Notes

- Syft produces the SBOMs; it does not decide vulnerability severity.
- OSV-Scanner reports vulnerabilities based on the OSV database.
- `ghcr.io/carverauto` serves the released images, but the trust and scanning policy is driven by the GitHub Actions workflows in this repository.
