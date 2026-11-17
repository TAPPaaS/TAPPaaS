# ADR-052 — Immutable Security Logs

| | |
|---|---|
| **Status** | **Accepted** (operator, 2026-11-17; no question open). Implementation starts with P0 |
| **Version** | 1.0 |
| **Date** | 2026-11-17 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Would amend ADR-050 D2 (the security streams also go to a write-once archive), ADR-012 §2.5.1 (the escrow and the key backup also carry the archive key) and the logging module. Builds on ADR-010's rule that an attacker on the home cluster must not be able to destroy the off-site copy. |
| **Changelog** | v1.0 (2026-11-17): **Accepted** by the operator, the rclone crypt relay included. Implementation starts with P0. · v0.2 (2026-11-17): **operator's answers.** Hetzner Object Storage is the provider; no satellite fallback (O1). No archive at `small` (O2). The site encrypts the objects; the key is kept beside the backup keys (O3). Alloy's experimental flag is accepted (O4). Because Alloy's S3 exporter cannot encrypt, it writes to an rclone S3 server on localhost that encrypts with rclone's crypt backend before uploading (D3). · v0.1 (2026-11-17): first draft. Loki stays the place to search; a copy of the security streams goes to an off-site S3 bucket with Object Lock in compliance mode, written by Alloy with a key that cannot delete. Loki's delete API is turned off. |

TAPPaaS keeps its logs in Loki on the logging VM, on its local filesystem. Root on that VM, on
the mothership or on a Proxmox node can change or delete any line, and nothing records that it
happened. Loki deletes old data on purpose when retention ends, and it has no write-once mode.
After a break-in, the logs that would show what happened are the first thing an attacker
removes. This ADR decides how the security logs become impossible to change or delete for as
long as they are kept.

## Context

- **What exists.** Every log line passes through Alloy on the logging VM before it reaches Loki:
  the guests' journals over `loki.source.api` (the sender's name forced into `host`), and the
  firewall's and the nodes' syslog. ADR-050 D2 names the security streams (audit records, sshd
  everywhere, Authentik, the firewall's blocks and audit log, CrowdSec, Suricata, Proxmox's
  logins) and keeps them 90 days at medium and 180 at large (`lib/security-monitoring.sh`
  `security_streams`).
- **The backup is a partial answer.** The logging VM is backed up by PBS, and the satellite
  pulls the backups with a credential the home cluster cannot use to delete them (ADR-010
  §3.1). An attacker who wipes Loki loses only what was logged since the last backup, and
  getting it back means restoring a whole VM.
- **PBS cannot use Object Lock** (Proxmox #6780), which is why ADR-010 settled on the pull
  model. A plain stream of new objects can: on a versioned bucket a delete just adds a marker,
  and the locked version stays.
- **Loki's delete API** (`/loki/api/v1/delete`) is not turned off in the configuration. With
  it, anyone who can reach Loki can ask for lines to be removed.
- **Hetzner Object Storage** offers S3 Object Lock in compliance mode: no one, the account
  owner included, can shorten or remove a lock.
- **Alloy's `otelcol.exporter.awss3`** writes batches to S3. It has no client-side
  encryption. rclone's `serve s3` presents any rclone remote as an S3 endpoint, a crypt remote
  included.

## Decision

### D1. What is protected, and what is not

**Protected:** every security line that reached the archive cannot be changed or deleted
before its retention ends, even by someone with root on every machine of the site and the
site's archive key. The provider sees only ciphertext.

**Not protected:**
- lines that were never written. ADR-050 P2's tamper rules (a stopped auditd, a changed
  journald) catch a host that goes quiet;
- lines forged by a host that is already compromised before it sends them;
- the short time between Alloy receiving a line and its batch reaching the bucket (D4).

### D2. Loki stays the store to search; the archive is a copy

Loki keeps its local filesystem and its retention. A copy of the security streams goes to a
write-once archive. Lines are not searched in the archive. It is read only when Loki's copy is
in doubt (D8).

We do not move Loki itself onto an Object Lock bucket:
- one bucket has one lock period, so every stream, not only the security ones, would be kept
  as long as the longest;
- every search would go over the WAN;
- Loki keeps chunks open for up to `max_chunk_age` (set to the retention so that backfill is
  accepted), so lines could stay on the VM for days before reaching the bucket;
