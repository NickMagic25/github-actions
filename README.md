# Reusable GitHub Actions and Runner Images

This repository contains reusable composite GitHub Actions and APKO image definitions that can be shared across public and private projects.

The current focus is on:

- Building and publishing Docker images, and keyless signing them by digest.
- Validating and publishing Helm charts as OCI artifacts.
- Building Wolfi packages with Melange.
- Building or publishing APKO images, optionally including locally built Melange packages.
- Keeping common CI runner images in one place.

## Repository Layout

```text
.
├── .github/workflows/  # CI for this repository (shellcheck + action tests)
├── apko-publish/       # Composite action for APKO image builds/publishes
├── cosign-sign/        # Composite action for keyless Cosign signing by digest
├── docker-build/       # Composite action for Docker buildx builds/publishes
├── helm-oci-publish/   # Composite action for Helm chart OCI publishes
├── images/             # APKO image definitions
├── melange-build/      # Composite action for Melange package builds
└── tests/              # Local by-effect tests for the action scripts
```

## Actions

Use these actions from another workflow with:

```yaml
uses: NickMagic25/github-actions/<action-directory>@main
```

For long-lived workflows, prefer pinning to a tag or commit SHA once you start versioning this repository.

### `docker-build`

Logs in to a container registry when it will push, builds a Docker image with `docker buildx`, and reports the pushed digest.

- `push: auto` (default): pull requests (`pull_request`, `pull_request_target`) build without pushing; every other event logs in, builds and pushes. This is the original behavior.
- `push: "true"`: always pushes, and is refused on pull-request events.
- `push: "false"`: never pushes or logs in.
- After a push, the action reads the digest buildx reports and, unless `verify-digest: "false"`, confirms the registry serves `image@digest`.
- Inputs reach `docker` as separate arguments through environment variables, never as shell code. Values that start with `-`, multi-line values, labels without `=` and digests in `image-name` are refused.

The runner needs `docker` with `buildx`. On GitHub-hosted runners, add `docker/setup-buildx-action` first.

Example (build on PRs, publish to GHCR and sign on `main`):

```yaml
jobs:
  image:
    runs-on: ubuntu-24.04
    permissions:
      contents: read
      packages: write
      id-token: write
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
      - uses: docker/setup-buildx-action@f87e5991a6d7451dcb8d9637bfbc97413f497069 # v4.4.1
      - id: build
        uses: NickMagic25/github-actions/docker-build@<commit-sha>
        with:
          dockerfile: ./Dockerfile
          context: .
          image-name: ghcr.io/my-org/my-app:sha-${{ github.sha }}
          tags: ghcr.io/my-org/my-app:latest
          labels: |
            org.opencontainers.image.source=${{ github.server_url }}/${{ github.repository }}
            org.opencontainers.image.revision=${{ github.sha }}
          registry: ghcr.io
          registry-username: ${{ github.actor }}
          registry-password: ${{ secrets.GITHUB_TOKEN }}
      - if: steps.build.outputs.pushed == 'true'
        uses: NickMagic25/github-actions/cosign-sign@<commit-sha>
        with:
          image: ${{ steps.build.outputs.image }}
          digest: ${{ steps.build.outputs.digest }}
          certificate-identity: ${{ github.server_url }}/${{ github.repository }}/.github/workflows/<file>.yml@refs/heads/main
          workflow-sha: ${{ github.sha }}
```

Inputs:

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `dockerfile` | Yes |  | Path to the Dockerfile. |
| `context` | Yes |  | Docker build context path. |
| `image-name` | Yes |  | Full image name including tag. |
| `platform` | No | `linux/amd64` | Target build platform(s). |
| `tags` | No |  | Additional full image references, one per line. |
| `labels` | No |  | Image labels as `key=value`, one per line. |
| `push` | No | `auto` | `auto`, `true` or `false` (see above). |
| `verify-digest` | No | `true` | After a push, check the registry serves the digest. |
| `registry` | No |  | Registry hostname. Required for push events. |
| `registry-username` | No |  | Registry username. Required for push events. |
| `registry-password` | No |  | Registry password or token. Required for push events. |

Outputs:

| Output | Description |
| --- | --- |
| `pushed` | `true` when the image was pushed. |
| `image` | Repository without tag, e.g. `ghcr.io/my-org/my-app`. |
| `digest` | Pushed manifest or index digest (`sha256:...`); empty when not pushed. |

### `cosign-sign`

Keyless-signs a pushed image **by digest** with the job's GitHub OIDC identity (Sigstore Fulcio and Rekor), then verifies that same digest against the expected certificate identity and issuer, and optionally the commit SHA. No long-lived key is involved.

