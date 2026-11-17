# ADR-052 — Immutable Security Logs

| | |
|---|---|
| **Status** | **Proposed** (draft for review) |
| **Version** | 0.1 |
| **Date** | 2026-11-17 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | Would amend ADR-050 D2 (the security streams also go to a write-once archive) and the logging module. Builds on ADR-010's rule that an attacker on the home cluster must not be able to destroy the off-site copy. |
| **Changelog** | v0.1 (2026-11-17): first draft. Loki stays the place to search; a copy of the security streams goes to an off-site S3 bucket with Object Lock in compliance mode, written by Alloy with a key that cannot delete. Loki's delete API is turned off. |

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
  model. Loki can: it only writes new objects and deletes old ones, and on a versioned bucket a
  delete just adds a marker, while the locked version stays.
- **Loki's delete API** (`/loki/api/v1/delete`) is not turned off in the configuration. With
  it, anyone who can reach Loki can ask for lines to be removed.
- **Providers.** S3 Object Lock in compliance mode (no one, the account owner included, can
  shorten or remove a lock) is offered by Hetzner Object Storage, OVHcloud, IONOS, STACKIT, AWS
  and others. Garage, a common self-hosted S3, has no Object Lock.

## Decision

### D1. What is protected, and what is not

**Protected:** every security line that reached the archive cannot be changed or deleted
before its retention ends, even by someone with root on every machine of the site and the
site's archive key.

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

### D3. Alloy writes the copy

On the logging VM, Alloy passes each line to a second pipeline as well as to Loki. That
pipeline keeps the security streams only, the same selectors as `security_streams` from one
list, and sends them through `otelcol.receiver.loki` → `otelcol.processor.batch` →
`otelcol.exporter.awss3`.

- The second pipeline branches off after `loki.relabel "pushed_by"`, so a guest's lines carry
  the name it authenticated as, not the name it claimed.
- Objects are compressed OTLP JSON under `<site>/<yyyy>/<mm>/<dd>/<hh>/`. The key carries the
  date and time only, so it reveals nothing about what the site runs.
- `otelcol.exporter.awss3` is experimental in Alloy and needs `--stability.level=experimental`.
  That flag allows every experimental component, so the configuration test checks that no
  other experimental component is in use (open question O4).

### D4. The window before upload is short and bounded

A batch is sent every 60 seconds or at 5 MB, whichever comes first. While a batch waits, root
on the logging VM can change it. That is the window D1 accepts.

If the bucket cannot be reached, the queue is kept on disk under `/var/lib/alloy` up to a cap
(1 GiB by default) and drains when the link returns. Lines dropped past the cap are counted
and reported (D7). Loki still has them.

### D5. The bucket: off the site, compliance mode, versioned

- **Off the site, with another provider.** The bucket is not on any machine the site
  controls: not the cluster, not the satellite. A self-hosted S3 on the same Proxmox cluster
  is not offered, because root on a node can reach its disks.
- **Object Lock in compliance mode** with a default retention equal to the security retention
  (`security.retentionDays`, 90 or 180 days). Versioning is on, which Object Lock requires.
- **A lifecycle rule** removes objects and old versions once their lock has run out, so the
  bucket does not grow without end.
- **Made by the operator** with the provider's owner credential, once, following the logging
  module's `INSTALL.md`. The site never holds the owner credential.

Hetzner Object Storage is the reference provider, because it is where a TAPPaaS satellite
usually runs. Any S3 provider with compliance-mode Object Lock works.

### D6. The site's key can write, not delete

The key on the site may put objects and read their retention. Where the provider allows keys
to be scoped (a bucket policy or a key policy), it gets no delete, no change of retention or
legal hold, and no change of the bucket's lock or lifecycle settings.

Compliance mode is what the protection rests on: even a key with full rights cannot remove a
locked version or shorten its lock. A scoped key only adds depth. It stops an attacker from
setting a shorter default retention for future objects, which the health check would otherwise
catch the next day (D7).

