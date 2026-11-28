# cluster:vm service

Creates and converges a module's **Proxmox QEMU guest** — the VM most TAPPaaS
modules run in. It owns the guest's identity, sizing, disks and NICs, and is the
reference implementation of the ADR-020 change model: every change class in the
taxonomy appears here, and `report-service.sh` is the one read of a guest's
actual state that drift, test and health all share.

26 fields — 5 `set` · 8 `composite` · 2 `hook` · 11 `none`.

The reference manifest: every class in the taxonomy appears here, each read off
what `update-service.sh` did before ADR-020.

## The composite: how eight fields become two strings

`bridge0`/`zone0`/`mac0`/`trunks0` are not applied one at a time — they are the
four inputs to `net0`, and `net1` is built the same way from the `…1` set. The
converge renders one `qm set -net0 …` per NIC no matter how many of the four
drifted, and the NIC's **effective class is the worst of the inputs that actually
drifted**: `trunks0` alone stays `in-place`, but `trunks0` together with `zone0`
reboots. See
[the apply modes](../../../tappaas-cicd/UPDATE-POLICY.md#composite--one-provider-string-many-declared-fields).

`bridge1` doubles as the second NIC's on/off switch — `NONE` removes `net1`
entirely, which is why it normalizes as `optional`.

<!-- BEGIN GENERATED FIELDS -- edit the manifest, not this block -->

## Fields

`cluster:vm` owns **34** declared field(s). Each table below carries the field's full definition and, where the service applies it, what a change to it does (in place, a restart, a rebuild).

### `vmname`

Name of the VM, also used as module name and OS hostname

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `<computed from module name + environment>` |
| Pattern | `^[a-zA-Z][a-zA-Z0-9-]*$` |
| Example | `nextcloud` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `in-place` |
| Apply mode | `set` |
| Reported as | `name` |
| Provider flag | `--name` |

**About the field.** vmname is COMPUTED at install time and need not be authored in the module JSON. The installer derives it from the module name and the target environment: '<module>' when the environment is the default environment, else '<module>-<environment>'. An explicit vmname in the JSON still wins (back-compat). The field is retained in the schema for legacy module configs.

**Why this change class.** Proxmox spells the guest name 'name'. Only reconciled when the guest reports one.

### `vmtag`

Proxmox tags for the VM. Comma-separated list, no spaces.

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `TAPPaaS` |
| Format | `^[a-zA-Z0-9]+(,[a-zA-Z0-9]+)*$` |
| Example | `TAPPaaS,Foundation` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `in-place` |
| Apply mode | `set` |
| Normalizer | `tags` |
| Reported as | `tags` |
| Provider flag | `--tags` |

**Why this change class.** Proxmox stores tags lowercased, de-duplicated and ';'-joined; module JSON may use mixed case and commas. The 'tags' normalizer is that canonicalisation, moved from update-service.sh's normalize_tags into the one differ. The schema default 'TAPPaaS' is DESIRED state, not just a create-time seed (ADR-020 D9): an undeclared vmtag means the guest should carry exactly 'TAPPaaS', which is also what both create paths apply, so config and guest agree from install without an adoption step. qm set --tags REPLACES the list, so a tag added in the Proxmox UI is drift and the converge writes it back — intended: config is authoritative.

### `cores`

Number of CPU cores allocated to the VM

| Attribute | Value |
|---|---|
| Type | `integer` |
| Default | `2` |
| Minimum | `1` |
| Maximum | `128` |
| Example | `4` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `in-place` |
| Apply mode | `set` |
| Normalizer | `integer` |
| Reported as | `cores` |
| Provider flag | `--cores` |

### `coresSmallLarge`

[small, large]: the cores this guest gets on a small site and on a large one; cores is the medium value. Absent: cores at every size.

| Attribute | Value |
|---|---|
| Type | `array` |
| Default | *(none)* |
| Example | `1`, `4` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**About the field.** small ≤ cores ≤ large. An explicit cores at install (--cores, --set) wins over the size.

**Why this change class.** A sizing policy, read when the config is written: at install and before the 3-way merge on update, where it picks the value of the field it sizes for the site's or environment's size. Nothing on the cluster to compare.

### `memory`

RAM allocation in megabytes

| Attribute | Value |
|---|---|
| Type | `integer` |
| Default | `4096` |
| Minimum | `512` |
| Example | `8192` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `in-place` |
| Apply mode | `set` |
| Normalizer | `integer` |
| Reported as | `memory` |
| Provider flag | `--memory` |

**About the field.** Value in MB (e.g., 4096 = 4GB)

### `memorySmallLarge`

[small, large]: the memory (MiB) this guest gets on a small site and on a large one; memory is the medium value. Absent: memory at every size.

| Attribute | Value |
|---|---|
| Type | `array` |
| Default | *(none)* |
| Example | `1024`, `8192` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**About the field.** small ≤ memory ≤ large. Small minimums are set so foundation, home and office fit one 32 GB node.

**Why this change class.** A sizing policy, read when the config is written: at install and before the 3-way merge on update, where it picks the value of the field it sizes for the site's or environment's size. Nothing on the cluster to compare.

### `cputype`

CPU type emulation for the VM

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `host` |
| Example | `host` |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `in-place` |
| Apply mode | `set` |
| Reported as | `cpu` |
| Provider flag | `--cpu` |

**About the field.** Use 'host' for best performance, or a specific CPU model for migration compatibility

**Why this change class.** Proxmox spells it 'cpu'. The undeclared default resolves to 'host' — from module-fields.json, via the one resolver, NOT from a cfg() ladder in this service.

### `bridge0`

Proxmox bridge for the VM's first network interface (net0)

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `lan` |
| Example | `lan` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `in-place-reboot` |
| Apply mode | `composite` |
| Reported as | `net0.bridge` |
| Composite input to | `net0` |

**Why this change class.** A bridge change moves the guest to a different L2 segment, so it must re-DHCP — hence the reboot.

### `zone0`

The security zone the FIRST network interface connects to; it must exist in zones.json. For a VM or LXC: which Proxmox bridge VLAN its virtual NIC is attached to. For a machine (kind: machine): which network its first physical NIC is cabled to — recorded, not yet enforced (connecting a machine's port on the switch is its own issue).

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `mgmt` |
| Format | `^[a-z][a-zA-Z0-9]*$` |
| Example | `srvHome` |
| Required by | *(none)* |
| Used by | `general`, `cluster:vm`, `cluster:lxc` |
| Change class | `in-place-reboot` |
| Apply mode | `composite` |
| Normalizer | `vlan` |
| Reported as | `net0.tag` |
| Composite input to | `net0` |

**About the field.** Zone determines VLAN tag. 'mgmt' is untagged traffic. camelCase only — no underscores or hyphens. When zone0 is unset it DEFAULTS to the target environment's zone (the Service zone in zones.json whose environment names it); pre-cutover (no site.json/environments) it falls back to resolve_default_zone()'s behaviour. An explicit zone0 in the module JSON always wins. A RELEASED module names zone0 only when it must live in a particular kind of zone (dmz, an IoT zone, edge); a foundation module that names none is recorded as mgmt by copy-update-json.sh. Once deployed it is the site's: the update merge keeps it (apply-json-merge.sh rule 1b) — move an install with module modify --set zone0=…

**Why this change class.** The zone resolves to net0's VLAN tag; a new tag is a new subnet, so the guest must renew DHCP and re-register DNS.

### `mac0`

MAC address for the net0 network port

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `<randomly generated>` |
| Format | `^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$` |
| Example | `BC:24:11:00:01:10` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `in-place-reboot` |
| Apply mode | `composite` |
| Reported as | `net0.mac` |
| Composite input to | `net0` |

**Why this change class.** A new MAC is a NEW IDENTITY on the wire: the guest takes a fresh DHCP lease, very likely a different address, and its DNS record must follow — exactly the reboot → wait-for-lease → re-register chain net0 already declares. Classed in-place until ADR-020 P6, inherited from a comment that grouped 'trunk- or MAC-only' changes as live; the two are not alike, because trunks is a BRIDGE-side allow-list the guest never sees while the MAC is the guest's own NIC. A netN property needing device re-creation (queues) is a disruptive hot-replug, and the MAC takes the same path. When the module pins no mac0 the field has no desired value at all and the LIVE MAC is carried across, which is why the manager assembles the finished netopts — so this only bites a module that deliberately re-MACs a guest.

### `trunks0`

Semicolon-separated list of additional zone names to trunk on net0. Zone names are resolved to VLAN tags. Used when a VM needs to see traffic from multiple VLANs on a single NIC (e.g., the firewall).

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `NONE` |
| Format | `^([a-z][a-zA-Z0-9]*(;[a-z][a-zA-Z0-9]*)*|ALL|\*|NONE)$` |
| Example | `srv;iot;dmz` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `in-place` |
| Apply mode | `composite` |
| Normalizer | `trunks` |
| Reported as | `net0.trunks` |
| Composite input to | `net0` |

**About the field.** Zone names must exist in zones.json, camelCase only [a-zA-Z0-9]. Semicolon-delimited, no spaces. Sentinels: ALL/* expand to every Active zone; NONE = empty.

**Why this change class.** A trunk-only change applies live on the bridge — no reboot.

### `bridge1`

Proxmox bridge for the VM's second network interface (net1). The sentinel 'NONE' — which is also what an absent bridge1 resolves to — means the VM has only one NIC.

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `NONE` |
| Example | `lan` |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `in-place-reboot` |
| Apply mode | `composite` |
| Normalizer | `optional` |
| Reported as | `net1.bridge` |
| Composite input to | `net1` |

**About the field.** cluster:vm only — a container has ONE NIC in TAPPaaS: neither Create-TAPPaaS-LXC.sh nor cluster:lxc's install/update service mentions net1, so the cluster:lxc claim these fields used to carry (bridge1/mac1/zone1/trunks1) was ownership that did not exist, and was removed. Only used if a second network interface is needed. The default was once 'lan', which contradicted both acting paths — Create-TAPPaaS-VM.sh and cluster:vm/update-service.sh have always read it as 'NONE' — and made the drift report claim a desired second NIC that nothing would ever create. Declaring a bridge1 on a VM that has none ADDS the NIC; removing it (back to the 'NONE' default) DELETES the live net1, which reboots the guest.

**Why this change class.** Also the ADD/REMOVE switch for the second NIC. Its module-fields.json default is the sentinel 'NONE', so an undeclared bridge1 resolves to 'no second NIC' — the same reading Create-TAPPaaS-VM.sh and update-service.sh have always had. 'NONE' with a live net1 means the NIC is removed, which likewise reboots.

### `zone1`

The security zone the SECOND network interface connects to, if there is one; it must exist in zones.json. For a VM: which Proxmox bridge VLAN its second virtual NIC is attached to. For a machine: which network its second physical NIC is cabled to — recorded, not yet enforced.

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `mgmt` |
| Format | `^[a-z][a-zA-Z0-9]*$` |
| Required by | *(none)* |
| Used by | `general`, `cluster:vm` |
| Change class | `in-place-reboot` |
| Apply mode | `composite` |
| Normalizer | `vlan` |
| Reported as | `net1.tag` |
| Composite input to | `net1` |

**About the field.** Only used if bridge1 is defined. Hyphens are NOT allowed — use underscores.

### `mac1`

MAC address for the net1 network port

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `<randomly generated>` |
| Format | `^([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}$` |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `in-place-reboot` |
| Apply mode | `composite` |
| Reported as | `net1.mac` |
| Composite input to | `net1` |

**Why this change class.** As mac0: a new MAC means a new lease and a new DNS record, so it earns net1's reboot chain. Unpinned, the live MAC is preserved and nothing drifts.

### `trunks1`

Semicolon-separated list of additional zone names to trunk on net1. Same format as trunks0.

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `NONE` |
| Format | `^([a-z][a-zA-Z0-9]*(;[a-z][a-zA-Z0-9]*)*|ALL|\*|NONE)$` |
| Example | `srv;iot;dmz` |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `in-place` |
| Apply mode | `composite` |
| Normalizer | `trunks` |
| Reported as | `net1.trunks` |
| Composite input to | `net1` |

**About the field.** Only used if bridge1 is defined. Zone names must exist in zones.json, camelCase only [a-zA-Z0-9].

### `diskSize`

Disk size with unit suffix

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `8G` |
| Pattern | `^[0-9]+[GMK]$` |
| Example | `32G` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `grow-only` |
| Apply mode | `hook` |
| Normalizer | `size` |
| Reported as | `diskSize` |
| Hook | `update-disk.sh` |

**About the field.** G=gigabytes, M=megabytes, K=kilobytes

**Why this change class.** A grow goes through resize-disk.sh. The direction is only knowable against the live size, so a SHRINK is refused at apply time (hook exit 20), not by the static pre-gate. The schema default 8G is DESIRED state (ADR-020 D9): it is also what both create paths build with, so an undeclared guest is in sync from install. When the guest is later grown outside the config path — check-disk-threshold.sh, resize-disk.sh by hand, qm resize — config falls BEHIND actual, which reads as a shrink and would be refused on every converge forever. That case is now ADOPTED instead: the converge writes the observed size into config, touching nothing on the cluster. A deliberately smaller value lands in the same place: the disk is kept, config is set back to the real size, and the converge warns that the field only grows. Excluding undeclared modules from the comparison, as v0.5 did, never helped here: a DECLARED module — which is all of them — got the permanent refusal anyway.

### `diskSmallLarge`

[small, large]: the disk size this guest gets on a small site and on a large one; diskSize is the medium value. Absent: diskSize at every size.

| Attribute | Value |
|---|---|
| Type | `array` |
| Default | *(none)* |
| Example | `16G`, `128G` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**About the field.** small ≤ diskSize ≤ large, and the small value is never below the image the guest is cloned from (16G for the NixOS template): a disk cannot shrink. The large value is where a large site starts, not a growth limit: auto-grow takes the disk further as it fills, capped by diskSizeMax when set, else by the pool's room.

**Why this change class.** A sizing policy, read when the config is written: at install and before the 3-way merge on update, where it picks the value of the field it sizes for the site's or environment's size. Nothing on the cluster to compare.

### `diskAutoGrow`

Grow this guest's disk automatically when its / fills up (site.json diskAutoGrow sets when and by how much). false: never — the disk is only grown by hand.

| Attribute | Value |
|---|---|
| Type | `boolean` |
| Default | `true` |
| Example | `false` |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**Why this change class.** A policy, not a property of the guest: nothing on the cluster reports it, so there is nothing to diff. auto-grow.sh reads it on every update.

### `diskSizeMax`

The largest size automatic growth takes this guest's disk to. Not declared: no cap beyond the pool's room.

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | *(none)* |
| Pattern | `^[0-9]+[GMKT]$` |
| Example | `200G` |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `in-place` |
| Apply mode | `reconcile` |

**Why this change class.** A policy read by auto-grow.sh; nothing on the cluster to compare. A disk already larger is left alone, never shrunk.

### `thinDisk`

Thin-provision the guest's ZFS disks: every zvol gets refreservation=none, so a disk takes pool space as it fills instead of reserving its full size on day one — on the HA node too, since replication carries the property. Opt-in per module: a thin disk can overcommit its pool, and a full pool fails writes for every guest on it, so choose it for disks that fill slowly from empty (immich's photo library) and watch the pool. Not declared = not managed: the guest keeps what its storage creates (thick on the tank pools).

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | *(none)* |
| Allowed values | `true` — Thin — refreservation=none on every zvol (the cloud-init drive excepted)<br>`false` — Thick — refreservation=auto, the full size reserved; refused by ZFS when the pool cannot hold it |
| Example | `true` |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `in-place` |
| Apply mode | `hook` |
| Normalizer | `boolean` |
| Reported as | `thinDisk` |
| Hook | `update-thin.sh` |

**About the field.** ZFS storage only. A guest with no zvol does not report the field, so declaring it there is a no-op, not drift.

**Why this change class.** refreservation is accounting, not data: setting it is instant and the guest does not notice. Created thin by Create-TAPPaaS-VM.sh, converged by update-thin.sh on the guest's node; the HA replica follows on its next replication run. No default on purpose — the differ then skips every module that does not declare it, so a pool an operator made sparse by hand is never re-thickened.

### `node`

Name of the Proxmox/TAPPaaS node where the module should be installed. If null, defaults to the first node in configuration.json.

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | *(none)* |
| Example | `tappaas1` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `migrate` |
| Apply mode | `hook` |
| Reported as | `node` |
| Hook | `update-node.sh` |
| Side effects | `ha-repoint` |

**Why this change class.** The ADR-019 bridge. The hook routes HA-vs-non-HA internally: a module that dependsOn cluster:ha has its node drift handled by the HA rule (re-point), a plain module by qm migrate. Live-OK decides whether the migrate needs downtime, so this refuses (exit 10) rather than migrating offline without --force. module-fields.json gives node NO default, so a module that declares none has no desired placement and is left where it runs. update-service.sh instead defaulted it to the FIRST site node, which would silently migrate an undeclared guest back to node 0 after any failover or manual move — a latent hazard that only stayed invisible because the estate's undeclared guests happen to sit on node 0. Expressing no placement is not the same as asking for node 0.

### `storage`

Name of the storage pool for the module. Left undeclared, the pool is resolved against the target node at create time: 'tanka1' when that node has it, otherwise the node's first ZFS pool that can hold VM disks.

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `tanka1` |
| Example | `tanka1` |
| Required by | *(none)* |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `in-place` |
| Apply mode | `hook` |
| Reported as | `storage` |
| Hook | `update-storage.sh` |

**About the field.** Must exist on the target node. A declared pool the node does not have is refused before the image is downloaded, naming the pools it does have — it is not silently replaced, because a declared pool is the operator's word.

**Why this change class.** A declared storage the guest is not on moves its disks there, live (qm disk move --delete 1): no restart, only IO. The case it exists for is ADR-037 D1's — a firewall or mothership the bootstrap built on the boot pool (local-zfs) before the node had a data pool, moved onto tanka1 once it has one so HA replication has a data pool to go to; update-storage.sh removes the guest's replication first and has cluster:ha make it again to the new storage. The cloud-init drive goes with the disks, made again on the new storage: Proxmox never replicates it (a CD-ROM) and full-sends it on a migration to the same storage name on the target (#146), so left behind it would tie every move to the target's boot pool. Only a DECLARED value acts (applyOnlyDeclared): the schema default 'tanka1' is a preference (#692), both create paths fall back from it to the node's own ZFS pool, and a guest that never asked for a storage is not moved by a default — that stays the skipped case #679 records. The hook refuses (exit 20) a storage the node lacks or one with too little free space. adoptWhenAbsentFrom (ADR-037 D1): when the storage config names is not on the guest's node at all — a firewall or mothership the bootstrap built on the boot pool, before any config existed — the guest standing elsewhere is that preference's fallback, and config adopts where it is.

### `bios`

BIOS type for VM creation

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `ovmf` |
| Allowed values | `ovmf` — UEFI firmware (recommended for modern OSes)<br>`seabios` — Legacy BIOS (for older OSes or special cases) |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `recreate` |
| Apply mode | `none` |
| Reported as | `bios` |

**Why this change class.** Firmware is chosen when the guest is created; changing it on a live VM is refused (main's update-service made it the script's only FATAL). Pre-gated, so config is never left claiming a firmware the guest does not have. Proxmox OMITS the bios: line for seabios, so an absent value decodes to seabios rather than unknown. The schema default 'ovmf' is DESIRED state (ADR-020 D9) and is what Create-TAPPaaS-VM.sh builds with, so a guest TAPPaaS created always matches it. The residual risk is a guest built ELSEWHERE and adopted while declaring nothing — on seabios it would report recreate drift that fails the converge and can never be resolved in place. install-service.sh therefore records the observed firmware into config at install, which closes that case at the only moment it can be closed.

### `ostype`

Proxmox guest OS profile. Controls QEMU clock, ACPI, and balloon-driver behaviour — it does NOT install the OS. The letter in 'l26' is a lowercase L (Linux), not the digit 1.

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `l26` |
| Allowed values | `l26` — Linux kernel 2.6 and later — NixOS, Debian, Ubuntu, and any modern Linux distro. Enables KVM paravirtual clock<br>`l24` — Linux kernel 2.4 — legacy, rarely needed.<br>`win11` — Windows 11 / Windows Server 2022 / Windows Server 2025. Enables Windows-specific ACPI, local-time hardware clo<br>`win10` — Windows 10 / Windows Server 2016 / Windows Server 2019. Same Windows treatment as win11 but with an earlier AC<br>`win8` — Windows 8.x / Windows Server 2012 / Server 2012 R2.<br>`win7` — Windows 7 / Windows Server 2008 R2.<br>`win2k25` — Explicit alias for Windows Server 2025. Equivalent to win11 in Proxmox — win11 is preferred.<br>`win2k22` — Explicit alias for Windows Server 2022. Equivalent to win11 in Proxmox — win11 is preferred.<br>`win2k19` — Explicit alias for Windows Server 2019. Equivalent to win10 in Proxmox — win10 is preferred.<br>`other` — Generic / unknown OS — minimal hypervisor optimisation.<br>`solaris` — Solaris / OpenSolaris / OpenIndiana. |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `recreate` |
| Apply mode | `none` |
| Reported as | `ostype` |

**About the field.** Pick the value that matches your guest OS. It also decides how the guest reads the emulated hardware clock: a Windows ostype gets Proxmox's localtime=1, everything else keeps the RTC in UTC. A wrong ostype therefore boots the guest a whole timezone offset away from real time until NTP walks it back, and changes power-management behaviour, but does not prevent the VM from booting.

**Why this change class.** A creation-time hint that selects emulated hardware defaults; never reconciled on a live guest.

### `autoInstall`

Whether this template can be built fully automatically without operator input. Used by cluster:vm/install-service.sh when a required template is missing — if true, the template is auto-built before the clone proceeds; if false, the operator must build it manually first.

| Attribute | Value |
|---|---|
| Type | `boolean` |
| Default | `false` |
| Allowed values | `true` — Fully unattended build — no console interaction required (e.g. tappaas-winserver with autounattend.xml)<br>`false` — Requires manual installation — operator must run `module-manager module add` and complete the setup (e.g. tapp |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `recreate` |
| Apply mode | `none` |
| Normalizer | `boolean` |

**Why this change class.** Drives the unattended install at creation. Meaningless afterwards.

### `sshAccess`

Whether TAPPaaS can manage this guest over SSH. Set false for sealed appliance images that expose no login shell (e.g. Home Assistant OS). When false, cluster:vm test-service skips its SSH-based health checks (connectivity, disk, memory) and relies on the module's own test.sh for app-level health — so a working appliance is not falsely reported as failing (which would otherwise abort updates).

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `true` |
| Allowed values | `true` — TAPPaaS manages the guest over SSH (NixOS VMs, OPNsense as root)<br>`false` — Unmanaged appliance — no SSH; skip SSH-based cluster:vm tests |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `recreate` |
| Apply mode | `none` |
| Normalizer | `boolean` |

**Why this change class.** Seeds the cloud-init SSH configuration at creation.

### `vmid`

Unique VM ID across all TAPPaaS nodes

| Attribute | Value |
|---|---|
| Type | `integer` |
| Minimum | `100` |
| Maximum | `999999` |
| Example | `200` |
| Required by | `cluster:vm`, `cluster:lxc` |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `immutable` |
| Apply mode | `none` |
| Reported as | `vmid` |

**Why this change class.** The guest's identity. Changing it IS a different guest — delete + reinstall.

### `os`

The operating system a system runs, held as its `id` (the freedesktop os-release ID); the family follows from it: debian, ubuntu, nixos → linux; windows → windows. For a VM it also drives cloud-init bootstrapping (the Debian vendor-data snippet). For a machine, `module adopt` reads it from /etc/os-release, and it selects the machine module.

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | <auto-detected from image filename: debian-*, ubuntu-*, *nixos* -> matching value; else unknown> |
| Allowed values | `debian` — Debian-family cloud image (apt). Receives the tappaas-debian vendor-data snippet.<br>`ubuntu` — Ubuntu-family cloud image (apt). Receives the tappaas-debian vendor-data snippet.<br>`nixos` — NixOS template VM. No vendor-data snippet.<br>`windows` — Windows Server clone VM. Create-TAPPaaS-VM.sh builds and attaches a per-VM OOBE answer ISO. No cloud-init.<br>`unknown` — OS family is unknown. No vendor-data snippet. |
| Example | `debian` |
| Required by | *(none)* |
| Used by | `general`, `cluster:vm` |
| Change class | `immutable` |
| Apply mode | `none` |
| Reported as | `os` |

**About the field.** Optional. If omitted, Create-TAPPaaS-VM.sh falls back to sniffing the 'image' filename. Set explicitly to override the sniff.

**Why this change class.** Auto-detected from the image at install and never changed in place. Reported from the QEMU guest agent (get-osinfo), whose distro id the reporter maps into this schema's vocabulary — Windows spells itself 'mswindows'. The agent only answers for a RUNNING guest with the agent installed; otherwise the reporter omits the key and the field records as not-reported rather than drifting against an empty actual.

### `imageType`

How the guest's image/rootfs is sourced. Applies to both VMs (cluster:vm) and containers (cluster:lxc); whether the guest is a VM or an LXC is determined by dependsOn (cluster:vm vs cluster:lxc), not by this field.

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `clone` |
| Allowed values | `{"clone": {"description": "cluster:vm \u2014 VM cloned from an existing Proxmox VM template. cluster:lxc \u2014 container created (pct create) from a CT template in local:vztmpl, downloaded via pveam if absent.", "image_field": "cluster:vm: VMID of the template to clone. cluster:lxc: CT template filename (e.g. debian-12-standard_12.12-1_amd64.tar.zst)"}, "iso": {"description": "VM is created with a CD-ROM drive attached to the ISO. ISO is downloaded and placed in local:iso. (VM only.)", "image_field": "Name of the ISO file", "requires": "imageLocation"}, "img": {"description": "VM disk imports the image (downloaded and unzipped if compressed). Image is discarded after import. (VM only.)", "image_field": "Name of the image file", "requires": "imageLocation"}, "apt": {"description": "Package is a simple apt package to be installed", "image_field": "Name of the apt package(s) to install"}}` |
| Required by | `cluster:vm`, `cluster:lxc` |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `immutable` |
| Apply mode | `none` |

**Why this change class.** clone vs. download decides how the guest was built; it cannot be re-decided in place.

### `image`

Image identifier. Interpretation depends on imageType.

| Attribute | Value |
|---|---|
| Type | `string` |
| Required by | `cluster:vm`, `cluster:lxc` |
| Used by | `cluster:vm`, `cluster:lxc` |
| Change class | `immutable` |
| Apply mode | `none` |

### `imageLocation`

URL or local path where the image file is located. For images already on the Proxmox node use the local directory path (e.g. '/var/lib/vz/template/iso/'). For remote images use an https:// URL.

| Attribute | Value |
|---|---|
| Type | `string` |
| Format | `^(https?://.+|/.+)$` |
| Example | `https://releases.ubuntu.com/24.04/` |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `immutable` |
| Apply mode | `none` |

**About the field.** For apt, if present, names an additional package repository to add

### `imageSha256`

SHA-256 of the file downloaded from imageLocation. A download that does not match is removed and not imported. Written by release/bump-version.sh for TAPPaaS-built images; for any other image, the hash its publisher states. Without it the download is used unchecked, with a warning.

| Attribute | Value |
|---|---|
| Type | `string` |
| Format | `^(sha256:)?[0-9a-fA-F]{64}$` |
| Example | `4e522d9011118f0bbeaea0df58ff517a45c71e6138a22af32a2151749ea87083` |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `immutable` |
| Apply mode | `none` |

### `imageLocationFallback`

A second location serving the same file as imageLocation, tried when imageLocation does not answer, answers an error or serves a file whose SHA-256 is not imageSha256. Written by release/bump-version.sh for TAPPaaS-built images (the GitHub Release the image was built into, behind the site's artifact repository).

| Attribute | Value |
|---|---|
| Type | `string` |
| Format | `^(https?://.+|/.+)$` |
| Example | `https://github.com/TAPPaaS/TAPPaaS/releases/download/nixos-template-v1.4/` |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `immutable` |
| Apply mode | `none` |

**About the field.** Every download is checked against imageSha256, whichever location served it, so the fallback needs no more trust than the primary.

### `cloudInit`

Whether the VM supports cloud-init for initial configuration

| Attribute | Value |
|---|---|
| Type | `string` |
| Default | `true` |
| Allowed values | `true` — VM supports cloud-init (SSH keys, hostname, etc.)<br>`false` — VM does not use cloud-init |
| Required by | *(none)* |
| Used by | `cluster:vm` |
| Change class | `immutable` |
| Apply mode | `none` |
| Normalizer | `boolean` |
| Reported as | `cloudInit` |

**Why this change class.** How the guest was provisioned; not re-decidable in place. Observed as the presence of the '<storage>:vm-<vmid>-cloudinit' drive, which is always readable from qm config, so this is reported for every guest — 'false' means the guest genuinely has no cloud-init drive.

## Composites

### `net0`

Built from `bridge0`, `zone0`, `mac0`, `trunks0`.

| Attribute | Value |
|---|---|
| Change class | `in-place-reboot` |
| Apply mode | `hook` |
| Reported as | `net0` |
| Hook | `update-net.sh` |
| Side effects | `reboot`, `wait-ip`, `dns` |

**Why this change class.** The primary NIC: one qm value 'virtio=<mac>,bridge=<b>,tag=<vlan>[,trunks=…][,queues=…]' assembled from four declared fields. The MANAGER builds the finished string because it must preserve two LIVE values the config never carries — the MAC when the module pins none, and queues, which must never change on a running NIC (#194). in-place-reboot is the CEILING: the runner escalates only when bridge0 or zone0 actually drifted; a MAC- or trunk-only change stays in-place, exactly as today.

### `net1`

Built from `bridge1`, `zone1`, `mac1`, `trunks1`.

| Attribute | Value |
|---|---|
| Change class | `in-place-reboot` |
| Apply mode | `hook` |
| Reported as | `net1` |
| Hook | `update-net.sh` |
| Side effects | `reboot`, `wait-ip`, `dns` |

**Why this change class.** The optional second NIC. Adding it, or changing its bridge/tag, reboots; a trunk- or MAC-only change applies live. Removing it (bridge1 gone from config while the guest still has net1) is a `qm set --delete net1` and also reboots.

<!-- END GENERATED FIELDS -->

## Automatic disk growth

Every update of a module checks its VM's disk before the converge
(`auto-grow.sh`), so a disk is grown before it fills rather than after. A
`cluster:lxc` container's rootfs is grown the same way, by the same script:

1. **Measure** — how full the guest's `/` is (`df`; in a container through
   `pct exec` on its node), and the disk's real size.
2. **Decide** — at or over `threshold` (80%): grow by `growPercent` (50%), at
   least `minGrowGB` (5 GB), never past the module's `diskSizeMax`.
3. **Room** — the disk's pool must hold the increase and stay at or under
   `poolCeiling` (80%) used, on the guest's node and on its HA replica node.
   Proxmox's pool use counts a thick disk's full size.
4. **Act** — with room, the new `diskSize` is written into the module config
   (a warning in the update log and a line in `logs/disk-resize.log`) and the
   converge that follows grows the disk, partition and filesystem: no reboot.
   Without room, a `DEFERRED:` line names the pool and nothing changes.

The step changes only the desired size, as `module modify --set diskSize=`
would, so check, rollback and adoption work as for any change: a rollback
returns disk and config to the snapshot's size, and the next update grows it
again. `module reconcile` (check) reports what it *would* grow.

| Setting | Where | Default |
|---|---|---|
| `diskAutoGrow` `{enabled, threshold, growPercent, minGrowGB, poolCeiling}` | `site.json` | on, 80 / 50 / 5 / 80 |
| `diskAutoGrow: false` | module | grown automatically |
| `diskSizeMax` | module | no cap |

Linux VMs only; a container's disk is grown by hand (its `diskSize` is
`manual`). `check-disk-threshold.sh <vm> <threshold>` runs the same decision
on demand. The `storage-pools` health gate shows every pool's use cluster-wide.

## When the migrate itself fails (#393)

When a `node` change migrates the guest, a shared-storage check, a resource
constraint or an HA lock can refuse the move while the guest carries on serving
from the node it is already on. That used to be `exit 1` — a hook error, which
makes the module update Fatal, and under ADR-020 D9 a dependency failure rolls
the guest back to its pre-update snapshot. A healthy guest therefore lost its
update because of *where it happened to live*.

So the hook now asks the node where the guest actually is, rather than trusting
the pre-migrate snapshot in the unit, and splits the two cases:

| after the failed migrate | verdict |
|---|---|
| it was running and still is | `exit 11` — deferred, drift stays recorded, run continues, nothing rolled back |
| it was not running, or the migrate left it down, or the status cannot be read | `exit 1` — a real failure, unchanged |

`exit 11` is its own code rather than a reuse of `10`: nothing here is about
authorizing downtime, so telling the operator to "rerun with `--force`" would be
a lie — and unlike `20` it is not refused forever, it simply did not work this
time. The placement drift is still reported, so the operator resolves it
deliberately instead of the platform discarding an update over it.

## Pending is not applied (#532)

For a running guest that cannot hot-apply a `memory` (or other hardware)
change — no `hotplug` line means Proxmox's default, which excludes memory —
`qm set --memory` is *accepted* and then **held until the guest restarts**.
`qm config` reports the target from that moment, so "actual" claimed a value the
guest was not running on, drift saw nothing to do, and the converge reported the
change applied. Measured on hrossen (vmid 911, 2026-09-26):

| | value |
|---|---|
| `qm set 911 --memory 4096` | accepted |
| `qm config 911` | `memory: 4096` — the target |
| `info balloon` | `actual=2048` — the guest |
| `qm pending 911` | `cur memory: 2048` / `new memory: 4096` |

So `report-lib.sh` now builds the live view from `qm pending`'s `cur` lines
rather than `qm config` (verified: identical key sets, 25/25, so it is a drop-in
that only differs where something is held), and `converge_apply_set` is followed
by the optional `converge_pending_fields` callback — anything still held is
counted **deferred**, not applied, and named in a `DEFERRED:` line the sweep
collects. A service that defines no callback behaves exactly as before.

Authorized (`module-manager module update <module> --allow-disruption`, or `rebootOk` in the
scheduled pass), held values are not left waiting: the converge restarts the VM
with `qm reboot` — once, together with any network change in the same pass —
waits for the guest to come back, and counts them applied.

