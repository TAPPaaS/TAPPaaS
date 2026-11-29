# Woodpecker test runner — Installation

Primary audience: TAPPaaS admin.

## Prerequisites

1. A woodpecker module instance accepting remote agents, in the zone the runner goes into:

   ```bash
   module-manager module modify woodpecker --set 'woodpeckerRemoteAgents=true'
   module-manager module update woodpecker
   ```

2. In Woodpecker, the repository the runner serves is **not** trusted (Settings → Project →
   Trusted: security, network and volumes all off), and none of its secrets is available on
   the `push`, `pull_request` or `manual` events.

## Install

```bash
module-manager add woodpecker-tester --woodpeckerTesterServer woodpecker --woodpeckerTesterRepo tappaas/TAPPaaS
```

The update connects the agent to the server and fences what containers reach. In
Woodpecker's admin UI, **Agents** then lists it, with the labels `repo=<repository>` and
`!ci-test=true`.

## Verification

```bash
cd src/devops/woodpecker-tester && ./test.sh woodpecker-tester
```

| Check | Expect |
|---|---|
| Docker, the egress fence, the agent | active |
| the agent's health check, its labels, its server | answers; only the repository's test workflows; named |
| Docker's IPv6 | off |
| from a container: the server's web port, the VM's own sshd | refused |
| from a container: the internet, the forge | reached |

## Troubleshooting

**The agent does not appear in Woodpecker.** `journalctl -u woodpecker-agent-tester` on the
VM; check that the server accepts remote agents (port 9000 on its VM) and run the runner's
update again, which copies the current agent secret.

**A pipeline waits for an agent.** Its workflow lacks `labels: { ci-test: "true" }`, or it is
from another repository than `woodpeckerTesterRepo`.
