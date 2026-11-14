# tappaas-cicd

Primary audience: TAPPaaS admin.

The TAPPaaS "mothership" — the control-plane VM that installs, updates, tests and
configures every other module in the system.

## What you get

| Capability | Access from | How |
|------------|-------------|-----|
| Admin shell + module toolbox | mgmt zone | `ssh tappaas@tappaas-cicd`; `install-module.sh`, `update-module.sh`, `test-module.sh`, `delete-module.sh`, … in `~/bin` |
| Domain managers (config state) | mothership CLI | `site-manager`, `environment-manager`, `module-manager`, `network-manager`, `identity-manager`, `health-manager`, `storage-manager`, `ca-manager`, … |
| Infrastructure controllers (runtime state) | mothership CLI | `opnsense-controller`, `proxmox-controller`, `switch-manager`, `authentik-controller`, `node-provisioner`, … |
| The CMDB: the actual state of the site, with history (ADR-040) | mothership CLI | `cmdb show` · `query` · `history` · `impact` · `report` · `rescan` · `class` · `resolve`, the client of `cmdb.service` ([`cmdb-controller`](./controller/cmdb-controller/README.md)) on `/run/cmdb/cmdb.sock`, its store PostgreSQL's database `cmdb` on this VM |
| Scheduled system updates | automatic | `update-tappaas.service`, started by a timer rendered from `site.json` `updateSchedule`; the unit updates the mothership itself first (logs → journald → Loki) |
| Run an update now | mothership CLI | `site-manager update [--dry-run] [--force] [--no-git-pull]` — starts the unit and follows it |
| Pause one repository's pull | mothership CLI | `site-manager repository hold <name> --reason … [--until …]` / `release` (#653) |
| Local changes a sync set aside | mothership CLI | `site-manager repository stash list` — then `show` / `restore` / `discard --force` (#681) |
| Failed-update notice | automatic | mail to `site.json` `email` through a Proxmox node, naming the step that failed, with a support bundle of the run attached; the next clean run sends "RESOLVED: update sweep OK again" as a reply to it |
| Alert mails | automatic | every notice goes through `site-notify.sh`: the update notices, the log alerts (see [logging](../logging/README.md)), the security scan. An ALERT and its RESOLVED are one condition, so they thread in your mail client; `site-notify.sh --list-open` lists the open ones |
| Support bundle | automatic, or mothership CLI | `tappaas-support-bundle.sh`: the logs of the event, the site's state and its configuration with personal data and secrets removed, attached to the alerts that need one. You decide whether to forward it — to `site.json` `supportEmail` (empty by default; `site-manager site modify --set supportEmail=<addr>`). Bundles and their decoding maps stay in `/var/lib/tappaas/support/` — see [Support bundle](#support-bundle) |
| Test the alert mail | mothership CLI | `tappaas-support-bundle.sh --test [--to <addr>]` — a test ALERT with a bundle of the last update run, then its RESOLVED ([Support bundle](#support-bundle)) |
| System configuration store | mothership | `/home/tappaas/config` (`site.json`, `zones.json`, environments, module jsons) |
| Unattended node adding (PXE or USB stick) | console Add node, or mothership CLI | `site-manager node add <name>` (netboot assets staged at install); `--adopt <ipv4>` joins a Proxmox installed by hand |
| Admin VPN termination on OPNsense | anywhere (WireGuard) | set up at install; enrol devices with `network-manager wgvpn` per [ADMIN-VPN.md](./manager/network-manager/ADMIN-VPN.md) |
| Module store registration | mothership CLI | `repository.sh add <repo>` for community module stores |
| The console: the site's web UI (ADR-034, P1 read-only) | mgmt, admin VPN | `tappaas-console.service` on port 9097, built from [`ui/`](./ui/README.md); published at `console.<domain>` behind the gate by the [`console`](../console/README.md) module; before identity exists, with the setup token in `~/config/console-setup-token` (the install summary names the file, never the token) |
| The mothership's SSH key | mothership CLI | `cicd-key.sh status` · `rotate` · `recover` — see [Mothership SSH key](#mothership-ssh-key) below (#122, #755) |

## Mothership SSH key

The mothership holds one SSH key, `~/.ssh/id_ed25519` (comment `tappaas-cicd`). It is root on
every node, so treat it as the site's master key. `cicd-key.sh` manages everything that trusts it:

| Target | Login | File the key lives in |
|--------|-------|-----------------------|
| Proxmox nodes | `root` | `/etc/pve/priv/authorized_keys` (cluster-wide) |
| VMs | `tappaas` | `/home/tappaas/.ssh/authorized_keys` (cloud-init put it there) |
| Managed machine modules — an adopted `debianhost`, the satellite | `root` at the machine's `address` | `/root/.ssh/authorized_keys` |

Not targets: the firewall (it trusts a separate key, `~/.ssh/tappaas-fw`), an **unmanaged**
machine (the mothership's key was removed on purpose — the satellite vault), and a `pvehost`
instance (it is a node, covered by the cluster file).

**`cicd-key.sh status`** — read-only. Shows each target with ✓, and warns about any *other*
`tappaas-cicd` key still trusted (a stale mothership key is root on every node until removed).

**`cicd-key.sh rotate [--dry-run] [--skip-unreachable]`** — use when the current key still works
but may have been exposed (a leaked backup, a lost disk), or as routine hygiene. Always start
with `--dry-run`, which lists every target and changes nothing. The real run:

1. checks the current key reaches every target — and **refuses to start** if any VM or managed
   machine is in doubt: no answer, a host key that does not match `known_hosts`, or a machine
   with no `address`. Skipping one would leave the old key valid there and lock the mothership
   out of it after the switch;
2. generates a new key and **adds** it everywhere;
3. **proves** the new key logs in to every target — if any refuses, it stops here and the old
   key keeps working everywhere;
4. **switches** the mothership to the new key (the old one is archived as
   `~/.ssh/id_ed25519.old-<time>`);
5. **revokes** every other `tappaas-cicd` key on every target, and refreshes the copies on the
   nodes (`/root/tappaas/tappaas-cicd.pub`, and the console debug key where it exists);
6. verifies every target again.

Run it when no update is in progress (it refuses while `update-tappaas.service` runs).
`--skip-unreachable` proceeds past a stopped VM or an unreachable machine and names it as
**not rotated**: the old key may still be valid there, so bring it up and rotate again.

**`cicd-key.sh recover [--dry-run]`** — use when the old key is **lost**, after a mothership
reinstall. Nodes first: paste the one line it prints into any node's web-GUI *Shell*. It then
puts the key on every VM through its QEMU guest agent (no SSH to the VM needed) and revokes the
old one. A machine has no guest agent: if it already takes the new key it is finished over SSH,
otherwise recover prints the line to run on that machine's console — run recover again after.
A Windows VM is named for a manual fix. The full procedure is in
[Disaster Recovery](../backup/RESTORE.md) §5.2.

## Support bundle

A support bundle is one file holding what a supporter needs to look at a problem: the logs of
the event, the site's state and its configuration, with personal data and secrets removed. Some
alert mails carry one; you can also make one yourself and mail it. Nothing is ever sent to the
maintainers by the site: you decide whether to forward a bundle.

**Make one** — on tappaas-cicd, as `tappaas`:

```bash
tappaas-support-bundle.sh --reason "<what went wrong>" [--unit <unit>]... [--since <time> [--until <time>]] [--out <dir>] [--no-cluster]
```

| Option | What it does |
|--------|--------------|
| `--reason` | why it was made; written into the bundle's `manifest.json` |
| `--unit` | a systemd unit whose journal goes in, e.g. `update-tappaas.service` or `tappaas-console.service`; repeatable |
| `--since` / `--until` | the time window, in `journalctl` syntax (`-3h`, `"2026-11-14 08:00"`). It picks the journal lines and the module test logs (`~/logs`) written in it. Without it: the first unit's last run, or the last two hours when no unit is given |
| `--out` | where the bundle is written (default `/var/lib/tappaas/support/`) |
| `--no-cluster` | do not ask a node for the cluster's state (when the nodes are the problem) |

It prints the bundle's path, `tappaas-support-<site>-<time>.tar.gz`, and shows its progress on
stderr. Bundles are mode 0600 and the newest 20 are kept.

**Mail it** — `site-notify.sh` sends through a Proxmox node's mail system, like every alert:

```bash
B=$(tappaas-support-bundle.sh --reason "console shows errors" --unit tappaas-console.service --since -3h)
echo "Support bundle attached." | site-notify.sh --subject "support bundle" --attach "$B" [--to <addr>]
```

Without `--to` it goes to the site's `email`. The mail says to forward the bundle to the
site's support address, `supportEmail` (empty by default; set it with
`site-manager site modify --set supportEmail=<addr>`). A bundle over 5 MB is not attached: the
mail says where it is on tappaas-cicd. Add `--dry-run` to print the mail instead of sending it.

**Test the whole path** — on a good day, to prove the alert mail and the attachment arrive:

```bash
tappaas-support-bundle.sh --test [--to <addr>] [--dry-run]
```

It makes a bundle of the last update run and sends it with a test ALERT, then its RESOLVED as a
reply, so the two thread in your mail client. No action is needed on either.

**What is in a bundle**

- `journal/` — the journals of the units named, over the window.
- `logs/` — the module test logs written in the window, newest first (at most 60 files, 4 MB).
- `state/` — versions, failed units, modules, disk use, open alerts, and the cluster's state
  and guests read from a node.
- the configuration: the files that say how the site is built — site, network, zones, cluster,
  storage, backup, control plane, switches, the environments and every module's own JSON.
- `manifest.json` — why it was made and how much was replaced.

**Never in it:** people and identities, VPN and backup peers, provisioning records, firewall
state, the SBOM, and backup copies of config files.

**Replaced, in the configuration and every log alike:**

| What | Becomes |
|------|---------|
| secrets (fields named like one, `password=…` in logs) | `REDACTED` |
| the owner's and users' names, peers' names | `person-N` |
| addresses, cities, coordinates | `place-N` |
| e-mail addresses | `user-N@<their domain>` |
| public IP addresses | `203.0.113.N` / `2001:db8::N` |

Domains, private addresses, MAC addresses and module, environment and zone names are kept, so
the bundle still shows how the site fits together. If anonymizing fails, no bundle is written.

**Decoding a supporter's question.** Next to each bundle in `/var/lib/tappaas/support/` lies its
map (original → replacement), also mode 0600. It is never in the bundle: when a supporter asks
about `person-2` or `place-1`, look it up there.

**Alerts that carry a bundle:** a failed, degraded or stopped update run; quorum lost, HA
fencing, a silent host, a stuck HA service, a lost network leg, failed replication or backup, an
out-of-memory kill; and "log alerting is down". Not the disk-error and security alerts, the
vulnerability scan, the switch read, or any RESOLVED mail.

## Architecture

```mermaid
flowchart TB
    subgraph Capabilities
        Automation[Automation Capability]
        Deployment[Deployment Capability]
    end

    subgraph CICDModule["tappaas-cicd module"]
        Mothership["tappaas-cicd VM — mothership"]
        subgraph SubComponents["Sub-Components"]
            Toolbox[Module toolbox scripts]
            Managers[Domain managers]
            Controllers[Infrastructure controllers]
        end
        Mothership --> Toolbox
        Mothership --> Managers
        Mothership --> Controllers
    end

    subgraph ClusterModule["cluster module"]
        VMService([vm service])
        HAService([ha service])
    end

    Automation -.->|realized by| Mothership
    Deployment -.->|realized by| Mothership
    Mothership -->|depends on| VMService
    Mothership -->|depends on| HAService
```

The Automation and Deployment capabilities are realized by the mothership VM through
its toolbox scripts, domain managers and infrastructure controllers. The module
provides no `dependsOn` services of its own (`provides: []` in `tappaas-cicd.json`)
— it is the control plane that installs and drives every other module.

## What is not included

- The hypervisor layer (`cluster`), the firewall (`network`), the base images
  (`templates`) — this VM *drives* them, it does not contain them.
- Backup, identity and logging services — separate foundation modules that this VM
  installs (`rest-of-foundation.sh`).
- TLS certificate issuance — a post-install step (`acme-setup.sh`).

## Requirements

- The NixOS template (VM 8080) imported on the cluster (`templates` module).
- The OPNsense firewall at `10.0.0.1` (`network` module). Without it the platform is
  configured with `firewallType: "NONE"` and proxy/rules need manual handling.
- Defaults (from `tappaas-cicd.json`): VM 130 in zone `mgmt`, 4 cores, 8 GB RAM,
  32 GB disk on `tanka1`, HA replication every 15 min.

## Dependencies

| Depends on | Purpose |
|------------|---------|
| `cluster:vm` | Creates the mothership VM (clone of the NixOS template) |
| `cluster:ha` | HA placement + `*/15` replication of the VM |

For installation steps see [INSTALL.md](./INSTALL.md).

How a release reaches a site — the three channels, the two-week boundary, the version each
boundary cuts and the `tappaas-train.sh` command that runs one:
[RELEASE-TRAIN.md](./RELEASE-TRAIN.md). What the
mothership updates on its own, and when: [UPDATE-POLICY.md](./UPDATE-POLICY.md). What a site checks
before it runs new code, and how to read the result: [VERIFIED-UPDATES.md](./VERIFIED-UPDATES.md).
How releases are signed, by whom, and how to sign a module repository of your own:
[SIGNING.md](./SIGNING.md).

Design and implementation detail (component contract, manager/controller dispatch):
[DESIGN.md](./DESIGN.md). Test coverage: [TEST.md](./TEST.md). Remote admin access:
[ADMIN-VPN.md](./manager/network-manager/ADMIN-VPN.md). The `manager/` and `controller/` subtrees carry their
own READMEs.