The key lives in the mothership's `/etc/secrets`. It is pushed to the logging VM the same way
as CrowdSec's credentials (`security_sync_logging`), into a file Alloy reads. `site.json`
`security.archive` holds `endpoint`, `region` and `bucket`. Without it, there is no archive.

### D7. The archive is checked every day

A health rule (ADR-049) on the logging module checks, once a day, from the mothership:

- the newest object is less than 10 minutes old;
- a sample object has mode `COMPLIANCE` and a retain-until date at least
  `retentionDays − 1` days ahead;
- the bucket's default lock is still compliance with the expected retention;
- Alloy's exporter shows no failed or dropped batches since the last check.

Any of these failing raises a condition on the logging CI. Exporter failures also alert at
once through the ADR-039 path.

### D8. Reading the archive

A mothership verb, `archive fetch --from <time> --to <time> [--selector <LogQL>]`, downloads
the objects for that period and prints the lines as JSON. Which manager carries it is settled
in P3, next to ADR-050's security verbs. With `--compare` it checks them against
what Loki returns for the same period and selector, and lists the lines that are missing or
different in Loki. That is the check to run after a suspected break-in.

### D9. Loki's delete API is turned off

`limits_config.deletion_mode = "disabled"`, whether or not the site has an archive. Retention
still removes old data. Nothing else can.

### D10. Sizes

The archive is available at every size once `security.archive` is set: it costs a few MB of
memory in the Alloy process that already runs. At small, where ADR-050's security monitoring
is off, the security streams still exist (sshd, audit, the firewall), and the archive keeps
them for `security.retentionDays` (90 by default) (open question O2).

## Consequences

- A break-in on the site can no longer remove the record of how it got in, as long as those
  lines reached the archive. The off-site backup no longer has to serve as the evidence.
- A site needs an account with an S3 provider and a bucket the operator sets up. This is a
  recurring cost, small next to the backup storage (the size is measured in P0).
- The security lines leave the site. They are stored by a third party, in compressed JSON,
  not encrypted on the client. Server-side encryption is the provider's (open question O3).
- Alloy runs with experimental components allowed.
- One more secret on the mothership, and one more thing the daily health check can flag.

## Alternatives considered

- **Loki itself on an Object Lock bucket.** Rejected (D2).
- **Pull to the satellite, in the style of ADR-010:** hourly files on the satellite, made
  append-only (`chattr +a`) and covered by ZFS snapshots. The home cluster could not delete
  them, but root on the satellite could. Kept as a fallback for a site without an S3 provider
  (O1).
- **A self-hosted S3 with Object Lock (MinIO, Ceph RGW).** On the cluster it protects nothing
  against root on the nodes. On the satellite it is heavy for a small VPS and no better than
  the pull fallback against satellite root.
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
| P1 | the second Alloy pipeline, `site.json` `security.archive`, the key pushed to the logging VM, the bucket steps in `INSTALL.md` | an sshd login on a guest is in the bucket within 2 minutes; a delete with the site's key fails; a delete of a locked version with the owner credential fails |
| P2 | the on-disk queue and its cap; the health rule and the exporter alert | 30 minutes with the bucket unreachable: the backlog drains on its own, nothing lost; a bucket set to governance mode raises a condition |
| P3 | `archive fetch` and `--compare` | a line removed from Loki on a test VM is reported by `--compare` |
| P4 | (only if O1 asks for it) the satellite pull fallback | the home cluster's credentials cannot remove a pulled file |

## Open questions

- **O1. Provider.** Hetzner Object Storage as the reference, rented by the operator per site?
  And is the satellite fallback (P4) needed for sites that will not use an S3 provider?
- **O2. Small sites.** Archive at small when `security.archive` is set (as proposed), or only
  where security monitoring is on?
- **O3. Encryption.** Is the provider's server-side encryption enough, or should the objects
  be encrypted on the site with a key kept beside the backup keys (ADR-012), at the cost of
  `fetch` needing that key?
- **O4. Experimental flag.** Accept `--stability.level=experimental` on the logging VM's Alloy,
  or write the batches to local files and upload them with a small uploader on a short timer
  (more code, the same window)?