- if the Internet link went down, searching would stop with it.

### D3. Alloy writes the copy, rclone encrypts it

On the logging VM, Alloy passes each line to a second pipeline as well as to Loki. That
pipeline keeps the security streams only, the same selectors as `security_streams` from one
list, and sends them through `otelcol.receiver.loki` → `otelcol.processor.batch` →
`otelcol.exporter.awss3`.

- The second pipeline branches off after `loki.relabel "pushed_by"`, so a guest's lines carry
  the name it authenticated as, not the name it claimed.
- The exporter does not write to Hetzner. It writes to `rclone serve s3` on `127.0.0.1`, with
  a local key that exists only on the VM. rclone serves a **crypt** remote over the Hetzner
  bucket: each object is encrypted on the VM and streamed on, with no local cache
  (`--vfs-cache-mode off`). File names are not encrypted. They carry only the date and time.
- Objects are compressed OTLP JSON under `<site>/<yyyy>/<mm>/<dd>/<hh>/`.
- Both `otelcol.exporter.awss3` and `rclone serve s3` are marked experimental. Alloy runs with
  `--stability.level=experimental` (operator, 2026-11-17). That flag allows every experimental
  component, so the configuration test checks that no other experimental component is in use.
- rclone runs as its own unit with its own user, `ProtectSystem=strict`, and listens on
  localhost only.

### D4. The window before upload is short and bounded

A batch is sent every 60 seconds or at 5 MB, whichever comes first. While a batch waits, root
on the logging VM can change it. That is the window D1 accepts.

If the bucket cannot be reached, rclone fails the put and Alloy keeps the batch in its queue,
on disk under `/var/lib/alloy`, up to a cap (1 GiB by default), and retries until the link
returns. Lines dropped past the cap are counted and reported (D7). Loki still has them.
rclone can leave a partly written temporary object behind after a killed upload. Such objects
are named `.rclone_temp_put_*`, are locked like any other, and expire with the retention.

### D5. The bucket: Hetzner, compliance mode, versioned

- **Hetzner Object Storage** (operator, 2026-11-17), in its own project, not the satellite's.
  There is no fallback for a site without it: such a site has no archive.
- **Object Lock in compliance mode** with a default retention equal to the security retention
  (`security.retentionDays`, 90 or 180 days). Versioning is on, which Object Lock requires.
  Objects take the bucket's default lock, so the writer sends no lock headers.
- **A lifecycle rule** removes objects and old versions once their lock has run out, so the
  bucket does not grow without end.
- **Made by the operator** with the project's owner credential, once, following the logging
  module's `INSTALL.md`. The site never holds the owner credential.

### D6. Keys

| Key | What it does | Where it lives |
|---|---|---|
| **S3 key** | puts objects and reads their retention. Where Hetzner allows it, scoped by a bucket policy to no delete, no change of retention or legal hold, no change of the bucket's lock or lifecycle | mothership `/etc/secrets`; pushed to the logging VM into rclone's configuration |
| **archive key** (rclone crypt password and salt) | encrypts and decrypts the objects | made by the mothership; in its escrow and on the key backup beside the backup keys (ADR-012 §2.5.1); pushed to the logging VM into rclone's configuration |
| **local key** | lets Alloy write to rclone on localhost | made on the logging VM; never leaves it |

Compliance mode is what the protection rests on: even a key with full rights cannot remove a
locked version or shorten its lock. A scoped key only adds depth. It stops an attacker from
setting a shorter default retention for future objects, which the health check would otherwise
catch the next day (D7).

Keys are pushed the same way as CrowdSec's credentials (`security_sync_logging`). `site.json`
`security.archive` holds `endpoint`, `region` and `bucket`. Without it, there is no archive.

Losing the archive key makes the archive unreadable. That is why it goes into the escrow and
onto the key backup, not only onto the mothership.

### D7. The archive is checked every day

A health rule (ADR-049) on the logging module checks, once a day, from the mothership:

- the newest object is less than 10 minutes old;
- a sample object is rclone ciphertext (its crypt header), has mode `COMPLIANCE`, and has a
  retain-until date at least `retentionDays − 1` days ahead;
- the bucket's default lock is still compliance with the expected retention;
- Alloy's exporter and rclone show no failed or dropped batches since the last check.

Any of these failing raises a condition on the logging CI. Exporter failures also alert at
once through the ADR-039 path.

