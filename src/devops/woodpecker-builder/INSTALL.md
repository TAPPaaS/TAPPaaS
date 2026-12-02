# Woodpecker image builder — Installation

Primary audience: TAPPaaS admin.

## Prerequisites

1. A woodpecker module instance, in the zone the builder goes into, accepting remote agents:

   ```bash
   module-manager module modify woodpecker --set 'woodpeckerRemoteAgents=true'
   module-manager module update woodpecker
   ```

2. Nested virtualisation on the node that runs the builder:
   `cat /sys/module/kvm_amd/parameters/nested` (or `kvm_intel`) answers `1`.

## Install

```bash
module-manager add woodpecker-builder --woodpeckerBuilderServer woodpecker \
  --woodpeckerBuilderPublish artifact-keeper --woodpeckerBuilderRepo tappaas/TAPPaaS
```

The update connects the agent to the server and fences what it reaches. In Woodpecker's admin
UI, **Agents** then lists it, with the labels `repo=<repository>` and `!image-builder=true`.

## Post-install

1. In the repository's Woodpecker settings, add the image pipelines' secrets, each for one event:
   - `ak_image_token`, event `tag`: an Artifact Keeper token that may write to `tappaas-images`;
   - `github_release_token`, event `tag`: a GitHub token for the backup releases;
   - `ak_image_test_token`, event `manual`: a token that may write only to `tappaas-images-test`,
     for test runs.

   A manual run can be started by anyone who may push to the repository, with a pipeline file
   of their own, so the release tokens never go to `manual`.
2. On the forge, protect the image tags (`nixos-template-v*`, `opnsense-firewall-v*`) so only
   release managers may push them: a tag push runs a publish with those secrets.

## Verification

```bash
cd src/devops/woodpecker-builder && ./test.sh woodpecker-builder
```

| Check | Expect |
|---|---|
| the egress fence, the agent, the nix daemon | active |
| the agent's health check, its labels, its server | answers; only the repository's image workflows; named |
| `/dev/kvm`, nix's `kvm` system feature, a nix build that requires kvm | usable; offered; built |
| what the builder reaches | the listed names; the server's web port refused; the internet open |

## Troubleshooting

**No `/dev/kvm`.** The VM needs `cputype host` (the module's default) and the node nested
virtualisation; after enabling it on the node, stop and start the VM.

**The agent does not appear in Woodpecker.** `journalctl -u woodpecker-builder-agent` on the VM;
check that the server accepts remote agents (port 9000 on its VM) and run the builder's update
again, which copies the current agent secret.
