# woodpecker-tester — Woodpecker test runner

Primary audience: TAPPaaS admin.

A Woodpecker agent on a VM of its own that runs one repository's test pipelines: the offline
suites of every branch a writer pushes. It runs code it does not trust, so it holds nothing
worth taking and reaches nothing on the site it does not need.

## What you get

| Capability | How |
|------------|-----|
| A commit status on every push | a workflow in the named repository with `labels: { ci-test: "true" }` runs here; Woodpecker reports it to the forge |
| Fresh, isolated steps | each step is a new, unprivileged Docker container, capped in memory and CPU, two workflows at a time |
| Nothing else | the runner takes no workflow without the label and none from another repository |

## How it is built

- A NixOS VM: 8 cores, 12 GB, a 64G thin disk for container images.
- **One Woodpecker agent** with the Docker backend, connected to its server
  (`woodpeckerTesterServer`) on port 9000 with the server's agent secret, which the update
  copies over. The server needs `woodpeckerRemoteAgents` set.
- **Steps in containers.** No privileged step and no host volume: the repository stays
  untrusted in Woodpecker, so a step gets neither, nor the forge credential (only the clone
  step does). Each container may use 5 GiB and 3 CPUs.
- **A fence.** Containers reach the internet, the site's DNS and the forge (to clone).
  Every other address on the site's networks is refused, and so is the VM itself. Docker
  gives them no IPv6: the site's IPv6 prefixes are public, and the fence could not tell
  them from the internet.
- **No secrets.** The test pipelines declare none. A secret meant for publishing is
  allowed on events a writer's branch cannot trigger.
- **Clean up.** Containers are removed after each step; images, volumes and build cache
  older than a week are pruned weekly. No backup: nothing on it is kept.

## What is not included

- **Builds that need KVM or publish anything.** Those are the image builder's
  (`woodpecker-builder`), for trusted, tag-triggered pipelines only.
- **Pipelines of other repositories.** They run on the Woodpecker server's own agent.

## Requirements

- 8 cores, 12 GB RAM, 64G thin disk.
- A woodpecker module instance with `woodpeckerRemoteAgents` true, in the same zone.

## Dependencies

| Service | Why |
|---|---|
| `cluster:vm`, `templates:nixos` | the VM and its NixOS configuration |
| `network:rules` | the firewall pinholes its integrations need (its logs to Loki); it opens no port of its own |
| `logging:logs` (optional) | the VM's logs in Loki |