- Refuses to run on `pull_request` and `pull_request_target` events.
- Accepts only `image` without tag or digest, and `digest` as `sha256:` plus 64 lowercase hex characters.
- Installs cosign with `sigstore/cosign-installer` (pinned by commit) unless `install-cosign: "false"`.
- The calling job needs `id-token: write`, registry write access (`packages: write` for GHCR) and a registry login, for example from `docker-build`.

Verify a published image yourself with:

```sh
cosign verify \
  --certificate-identity https://github.com/OWNER/REPO/.github/workflows/FILE.yml@refs/heads/main \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com \
  ghcr.io/owner/name@sha256:...
```

Inputs:

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `image` | Yes |  | Repository without tag or digest. |
| `digest` | Yes |  | Digest to sign, e.g. `docker-build`'s `digest` output. |
| `certificate-identity` | Yes |  | Expected signer identity (workflow file at ref). |
| `certificate-oidc-issuer` | No | `https://token.actions.githubusercontent.com` | Expected OIDC issuer. |
| `workflow-sha` | No |  | If set, verification also requires this commit SHA. |
| `verify` | No | `true` | Verify after signing. |
| `install-cosign` | No | `true` | Install cosign first. |
| `cosign-release` | No | `v3.1.5` | cosign release to install. |

Output: `ref`, the signed `image@digest`.

### `helm-oci-publish`

Validates a Helm chart, packages it, and publishes it to an OCI registry.

- Pull requests: runs dependency build, lint, render validation, and local packaging without publishing.
- Non-PR events: runs the same validation and packaging, logs in to the registry, and pushes the packaged chart with `helm push`.

Example:

```yaml
jobs:
  chart:
    runs-on: ubuntu-latest
    permissions:
      contents: read
      packages: write
    steps:
      - uses: actions/checkout@v4

      - uses: NickMagic25/github-actions/helm-oci-publish@main
        with:
          chart-path: charts/my-app
          registry: ghcr.io
          registry-project: my-org/charts
          registry-username: ${{ github.actor }}
          registry-password: ${{ secrets.GITHUB_TOKEN }}
```

Inputs:

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `chart-path` | Yes |  | Path to the Helm chart directory. |
| `registry` | No |  | Registry hostname. Required for non-PR publishing. |
| `registry-project` | No |  | Registry namespace or project path. Optional for registries that publish at the root. |
| `registry-username` | No |  | Registry username. Required for non-PR publishing. |
| `registry-password` | No |  | Registry password or token. Required for non-PR publishing. |
| `package-destination` | No | `.helm-packages` | Directory where the packaged chart archive is written. |
| `chart-version` | No |  | Override the chart version during packaging. |
| `app-version` | No |  | Override the app version during packaging. |
| `dependency-build` | No | `true` | Run `helm dependency build` before validation. |
| `lint-strict` | No | `false` | Run `helm lint` with `--strict`. |

Output:

| Output | Description |
| --- | --- |
| `package-path` | Path to the packaged chart archive. |

### `melange-build`

Generates a Melange signing key, builds one or more Melange package configs, and uploads the generated packages plus public key as a workflow artifact.

The artifact name is:

```text
<component>-melange-packages
```

Example:

```yaml
jobs:
  packages:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4
        with:
          path: src

      - uses: NickMagic25/github-actions/melange-build@main
        with:
          component: my-component
          configs: melange.yaml
          source-path: src
          arch: x86_64
          runner: docker
```

Inputs:

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `component` | Yes |  | Component directory name. Used for paths and artifact naming. |
| `configs` | Yes |  | Comma-separated Melange config paths relative to the component directory. |
| `source-path` | Yes |  | Checkout path of the source repository. |
| `arch` | No | `x86_64` | Build architecture. |
| `runner` | No | `docker` | Melange runner backend: `bubblewrap`, `docker`, or `qemu`. |

Notes:

- The action writes packages to `<source-path>/<component>/packages`.
- The action writes the signing key to `<source-path>/<component>/melange.rsa`.
- For `runner: qemu`, the action provisions an Alpine `vmlinuz-virt` kernel if `QEMU_KERNEL_IMAGE` is not already set.

### `apko-publish`

Builds or publishes an APKO image.

- Pull requests: builds a local image tarball without publishing.
- Non-PR events: publishes the image to the configured registry.
- If `component` is provided, the action downloads the matching Melange artifact and appends the generated package repository and signing key to the APKO build.
- If `component` is omitted, the image is built directly from public APKO repositories.

Example with Melange packages:

