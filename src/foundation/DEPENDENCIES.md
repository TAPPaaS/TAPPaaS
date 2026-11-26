# TAPPaaS Foundation Layer - Dependency Documentation

Generated: 2026-11-26 by `src/foundation/generate-dependencies.py`, with [PROGRAMS.csv](PROGRAMS.csv) and [DEPENDENCIES.csv](DEPENDENCIES.csv). Do not edit by hand: change the generator and run it again.

What a foundation program is, and what each code file under `src/foundation/` depends on: the bash files it sources, the TAPPaaS programs its code names, and the site config files it reads. Read from the code, so a program called through a variable is missed and a name that only appears in a message counts; the generator's docstring has the exact rules.

## Summary

175 programs, 936 code files read (446 bash, 385 typescript, 77 python, 28 nix), 1658 direct dependencies.

| Area | Bash | Python | TypeScript | Nix | Files |
|------|-----:|-------:|-----------:|----:|------:|
| `tappaas-cicd/ui` | 6 | 0 | 173 | 1 | 180 |
| `tappaas-cicd/lib` | 36 | 0 | 37 | 1 | 74 |
| `tappaas-cicd/manager/health-manager` | 12 | 0 | 54 | 1 | 67 |
| `cluster` | 54 | 0 | 0 | 0 | 54 |
| `tappaas-cicd/controller/opnsense-controller` | 5 | 45 | 0 | 1 | 51 |
| `tappaas-cicd/scripts` | 34 | 12 | 0 | 0 | 46 |
| `backup` | 41 | 0 | 0 | 0 | 41 |
| `tappaas-cicd/manager/module-manager` | 17 | 0 | 18 | 1 | 36 |
| `tappaas-cicd/manager/site-manager` | 11 | 0 | 22 | 1 | 34 |
| `network` | 30 | 0 | 2 | 1 | 33 |
| `tappaas-cicd/manager/network-manager` | 7 | 0 | 22 | 1 | 30 |
| `tappaas-cicd/migrations` | 27 | 0 | 0 | 0 | 27 |
| `logging` | 19 | 1 | 0 | 2 | 22 |
| `tappaas-cicd/manager/backup-manager` | 4 | 0 | 14 | 1 | 19 |
| `tappaas-cicd/manager/identity-manager` | 5 | 0 | 12 | 1 | 18 |
| `templates` | 15 | 0 | 0 | 3 | 18 |
| `identity` | 14 | 0 | 0 | 2 | 16 |
| `satellite` | 14 | 0 | 0 | 0 | 14 |
| `tappaas-cicd/controller/cmdb-controller` | 3 | 0 | 9 | 1 | 13 |
| `tappaas-cicd/controller/node-provisioner` | 3 | 9 | 0 | 1 | 13 |
| `tappaas-cicd/manager/environment-manager` | 4 | 0 | 8 | 1 | 13 |
| `storage` | 10 | 0 | 0 | 0 | 10 |
| `tappaas-cicd/controller/authentik-controller` | 3 | 6 | 0 | 1 | 10 |
| `tappaas-cicd/manager/asset-manager` | 4 | 0 | 4 | 1 | 9 |
| `tappaas-cicd/manager/ca-manager` | 3 | 0 | 5 | 1 | 9 |
| `tappaas-cicd/manager/storage-manager` | 3 | 0 | 5 | 1 | 9 |
| `env-control` | 7 | 0 | 0 | 1 | 8 |
| `tappaas-cicd` | 5 | 0 | 0 | 2 | 7 |
| `tappaas-cicd/controller/proxmox-controller` | 7 | 0 | 0 | 0 | 7 |
| `tappaas-cicd/update-tappaas` | 3 | 3 | 0 | 1 | 7 |
| `pvehost` | 6 | 0 | 0 | 0 | 6 |
| `tappaas-cicd/manager/ap-manager` | 5 | 0 | 0 | 0 | 5 |
| `tappaas-cicd/manager/switch-manager` | 5 | 0 | 0 | 0 | 5 |
| `console` | 4 | 0 | 0 | 0 | 4 |
| `debianhost` | 4 | 0 | 0 | 0 | 4 |
| `tappaas-cicd/controller/pbs-controller` | 4 | 0 | 0 | 0 | 4 |
| `(top level)` | 2 | 1 | 0 | 0 | 3 |
| `tappaas-cicd/controller` | 3 | 0 | 0 | 0 | 3 |
| `tappaas-cicd/manager` | 3 | 0 | 0 | 0 | 3 |
| `tappaas-cicd/test-vm-creation` | 2 | 0 | 0 | 0 | 2 |
| `tappaas-cicd/test-repository` | 1 | 0 | 0 | 0 | 1 |
| `tappaas-cicd/test-variants` | 1 | 0 | 0 | 0 | 1 |

