# Installing the foundation-manager

It is installed into an Environment like any Stack manager:

```bash
module-manager add foundation-manager --environment <environment>
```

This installs the Environment's `env-control` first if it has none, gives the manager its own user
and folder there, issues and delivers `env-control-<environment>`'s certificate for the foundation
peer, builds the manager on the mothership and puts it on `env-control`.

Before it can answer:

- the mothership's update has issued the peer's own certificate (`ca-manager status` lists
  `foundation-peer`) and the site console runs the peer (its log says `foundation peer on …:9443`);
- the Environment has its groups: `environment-manager reconcile <environment> --apply` makes
  `<environment>-admins` and `<environment>-users` for an Environment made before they existed.

Check it on `env-control` as its own user:

```bash
sudo -u foundation-manager /var/lib/tappaas/stack/foundation-manager/bin/foundation-manager status
```

Remove it with `module-manager delete foundation-manager-<environment> --force` (a foundation
module); its certificate is removed with it.
