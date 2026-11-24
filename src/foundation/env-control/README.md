# env-control

An Environment's control plane: a small NixOS VM, one per Environment, that the
Environment's Stack managers run on.

The foundation's own managers run on the mothership and manage what every
module declares: its VM, network, identity, backup and updates. A Stack (home,
ai, …) can bring managers of its own, which configure the inside of its
running modules: the libraries in Jellyfin, the models vLLM serves, who may use
what. Those managers run here, apart from every other Environment.

- **One per Environment.** It is installed the first time a Stack manager is
  installed in an Environment, and removed when the Environment is deleted.
  Removing the last Stack manager leaves it in place. `mgmt` has none.
- **Its name** is `env-control-<env>`, and `env-control` in the default
  Environment.
- **What runs on it** are Stack managers, each an application module of its
  Stack (see [services/stackHost](services/stackHost/README.md)). A module of
  another Environment is never placed on it.
- **Each manager runs as its own user**, never as `tappaas`, so the
  credentials its modules issued for it are readable by it alone.
- **State.** Each Stack keeps its config and desired state under
  `~tappaas/config/<stack>/`. The VM is backed up as a whole.
- **Updates** come with the nightly run, like every module.

Nothing to install by hand: install a Stack manager and the control plane comes
with it.