## Programs

89 programs, 56 scripts and 30 sourced libraries (PROGRAMS.csv lists each with its source). The front doors are the managers; controllers plug into them; the services run beside them.

| Component | Kind | Programs |
|-----------|------|----------|
| `module-manager` | manager | `module-manager`, `adopt-module.sh`, `copy-update-json.sh`, `delete-module.sh`, `install-module.sh`, `module-format.sh`, `rename-instance.sh`, `resolve-module.sh`, `set-module-field.sh`, `snapshot-vm.sh`, `suspend-module.sh`, `test-module.sh`, `test-validate-module-tier-source.sh`, `update-module.sh`, `validate-module-tier-source.sh`, `validate-modules-mandatory.sh` |
| `site-manager` | manager | `site-manager`, `convert-json-to-config.sh`, `create-configuration.sh`, `create-site.sh`, `repository.sh`, `test-create-site.sh`, `validate-catalog.sh`, `validate-configuration.sh`, `validate-site.sh` |
| `network-manager` | manager | `network-manager`, `zone-reconcile`, `network-manager-wgvpn` |
| `environment-manager` | manager | `environment-manager` |
| `identity-manager` | manager | `identity-manager`, `validate-identities.sh`, `validate-people.sh`, `people-manager` |
| `backup-manager` | manager | `backup-manager` |
| `health-manager` | manager | `health-manager`, `check-disk-threshold.sh`, `check-egress-baseline.sh`, `check-firewall-cert.sh`, `check-ha-health.sh`, `check-pve-unmanaged.sh`, `check-repo-signatures.sh`, `check-siem-coverage.sh`, `reboot-guest.sh`, `update-os.sh` |
| `storage-manager` | manager | `storage-manager` |
| `ca-manager` | manager | `ca-manager` |
| `asset-manager` | manager | `asset-manager`, `position-manager`, `rack-manager` |
| `ap-manager` | manager | `ap-manager`, `setup-wlan-secrets.sh`, `ap-controller` |
| `switch-manager` | manager | `setup-switches.sh`, `switch-manager`, `switch-controller` |
| `pbs-controller` | controller | `pbs-controller`, `backup-controller` |
| `authentik-controller` | controller | `authentik-controller`, `authentik-manager`, `identity-controller` |
| `node-provisioner` | controller | `node-provisioner` |
| `opnsense-controller` | controller | `opnsense-controller`, `opnsense-firewall`, `zone-manager`, `dns-manager`, `dhcp-manager`, `unbound-manager`, `ipv6-manager`, `mdns-manager`, `caddy-manager`, `nat-manager`, `snat-manager`, `acme-manager`, `trust-manager`, `syslog-manager`, `rules-manager`, `test-network-manager`, `opnsense-ensure-patches`, `opnsense-manager` |
| `proxmox-controller` | controller | `migrate-node.sh`, `migrate-vm.sh`, `proxmox-controller`, `resize-disk.sh`, `proxmox-manager` |
| `cmdb-controller` | controller | `cmdb-controller`, `cmdb` |
| `update-tappaas` | service | `update-tappaas` |
| `console` | service | `console`, `tappaas` |

## Most depended upon

