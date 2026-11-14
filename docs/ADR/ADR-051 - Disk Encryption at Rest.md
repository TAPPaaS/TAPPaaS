# ADR-051 — Disk Encryption at Rest

| | |
|---|---|
| **Status** | **Proposed** (draft for review) |
| **Version** | 0.7 |
| **Date** | 2026-11-14 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Implementation: #928. Would amend ADR-037 (the node install builds its pools on LUKS), ADR-042 (a disk CI records its encryption and is crypto-erased when retired), ADR-012 §2.5.1 (the escrow and the USB sticks also carry the disk recovery keys). No key server lives off the site. |
| **Changelog** | v0.7 (2026-11-14): **O3 and O4 settled** (operator). The TPM binds without PCRs by default; Secure Boot with PCR 7 is an optional hardening for pools on `tpm` alone. The key device is a Raspberry Pi on PoE from the UPS-backed switch, running tang and, where the cluster needs one, the corosync QDevice; the ESP32 is dropped. · v0.6 (2026-11-14): makerfloss stays unencrypted (operator); its firmware TPMs are not turned on. P6 rehearses a node without TPM on hrossen with the TPM switched off. · v0.5 (2026-11-14): **key storage settled** (operator). Three ways to open a volume: the TPM alone (`tpm`, risk accepted: a stolen server opens), the TPM and an alternative key off the server (`tpm+alt`; `alt` without a TPM), and the recovery key by hand. The alternative key's holder is tappaas-cicd (not for the boot path, which holds tappaas-cicd) or a device on the LAN: a key device or the operator's computer. The recovery key is always in tappaas-cicd's escrow and on the key backup, for unlocking over SSH or at the console; tappaas-cicd sends it only when asked. A table of where each key lives (D4). D10 rewritten. · v0.4 (2026-11-14): **the unlock is a chain that starts at the boot path** (operator). No satellite: after a power cut the Internet returns only with the firewall, and then tappaas-cicd runs too. Each pool has a policy, `tpm`, `device` or `chain`; the boot path (tappaas-cicd's pool and its node's `rpool`) is `tpm` and opens by itself, tappaas-cicd's tang opens every `chain` pool. TPM-only protects a disk taken out, not a stolen server; a key device added later joins the chain and can be required on the boot path (D3). Recovery keys are made by tappaas-cicd; nothing is encrypted before it runs (D4, D8). Disks that held data are wiped first (D9). D10 is about a boot path with neither TPM nor key device. · v0.3 (2026-11-14): **O1 settled** (operator): the Proxmox installer stays; a two-disk `rpool` is encrypted member by member as the install's last step, data pools are built encrypted, a one-disk `rpool` stays plain until TAPPaaS builds its own installer, when a site asks (D8). Phases follow. · v0.2 (2026-11-14): **operator's answers.** Off at `small`, on at medium and large, and a setting per site, node and pool (D2). Encryption can be added later and a node may mix encrypted and plain pools; the pool is the unit (D2, D9). The TPM is an optional factor: hrossen's three nodes have a firmware TPM 2.0, makerfloss's three show none, Secure Boot is off on all six (D3). A key device on the LAN is a third key server beside tappaas-cicd and the satellite (D3). A single node with no satellite is not encrypted by default, or uses the operator's computer as its key server (D10). O1 is explained; O3 is open. · v0.1 (2026-11-14): first draft. Node-level LUKS2 under ZFS, on by default for new installs; automatic unlock by TPM2 together with tang on the mothership or the satellite; a per-node recovery key escrowed beside the backup keys; disk keys kept apart from backup keys. |

TAPPaaS encrypts every backup on the client (ADR-012), so every copy that leaves a node is
ciphertext. The nodes' own disks are not encrypted: the guests' disks, `/etc/pve` with the
PBS storage key, and the mothership's `/etc/secrets` inside its VM disk are all plain data on
the pools. This ADR decides where encryption at rest goes, how a node unlocks, and how the
disk keys relate to the backup keys, snapshots, restore and the disk lifecycle.

## Context

