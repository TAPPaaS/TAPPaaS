# ADR-050 — Security Monitoring (SIEM)

| | |
|---|---|
| **Status** | **Accepted** (operator, 2026-11-12; no question open). Layer 1 (P0–P4) is this iteration; the Wazuh module is future work |
| **Version** | 1.3 |
| **Date** | 2026-11-18 |
| **Author** | Lars Rossen |
| **Deciders** | @LarsRossen |
| **Closes / addresses** | #843 (a SIEM for TAPPaaS); the basis for #886 (the console's security view). Settles the SIEM part of ADR-040 O6. Would amend ADR-039 (a `type` label on security rules), ADR-041 and ADR-049 (security conditions that age out), and ADR-011 (a Windows layer, with the future Wazuh work). Analysis: [`docs/plans/siem-analysis.md`](../plans/siem-analysis.md). |
| **Changelog** | v1.3 (2026-11-18): **layer 1, the rest as built** (see *Implementation status*): Caddy's access logs and CrowdSec's log reach Loki through a syslog-ng file on the firewall; every line carries `tappaas_ci_id`, stamped on the logging VM from the authenticated host; 17 Sigma rules, converted with pySigma's Loki backend (D3); the weekly store check is a timer on each guest; the hardening is checked on the system as built, before it is activated, not by `module-manager validate`, which has no evaluated configuration; egress was already logged (every TAPPaaS rule logs), and the flow baseline runs hourly on the mothership; an exploit attempt for a CVE open on a module raises a critical there; a guest no instance declares is flagged within minutes; a daily coverage report; acks are per finding (D12). `debianhost`'s audit is not built: it ships no logs. · v1.2 (2026-11-12): **the condition type is `threat`** (ADR-041 v1.8): a finding raises a `threat` condition, not `security`, which split into `vulnerability` (the supply chain) and `threat`; the rules keep their `type=security` label. The console's Security page has a Threats tab (P4): the open findings with count, first and last hit and the hold left, the CVE state beside each, Ack with the rule's wording, a Logs link with the rule's query. · v1.1 (2026-11-12): **as built, first part** (see *Implementation status*): the switch is `site.json` `security.monitoring` beside `performance`, not a field of the logging module; guests' audit records go through journald's audit socket, no auditd daemon; the closure check is a health-manager gate over the systems update-os.sh records. · v1.0 (2026-11-12): **Accepted** by the operator. Implementation starts with P0. · v0.5 (2026-11-12): D12, the ageing of security conditions, approved by the operator as proposed. No question is open. · v0.4 (2026-11-12): Suricata alerts first; IPS later on the WAN only (D5, operator). Only D12 is left for review. · v0.3 (2026-11-12): **operator's answers**: layer 1 is off at `small` (D1, D11); security streams kept 90 days at medium and 180 at large (D2); the security part rides on `logging:logs`, no new service (D9); host bouncers are future work, off-site lookups off by default, event management parked. **D12 proposes how a security condition ages.** Open: Suricata IDS or IPS. · v0.2 (2026-11-12): **operator's decisions**: this iteration builds layer 1 only, and the Wazuh module is future work (D1, Phases); security streams are kept 90 days (D2). The Sigma claim is corrected: Sigma gives about a third of the rules, the platform-specific rules are TAPPaaS's own (D3, Consequences). · v0.1 (2026-11-12): first draft from the analysis. Two layers: detection on the existing logging stack at every size, with Wazuh as an optional module at medium and large. |

TAPPaaS collects every guest's journal, the firewall log and the nodes' audit log in Loki. It
alerts on single lines, bans abusive clients of published names with CrowdSec, and scans for
CVEs. Nothing looks at security events as a whole. This ADR decides what the SIEM is, where it
runs, and how it meets the CMDB.

## Context

