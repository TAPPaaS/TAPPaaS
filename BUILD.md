# TAPPaaS Build Process

How the artifacts that make up a TAPPaaS deployment are produced: the Proxmox
install media, the prebuilt VM images (NixOS template, OPNsense firewall), and —
in a separate repo — the documentation site.

Two facts shape everything below:

- **Codeberg (`codeberg.org/TAPPaaS/TAPPaaS`) is the source of truth** for code,
  issues and PRs. See [docs/codeberg-migration.md](docs/codeberg-migration.md).
- **GitHub (`github.com/TAPPaaS/TAPPaaS`) is a mirror** of the Codeberg source —
  it holds no independent history. The one thing that runs there is the **image
  build CI (GitHub Actions)**, whose output is hosted as **GitHub Release
  assets**. That lives on the mirror *only* because open-source repos get free
  Actions minutes and free Release bandwidth for the multi-GB images; nothing
  else depends on GitHub.

```mermaid
flowchart LR
  subgraph Codeberg["Codeberg — source of truth"]
    SRC[TAPPaaS source repo]
  end
  subgraph GH["GitHub Actions — image CI + Release hosting"]
    NIX[NixOS template image]
    OPN[OPNsense firewall image]
  end
  subgraph Docs["Codeberg — Documentation repo"]
    SITE[MkDocs site → tappaas.org]
  end
  OP([Operator]) -->|bootstrap-tappaas.sh| USB[Proxmox install USB]
  SRC -->|push tag| NIX
  SRC -->|push tag| OPN
  SRC -->|WS0 source-sync| SITE
  USB --> PVE[Proxmox node]
  NIX -->|Release asset| PVE
  OPN -->|Release asset| PVE
```

---

## 1. Proxmox install media

There is **no custom Proxmox host image**. TAPPaaS installs *stock* Proxmox VE and
layers configuration on top via the `cluster` foundation module. The only build
step is turning the stock ISO into an unattended installer stick.

- **Script:** [src/foundation/cluster/bootstrap-tappaas.sh](src/foundation/cluster/bootstrap-tappaas.sh)
- **Tech:** Proxmox's own `proxmox-auto-install-assistant` (`validate-answer` +
  `prepare-iso --fetch-from iso`), driven by a generated `answer.toml` (four
  operator answers: email, locale, root password, boot disk). On macOS the
  Linux-only assistant is run inside a `debian:trixie` Docker container; on Linux
  the `.deb` is fetched from `download.proxmox.com`. `xorriso`/`cpio` inject an
  ask-at-install boot-disk prompt into the installer initrd; `dd` writes the USB.
- **Runner:** none — this is a **manual operator script**, run anywhere (there is
  no PVE yet on the first node; chicken-and-egg).
- **Result:** a bootable USB stick. Not published anywhere.

See [docs/design/node-provisioning.md](docs/design/node-provisioning.md) (N2) and
the `cluster` module ([src/foundation/cluster/](src/foundation/cluster/)).

## 2. NixOS template image

The prebuilt, pre-configured NixOS VM template that every foundation/app VM is
cloned from.

- **Source:** [src/foundation/templates/flake.nix](src/foundation/templates/flake.nix)
  — a Nix flake pinning `nixpkgs` to `nixos-25.11`, baking in
  [tappaas-common.nix](src/foundation/templates/tappaas-common.nix) (the
  hardware-agnostic TAPPaaS baseline; no `hardware-configuration.nix` — the image
  format module supplies disk/fs/EFI). Output: `packages.x86_64-linux.image`, an
  EFI qcow2 (`nix build .#image`, i.e. `nixos-rebuild build-image
  --image-variant qemu-efi`).
