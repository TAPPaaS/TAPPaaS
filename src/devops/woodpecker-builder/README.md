# woodpecker-builder — Woodpecker image builder

Primary audience: TAPPaaS admin.

A Woodpecker agent with KVM, on a VM of its own, for one repository's image pipelines. It builds
the TAPPaaS VM images (the NixOS template and the OPNsense firewall image) and publishes them to
the site's artifact repository, with the GitHub release as the backup.

## What you get

| Capability | How |
|------------|-----|
| Image pipelines that need KVM | a workflow in the named repository with `labels: { image-builder: "true" }` runs here; nix builds that require `kvm` run with it |
| The OPNsense image's UFS2 step | the build boots a FreeBSD VM under KVM on this VM |
| Everything else stays where it was | the builder takes no workflow without the label, and none from another repository |

## How it is built

- A NixOS VM (`cputype host`, so the guest has `/dev/kvm`; the node needs nested
  virtualisation), 8 cores, 16 GB, a 160G thin disk for the nix store and the images in flight.
- **One Woodpecker agent**, connected to its server (`woodpeckerBuilderServer`) on port 9000 with
  the server's agent secret; the update copies the secret and the address over. The server needs
  `woodpeckerRemoteAgents` set.
- **Steps run on the VM itself** (Woodpecker's local backend), as the user `woodpecker-builder`,
  one workflow at a time. This is not isolation: it is for one repository whose image tags only
  release managers may push. The agent takes a workflow only when it is from
  `woodpeckerBuilderRepo` and carries the label `image-builder: "true"`.
- **Nix builds** go through the daemon, which offers the `kvm`, `big-parallel` and `nixos-test`
  system features. The store is cleaned weekly (older than 14 days).
- **A fence** on what the builder user reaches on the site's networks: DNS, its server's port
  9000, the forge (to clone) and the artifact repository's name on 443 (to upload). Every other
  private address is refused. The internet is open (the nix cache, base images, GitHub).
- No backup: everything on it is rebuilt from the repository.

## What is not included

- **Pipelines of other repositories, or untrusted ones.** They run on the Woodpecker server's
  own agent, in containers.
- **The secrets of the image pipelines.** They are Woodpecker secrets of the repository (an
  Artifact Keeper write token, a GitHub release token), set in Woodpecker's UI.

## Requirements

- 8 cores, 16 GB RAM, 160G thin disk; a node with nested virtualisation.
- A woodpecker module instance with `woodpeckerRemoteAgents` true, in the same zone.

## Dependencies

| Service | Why |
|---|---|
| `cluster:vm`, `templates:nixos` | the VM and its NixOS configuration |
| `network:rules` | the firewall pinholes its integrations need (its logs to Loki); it opens no port of its own |
| `logging:logs` (optional) | the VM's logs in Loki |
