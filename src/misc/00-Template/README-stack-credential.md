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

Two options, for a module that needs them:

- **A part of its own file.** A credential the manager must find apart (a
  write credential beside a read one) goes under `"parts": {"write": {…}}`,
  itself a whole credential with `"purpose": "write"`. module-manager writes it
  to `credentials/<instance>-write.json` and removes that file when an issue no
  longer carries the part. Only the part names module-manager knows (`write`)
  are taken.
- **Replace, don't revoke first.** If `issue` replaces an earlier credential
  itself, the new one in before the old one goes, say `"replaces": true` in
  `stackCredential`: `stack-credentials.sh reissue` then runs `issue` alone.

Without `stackCredential` and the hook, no Stack manager ever sees your module.
