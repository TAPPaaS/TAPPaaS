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

| What | For |
|---|---|
| a user of its own, named like the module, in the group `stack-<stack>` | it runs as this user, never as `tappaas` (which has sudo) |
| `/var/lib/tappaas/stack/<module>/` | its executables and its descriptor, which the Environment Console reads |
| `/var/lib/tappaas/stack/<module>/credentials/` | the credentials its modules issued for it, readable by its user alone |
| `~tappaas/config/<stack>/` | its config and the desired state of its Stack's modules, shared by the Stack's managers through `stack-<stack>` |

A manager's processes (its timers, and the verbs the Environment Console runs)
run as its user, so no manager can read another's credentials.

When the manager is deleted, its user and `/var/lib/tappaas/stack/<module>/`
go, and `~tappaas/config/<stack>/` stays, so a reinstall finds the desired state
it left. The modules it managed keep their configuration.
