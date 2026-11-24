# env-control:stackHost

The place a Stack manager runs: an Environment's control plane.

A Stack manager is an application module of its Stack whose `node` is
`env-control`. It declares:

```json
"kind": "application",
"stack": "home",
"node": "env-control",
"vmname": "env-control",
"dependsOn": ["env-control:stackHost"]
```

When it is installed in an Environment, module-manager installs that
Environment's `env-control` first if it has none, and places the manager on it
(`env-control-<env>`, or `env-control` in the default Environment). A Stack
manager only ever runs on its own Environment's control plane.

What the manager gets on the control plane:

| Path | For |
|---|---|
| `/var/lib/tappaas/stack/<module>/` | its executables and its descriptor, which the Environment Console reads |
| `~tappaas/config/<stack>/` | its config and the desired state of its Stack's modules |

When the manager is deleted, its `/var/lib/tappaas/stack/<module>/` goes and
`~tappaas/config/<stack>/` stays, so a reinstall finds the desired state it
left. The modules it managed keep their configuration.