| File or program | Files that name it | What it is |
|-----------------|------------------:|------------|
| `common-install-routines.sh` | 163 | script — tappaas-cicd/lib |
| `site.json` | 132 | config file |
| `module-manager` | 101 | program — manager: module-manager |
| `zones.json` | 94 | config file |
| `site-manager` | 70 | program — manager: site-manager |
| `network-manager` | 54 | program — manager: network-manager |
| `backup-manager` | 52 | program — manager: backup-manager |
| `health-manager` | 49 | program — manager: health-manager |
| `environments/` | 34 | config file |
| `asset-manager` | 31 | program — manager: asset-manager |
| `update-tappaas` | 27 | program — service: update-tappaas |
| `environment-manager` | 26 | program — manager: environment-manager |
| `dns-manager` | 24 | program — controller: opnsense-controller |
| `ap-manager` | 24 | program — manager: ap-manager |
| `network.json` | 23 | config file |
| `opnsense-controller` | 23 | program — controller: opnsense-controller |
| `switch-manager` | 22 | program — manager: switch-manager |
| `identity-manager` | 22 | program — manager: identity-manager |
| `component-install-lib.sh` | 22 | script — tappaas-cicd/lib |
| `ca-manager` | 21 | program — manager: ca-manager |
| `storage-manager` | 20 | program — manager: storage-manager |
| `module-catalog.json` | 19 | config file |
| `pbs-job.sh` | 18 | sourced file |
| `update-module.sh` | 15 | program — manager: module-manager |
| `node-provisioner` | 15 | program — controller: node-provisioner |
| `install-module.sh` | 15 | program — manager: module-manager |
| `authentik-controller` | 15 | program — controller: authentik-controller |
| `control-plane.json` | 14 | config file |
| `pbs-namespace.sh` | 14 | sourced file |
| `components.json` | 13 | config file |

## Entry points

Programs and scripts no other foundation code names: what an operator, a timer, a node or another repository runs.

- **manager: ap-manager:** `ap-controller`, `setup-wlan-secrets.sh`
- **manager: health-manager:** `check-firewall-cert.sh`, `check-repo-signatures.sh`, `check-siem-coverage.sh`
- **manager: module-manager:** `module-format.sh`, `validate-module-tier-source.sh`, `validate-modules-mandatory.sh`
- **manager: site-manager:** `test-create-site.sh`
- **controller: opnsense-controller:** `opnsense-manager`
- **controller: pbs-controller:** `backup-controller`
- **tappaas-cicd/lib:** `audit-jq-readers.sh`, `test-common-install-routines.sh`, `test-config-readers.sh`, `test-converge-lib.sh`, `test-ha-vm-lib.sh`, `test-log-shipping.sh`, `test-metrics-shipping.sh`, `test-repo-sync.sh`, `test-security-monitoring.sh`, `test-service-metrics.sh`, `test-simulate.sh`, `test-unbound-prune.sh`, `test-verify-repo.sh`
- **tappaas-cicd/scripts:** `control-plane-registry.sh`, `flake-pin-audit.sh`, `migrate-drop-variant.sh`, `move-module.sh`, `nixos-baseline-eval.sh`, `tappaas-alert-watchdog.sh`, `tappaas-render-fragments.sh`, `tappaas-unit-notice.sh`, `tappaas-unit-run.sh`, `test-tappaas-repair-ownership.sh`, `update-tappaas-schedule.sh`

## What each front door calls

Each manager, controller and service, with the programs, sourced files and config files its source names directly.

### `module-manager` (manager)

```mermaid
graph LR
    n0["module-manager"]
    n0 --> n1["switch-manager"]
    n0 --> n2["components.json"]
    n0 --> n3["install-module.sh"]
    n0 --> n4["adopt-module.sh"]
    n0 --> n5["update-module.sh"]
    n0 --> n6["delete-module.sh"]
    n0 --> n7["test-module.sh"]
    n0 --> n8["snapshot-vm.sh"]
    n0 --> n9["migrate-vm.sh"]
    n0 --> n10["suspend-module.sh"]
    n0 --> n11["control-plane.json"]
    n0 --> n12["site.json"]
    n0 --> n13["module-catalog.json"]
    n0 --> n14["zones.json"]
    n0 --> n15["site-manager"]
    n0 --> n16["rename-instance.sh"]
    n0 --> n17["set-module-field.sh"]
    n0 --> n18["network.json"]
    n0 --> n19["network-manager"]
```

### `site-manager` (manager)

