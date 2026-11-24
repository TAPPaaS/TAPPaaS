# Letting a Stack manager manage your module — `stack-credential.sh`

Read this only if a Stack manager (a module with `stackManager`) should be able
to configure the inside of your module: its users, libraries, models, rules.

A Stack manager runs on its Environment's control plane, `env-control`, and
reaches your module with a credential your module issues for it alone. Your
module states that it offers one:

```json
"stackCredential": { "kind": "api-key", "port": 8096, "contract": "mymodule-admin/1" }
```

- `kind`: `api-key`, an admin credential for your application's API; or
  `ssh-user`, a user on your VM whose sudo is limited to the commands your
  module declares. Never root.
- `port`: where the manager reaches it.
- `contract`: a name and version for what the manager may expect.

And it ships a hook, `stack-credential.sh`, beside `install.sh`. module-manager
runs it on the mothership, from your module's directory:

| Call | Does |
|---|---|
| `stack-credential.sh issue <instance> <manager>` | makes a credential for that manager only, and prints it as JSON on stdout |
| `stack-credential.sh revoke <instance> <manager>` | removes it at your module; does nothing if it is already gone |

What `issue` prints:

```json
{ "credential": 1, "instance": "mymodule", "kind": "api-key",
  "url": "http://mymodule.<zone>.internal:8096", "header": "Authorization",
  "value": "…", "contract": "mymodule-admin/1" }
```

module-manager passes it straight to the manager's `credentials/` directory on
`env-control` and keeps no copy. It calls `issue` when the manager or your
module is installed, and `revoke` when either is deleted. Print nothing else on
stdout; write messages to stderr.

Without `stackCredential` and the hook, no Stack manager ever sees your module.
