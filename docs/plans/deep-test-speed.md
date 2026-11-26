# Site deep test: where the time goes, and how to cut it

Status: proposal, 2026-11-26. Measured on hrossen (37 modules), main 6b4d4045,
`site-manager test --deep` on 2026-11-25: 1:56 in all, one module after another.

## Where the time goes

| Module | Time | Share |
|---|---|---|
| tappaas-cicd | 65:56 | 57% |
| network | 16:30 | 14% |
| storage | 13:59 | 12% |
| cluster | 12:06 | 10% |
| identity | 5:05 | 4% |
| the other 32 modules | ~3:30 together | 3% |

Four suites are the run. Inside them:

**tappaas-cicd** (from its own step times)

| Step | Time | What it is |
|---|---|---|
| 5 VM creation suite | 25:38 | 7 test VMs installed, tested and deleted one after another (~3 min install, a fixed 30 s wait, ~10 s test each) |
| 8 manager, controller, console suites | 14:56 | ~15 component test.sh dispatchers, one after another, mostly offline |
| 6 reinstall round-trip, snapshot rollback | 11:07 | two more VM installs |
| 7 alias names, variant suite | 8:10 | variant installs (zone-node, provider resolution) |
| 3 tabletop suites, contract checks | 5:15 | offline |
| 1, 2, 4, 9 | 0:50 | |

**network** (14:23 in test.sh, 2 min more in dependency checks): step 5, test zones
and three test VMs, 5:10; step 8, source NAT, IP blocklists and teardown, 5:34;
step 6, proxy, rules and connectivity, 2:19.

**storage**: phases 2 (1:59), 4 (1:49), 5 (3:59) and 11 (4:07) are consumer
rebuilds and the migration; everything else is seconds.

**cluster** and **identity** print no step times yet, so their time is not split.

Fixed sleeps are not the problem: about 2½ minutes in all (cluster 70 s, network
25 s, storage 15 s, the VM suite 30 s × 7). The time is in VM installs and in
everything running one after another.

## Options

### 1. Step times in cluster and identity (needed first, minutes of work)

cicd, network and storage already print one `step times:` line. cluster and
identity need the same `test_step` calls before anything there can be judged.

### 2. tappaas-cicd: the VM-installing steps side by side (~25 min)

Steps 5, 6 and 7 install 7 + 2 + a few VMs, each with its own fixed VMID
(901-912) and name, and spend most of their time waiting on Proxmox and the
guest. Run the installs of step 5 at the site's `updateConcurrency` (4), and
steps 6 and 7 next to step 5 rather than after it. Installs already serialize
their shared providers (network:rules, proxy, backup) under the provider locks
when `TAPPAAS_PROVIDER_LOCKS=1`, which is the same contract the parallel app
update relies on. The fixed 30 s wait after an install becomes a wait for ssh.
Gain: ~45 min of installs becomes ~12-15 min.

To check first: that clones of the same template can run at once on one node
(PVE locks the source of a clone unless it is a template; ours are templates),
and that no two cases share a VMID or name across steps 5-7.

### 3. tappaas-cicd: the offline suites side by side (~12 min)

Steps 3 and 8 are ~20 min of offline suites (TypeScript builds and unit tests,
bash tabletop tests). Run the component dispatchers in parallel the way
test-module.sh already runs dependency checks and test.sh side by side: each
writes to its own buffer, the results are reported in order. Measure each
dispatcher first (add a time per dispatcher to the step-8 loop): one or two
large ones (network-manager, cmdb-controller with its throwaway PostgreSQL) may
set the floor. These can also overlap the VM steps in option 2, since they do
not touch the site.

With 2 and 3, tappaas-cicd comes from 66 min to about 20.

### 4. The site run: suites side by side (~45 min today, ~15 after 2-3)

`site-manager test --deep` runs one module at a time. The 32 quick modules can
run four at a time without question (read-only checks, ~3:30 → ~1 min). The
four long suites change site-wide state, so they need care:

| Suite | Changes site-wide |
|---|---|
| network | merges probe zones into the deployed zones.json; firewall rules, source NAT, blocklists |
| storage | shares.json, a firewall alias, NFS exports on two nodes |
| cluster | test VMs, drift reconcile on its own test VM |
| identity | Authentik apps under a throwaway name, ephemeral proxy hostnames |
| tappaas-cicd | test VMs in mgmt and VLAN zones, a zone-node variant |

A first cut that needs no new contract: network alone first (it is the one that
rewrites zones.json, which every install reads), then the others side by side
under the provider locks. Total ≈ network + the longest of the rest: today
16:30 + 65:56 ≈ 82 min instead of 116; after options 2-3, 16:30 + ~20 ≈ 37 min.

A later cut: each deep suite declares the site resources it changes (zones,
firewall, shares, identity), and the site run serializes only suites that share
one. That needs one line in each module and a small scheduler change (the
update's scheduler.py already does dependsOn and concurrency).

### 5. network and storage inside (later, ~5 min each)

- network step 5 installs three probe VMs one after another and waits up to
  90 s for each DNS registration: install them side by side.
- network step 8's 5:34 is mostly teardown: delete the probe VMs side by side.
- storage phases 2, 4, 5 and 11 are NixOS switches on the consumer; a build
  cache hit (#942's ncps) helps more than test changes would.

## Findings while building (2026-11-26)

- Done on feat/update-speed: step times in cluster (7 steps) and identity (3);
  the VM creation suite three at a time (`TAPPAAS_DEEP_VM_CONCURRENCY`, provider
  locks, lines in order); the manager and controller dispatchers time each
  child suite and print them slowest first.
- Steps 5 and 6 of tappaas-cicd cannot simply overlap: `test-reinstall.sh`
  reinstalls `test-debian`, one of the VM suite's own cases. Overlapping them
  needs the reinstall to use a case of its own.
- network's probe VMs are not independent: test-fw-a is the auto-pinhole
  consumer of test-fw-c and must come after it. test-fw-b could be installed
  next to test-fw-a (~1½ min), but Deep 3-4 check test-fw-a's rules with
  test-fw-b absent; small gain, left for later.
- The site run (option 4): besides network (zones.json), cluster's deep test
  drops a node from a REAL pool's storage.cfg nodes list for its storage drift
  check, and storage moves NFS exports and a firewall alias. A safe first cut is
  therefore: network, cluster and storage one after another; everything else
  (tappaas-cicd, identity, the 32 quick modules) side by side, under the
  provider locks. Estimate: ~43 min serial + the longest of the rest.
- `site-manager test` is synchronous (spawnSync per module, like every TS
  manager); a pool needs either an async path through cmdTest and the client,
  or a small shell runner that `wait -n`s module tests and reports each as it
  ends. To be chosen after the branch's live deep run gives step-8 numbers.

## Recommendation

1 now (cheap, and cluster/identity need it before they can be judged). Then 2
and 3 in tappaas-cicd, which is more than half of the run and needs no new
contract. Then 4's first cut. Target: the site deep test from 1:56 to under
45 min, with the same checks.

Risks: running installs side by side is what `updateConcurrency` already does
for updates, but deep suites also delete and recreate; a failure report must
still name the case that failed, and the teardown must still remove only what
the run created (the VM suite's DEPLOYED_BEFORE rule).
