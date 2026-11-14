# ADR-051 — Disk Encryption at Rest

| | |
|---|---|
| **Status** | **Proposed** (draft for review) |
| **Version** | 0.3 |
| **Date** | 2026-11-14 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Implementation: #928. Would amend ADR-037 (the node install builds its pools on LUKS), ADR-042 (a disk CI records its encryption and is crypto-erased when retired), ADR-012 §2.5.1 (the escrow and the USB sticks also carry the disk recovery keys) and ADR-010 (the satellite runs a tang server). |
| **Changelog** | v0.3 (2026-11-14): **O1 settled** (operator): the Proxmox installer stays; a two-disk `rpool` is encrypted member by member as the install's last step, data pools are built encrypted, a one-disk `rpool` stays plain until TAPPaaS builds its own installer, when a site asks (D8). Phases follow. · v0.2 (2026-11-14): **operator's answers.** Off at `small`, on at medium and large, and a setting per site, node and pool (D2). Encryption can be added later and a node may mix encrypted and plain pools; the pool is the unit (D2, D9). The TPM is an optional factor: hrossen's three nodes have a firmware TPM 2.0, makerfloss's three show none, Secure Boot is off on all six (D3). A key device on the LAN is a third key server beside tappaas-cicd and the satellite (D3). A single node with no satellite is not encrypted by default, or uses the operator's computer as its key server (D10). O1 is explained; O3 is open. · v0.1 (2026-11-14): first draft. Node-level LUKS2 under ZFS, on by default for new installs; automatic unlock by TPM2 together with tang on the mothership or the satellite; a per-node recovery key escrowed beside the backup keys; disk keys kept apart from backup keys. |

TAPPaaS encrypts every backup on the client (ADR-012), so every copy that leaves a node is
ciphertext. The nodes' own disks are not encrypted: the guests' disks, `/etc/pve` with the
PBS storage key, and the mothership's `/etc/secrets` inside its VM disk are all plain data on
the pools. This ADR decides where encryption at rest goes, how a node unlocks, and how the
disk keys relate to the backup keys, snapshots, restore and the disk lifecycle.

## Context