### D8. Reading the archive

A mothership verb, `archive fetch --from <time> --to <time> [--selector <LogQL>]`, downloads
the objects for that period, decrypts them with the archive key, and prints the lines as JSON.
Which manager carries it is settled in P3, next to ADR-050's security verbs. With `--compare`
it checks them against what Loki returns for the same period and selector, and lists the lines
that are missing or different in Loki. That is the check to run after a suspected break-in.

If the mothership itself is in doubt, the same can be done from any machine with rclone, the
S3 key (or the owner credential) and the archive key from the key backup.

### D9. Loki's delete API is turned off

`limits_config.deletion_mode = "disabled"`, whether or not the site has an archive. Retention
still removes old data. Nothing else can.

### D10. Sizes

The archive goes with ADR-050's security monitoring: on at medium and large when
`security.archive` is set, **never at `small`** (operator, 2026-11-17), even when a small site
sets `security.monitoring: on`.

## Consequences

- A break-in on the site can no longer remove the record of how it got in, as long as those
  lines reached the archive. The off-site backup no longer has to serve as the evidence.
- A medium or large site needs a Hetzner Object Storage project and a bucket the operator sets
  up. This is a recurring cost, small next to the backup storage (the size is measured in P0).
- The security lines leave the site encrypted. The provider holds only ciphertext.
- One more service on the logging VM (rclone), and two experimental components on the write
  path.
- Two more secrets on the mothership; the archive key also goes into the escrow and onto the
  key backup.
- A small site keeps what it has today: Loki, and the PBS backups pulled to the satellite.

## Alternatives considered

- **Loki itself on an Object Lock bucket.** Rejected (D2).
- **Pull to the satellite, in the style of ADR-010:** hourly files on the satellite, made
  append-only (`chattr +a`) and covered by ZFS snapshots. Root on the satellite could still
  delete them. Rejected as a fallback (operator, 2026-11-17).
- **A self-hosted S3 with Object Lock (MinIO, Ceph RGW).** On the cluster it protects nothing
  against root on the nodes. On the satellite it is heavy for a small VPS.
- **Hetzner's server-side encryption alone.** The provider holds the key. Rejected: the site
  encrypts (operator, 2026-11-17).
- **SSE-C** (the site sends its key with each request). The provider still sees the key on
  every write, and Alloy's exporter does not offer it.
- **Batches written to local files, encrypted with `age` and uploaded by a timer.** Encrypts
  without rclone, but needs its own writer, queue and uploader. The operator accepted Alloy's
  experimental exporter instead (O4).
- **journald Forward Secure Sealing** on the guests. It detects changes made on the host but
  does not stop deletion, and it does not cover the firewall or the nodes. It may be added
  later as a cheap extra.
- **A hash chain over Loki's chunks**, signed and kept on the satellite. It detects changes
  but does not prevent them, and it needs its own verifier. The archive with `--compare` gives
  the same detection and also keeps the lines.

## Phases

| Phase | Content | Done when |
|---|---|---|
| P0 | `deletion_mode = "disabled"`; measure the security streams' daily volume on hrossen | a delete request to Loki is refused; the bucket size for 180 days is known |
| P1 | the second Alloy pipeline; rclone `serve s3` over a crypt remote; `site.json` `security.archive`; the three keys, the archive key into the escrow and the key backup; the bucket steps in `INSTALL.md` | an sshd login on a guest is in the bucket within 2 minutes, as ciphertext; a delete with the site's key fails; a delete of a locked version with the owner credential fails |
| P2 | the on-disk queue and its cap; the health rule and the exporter alert | 30 minutes with the bucket unreachable: the backlog drains on its own, nothing lost; a bucket set to governance mode raises a condition |
| P3 | `archive fetch` with decryption, and `--compare` | a line removed from Loki on a test VM is reported by `--compare`; the same fetch works from the operator's computer with the key backup alone |

## Settled in review

- **O1. Provider:** Hetzner Object Storage; no satellite fallback (operator, 2026-11-17).
- **O2. Small sites:** no archive at `small` (operator, 2026-11-17).
- **O3. Encryption:** the site encrypts; the key is kept beside the backup keys (operator,
  2026-11-17).
- **O4. Experimental flag:** accepted on the logging VM's Alloy (operator, 2026-11-17).

## Open questions

None.