```mermaid
graph LR
    n0["site-manager"]
    n0 --> n1["asset-manager"]
    n0 --> n2["validate-site.sh"]
    n0 --> n3["identity-manager"]
    n0 --> n4["network-manager"]
    n0 --> n5["tappaas-metrics-target.sh"]
    n0 --> n6["module-manager"]
    n0 --> n7["environment-manager"]
    n0 --> n8["create-site.sh"]
    n0 --> n9["repository.sh"]
    n0 --> n10["update-tappaas"]
    n0 --> n11["adopt-module.sh"]
    n0 --> n12["site.json"]
    n0 --> n13["health-manager"]
    n0 --> n14["prepare-netboot.sh"]
    n0 --> n15["copy-update-json.sh"]
    n0 --> n16["channels.json"]
    n0 --> n17["module-catalog.json"]
    n0 --> n18["node-provisioner"]
    n0 --> n19["switch-manager"]
    n0 --> n20["zones.json"]
    n0 --> n21["update-module.sh"]
    n0 --> n22["storage-manager"]
    n0 --> n23["tappaas-support-bundle.sh"]
    n0 --> n24["site-notify.sh"]
```

### `network-manager` (manager)

```mermaid
graph LR
    n0["network-manager"]
    n0 --> n1["dns-manager"]
    n0 --> n2["caddy-manager"]
    n0 --> n3["network-manager-wgvpn"]
    n0 --> n4["opnsense-firewall"]
    n0 --> n5["zones.json"]
    n0 --> n6["cmdb-controller"]
    n0 --> n7["health-manager"]
    n0 --> n8["asset-manager"]
    n0 --> n9["site-manager"]
    n0 --> n10["switch-manager"]
    n0 --> n11["ap-manager"]
    n0 --> n12["module-manager"]
    n0 --> n13["backup-manager"]
    n0 --> n14["environment-manager"]
    n0 --> n15["site.json"]
    n0 --> n16["environments/"]
    n0 --> n17["zone-manager"]
    n0 --> n18["proxmox-controller"]
    n0 --> n19["snat-manager"]
    n0 --> n20["ipv6-manager"]
```

### `environment-manager` (manager)

```mermaid
graph LR
    n0["environment-manager"]
    n0 --> n1["site.json"]
    n0 --> n2["network-manager"]
    n0 --> n3["module-manager"]
    n0 --> n4["unbound-manager"]
    n0 --> n5["acme-manager"]
    n0 --> n6["ca-manager"]
    n0 --> n7["zones.json"]
    n0 --> n8["environments/"]
    n0 --> n9["health-manager"]
    n0 --> n10["tappaas-metrics-target.sh"]
```

### `identity-manager` (manager)

```mermaid
graph LR
    n0["identity-manager"]
    n0 --> n1["authentik-controller"]
```

### `backup-manager` (manager)

```mermaid
graph LR
    n0["backup-manager"]
    n0 --> n1["pbs-controller"]
    n0 --> n2["tappaas-metrics-target.sh"]
    n0 --> n3["site.json"]
    n0 --> n4["update-module.sh"]
    n0 --> n5["cmdb-controller"]
    n0 --> n6["site-manager"]
    n0 --> n7["environment-manager"]
    n0 --> n8["module-manager"]
    n0 --> n9["zones.json"]
```

### `health-manager` (manager)

```mermaid
graph LR
    n0["health-manager"]
    n0 --> n1["tappaas"]
    n0 --> n2["backup-manager"]
    n0 --> n3["storage-manager"]
    n0 --> n4["proxmox-controller"]
    n0 --> n5["site-manager"]
    n0 --> n6["switch-manager"]
    n0 --> n7["site.json"]
    n0 --> n8["module-manager"]
    n0 --> n9["control-plane.json"]
    n0 --> n10["components.json"]
    n0 --> n11["site-notify.sh"]
    n0 --> n12["tappaas-metrics-target.sh"]
    n0 --> n13["network-manager"]
    n0 --> n14["ipv6-manager"]
    n0 --> n15["zones.json"]
    n0 --> n16["update-os.sh"]
    n0 --> n17["reboot-guest.sh"]
    n0 --> n18["update-tappaas"]
    n0 --> n19["tappaas-train.sh"]
    n0 --> n20["cve-triage.sh"]
    n0 --> n21["module-catalog.json"]
```

### `storage-manager` (manager)

```mermaid
graph LR
    n0["storage-manager"]
    n0 --> n1["module-manager"]
    n0 --> n2["proxmox-controller"]
    n0 --> n3["cmdb-controller"]
    n0 --> n4["install-module.sh"]
    n0 --> n5["site-manager"]
```

### `ca-manager` (manager)