```yaml
jobs:
  image:
    runs-on: ubuntu-latest
    needs: packages
    steps:
      - uses: actions/checkout@v4
        with:
          path: src

      - uses: NickMagic25/github-actions/apko-publish@main
        with:
          component: my-component
          source-path: src
          apko-config: apko.yaml
          image-name: my-component
          image-tag: ${{ github.sha }}
          registry: ghcr.io
          registry-project: my-org
          registry-username: ${{ github.actor }}
          registry-password: ${{ secrets.GITHUB_TOKEN }}
```

Example for an image that only uses public package repositories:

```yaml
jobs:
  image:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v4

      - uses: NickMagic25/github-actions/apko-publish@main
        with:
          apko-config: images/base/apko.yaml
          image-name: base
          image-tag: latest
          registry: ghcr.io
          registry-project: my-org
          registry-username: ${{ github.actor }}
          registry-password: ${{ secrets.GITHUB_TOKEN }}
```

Inputs:

| Input | Required | Default | Description |
| --- | --- | --- | --- |
| `component` | No |  | Component name. Enables Melange artifact download and local package repository use. |
| `image-name` | Yes |  | Image name suffix for the registry reference. |
| `image-tag` | No | `latest` | Image tag to build or publish. |
| `apko-config` | Yes |  | Path to `apko.yaml`. Relative to the component directory when `component` is set, otherwise relative to the workspace root. |
| `source-path` | No |  | Checkout path of the source repo. Required when `component` is set. |
| `registry` | Yes |  | Registry hostname. |
| `registry-project` | Yes |  | Registry namespace or project. |
| `registry-username` | No |  | Registry username. Required for non-PR publishing. |
| `registry-password` | No |  | Registry password or token. Required for non-PR publishing. |
| `arch` | No | `x86_64` | Build architecture. |

## Image Definitions

The `images/` directory contains APKO definitions for reusable CI images. They are based on Wolfi packages, run as a non-root `runner` user with UID/GID `1001`, set `HOME=/home/runner`, and use `/bin/sh` as the entrypoint.

| Image | Config | Included tools |
| --- | --- | --- |
| `base` | `images/base/apko.yaml` | Shell/core utilities, Git, curl, APKO, Melange, Bubblewrap, Docker CLI, buildx, BuildKit. |
| `flux` | `images/flux/apko.yaml` | Shell/core utilities, Git, curl, Flux. |
| `go` | `images/go/apko.yaml` | Shell/core utilities, Git, curl, Go. |
| `python` | `images/python/apko.yaml` | Shell/core utilities, Git, curl, Python 3.12 dev base, uv. |
| `terraform` | `images/terraform/apko.yaml` | Shell/core utilities, Git, curl, OpenTofu 1.11, Terragrunt. |

## Publishing the Shared Images

Each shared image can be published with `apko-publish` because these definitions only use public Wolfi repositories.

```yaml
jobs:
  publish-images:
    runs-on: ubuntu-latest
    strategy:
      matrix:
        image:
          - base
          - flux
          - go
          - python
          - terraform
    steps:
      - uses: actions/checkout@v4

      - uses: NickMagic25/github-actions/apko-publish@main
        with:
          apko-config: images/${{ matrix.image }}/apko.yaml
          image-name: ${{ matrix.image }}
          image-tag: latest
          registry: ghcr.io
          registry-project: my-org/github-actions
          registry-username: ${{ github.actor }}
          registry-password: ${{ secrets.GITHUB_TOKEN }}
```

## Runner Requirements

These composite actions expect the runner environment to provide the tools they call:

- `docker` and `docker buildx` for `docker-build`.
- `sh`, plus `bash` and `curl` for the cosign installer, for `cosign-sign` (GitHub-hosted runners have them).
- `helm` 3.8 or newer for `helm-oci-publish`.
- `melange` for `melange-build`.
- `apko` for `apko-publish`.
- `curl` when using `melange-build` with `runner: qemu`.

The `images/base/apko.yaml` image is intended to provide the common toolchain for APKO and Melange workflows.

## Versioning

Pin consumers to a full commit SHA of this repository:

```yaml
uses: NickMagic25/github-actions/docker-build@<40-hex commit sha>
```

External actions used inside these composites are pinned to full commit SHAs with a `# vX.Y.Z` comment. Renovate (`renovate.json`) keeps those pins current: patch and minor updates automerge after `CI` passes, majors wait for manual review.

## Testing

```sh
bash tests/run.sh
```

The tests run the real `docker-build/build.sh` and `cosign-sign/sign.sh` against stub `docker` and `cosign` binaries. They check push gating, argument quoting, digest parsing and verification failures. They do not contact a registry or Sigstore.
