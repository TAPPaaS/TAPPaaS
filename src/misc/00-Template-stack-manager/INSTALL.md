# 00-Template-stack-manager — installation

A template: copy it, do not install it. A Stack manager made from it installs
like any module, into the Environment whose modules it manages:

```bash
module-manager add <your-manager> --environment <env>
```

The Environment's `env-control` comes with it if the Environment has none yet.