- **What it protects against.** A disk that leaves the site: a failed disk sent back or thrown
  away (hrossen's dead 8 TB disk is such a disk), a disk retired from a pool, a stolen disk, a
  hosted server's disks reused by the provider after the contract ends. A whole server carried
  away only with `tpm+alt` on its boot path (D3); with the TPM alone, a stolen server that
  carries tappaas-cicd opens itself.
- **What it does not protect against.** A running node that is compromised, root on a node, a
  provider or an intruder with live access to the console or BMC, cold-boot attacks, and an
  attacker who can change the disk unnoticed and come back (an "evil maid"). Those are the
  business of hardening (#128), ADR-050 and the network design.
- **The estate.** Guests are mostly NixOS, built from templates and cloned. The firewall is
  OPNsense, and some modules are other operating systems. Guests sit on ZFS zvols: the boot pool
  `rpool` (`local-zfs`) and data pools `tank<class><N>` (ADR-037 D1). Proxmox storage
  replication and HA move guests between nodes with `zfs send` (ADR-019). PBS backs guests up
  through vzdump, which reads the volume as the guest sees it.
- **The install.** A node is installed by the Proxmox auto-installer from an answer file: over
  PXE at home (ADR-037 D4), and in QEMU from the rescue system on a hosted server (Hetzner,
  choice 6). The auto-installer has no option for LUKS.
- **The backup keys** are escrowed in `/etc/secrets` on tappaas-cicd and taken off the site on
  two password-protected USB sticks (`keys-to-usb.sh`, `keys-from-usb.sh`). They are what
  disaster recovery depends on (ADR-012 §2.5.1).

### Where encryption can go

| | In each guest (LUKS in the VM) | ZFS native encryption on the node | LUKS2 under ZFS on the node |
|---|---|---|---|
| Covers every guest, the firewall included | no: per operating system | yes | yes |
| Covers the node's root (`/etc/pve`, PBS storage key) | no | awkward on `rpool` | yes |
| Cloned guests | every clone has the template's master key until re-encrypted | n/a | n/a |
| PBS deduplication | lost: PBS sees ciphertext | kept | kept |
| What a restore needs | backup key **and** a disk key per guest | backup key | backup key |
| Replication, HA, migration | unchanged | listed by Proxmox as a known limitation | unchanged: ZFS sees plain data |
| Metadata (dataset names, sizes, properties) | hidden inside the guest | visible | hidden |
| Unlocks | every guest at every boot | per dataset | once per node at boot |
| In the installer | no | no | no |

### The quality of LUKS and of ZFS on top of LUKS

What the record shows, as of November 2026:

- **LUKS2 and dm-crypt are the mature choice.** dm-crypt has been in the mainline kernel for
  two decades and LUKS is the default full-disk encryption of every major Linux distribution.
  LUKS2 derives keyslot keys with Argon2id by default (memory-hard, the variant OWASP
  recommends). Its known weaknesses are about the header: the header is not authenticated, so
  an attacker who can **write** to the disk can change it. The latest findings (Trail of Bits,
  October 2025, CVE-2025-59054 and CVE-2025-58356) use that against confidential VMs on a
  hostile host. cryptsetup 2.8.1 mitigates part of it. It does not apply to a thief who reads a
  disk, which is this ADR's threat. Older keyslots made with PBKDF2 should be converted to
  Argon2id (`cryptsetup luksConvertKey`).
- **ZFS on top of LUKS keeps ZFS's self-healing.** ZFS sees each LUKS mapping as a disk, so
  checksums, mirrors, raidz and scrub work as on a plain disk. A bit flipped in the ciphertext
  decrypts to a garbled block, which ZFS's checksum catches and repairs from the redundant copy.
  A small published test (ThingLab, January 2026, ZFS 2.4.0, RAIDZ3 on LUKS) found one
  correctable checksum error per flip, the same as without LUKS. A redundant pool needs **one
  LUKS mapping per member disk**, never one mapping under the whole pool. Each mapping's
  header is a single point of failure for that disk, so headers are backed up (D4).
- **ZFS native encryption has an open record.** OpenZFS had a long-running series of snapshot
  and `send`/`recv` corruption reports on encrypted datasets (openzfs/zfs#12014, #12614). Two
  non-raw send bugs were fixed in OpenZFS 2.2.8 and 2.3.3 (2025). The docs issue that asked
  for a production warning (openzfs-docs#494) was closed in October 2025, with one snapshot
  corruption reported in April 2025 whose cause the maintainers had not fully understood.
  Proxmox VE's admin guide (9.2) still calls native encryption experimental, naming replication
  of encrypted datasets and checksum errors on snapshots and zvols. Proxmox staff say it is
  outside their support scope.
- **Practitioner consensus.** On the Proxmox forum and elsewhere the view is consistent: LUKS
  under ZFS is the more robust and the more opaque, native encryption the easier to set up, and
  replication or migration of encrypted guests is the usual reason to choose LUKS. The common
  complaint about LUKS on Proxmox is the install: it has to be built by hand.
- **Cost.** With AES-NI, dm-crypt's cost is a few percent of CPU at NVMe speeds. Without AES-NI
  it is large. Native encryption has been reported much slower than LUKS on low-power CPUs
  (openzfs/zfs#11525).

The record supports LUKS2 under ZFS for TAPPaaS. The price is the installer.

## Decision

### D1. LUKS2 under ZFS, on the node

An encrypted pool (D2 decides which) is built on LUKS2 mappings: each of its members, whether
the `rpool` partition of a boot disk or a data pool's disk, is a LUKS2 volume. ZFS native
encryption is not used, and guests do not encrypt their own disks for this purpose. A guest
that wants encryption of its own (a module's secret store, say) may have it, as data of that
module.

- **One mapping per disk**, named `crypt-<serial>` and opened by the disk's
  `/dev/disk/by-id` name, so a disk keeps its name when kernel names swap between boots.
- **The ESPs are not encrypted.** They hold the bootloader and kernels, which
  `proxmox-boot-tool` keeps in step as today (ADR-037 D1). Swap, if a node has any, is on a
  mapping too, or is a zvol.
- **Cipher**: `aes-xts-plain64` with a 512-bit key, Argon2id keyslots, LUKS2 with a 4 KiB
  sector size on disks that report 4 KiB. TRIM is passed through (`discard`), accepting that an
  attacker can see which blocks are free.
- A node without AES-NI is refused with a reason, unless the operator turns encryption off for
  it.

### D2. A setting, off at `small`, and the pool is the unit

Encryption is configuration, set at three levels, the nearest winning:

- **Site**: `site.json` `encryption.atRest: on | off`. Not set, it follows the site's size
  (ADR-044 D3): **off at `small`, on at `medium` and `large`**, as ADR-050 does for security
  monitoring.
- **Node**: the node's record may say `on` or `off` (a lab machine, a node without AES-NI).
- **Pool**: `node storage add … --encrypt | --no-encrypt` overrides both for one data pool.

**The pool is the unit, not the disk.** Every member of a pool is encrypted or none is, because
one plain member of a mirror holds a full plain copy of the pool. A node may mix: `rpool` plain
and `tanka1` encrypted, or the reverse. The setting decides how new pools are built; changing it
does not touch a pool that exists. Encrypting an existing pool is a deliberate step (D9), and a
pool is never decrypted in place.

### D3. Unlock: the TPM, an alternative key off the server, and the recovery key

Each encrypted volume can be opened in up to three ways. Every member of a pool is set up the
same way (the pool is the unit, D2).

**1. Automatically, by the policy of its pool:**

| Policy | Opens when | For |
|---|---|---|
| `tpm` | the node's own TPM agrees | any pool on a node with a TPM; the accepted risk is below |
| `tpm+alt` | the TPM agrees **and** one of the pool's alternative key holders answers | any pool on a node with a TPM |
| `alt` | one of the pool's alternative key holders answers | a node without a TPM |

In clevis' terms `tpm` is the `tpm2` pin, `alt` an `sss` of 1 over the holders' `tang` pins,
and `tpm+alt` an `sss` of 2 over both. Clevis runs in the initramfs for `rpool` and in the
running system for data pools.

**2. By hand, with the recovery key**, which every volume has in a keyslot of its own. It is
kept in two places (D4): in tappaas-cicd's escrow and on the key backup sticks. The operator
unlocks a waiting node from the TAPPaaS console or `site-manager node encryption unlock <node>`
(tappaas-cicd sends the escrowed key to the node's initramfs over SSH), over SSH from their own
computer with the key from a stick (dropbear in the initramfs, a host key TAPPaaS records), or
by typing it at the node's own console. tappaas-cicd does this only when asked: on its own it
would make the escrow a key holder for every pool, whatever its policy.

**The alternative key holders.** An alternative key is a key that does not live on the server
it opens. With tang, the holder never sees the disk key: it keeps a server key without which the
node cannot recover its disk key, and answers only while it is reachable on the management
network. There are two kinds:

- **tappaas-cicd** runs a tang server. It can hold the alternative key for every pool **except
  the boot path**: the pool that holds tappaas-cicd's own disk and the `rpool` of the node it
  runs on. tappaas-cicd cannot open the disk it is stored on.
- **A device on the LAN**, kept apart from the nodes:
  - a **key device**: a Raspberry Pi (a Compute Module 4/5 with eMMC, or a Pi 5 with NVMe;
    no SD card) on the management network, powered by PoE from the site's switch. The switch
    is on the UPS, so the device is up exactly when the network is, and the nodes can only
    reach it then anyway; a battery HAT takes PoE's place where the site has no PoE switch.
    It stands apart from the nodes (another room, a locked cabinet, fixed in place) and runs
    stock tang and, where the cluster needs a tie-breaker (an even number of nodes, in
    practice two), `corosync-qnetd` as the cluster's QDevice, and nothing else. Only tang
    (80/tcp) and qnetd (5403/tcp) answer; the root SSH that Proxmox needs to set up the
    QDevice is closed again afterwards. Its tang key lies unprotected on its storage: the
    protection is where the device stands;
  - **the operator's Mac or PC**: a small TAPPaaS helper runs a tang server while the computer
    is on the site's LAN, with its key in the system keychain. The node opens when the
    operator's computer is there.

A pool may have several holders, and any one of them is enough: tappaas-cicd and a key device,
say, so that a node comes up while tappaas-cicd is down.

**The boot path decides the order after a power cut.** The boot path's policy is `tpm`, or
`tpm+alt` (or `alt` on a node without a TPM) with a device on the LAN as its holder. It opens
first, tappaas-cicd starts, and its tang server opens every pool that names it. A node's
initramfs reaches tappaas-cicd and the LAN devices on the management network directly, with a
static address and no firewall in between. Nothing off the site takes part: after a power cut
the Internet returns only with the firewall, and by then tappaas-cicd runs.

**Defaults**, where encryption is on (D2):

| Pool | Node with a TPM | Node without a TPM |
|---|---|---|
| The boot path | `tpm` | no automatic unlock: D10 |
| Every other pool | `tpm+alt`, holder tappaas-cicd | `alt`, holder tappaas-cicd |

A LAN device, when the site has one, is added as a holder to every `tpm+alt` and `alt` pool,
and the operator may move the boot path to `tpm+alt` with it (below).

The installer places tappaas-cicd and the firewall on `rpool` and moves them to `tanka1` when
it exists (ADR-037 D1). The boot path follows tappaas-cicd: site-manager knows where it is, sets
the policy of the pool it lands on to the boot path's when it moves, and gives the pool it left
the default of every other pool. An HA failover onto a pool whose holder is tappaas-cicd works,
since that pool is already open, but the next cold start would not find tappaas-cicd; the
health view shows the boot path's policy out of line until it is moved back or the policy is
changed.

**What each choice protects, in plain terms:**

| On a pool with | A disk taken out | The whole server stolen | Server and its holder stolen |
|---|---|---|---|
| `tpm` | **protected** | **not protected**: the server unlocks itself when it boots, and without the Secure Boot binding it does so for any operating system started on it | — |
| `tpm+alt`, holder tappaas-cicd on another node | **protected** | **protected** | not protected |
| `tpm+alt`, holder a LAN device | **protected** | **protected** | not protected |
| recovery key only | **protected** | **protected** | **protected** (the sticks are elsewhere) |

TPM-only is allowed, and its risk is accepted: it protects every disk that leaves the site, and
does not protect a stolen server. The server that carries tappaas-cicd matters most, since its
escrow holds every node's recovery key: with its boot path on `tpm`, stealing that one server
opens it and, with the escrow, any other node's disks taken with it. Moving its boot path to
`tpm+alt` with a LAN device closes that. A single-node site is one server: with `tpm` it is
protected against a disk leaving, not against the box leaving.

**Adding a LAN device later.** `site-manager keydevice add <name> <address>` records it and
binds it as a further holder on every `tpm+alt` and `alt` pool of every node. `--boot-path
require` also moves the boot path from `tpm` to `tpm+alt` with the device as its holder: the
boot path then opens only with the device. `keydevice remove` reverses both, with a warning when
the boot path is left with no automatic unlock. Binding and unbinding run on the running nodes
with no reboot, and the health view shows a pool whose bindings do not match its policy.

**The TPM** is bound without PCRs by default, so kernel and firmware updates do not break it. A
firmware TPM (AMD fTPM, Intel PTT) can still lose its keys on a firmware update or a CMOS clear;
the node then waits for its recovery key and is bound again (`node encryption bind`).

**Secure Boot binding** is an optional hardening for pools on `tpm` alone, in practice the boot
path. On a node with Secure Boot turned on, the TPM share is bound to PCR 7 (Secure Boot state
and keys) and the boot loader's editor is turned off. The TPM then releases its share only to
the node's own boot chain: a live USB stick, or Secure Boot switched off, gets nothing, and a
stolen server opens only to an attack on the running system. The cost: the TPM refuses after a
firmware update, a change to the Secure Boot key lists or Secure Boot being switched off, and
the node falls back to its holder or its recovery key. Proxmox and most live sticks start
through the same Microsoft-signed first stage, so P0 checks on a hrossen node that another
vendor's live stick gives a different PCR 7; if it does not, the binding needs TAPPaaS's own
Secure Boot keys enrolled. It is not offered on `tpm+alt`: the holder already covers a stolen
server. PCRs that measure the kernel are not used, since every kernel update would break them.
Each node's TPM (present, kind, turned on) and Secure Boot state are recorded on its node CI,
so the console offers only what a node can do.

**What the reference systems have** (read 2026-11-14):

| Site | Node | Hardware | TPM | Secure Boot | AES-NI |
|---|---|---|---|---|---|
| hrossen | tappaas1 | ASUS Pro WS B850M, EPYC 4464P | 2.0 (firmware) | off | yes |
| hrossen | tappaas2 | MS-S1 MAX, Ryzen AI Max+ 395 | 2.0 (firmware) | off | yes |
| hrossen | tappaas3 | TianBei WTR PRO, Ryzen 7 5825U | 2.0 (firmware) | off | yes |
| makerfloss | tappaas1 | ASUS Z170-P, i5-6600 | none visible | off | yes |
| makerfloss | tappaas2 | HP EliteDesk 800 G4, i5-8500 | none visible | off | yes |
| makerfloss | tappaas3 | ASRock B550M, Ryzen 7 3800X | none visible | off | yes |

The EliteDesk 800 G4 normally has a discrete TPM 2.0 and the B550/Ryzen board a firmware TPM;
both are likely turned off in the firmware setup. The Z170-P has only a TPM header. So a site
cannot be assumed to have a TPM, and rented servers often do not expose one either. makerfloss stays unencrypted (operator, 2026-11-14), so its TPMs are left as they are.

A node waiting for its key is a health finding (ADR-041) on its node CI, raised by tappaas-cicd
when it sees the initramfs SSH answer where the node should be, with the console's unlock
action beside it.

### D4. The disk keys and where they live

| Key | Where it lives | What it does |
|---|---|---|
| The volume key | in the LUKS header, wrapped by each keyslot | encrypts the disk |
| The TPM share | sealed in the node's TPM | `tpm`, and half of `tpm+alt` |
| The alternative key | a tang key on each holder: tappaas-cicd, a key device, the operator's computer | `alt`, and the other half of `tpm+alt` |
| The recovery key | tappaas-cicd's escrow and the key backup sticks | opening by hand, over SSH or at the console |
| The LUKS header backup | tappaas-cicd's escrow and the key backup sticks | repairing a damaged header |

- **tappaas-cicd makes each node's recovery key** when it first encrypts a pool on that node,
  keeps it in its escrow (`/etc/secrets/disk-keys/<node>/`, recorded by each disk's LUKS UUID)
  and hands it to the node over SSH only to format the volume; it is never written on the node.
  Encryption always runs with tappaas-cicd up (D8), so there is always an escrow to take it.
- **LUKS headers are backed up** (`cryptsetup luksHeaderBackup`) into the same escrow when a
  volume is made or its keyslots change, so a damaged header does not lose a disk.
- **The key backup.** `/etc/secrets` is already a `backup:filesystem` capture (ADR-012 D20).
  `keys-to-usb.sh` writes the recovery keys and headers to the same password-protected sticks as
  the backup keys, and `keys-from-usb.sh` brings them back. The sticks become the site's keys,
  not only the backup keys. With a stick, a node opens even when tappaas-cicd is gone.
- **Rekey on a running node.** A running node can add a keyslot without the old key (from the
  volume key of the open mapping). `site-manager node encryption rekey <node>` makes a new
  recovery key, adds it, removes the old one and escrows the new one; the sticks are written
  again after. A lost escrow is therefore repaired as long as the node runs. `node encryption
  bind <node>` redoes the clevis binding, after a TPM is replaced or a holder's key rotated.
- **Holder keys are replaceable.** Losing a holder's tang key costs only the automatic unlock:
  the node is opened by its recovery key and bound again. Tang keys rotate yearly.
  tappaas-cicd's tang keys are restored with `/etc/secrets`, so a restored tappaas-cicd opens
  the nodes it opened before. A key device or the operator's computer that is lost or replaced
  is removed and added again (`keydevice remove`, `keydevice add`).

### D5. Disk keys are kept apart from backup keys

The **backup keys** decide whether data survives: without them an encrypted backup is lost
(ADR-012 §2.5.1). The **disk keys** decide only whether one node's local disks can be read
again. A node whose disks cannot be unlocked is reinstalled with new keys and its guests
restored from backup, as a lost node is today (rehearsed 2026-10-03). The two are never the same
key, and a restore never needs a disk key.

- **Backups are unchanged.** vzdump reads the decrypted volume and the PBS client encrypts with
  the backup key, so deduplication keeps working and every copy is ciphertext, as now.
- **A PBS datastore** on a node is on an encrypted pool like any other. A PBS on a machine of
  its own (the backup buddy, an off-site box, ADR-026) gets LUKS when TAPPaaS installs it, and
  stays a valid target without it, since it holds only ciphertext.
- **Restore and disaster recovery.** Install the nodes encrypted with new keys, bring the
  backup keys back from a stick, restore. The order in RESTORE.md does not change. Restoring
  `/etc/secrets` from a backup **merges** the disk-key escrow by LUKS UUID: an entry for a disk
  that exists now is kept, an entry for a disk no longer present is moved to an archive, and the
  current entries are never overwritten by older ones.

### D6. Snapshots, replication, HA and migration are unchanged

ZFS works above LUKS, so snapshots, rollbacks, `zfs send`, Proxmox storage replication, HA
failover and live migration work as on unencrypted pools. Replication between nodes runs over
SSH, so data is encrypted in transit and at rest at both ends. While a site is moving (D9), a
replica of a guest from an encrypted node on an unencrypted node is plain data; the health view
shows that as a warning on the target pool.

### D7. Disks in the CMDB (ADR-042)

- A `disk` CI records `encryption: luks2 | none` and its `luksUuid`, and a `storage-pool`
  records whether every member is encrypted. A pool that is not, on a site where
  `encryption.atRest` is on, is a `warning` (ADR-049 rule).
- **Retiring a disk erases it.** Before a disk leaves a pool for good, `cryptsetup luksErase`
  destroys its keyslots, and the disk CI records `erased` with the date. A failed disk that can
  no longer be written to is safe as it is: without a keyslot or the escrowed header, the
  ciphertext is not readable.
- **Replacing a mirror member** follows ADR-037 D1 with one step added: the new disk is
  formatted as LUKS with the node's keyslots and the mapping, not the partition, goes into
  `zpool replace`.

### D8. The install keeps the Proxmox installer and encrypts afterwards

The Proxmox auto-installer lays out the disks and cannot put LUKS under them. TAPPaaS keeps it
(operator, 2026-11-14) and encrypts after it, with D9's steps:

- **Nothing is encrypted before tappaas-cicd runs.** The installer puts tappaas-cicd and the
  firewall on `rpool` first and moves them to `tanka1` once that pool exists (ADR-037 D1), so
  every pool that is encrypted is encrypted with tappaas-cicd up to escrow its key.
- **Data pools** are built encrypted from the start: `node storage add` makes the LUKS volumes
  and builds the pool on the mappings, with the policy D3 gives it. No conversion is needed.
  On the first node, `tanka1` is built `tpm+alt` (holder tappaas-cicd), becomes the boot path (`tpm`) when tappaas-cicd
  moves onto it, and the order is: node, firewall and tappaas-cicd on `rpool`; `tanka1`
  encrypted; tappaas-cicd and the firewall moved; `rpool` encrypted.
- **A two-disk `rpool`** is encrypted member by member (D9) as the last step of the install.
  The pool is nearly empty then, so each resilver takes minutes, and the member swap does not
  stop guests. Rented servers usually come with two disks, so this covers them too.
- **A one-disk `rpool` stays plain.** The node's guests go to an encrypted data pool when it has
  one (ADR-037 D1's order already puts them there before the boot pool). What stays plain is
  the root filesystem with `/etc/pve` and any guest on `local-zfs`; the health view shows the
  pool as plain, and the console says why.

**Later, when a one-disk site asks for it:** TAPPaaS lays out the disks itself, from the Linux
environment the install already runs in (the rescue system on a rented server, a netbooted live
image at home): partition (ESP, LUKS), open the mapping, create `rpool` on it, install Debian
and the `proxmox-ve` packages (Proxmox's own "install on Debian" route), add clevis, dropbear
and the `crypttab` to the initramfs, register the ESP with `proxmox-boot-tool`. That is an
installer of TAPPaaS's own beside Proxmox's, built only when there is a need.

### D9. Adding encryption later

A pool can be encrypted after the install, including on existing sites, one pool at a time
(`site-manager node encryption add <node> <pool>`). How depends on the pool:

| Pool | How | Guests |
|---|---|---|
| A data pool that is a mirror or raidz | member by member: take one member out, make it a LUKS volume, put the mapping back, wait for the resilver, next member | stay up; the pool has less redundancy during each resilver |
| A data pool on one disk | move its guests to another pool or node, rebuild the pool on LUKS, move them back | moved, by migration or `qm disk move` |
| `rpool` on two disks | member by member as above, after the node's initramfs has clevis, dropbear and the `crypttab` | stay up; one reboot at the end to prove the unlock |
| `rpool` on one disk | reinstall the node encrypted: in a cluster evict, reinstall, rejoin, let replication and HA bring the guests back; on a single node, restore from the off-node backup | moved or restored |

**A disk that held data is wiped before it becomes a LUKS volume.** Formatting does not erase
what was there, and blocks ZFS never rewrites would keep their old plain content. An SSD or NVMe
disk is discarded whole (`blkdiscard`, seconds); a spinning disk is overwritten through the new
mapping (hours on a large disk, which the verb says before it starts). A new disk from its box
is not wiped.

The verb refuses while a pool is degraded or its backups are older than a day, and it never
works on two members of the same vdev at once. Nothing moves by itself: the console shows each
pool's state and what adding encryption would take.

### D10. When the boot path has no automatic unlock

The boot path cannot have tappaas-cicd as its holder (D3). On a node without a TPM and with no
device on the LAN, it therefore has no automatic unlock, and the site cannot come back after a
power cut without someone. Such a boot path is **not encrypted by default**, whatever the size,
and the console says why; the node's other pools still are (`alt`, holder tappaas-cicd). An
operator who wants the boot path encrypted chooses one of:

- **a device on the LAN** (D3) as its holder: a key device, or the operator's computer, in which
  case the site comes up when that computer is on the LAN;
- **by hand** with the recovery key, after every cold start (D3).

Turning on a firmware TPM that is switched off in the firmware setup gives the node `tpm` like
any other. The console's Setup wizard asks this only where it applies, and
says what each choice means after a power cut.

## Consequences

- Every disk that leaves a site is unreadable, and retiring a disk becomes a single command.
- The PBS storage key in `/etc/pve` and the mothership's escrow are protected at rest.
- Restore, backups, snapshots, replication and HA do not change.
- The install stays Proxmox's own. The member-by-member conversion (D9) is the main piece of
  new code, and the install and later encryption share it. A one-disk node's `rpool` stays
  plain until TAPPaaS builds an installer of its own (D8), which would then have to be kept
  working across Proxmox and Debian releases.
- A site comes back by itself after a power cut when tappaas-cicd's node has a TPM or the boot
  path has a device on the LAN as its holder. Without either, the boot path stays plain by
  default (D10). Any node can still boot into a locked state; the recovery key, in the escrow
  and on the sticks, always opens it.
- With the TPM alone, a stolen server that carries tappaas-cicd is not protected, and its
  escrow opens the other nodes' disks taken with it (D3). The ADR says so, the console says so,
  and `tpm+alt` with a device on the LAN is the answer for a site that needs more.
- Sites differ: small sites, boot paths without an automatic unlock and nodes added before this ADR
  stay plain until the operator chooses otherwise. The health view shows which pools are which.
- The USB sticks become more important: they now also hold the recovery keys and LUKS headers.
- A few percent of CPU on I/O-heavy nodes.

## Alternatives considered

- **LUKS inside each guest.** Rejected: it misses the firewall and other operating systems,
  clones share the template's master key, PBS deduplication is lost, and every restore needs a
  second key per guest.
- **ZFS native encryption.** Rejected for now: Proxmox calls it experimental and outside its
  support, replication and migration are listed limitations, OpenZFS's snapshot and send record
  is still open, and it leaves pool metadata visible. Worth looking at again when Proxmox
  supports it.
- **Self-encrypting drives (SED, Opal).** Not chosen: support varies by drive and firmware,
  past firmware implementations have been broken, and TAPPaaS cannot check what a drive does.
  It could be added below LUKS later.
- **Encrypt the data pools only, leave `rpool` plain.** Simpler to install, but leaves
  `/etc/pve` and any guest on `local-zfs` (every one-disk site) unencrypted.

## Phases

| Phase | What |
|---|---|
| P0 | Prove on lab2: a two-disk `rpool` installed by the Proxmox installer and encrypted member by member with guests running, clevis with and without the TPM, the PCR 7 check against another vendor's live stick (D3), tang, dropbear, the unlock after a reboot, a cluster join, replication and HA between an encrypted and a plain node; measure the I/O cost. |
| P1 | `node encryption add` for a two-disk `rpool` and for data pools (D9), and as the install's last step (D8); recovery key fetch and escrow (D4); the setting at site, node and pool (D2). |
| P2 | Unlock policies `tpm`, `tpm+alt` and `alt`, the boot path following tappaas-cicd (D3); tang on tappaas-cicd; unlock by hand from the console and over SSH with the escrowed or stick key; the locked-node finding. |
| P3 | `node storage add --encrypt`; disk CI fields, the ADR-049 rule, `luksErase` on retire (D7). |
| P4 | `keys-to-usb.sh` / `keys-from-usb.sh` with disk keys and headers; escrow merge on restore (D4, D5); RESTORE.md and the install docs. |
| P5 | LAN devices as holders: `keydevice add/remove`, binding on every node, `--boot-path require` (D3); the key device: a Raspberry Pi on PoE with tang and `corosync-qnetd`, its image and updates, and `keydevice add --qdevice` for a cluster that needs a tie-breaker; Secure Boot binding (D3); the helper on the operator's Mac or PC; the Setup wizard's question (D10). |
| P6 | Rehearse on hrossen (it has TPMs) and one hrossen node with its TPM switched off in the firmware: a data pool and a two-disk `rpool` encrypted in place (D9), a full power cut with the boot path opened by the TPM and the rest by tappaas-cicd, then again with the key device required, a node unlocked by hand, a disk retired and erased. |
| Later | TAPPaaS's own installer for a one-disk encrypted `rpool` (D8), when a site asks for it. |

## Settled in review

- **Default by size** (operator, 2026-11-14): off at `small`, a configuration setting in
  general; encryption can be added later and a site may mix encrypted and plain disks. → D2, D9.
- **No key server off the site** (operator, 2026-11-14, replaces an earlier yes to the
  satellite): after a power cut the Internet returns only with the firewall, and by then
  tappaas-cicd runs. → D3.
- **Key storage** (operator, 2026-11-14): TPM-only is allowed, risk accepted; TPM plus an
  alternative key off the server, held by a device on the LAN (a key device or a Mac) or by
  tappaas-cicd (not for the disk tappaas-cicd is on); the recovery key always in tappaas-cicd's
  escrow and on the key backup, for unlocking over SSH or at the console. → D3, D4.
- **A boot path with no automatic unlock** (operator, 2026-11-14): not a person after every
  reboot by default; not encrypted, or the operator's computer or a key device. → D10.
- **No pool before tappaas-cicd** (operator, 2026-11-14): the installer puts tappaas-cicd and
  the firewall on `rpool` and moves them to `tanka1` later, so everything encrypted is encrypted
  with the escrow up. → D4, D8.
- **How an encrypted node is installed** (operator, 2026-11-14, was O1): keep the Proxmox
  installer and encrypt afterwards, member by member; TAPPaaS's own installer later, when a
  one-disk site asks for it. → D8.

- **TPM binding** (operator, 2026-11-14, was O3): no PCRs by default; Secure Boot with PCR 7
  as an optional hardening for pools on `tpm` alone. makerfloss stays unencrypted and its TPMs
  are left as they are. → D3.
- **The key device** (operator, 2026-11-14, was O4): a Raspberry Pi on PoE from the
  UPS-backed switch, with tang and, in a pinch, the cluster's corosync QDevice; a battery HAT
  where there is no PoE. The ESP32 is dropped: it cannot run `corosync-qnetd`, and its tang
  server would have to be written. → D3, P5.

## Open questions

None.

## References

- Proxmox VE Administration Guide, "Encrypted ZFS Datasets" (9.2):
  <https://pve.proxmox.com/pve-docs/chapter-sysadmin.html>
- OpenZFS docs issue on native encryption with send/recv: <https://github.com/openzfs/openzfs-docs/issues/494>;
  snapshot corruption: <https://github.com/openzfs/zfs/issues/12014>; raw send:
  <https://github.com/openzfs/zfs/issues/12614>; performance on low-power CPUs:
  <https://github.com/openzfs/zfs/issues/11525>
- Trail of Bits, "Vulnerabilities in LUKS2 disk encryption for confidential VMs" (2025):
  <https://blog.trailofbits.com/2025/10/30/vulnerabilities-in-luks2-disk-encryption-for-confidential-vms/>
- ThingLab, "Evaluating ZFS self healing with LUKS encryption" (2026):
  <https://thinglab.org/2026/01/luks_zfs_bitflip/>
- dys2p, "On the security of the Linux disk encryption LUKS" (2023):
  <https://dys2p.com/en/2023-05-luks-security.html>
- Proxmox forum, "pve limitations with encrypted zfs datasets":
  <https://forum.proxmox.com/threads/pve-limitations-with-encrypted-zfs-datasets.158281>