```mermaid
graph LR
    n0["ca-manager"]
    n0 --> n1["trust-manager"]
    n0 --> n2["caddy-manager"]
    n0 --> n3["acme-manager"]
    n0 --> n4["site.json"]
```

### `asset-manager` (manager)

```mermaid
graph LR
    n0["asset-manager"]
    n0 --> n1["site-manager"]
    n0 --> n2["site.json"]
    n0 --> n3["network-manager"]
    n0 --> n4["cmdb-controller"]
```

### `ap-manager` (manager)

```mermaid
graph LR
    n0["ap-manager"]
    n0 --> n1["common-install-routines.sh"]
    n0 --> n2["cli-gate.sh"]
    n0 --> n3["wlan-lib.sh"]
    n0 --> n4["asset-role.sh"]
    n0 --> n5["controller-lib.sh"]
    n0 --> n6["locations.sh"]
    n0 --> n7["cmdb-report.sh"]
    n0 --> n8["asset-manager"]
    n0 --> n9["site-manager"]
    n0 --> n10["network-manager"]
    n0 --> n11["zones.json"]
```

### `switch-manager` (manager)

```mermaid
graph LR
    n0["switch-manager"]
    n0 --> n1["common-install-routines.sh"]
    n0 --> n2["cli-gate.sh"]
    n0 --> n3["controller-lib.sh"]
    n0 --> n4["locations.sh"]
    n0 --> n5["asset-role.sh"]
    n0 --> n6["cmdb-report.sh"]
    n0 --> n7["asset-manager"]
    n0 --> n8["site-manager"]
    n0 --> n9["ap-manager"]
    n0 --> n10["network-manager"]
    n0 --> n11["zones.json"]
```

### `pbs-controller` (controller)

```mermaid
graph LR
    n0["pbs-controller"]
    n0 --> n1["cli-gate.sh"]
    n0 --> n2["module-manager"]
    n0 --> n3["backup-manager"]
```

### `authentik-controller` (controller)

Names no other program or config file.

### `node-provisioner` (controller)

```mermaid
graph LR
    n0["node-provisioner"]
    n0 --> n1["dhcp-manager"]
```

### `opnsense-controller` (controller)

Names no other program or config file.

### `proxmox-controller` (controller)

```mermaid
graph LR
    n0["proxmox-controller"]
    n0 --> n1["common-install-routines.sh"]
    n0 --> n2["zones.json"]
```

### `cmdb-controller` (controller)

```mermaid
graph LR
    n0["cmdb-controller"]
    n0 --> n1["components.json"]
    n0 --> n2["health-manager"]
    n0 --> n3["asset-manager"]
    n0 --> n4["module-manager"]
    n0 --> n5["zones.json"]
    n0 --> n6["environments/"]
```

### `update-tappaas` (service)

```mermaid
graph LR
    n0["update-tappaas"]
    n0 --> n1["module-manager"]
    n0 --> n2["backup-manager"]
    n0 --> n3["unbound-manager"]
    n0 --> n4["tappaas-repair-ownership.sh"]
    n0 --> n5["site-manager"]
    n0 --> n6["tappaas-self-rebuild.sh"]
    n0 --> n7["tappaas-collation-reconcile.sh"]
    n0 --> n8["site.json"]
    n0 --> n9["zones.json"]
```

### `console` (service)

```mermaid
graph LR
    n0["console"]
    n0 --> n1["install-access.sh"]
    n0 --> n2["module-manager"]
    n0 --> n3["network-manager"]
    n0 --> n4["health-manager"]
    n0 --> n5["backup-manager"]
    n0 --> n6["switch-manager"]
    n0 --> n7["site.json"]
    n0 --> n8["module-catalog.json"]
    n0 --> n9["cmdb"]
    n0 --> n10["zones.json"]
    n0 --> n11["site-manager"]
    n0 --> n12["storage-manager"]
    n0 --> n13["environment-manager"]
    n0 --> n14["node-provisioner"]
    n0 --> n15["identity-manager"]
    n0 --> n16["rest-of-foundation.sh"]
    n0 --> n17["ap-manager"]
    n0 --> n18["cmdb-controller"]
    n0 --> n19["update-tappaas"]
    n0 --> n20["control-plane.json"]
    n0 --> n21["asset-manager"]
    n0 --> n22["ca-manager"]
    n0 --> n23["ipv6-manager"]
```