- **Runner / CI:** the forge's Woodpecker,
  [.woodpecker/image-nixos.yml](.woodpecker/image-nixos.yml), on the image builder (the
  [woodpecker-builder](src/devops/woodpecker-builder/) module: a VM with KVM that takes only
  this repository's image pipelines). The build is
  [templates/build-image.sh](src/foundation/templates/build-image.sh): `nix build` of the
  pinned flake (`--no-write-lock-file`), `zstd -19 --long=27`, `SHA256SUMS`; it runs by hand
  on any Linux host whose nix daemon offers `kvm`.
- **Trigger:** a tag `nixos-template-v<version>` on the forge (release managers only). A
  manual run with `IMAGE=nixos` and `IMAGE_VERSION=<test version>` is a test: it publishes to
  `tappaas-images-test` only (not GitHub), reads it back and removes it. A test run has only a
  token for that repository; the release tokens are given to tag runs alone.
- **Result:** the asset with the **stable, unversioned** name `tappaas-nixos.qcow2.zst` (the
  tag carries the version) and `SHA256SUMS`, published by
  [release/publish-image-release.sh](release/publish-image-release.sh) to
  `artifacts.tappaas.org/general/tappaas-images/nixos-template-v<version>/` and, as the backup,
  to the GitHub release `nixos-template-v<version>` in `TAPPaaS/images`; both are read back. A
  release manager signs `SHA256SUMS`, then `release/bump-version.sh` points
  [tappaas-nixos.json](src/foundation/templates/tappaas-nixos.json) at it: the repository as
  `imageLocation`, GitHub as `imageLocationFallback`, the hash as `imageSha256`.

```mermaid
flowchart LR
  TAG[forge tag nixos-template-vX] --> WP[Woodpecker image builder, KVM]
  WP -->|nix build .#image| QCOW[EFI qcow2]
  QCOW -->|zstd -19| ZST[tappaas-nixos.qcow2.zst]
  ZST -->|publish-image-release.sh| AK[(artifacts.tappaas.org)]
  ZST -->|publish-image-release.sh| REL[(GitHub release, backup)]
  AK -->|Create-TAPPaaS-VM.sh: curl, hash check, zstd -d| NODE[Proxmox node]
  REL -.->|fallback| NODE
  NODE -->|qm importdisk → tanka1| DISK[imported disk]
  DISK -->|qm template vmid 8080| TPL[VM template]
```

**Consumption** happens on the first Proxmox node during foundation install:
[install-platform.sh](src/foundation/cluster/install-platform.sh) (Phase A
`build_template`) calls
[Create-TAPPaaS-VM.sh](src/foundation/cluster/Create-TAPPaaS-VM.sh), which `curl`s
the asset, `zstd -d`s it, `qm importdisk`s it into the storage pool (`tanka1`),
and `qm template`s VMID 8080 into a reusable template.

## 3. OPNsense firewall image

The preconfigured firewall image (issue #231) — the OPNsense analog of the NixOS
template.

- **Source:** a base installed OPNsense qcow2 (pinned upstream:
  `maurice-w/opnsense-vm-images`) with TAPPaaS management config injected into
  `/conf/config.xml` from
  [src/foundation/network/firewall-config.xml.template](src/foundation/network/).
  It boots fully configured (LAN `10.0.0.1`, DNS/DHCP, hostname `network`, API).
- **Runner / CI:** the forge's Woodpecker,
  [.woodpecker/image-opnsense.yml](.woodpecker/image-opnsense.yml), on the image builder. The
  build is [network/build-image.sh](src/foundation/network/build-image.sh): the base image is
  checked against its pinned SHA-256 and its release's digest; the config injection runs
  **inside a FreeBSD VM** under KVM (a pinned FreeBSD cloud image, the inject script on a
  NoCloud seed, its result on a marker disk) because Linux cannot write UFS2; then
  `zstd`, `SHA256SUMS`.
- **Trigger:** a tag `opnsense-firewall-v<version>` on the forge (or a manual test run,
  `IMAGE=opnsense`).
- **Result:** `tappaas-firewall.qcow2.zst`, published like the NixOS image.
- **Secrets model — bootstrap-then-rotate:** the public image bakes a well-known
  bootstrap API key + root password; on first deploy `config-firewall.sh` rotates
  both to unique values over the API and deletes the bootstrap key. Never leave a
  deployed firewall on bootstrap creds.

## 4. Documentation build

The documentation site is built in a **separate repo** and published to
**Codeberg Pages** at [tappaas.org](https://tappaas.org). It is MkDocs (Material)
built by Woodpecker CI; a source-sync step copies allow-listed `README.md` /
`INSTALL.md` / `DESIGN.md` files out of *this* repo into the site at build time,
so upstream docs stay canonical here and are never hand-copied.

A push to `main` here that changes a synced file starts that build:
[`.woodpecker/docs-trigger.yml`](.woodpecker/docs-trigger.yml) path-filters the
push and asks Woodpecker for a run of the Documentation repo. A push that changes
no synced file starts nothing, so there is no cron and no idle load on Codeberg.

The full documentation build — the sync mechanism, the CI pipeline and the
Pages hosting — is documented in the Documentation repo:

**→ [Documentation/BUILD.md](https://codeberg.org/TAPPaaS/Documentation/src/branch/main/BUILD.md)**