- **Collection exists, detection does not.** The logging module ships journals with a credential
  per host, and syslog from OPNsense and the nodes over TLS (#787). ADR-039 turns lines into
  mailed alerts, and ADR-041/049 turn findings into conditions on CMDB objects, a `security` type
  among them. The rule set has no security content, and log lines carry no CI id yet (ADR-040,
  implementation step 5).
- **The estate is mostly NixOS.** Guests are built by the mothership from a pinned nixpkgs.
  Their integrity can be checked against what was built, and their vulnerabilities are scanned by
  ADR-011's per-layer scanners with ADR-045/047's states and score.
- **The small size is tight.** ADR-044 D6 fits foundation, home and office into 26.25 GiB of
  guest memory on a 32 GB node, with 0.25 GiB to spare.
- **The candidates** (compared in the analysis, §2):
  - **Wazuh**: GPL/AGPL, free SAML with Authentik, an OPNsense agent. 8 GiB all-in-one and not in
    nixpkgs. Its vulnerability detector and CIS checks do not cover NixOS. 5.0 needs a fresh
    install and drops frequency rules for now.
  - **Ruled out by licence or paid SSO**: Security Onion (ELv2, OIDC in Pro, 24 GB), Graylog Open
    (SSPL, no SSO), Elastic Basic (ELv2 binaries, no SSO).
  - **OpenSearch Security Analytics**: open, but a second log store with no host side.
  - **CrowdSec** (MIT, in nixpkgs, already on the firewall) and **Suricata** (in OPNsense) fill
    response and network IDS.

## Decision

### D1. Two layers

| Layer | Where | What |
|---|---|---|
| **1: security monitoring** | medium and large sites, **off at `small`**; the `logging` and `network` modules and the NixOS templates | security sources into Loki; a security rule pack on the ADR-039 path; CrowdSec as the response; Suricata as the network IDS; auditd and a closure check on guests; findings as `security` conditions on CIs |
| **2: deep host checks** (future work) | optional `wazuh` module in the `security` stack, for medium and large sites | Wazuh manager, indexer and dashboard for the machines Wazuh understands: Proxmox nodes, Debian hosts and guests, OPNsense, Windows. CIS checks (SCA), syscheck, rootcheck, and an investigation UI |

Layer 1 is the SIEM. Layer 2 adds depth where Wazuh's checks apply, and reports through layer 1.

**At `small`, layer 1 is off** (operator, 2026-11-12). A small site keeps what it has today:
CrowdSec on published names (#851), the nodes' auditd, the existing alerts. `site.json`
`security.monitoring: on | off` decides; not set, it is off at small and on at medium and large
(the site's size, ADR-044 D3), as `performance.level` is. An operator may set `on` at small and
take the memory.

**This iteration builds layer 1 only** (operator, 2026-11-12). Layer 2 is future work. What
this ADR says about Wazuh (D7–D11) is the design to start from when it is taken up, not part of
this iteration's scope.

### D2. Sources

These reach Loki, each line labelled with its CI (`tappaas_ci_id`):

- the existing ones: journals (sshd, sudo, Authentik's events, the apps), OPNsense syslog
  (`filterlog`, `audit`), the nodes' syslog and auditd;
- new: auditd on NixOS guests and `debianhost`, Caddy's access logs, CrowdSec's log, and
  Suricata's `eve.json`, all over the existing syslog path.

Security streams are kept by Loki's per-stream retention for **90 days at medium and 180 days at
large** (operator, 2026-11-12), or `site.json` `security.retentionDays`. Everything else keeps
30.

### D3. Detection content

- A **security rule pack**, shipped as ADR-039 rule files: `logging-security-alerts.json` for
  site-wide rules, and a module's own file for its app. Each rule carries `type=security`.
- **About a third comes from Sigma.** These are the generic Linux rules (auditd, sshd, sudo:
  privilege escalation, persistence, log clearing) and the web-attack rules for Caddy's logs. They
  are converted to LogQL at build time (`sigma-cli` with the Loki backend, both in nixpkgs),
  through a field mapping from Sigma's names to auditd's, the journal's and Caddy's. The converted
  rules are committed.
- **The rest are TAPPaaS's own.** Sigma has nothing for Authentik, Proxmox, PBS, OPNsense's
  `filterlog` and audit log, Suricata, CrowdSec, the closure check, or anything that needs the
  CMDB. Most of Sigma (Windows, cloud) does not apply.

### D4. Response through CrowdSec

- A CrowdSec **log processor on the logging VM** reads Loki and registers with the **LAPI on the
  firewall**, the one that already runs. Its decisions go into pf through the existing bouncer.
- Scenarios cover sshd, Authentik, the Proxmox and PBS interfaces, and the web logins each module
  declares.
- No agent runs on the guests. Bans affect traffic that crosses the firewall. Bans inside a zone
  are future work (settled).

### D5. Network IDS

Suricata on OPNsense in **IDS mode** with ET Open, converged by the network module as CrowdSec is.
It is off by default at `small`. **It alerts first** (operator, 2026-11-12). After 2–4 weeks
of alerts, IPS (drop) may be turned on for the WAN only, with only the categories that rarely
misfire (known-bad networks, command-and-control, compromised hosts). Internal zones stay
alert-only. That step is its own issue, with a rollback switch and a netmap test on the firewall
VM.

### D6. Integrity of NixOS guests is checked against the build

- **Closure check.** The mothership compares each guest's running system with the closure it
  built for that guest (nightly and after each update). A difference that no `change` explains is
  drift and a `security` critical.
- **Store check.** `nix-store --verify --check-contents` runs on the running closure weekly.
- **Watched paths.** auditd watches the mutable paths that matter: secrets, SSH keys, the
  module's state.
- **Hardening.** It is checked on the evaluated configuration by `module-manager validate`, not
  scanned after deploy.

### D7. One path for findings, into the CMDB

```
rule or source (in Loki) → ADR-039 rule (type=security, tappaas_ci_id) → Grafana
  → tappaas-alert-receiver → health-manager assess → classify (ADR-049)
  → condition {type: security, owner: siem} on the CI → emit, mail, Operations, #886
```

- `assess` takes the condition type from the alert's labels.
- A security condition **ages out or waits for an acknowledgement** as its classify record says
  (D12).
- Attacker addresses, log lines and decisions are not CIs and stay in Loki. Wazuh alerts take
  the same path: the `wazuh` VM's own Alloy ships them to Loki, and `wazuh-alerts.json` matches
  them.

### D8. CVEs stay with ADR-011/045/047

- The CVE pipeline remains the one authority on vulnerable packages.
- Wazuh's vulnerability detector is **off**, except perhaps for Windows as a new CVE layer, decided with the Wazuh work.
- The SIEM uses the CVE states for severity: an exploit attempt (CrowdSec `http-cve`, Suricata
  ET) against a CVE that is `open` or `risk` on the target module, or on the KEV list, is
  critical.

### D9. The agent follows the module

Coverage uses the provider-service pattern that `logging:logs` already follows.

- **Layer 1 rides on `logging:logs`** (operator, 2026-11-12). No new service: every module that
  ships logs is covered. When security monitoring is on, `logging:logs`'s `install-service`
  also writes the guest's audit and FIM fragment, adds the module's log files and scenarios to
  CrowdSec's acquisition, and applies its security rules. `delete-service` undoes it. A module
  adds to it through optional fields beside `dropUnits`: `securityPaths` (extra FIM watches) and
  `loginScenarios` (its web login).
- **`wazuh:agent`** (layer 2, future). It installs and enrols the agent under the CI's name, with
  labels and agent groups from the CMDB (module, zone tier, environment). On delete it removes
  the agent and revokes its key. It is `integratesWith`, so a module never needs Wazuh to
  install.

A `siem` source in the discovery sweep (ADR-040 D15) compares
operational node CIs with what is monitored: a CI without coverage is *unmonitored*, and an agent
without a CI is removed.

### D10. Sign-in and reach

The `wazuh` dashboard signs in through Authentik (SAML, Wazuh's documented integration) and is
reached inside the site only, behind the identity gate. Layer 1 has no UI of its own beyond
Grafana (already on Authentik) and the console.

### D11. Sizing (ADR-044)

| Module | cores | memory MiB | disk |
|---|---|---|---|
| `logging` | 1 / 2 / 4 (unchanged) | 2048 (unchanged, off at small) / **4608** / 8192 | 16G / **48G** / 256G |
| `network` | unchanged | unchanged; Suricata off at small, measured at medium in P3 | – |
| `wazuh` | 4 / 4 / 8 | 6144 / 8192 / 16384 | 64G / 100G / 500G |

The values are first estimates, to be confirmed by measurement. The small budget of ADR-044 D6 is
untouched, because layer 1 is off at small.

### D12. How a security condition ages

A security finding is an event; the condition it raises is a **hold** on the CI.

- **One finding per CI and rule**, with `count`, first and last hit. Repeats update it and do not
  mail again. The CI's `threat` condition is its worst held finding (ADR-049 D2), and carries
  the hits and the hold as fields (`hits`, `heldUntil`; ADR-041 D1). Before ADR-041 v1.8 the type
  was `security`; the alert rules keep the label `type=security`, which says a rule is a hit.
- **A hold per severity**, set by a new classify outcome `hold`:
  - info is `quiet`: no condition;
  - a warning is held `24h` from the last hit, mailed on the first, and ages out without a mail
    (the digest lists it);
  - a critical is held `until-ack`, mailed at once. `health-manager ack <ci> --reason` ends it;
    the reason is required and recorded as a CMDB `change`.
  - Shipped criticals: a login after a failure burst, a root login from outside mgmt, a closure
    mismatch, a failed store check, auditd stopped, FIM on tier 0, and an exploit against an open
    CVE.
- **An ack covers the finding, not the future.** A new hit opens a new finding. To silence a rule
  for good, a site writes a `quiet` classify record.
- **Maintenance windows do not hide security criticals.** The exception is a finding a record
  names as expected in a window, such as a closure mismatch on the guest being updated.
- **A retired CI closes its findings** without a mail.
- **The receiver keeps the times.** It stores first and last event and count per CI and rule,
  and `assess` reads that, not Grafana's alert state.

D12 amends ADR-041 D1 and D4 and ADR-049 D5.

## Consequences

- **Good.**
  - Medium and large sites get security detection and response at no new store, sign-in or alert
    pipeline; small sites pay nothing.
  - Findings sit on CIs, so root cause and impact (ADR-041) correlate them with everything else.
  - The CVE work gains an operational use: exploit attempts are rated by it.
- **Cost.**
  - A rule pack to write and maintain. Sigma gives about a third (generic Linux and web
    rules); the platform-specific two thirds are ours, written and tested phase by phase.
  - auditd and a closure check on every guest.
  - Suricata on the firewall.
  - Later, a Wazuh module to package and follow upstream, for those who want it.
- **Risk.**
  - LogQL's correlation is weaker than a SIEM engine's. Mitigated by doing correlation over the
    CMDB, not in queries.
  - The Sigma-to-LogQL backend has a single maintainer. The converted rules are committed, so a
    stalled backend stops new conversions, not detection.
  - False-positive bans of site users. CrowdSec's site whitelist and a warning when a known user
    is banned.

## Alternatives considered

- **Wazuh as the base** (#843's starting assumption). It is blind on NixOS for vulnerabilities
  and CIS, 8 GiB does not fit small, it is not in nixpkgs, and a 4-to-5 rebuild is near. Kept as
  layer 2.
- **OpenSearch with Security Analytics.** It is the strongest open detection engine, but a
  second store beside Loki, with no host side.
- **Security Onion, Graylog Open, Elastic Basic.** Licence or paid SSO.
- **CrowdSec alone.** It responds well but has no search, retention or host integrity.

## Phases

This iteration is P0–P4.

| Phase | Content | Done when |
|---|---|---|
| P0 | CI id on log lines; Caddy and CrowdSec logs into Loki; security retention; `assess` reads `type`; the hold and ack of D12; `security.monitoring` by size | a labelled test alert becomes an ageing `security` condition on its CI |
| P1 | the security part of `logging:logs`; CrowdSec processor on the logging VM with the firewall's LAPI; auth scenarios and rules | an SSH brute force from another zone is banned within a minute and shows on the CI |
| P2 | auditd on guests; FIM paths; privilege, module-load and tamper rules; closure and store checks; hardening check at validate | a hand edit of `authorized_keys`, a hand `nixos-rebuild`, a stopped auditd each raise a condition |
| P3 | Suricata IDS; egress logging and the flow baseline | an ET test signature raises an alert on the right CI |
| P4 | CVE-aware severity; Proxmox tasks against CMDB changes; the sweep's coverage report; #886 | an exploit attempt against an open CVE mails a critical; a VM made by hand is flagged |
| Future | the `wazuh` module, after Wazuh 5.0 GA; not this iteration | nodes, firewall and a Debian guest report SCA; a deleted guest's agent is removed |

## Implementation status

Merged to `main` 2026-11-12 (`00745bfe`), live-tested on hrossen the same day. The rest of layer 1 merged 2026-11-18 and was live-tested on hrossen the same day.

**Live test, hrossen, 2026-11-12** (deployed from the branch under a pull hold):

- tappaas-cicd and logging updated, their module tests pass; the 11 security rules are in
  Grafana with their levels; Loki reloaded its runtime config (the security streams at 90 days).
- lazysite updated: audit rules loaded, journald `Audit=true`, its system recorded. A write in
  `/etc/secrets` and a kernel module loaded from a session reached Loki as `transport="audit"`
  records; the module load raised KernelModuleFromSession (warning).
- Seven failed SSH logins as an unknown user, then a key login, from the mothership: sshd's own
  `PerSourcePenalties` dropped the later attempts, and SshLoginAfterBruteForce raised a
  **critical** security condition on lazysite, owner `siem`, not in maintenance. An ack with a
  note closed it at the next assess; the 24 h warning stayed.
- The guest-system gate passed for lazysite, failed critical when its record was swapped for a
  foreign system, and passed again when it was restored.
- Real logs changed four things (`23091a53`, `736e3f86`): health-manager's gates probed the
  firewall as `tappaas` every 5 minutes (four "Invalid user" lines each run, which made a false
  critical on `network`); the mothership's internet-facing sshd sees 75–150 failed logins a day
  per scanning address, so SSH brute force is `info` (recorded, not mailed, no condition);
  pvedaemon's message starts with a space; each boot's `audit_enabled=0` initialisation line is
  no switch-off.
- **CrowdSec and Suricata, the same day:** the logging VM's processor logged in to the firewall
  and its SSH scenarios filled on hrossen's real traffic. Moving the local API needs a restart
  of the engine and the bouncer, which the plugin's reconfigure does not do (fixed). Suricata
  with all 21 rule sets was killed for memory on the 4 GB firewall, whose `/var/log` takes
  about 740 MB of RAM (its filter log); turning sets off needs a rule update before the start,
  or their files still load. With the core set it runs in 200 MB, and an `id check returned
  root` test reached the receiver as an info hit. The firewall now keeps its own logs two days in
  its RAM disk, not 31 (`log-retention-converge.sh`; seven without the logging module): on
  hrossen `/var/log` fell from 744 to 237 MB and about 500 MB of memory came back.
- Found: an ack is per condition type (ADR-041), so an ack given on a security hit also silences
  a CVE warning on the same object until the status changes. D12's "an ack covers the finding"
  needs acks per finding. Since v1.2 a hit is a `threat` and a CVE a `vulnerability`, so an ack
  on one no longer silences the other; two hits of different rules on one CI still share one ack. Acks are per finding since v1.3.

**Live test of the rest of layer 1, hrossen, 2026-11-18** (deployed from the branch under a pull
hold; logging, karakeep and tappaas-cicd updated):

- **P0.** Caddy's access lines and CrowdSec's reach Loki as `unit="caddy-access"` and `"crowdsec"`;
  every stream carries `tappaas_ci_id`. A request with `?api_key=…&access_token=…` was stored as
  `***REDACTED***`. All 32 rules of logging's and network's groups evaluate without error.
- **D3.** Path traversal, a JNDI lookup and `/.git/config` against a published name were recorded
  as info hits on the firewall's CI, naming the published name; the SQL injection and XSS rules
  skip 404 answers, as Sigma's rules do.
- **P2.** On karakeep (rossen zone): a write to `~/.ssh/authorized_keys` from a terminal raised
  SecurityFileEditedByHand, `touch /etc/ld.so.preload` the Sigma rule, and a store file changed
  by hand StoreVerifyFailed, a **critical** held until ack (the file was restored byte for byte,
  the store check passed again, the store went back to read-only). The hardening check let
  karakeep's new system through with keyboard-interactive SSH off.
- **D12.** `ack karakeep --type threat` without `--finding` was refused, naming the three
  findings; acknowledging StoreVerifyFailed alone left the condition a warning held by the other
  two. Found: an ack ended only an until-ack hold, so a warning finding could not be acknowledged
  at all once acks were per finding (fixed: an ack ends any hold).
- **P3.** The baseline learnt 87 guest and port pairs in its first hour. With one of karakeep's
  pairs taken out of a copy of the state, NewEgressPort was a warning on karakeep's own CI.
  Found: a LogQL label regex matches the whole value, so private destinations were counted as
  the internet (fixed).
- **P4.** A labelled exploit hit for CVE-2019-1010022 (at risk on coturn) became a critical on
  coturn and was **mailed**. Found: the CVE is in the shared NixOS baseline, so it was raised and
  mailed on all 17 guests that carry it, then closed at the next assess when the test hit was
  removed (fixed: a baseline CVE's exploit is one finding, on the baseline's CI, as its level is).
  The coverage report found the mothership without audit rules (its fragment was rendered without
  the security part; fixed) and four hosts writing to Loki with no CI (old instance names).
- **AuditStopped leftover** (from the console clean-up): not a condition any more; logging's
  threat is ok. One entry from 2026-11-12, recorded before lines carried a CI id, stays in the
  receiver's state file until it ages out on 2026-12-12.

| Part | State |
|---|---|
| D12 hold and ack | **Built; acks per finding since v1.3.** A threat condition lists every finding it holds (`hits.findings`); `health-manager ack <ci> --type threat --finding <rule>` (or `all`) ends one hold, the others keep holding; an object with several refuses an ack that names none; the console's Threats tab gives each finding its Ack. Before, a hit on the same CI by another rule shared one ack. `siem.ts` (a source, owner `siem`); classify outcome `hold`; core records `core.classify.siem-warning` (24 h) and `siem-critical` (until-ack); a siem critical is never put in maintenance; a security alert is not also an operational one |
| Hits recorded | **Built.** The alert receiver folds every `type=security` alert into `/var/lib/tappaas/siem-findings.json`: per rule, host and CI id, first, last and count; pruned at 7, 30 and 90 days by level |
| Rule format | **Built.** `security: info \| warning \| critical` on an ADR-039 rule adds `type` and `level` labels; security rules are rendered only while monitoring is on |
| Switch and retention (D1, D2) | **Built.** `site.json` `security` (`monitoring`, `retentionDays`); Loki's runtime config (`/etc/tappaas-loki/runtime.yaml`) keeps the security streams, written by logging's update |
| Rule pack (D3) | **Built.** Hand-written: SSH brute force (info), login after a brute force (critical), password login, sudo refused, audit stopped, kernel module from a session, secrets or SSH keys edited from a terminal (warning; critical on a mgmt host), store check failed (critical), a new egress port, a hand-made guest, an unmonitored host (logging, scope all or the mothership); Authentik login brute force, suspicious request, impersonation (identity); Proxmox sign-in failures (pvehost); firewall sign-in failures, IDS alerts, CrowdSec bans (network). **The Sigma part**: 17 SigmaHQ rules (r2026-07-01), converted by `logging/sigma/convert.py` with pySigma's Loki backend and committed as `logging-security-alerts.json`, which joins logging's rule group: seven web-attack rules on Caddy's access logs (info: the internet's background; they name the published name and the client), seven keyword rules over every journal (reverse shells, `/dev/tcp`, Shellshock, log clearing, a privileged user made, sshd exploit messages, syslog switched off) and three audit path rules (ld.so.preload, the audit and the syslog configuration). pySigma is used directly rather than through `sigma-cli`: the field mapping and the selector need a few lines of Python either way |
| Guests' audit records (D6) | **Built.** NixOS guests and, since v1.3, the mothership: journald's audit socket, rules on `/etc/secrets`, `/root/.ssh`, `/etc/ssh`, `/home/tappaas/.ssh`, `/etc/ld.so.preload` and kernel modules from a session, plus a module's `securityPaths` that exist; labelled `transport="audit"`. The mothership's tools write its `/etc/secrets` from the operator's terminal, so its secrets watch has a key the hand-edit rule leaves alone |
| Closure check (D6) | **Built** as the `guest-system` gate (critical): update-os.sh records each system it activates or stages in `config/.guest-systems/<vmname>` (the last 20); a profile or running system not in it fails. **The store check** is a weekly timer on each NixOS guest (spread over the week, idle priority): `nix-store --verify-path` over the running closure, `tappaas-store-verify: FAILED` raises StoreVerifyFailed (critical). About 10 s and 1.8 GB read on a guest of 800 paths |
| CrowdSec processor (D4) | **Built, live on hrossen.** A CrowdSec log processor on the logging VM reads Loki (sshd, Authentik, pvedaemon; the line's program from its acquisition's `type`) and reports as machine `tappaas-logging` to the firewall's local API, moved to the mgmt address (`crowdsec-converge.sh`, step 5); the firewall's bouncer bans. Runs only while the mothership has written its credentials (security monitoring on) |
| Suricata (D5) | **Built, live on hrossen.** `suricata-converge.sh`: alert only (PCAP) on the WAN, eve to syslog and so to Loki; rule sets by size (operator, 2026-11-12): a core set at medium (about 3 600 rules, 200 MB), the full set at large (about 60 000); not started while the firewall lacks the memory. Rules: IdsAlert (info), IdsAlertHigh (warning, severity 1) |
| Caddy and CrowdSec logs into Loki (P0) | **Built.** Both are files on the firewall, not syslog. While security monitoring is on, `logging:logs` writes `/usr/local/etc/syslog-ng.conf.d/tappaas-security.conf` (checked by `syslog-ng --syntax-only` first): it reads `/var/log/caddy/access/*.log` and `crowdsec.log` from their end and hands each line to the firewall's syslog socket as `caddy-access` or `crowdsec` at level info, so the remote destination forwards them and no local log file keeps them twice. It names no OPNsense destination, whose generated name changes. Secret-looking query values (`api_key=`, `token=`, …) are replaced on the logging VM. Caddy's lines are kept as security streams |
| CI id on log lines (P0) | **Built.** On the logging VM, for every line: the identity module the mothership renders from the CMDB (`declare "stamp_logs"`, beside the metrics' and spans') drops what a sender wrote and sets `tappaas_ci_id` from `host`, which is already the authenticated name. Not on the guests, as ADR-040 step 5 first had it: a sender's own word never counts. Log rules group by it, and the receiver places a hit by it |
| Threats in the console (P4) | **Built.** Security has a Threats tab beside Vulnerabilities: open findings per node and module, critical first, with hits, first and last, the hold left and the CVE state; Ack with the wording of the rule that holds it, Logs with its query; recent acknowledgements and why |
| CVE-aware severity, coverage report (P4) | **Built.** A hit that names a CVE (CrowdSec's scenario, Suricata's `cve` metadata) is its own finding; assess looks the CVE up in the last scan and raises `ExploitAttempt/<CVE>`, critical until acknowledged, on every CI where it is open, at risk, or known exploited and not analysed as not affecting it. The target is not narrowed to the published name the request went to: Suricata on the WAN sees the NAT address, and CrowdSec's ban names no target. **Coverage**: `check-siem-coverage.sh`, daily, on the mothership: each instance that ships against Loki's hosts of the last 6 hours, and each NixOS guest's audit rules; a gap raises UnmonitoredHost on it; `/var/lib/tappaas/siem-coverage.json` lists hosts in Loki without a CI, which are reported, not removed (their push credential is logging's to take back) |
| Hardening check (D6) | **Built, before activation rather than at validate**: `module-manager validate` lints configuration and evaluates no NixOS. update-os.sh reads the system it has just built on the mothership (its `sshd_config` and firewall unit) and, while security monitoring is on, does not activate one with password, keyboard-interactive or root password login, or without its firewall. Keyboard-interactive SSH was on in every guest (NixOS's default, and through PAM a password login): the baseline turns it off. A system built on the guest (the fallback) is not checked |
| `debianhost` audit | **Not built.** A `debianhost` ships no logs (it does not declare `logging:logs`, and the Debian log client is for guests), so its audit records would reach nothing; no test site has one. It needs the log client for machines first, its own issue; the Wazuh module (layer 2) covers Debian hosts too |
| Egress logging and the flow baseline (P3) | **Built.** Every TAPPaaS firewall rule logs (`log=1`), so each connection a zone's pass lets out was already a filterlog line in Loki (hrossen: about 16 000 passes an hour); nothing was turned on. `check-egress-baseline.sh`, hourly on the mothership, asks Loki which guest opened which protocol and port to a public IPv4 address, against the last 7 days; a new one raises NewEgressPort on the guest (the line names it; the rule sets host and CI from it). The first 7 days only learn. IPv6 is left out: the site's clients use global addresses that filterlog cannot tell from the internet's. A 7-day LogQL query per minute in Grafana would have been too heavy for Loki |
| Proxmox's work against TAPPaaS's records (P4) | **Built** as `check-pve-unmanaged.sh`, every 10 minutes: a guest no instance declares, not a template, there for 15 minutes, raises HandMadeGuest on its node once, naming the task that made it. Compared with config, not with CMDB changes: a clone's task names its template, not the new guest, and the declared VMIDs say what TAPPaaS made |

## Settled in review

Settled 2026-11-12 (operator):

- Two layers, with layer 1 built in this iteration and the Wazuh module as future work.
- Layer 1 is off at `small`.
- Security streams are kept 90 days at medium and 180 days at large.
- The security part rides on `logging:logs`; no new service.
- Host bouncers on guests for attacks inside a zone are future work.
- Off-site lookups (the CrowdSec community list, later VirusTotal) are off by default.
- Event management (incidents, on-call; ADR-040 O6) is parked.
- Windows CVEs through Wazuh, and whether to wait for Wazuh 5.0, are decided with the Wazuh work.
- Suricata alerts first; IPS later, on the WAN only.
- D12, the ageing of security conditions, as proposed.

## Open questions

None.