- **What it protects against.** A disk that leaves the site: a failed disk sent back or thrown
  away (hrossen's dead 8 TB disk is such a disk), a disk retired from a pool, a stolen disk, a
  hosted server's disks reused by the provider after the contract ends. With unlock bound to
  something outside the box (D3), also a whole node carried away.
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

### D3. Unlock: key servers on the site, the TPM when there is one, a person as the fallback

**Key servers.** A node unlocks automatically when it reaches one of the site's key servers
(tang, in the initramfs, through clevis). There are up to three:

- **tappaas-cicd**: unlocks a node of a cluster that reboots while the others run. It cannot
  help after a full power loss, since it is a guest of the locked nodes.
- **The satellite** (ADR-010): unlocks after a full power loss. It answers before WireGuard is
  up, so it listens on the Internet, limited to the site's public addresses; a disk read
  elsewhere cannot ask it.
- **A key device on the LAN**: a small, locked-down device on the management network, placed
  apart from the nodes (another room, a locked cabinet), with no other service, no USB console
  and no way in but the key protocol. It unlocks after a power loss without the Internet, and
  a thief who takes the nodes does not have it. The reference is an ESP32-class board with
  flash encryption and secure boot, which costs a few euros and draws under a watt; a Raspberry
  Pi running stock tang is the easy alternative. A tang server for the ESP32 does not exist
  ready-made and is part of P2.

**The TPM, when there is one,** binds a volume to its machine: a disk moved to another box does
not open, even if it reaches a key server. It is an extra factor, not a requirement:

- with a TPM: TPM **and** one key server
  (`sss {t:2, pins: {tpm2: {}, sss: {t:1, pins: {tang: [...]}}}}`);
- without one: one key server (`sss {t:1, pins: {tang: [...]}}`).

The TPM binding uses no PCRs (O3), so kernel updates do not break it. A firmware TPM (AMD fTPM,
Intel PTT) can lose its keys on a firmware update or a CMOS clear; the node then falls back to
its recovery key and is bound again (`node encryption bind`).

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
cannot be assumed to have a TPM, and rented servers often do not expose one either.
**The recovery key** is each volume's second keyslot: a random key for each node (D4), typed
at the console or sent over SSH to the initramfs (dropbear, the operator's and the mothership's
SSH keys, a host key of its own that TAPPaaS records). When tappaas-cicd is up and the automatic
unlock failed, it unlocks the node itself over that SSH. Otherwise a person does (D10), or the
hosting provider's KVM at the very last.

A node waiting for its key is a health finding (ADR-041) on its node CI, raised by tappaas-cicd
when it sees the initramfs SSH answer where the node should be.

### D4. The disk keys and where they live

- **The node makes its own recovery key** in the installer, and keeps it in a root-only file.
  On the node's first boot tappaas-cicd fetches it into its escrow
  (`/etc/secrets/disk-keys/<node>/`, recorded by each disk's LUKS UUID) and deletes the node's
  copy. The key never travels over the answer server.
- **LUKS headers are backed up** (`cryptsetup luksHeaderBackup`) into the same escrow when a
  volume is made or its keyslots change, so a damaged header does not lose a disk.
- **The escrow is backed up and taken off site like the backup keys.** `/etc/secrets` is
  already a `backup:filesystem` capture (ADR-012 D20). `keys-to-usb.sh` writes the disk keys and
  headers to the same password-protected sticks, and `keys-from-usb.sh` brings them back. The
  sticks become the site's keys, not only the backup keys.
- **Rekey on a running node.** A running node can add a keyslot without the old key (from the
  volume key of the open mapping). `site-manager node encryption rekey <node>` makes a new
  recovery key, adds it, removes the old one and escrows the new one. A lost escrow is therefore
  repaired as long as the node runs. `node encryption bind <node>` redoes the clevis binding,
  after a TPM is replaced or a tang key rotated.
- **Tang keys are replaceable.** Losing a tang server's keys costs only the automatic unlock:
  the node is unlocked by its recovery key and bound again. Tang keys rotate yearly.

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

- **Data pools** are built encrypted from the start: `node storage add` makes the LUKS volumes
  and builds the pool on the mappings. No conversion is needed.
- **A two-disk `rpool`** is encrypted member by member (D9) as the last step of the install,
  once tappaas-cicd is up to escrow the recovery key and serve as a key server. The pool is
  nearly empty then, so each resilver takes minutes. On the first node of a new site this runs
  after tappaas-cicd is installed, with it running: the member swap does not stop guests.
  Rented servers usually come with two disks, so this covers them too.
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

The verb refuses while a pool is degraded or its backups are older than a day, and it never
works on two members of the same vdev at once. Nothing moves by itself: the console shows each
pool's state and what adding encryption would take.

### D10. A single node with no satellite

A one-node site whose node carries tappaas-cicd has no key server of its own after a reboot
unless it has a satellite or a key device (D3). Such a site is **not encrypted by default**,
whatever its size. An operator who wants it encrypted has two ways:

- **a key device on the LAN** (D3), when the node is on site;
- **the operator's computer as the key server**: a small TAPPaaS helper on the operator's Mac
  or PC, holding the node's key in the system keychain, that unlocks the node over its initramfs
  SSH when it sees the node waiting: on the site's LAN at home, or on the server's public
  address for a rented one. The node then comes up when the operator's computer is around, and
  the helper says so when it unlocks. The satellite's unlock role, carried by a laptop.

The console's Setup wizard asks for this only on such a site, and says what each choice means
after a power cut.

## Consequences

- Every disk that leaves a site is unreadable, and retiring a disk becomes a single command.
- The PBS storage key in `/etc/pve` and the mothership's escrow are protected at rest.
- Restore, backups, snapshots, replication and HA do not change.
- The install stays Proxmox's own. The member-by-member conversion (D9) is the main piece of
  new code, and the install and later encryption share it. A one-disk node's `rpool` stays
  plain until TAPPaaS builds an installer of its own (D8), which would then have to be kept
  working across Proxmox and Debian releases.
- A node can boot into a locked state. Operators need the recovery path, and an encrypted
  single node depends on its satellite, a key device or the operator's computer after every
  reboot (D10).
- Sites differ: small sites, single nodes without a key server and nodes added before this ADR
  stay plain until the operator chooses otherwise. The health view shows which pools are which.
- The USB sticks become more important: they now also hold the disk keys.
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
| P0 | Prove on lab2: a two-disk `rpool` installed by the Proxmox installer and encrypted member by member with guests running, clevis with and without the TPM, tang, dropbear, the unlock after a reboot, a cluster join, replication and HA between an encrypted and a plain node; measure the I/O cost. |
| P1 | `node encryption add` for a two-disk `rpool` and for data pools (D9), and as the install's last step (D8); recovery key fetch and escrow (D4); the setting at site, node and pool (D2). |
| P2 | tang on tappaas-cicd and the satellite; unlock by tappaas-cicd over the initramfs SSH; the locked-node finding (D3). The LAN key device: a Raspberry Pi with tang first, an ESP32 tang server as a prototype. |
| P3 | `node storage add --encrypt`; disk CI fields, the ADR-049 rule, `luksErase` on retire (D7). |
| P4 | `keys-to-usb.sh` / `keys-from-usb.sh` with disk keys and headers; escrow merge on restore (D4, D5); RESTORE.md and the install docs. |
| P5 | The operator's-computer helper for a single node (D10); the Setup wizard's question. |
| P6 | Rehearse on hrossen (it has TPMs) and one makerfloss node without: a data pool and a two-disk `rpool` encrypted in place (D9), a full power loss unlocked by the satellite and by the key device, a node unlocked by hand, a disk retired and erased. |
| Later | TAPPaaS's own installer for a one-disk encrypted `rpool` (D8), when a site asks for it. |

## Settled in review

- **Default by size** (operator, 2026-11-14): off at `small`, a configuration setting in
  general; encryption can be added later and a site may mix encrypted and plain disks. → D2, D9.
- **The satellite's key server on the Internet** (operator, 2026-11-14): accepted, with
  alternatives beside it: a locked-down key device on the LAN. → D3, O4.
- **A single node with no satellite** (operator, 2026-11-14): not a person after every reboot;
  not encrypted by default, or the operator's computer as the key server. → D10.
- **How an encrypted node is installed** (operator, 2026-11-14, was O1): keep the Proxmox
  installer and encrypt afterwards, member by member; TAPPaaS's own installer later, when a
  one-disk site asks for it. → D8.

## Open questions

- **O3. TPM binding and Secure Boot.** D3 binds to the TPM with no PCRs. PCR 7 (Secure Boot
  state) would also catch a changed boot chain, but Secure Boot is off on all six reference
  nodes and TAPPaaS does not set it up. To discuss: bind without PCRs for now; whether
  TAPPaaS should turn on the firmware TPM where it exists (makerfloss's EliteDesk and B550)
  and record each node's TPM in the CMDB; whether Secure Boot is worth a decision of its own.
- **O4. The ESP32 key device.** A tang server on an ESP32 has to be written (the protocol is
  small: one elliptic-curve exchange and JOSE). Is that worth owning, or is a Raspberry Pi with
  stock tang, physically secured, enough?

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
