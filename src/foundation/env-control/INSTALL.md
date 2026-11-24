# env-control — installation

Nothing to do by hand. `env-control` is installed when the first Stack manager
is installed in an Environment:

```bash
module-manager add <stack-manager> --environment <env>
```

To install it on its own, ahead of any Stack manager:

```bash
module-manager add env-control --environment <env>
```

It cannot be installed in `mgmt`. It is deleted with its Environment
(`environment-manager delete <env>`); deleting it alone needs `--force`.
