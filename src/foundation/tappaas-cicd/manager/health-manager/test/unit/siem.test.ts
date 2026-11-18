// siem.test.ts — security hits hold their condition (ADR-050 D12): a warning
// for 24 h from its last hit, a critical until acknowledged after its last hit;
// one finding per rule and CI with its count; info never a condition; a record
// may re-rate a hit and set its hold; a security critical from a hit is not
// put in maintenance by an open window; a security alert is not also an
// operational alert.

import { assess } from "../../src/assess";
import { Condition } from "../../src/assess-model";
import { fromAlerts } from "../../src/assess-sources";
import { SiteIndex } from "../../src/assess-model";
import { SiemItem, held, readSiem } from "../../src/siem";
import { HealthRecord, checkRecord } from "../../../../lib/ts/src/health-records";
import { StubIO, obj, rel, shippedModel } from "./assess-fixture";
import { mkdtempSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";

let passed = 0;
let failed = 0;
function check(c: boolean, name: string): void {
  if (c) { passed++; console.log(`  ✓ ${name}`); }
  else { failed++; console.log(`  ✗ ${name}`); }
}

const H = 3600_000;
const T = Date.parse("2026-11-12T08:00:00.000Z");
const iso = (ms: number): string => new Date(ms).toISOString();

const site = obj("site", "rossen");
const node = obj("machine", "tappaas1");
const nc = obj("vm", "nextcloud", { module: "nextcloud" });
const rels = [rel("runs-on", nc, node)];

function hit(alertname: string, level: SiemItem["level"], last: number, extra: Partial<SiemItem> = {}): SiemItem {
  return { alertname, host: "nextcloud", module: "nextcloud", level, labels: { src_ip: "203.0.113.9" }, first: iso(last - H), last: iso(last), count: 7, subject: { kind: "module", name: "nextcloud" }, ...extra };
}

function run(io: StubIO & { hits?: SiemItem[] }, at: number): Condition | undefined {
  io.siem = () => io.hits ?? [];
  assess(io, {}, new Date(at));
  const cs = (io.items.find((o) => o.id === nc.id)!.attributes.conditions ?? []) as Condition[];
  return cs.find((c) => c.type === "threat");
}

function fresh(extra: HealthRecord[] = []): StubIO & { hits?: SiemItem[] } {
  const items = [obj("site", "rossen"), obj("machine", "tappaas1"), obj("vm", "nextcloud", { module: "nextcloud" })];
  return new StubIO(items, rels, shippedModel(extra)) as StubIO & { hits?: SiemItem[] };
}

console.log("== hold ==");
check(held("24h", T, T + 23 * H, null), "a 24h hold holds inside the day");
check(!held("24h", T, T + 25 * H, null), "and ends after it");
check(held("until-ack", T, T + 30 * 24 * H, null), "until-ack holds without an ack");
check(!held("until-ack", T, T + H, T + H / 2), "an ack after the last hit ends it");
check(held("until-ack", T, T + H, T - H), "an ack before the last hit does not");
check(!held("24h", T, T + H, T + H / 2), "an ack ends a warning's hold too: it covers the finding");

console.log("== warning: 24 h from the last hit ==");
{
  const io = fresh();
  io.hits = [hit("SshBruteForce", "warning", T)];
  let c = run(io, T + H);
  check(c?.status === "warning" && c.owner === "siem" && c.reason === "siem-ssh-brute-force", "a warning hit is a threat warning on its CI, owned by siem");
  check(c?.hits?.count === 7 && c.hits.alerts?.join() === "SshBruteForce" && !c.message.includes("hits"), "one finding with the count, as a field, not in the message");
  check(c?.heldUntil === new Date(T + 24 * H).toISOString() && c.heldBy === "core.classify.siem-warning", "…held for a day from the last hit, by the warning record");
  c = run(io, T + 23 * H);
  check(c?.status === "warning", "still held after 23 h");
  io.hits = [hit("SshBruteForce", "warning", T + 22 * H)];
  c = run(io, T + 30 * H);
  check(c?.status === "warning", "a new hit moves the hold on");
  c = run(io, T + 47 * H);
  check(c?.status === "ok", "over 24 h after the last hit: ok");
}

console.log("== critical: until acknowledged ==");
{
  const io = fresh();
  io.hits = [hit("LoginAfterBruteForce", "critical", T)];
  let c = run(io, T + H);
  check(c?.status === "critical" && c.heldUntil === "ack" && c.heldBy === "core.classify.siem-critical", "a critical hit is critical, held until acknowledged");
  c = run(io, T + 10 * 24 * H);
  check(c?.status === "critical", "still critical ten days later, unacknowledged");
  // The ack verb's word, as ack.ts writes it.
  const o = io.items.find((x) => x.id === nc.id)!;
  o.attributes.acknowledgements = { security: { ack: { by: "lars", note: "known pen test", until: null, sticky: false, at: iso(T + 10 * 24 * H + 60_000) }, at: iso(T + 10 * 24 * H + 60_000) } };
  c = run(io, T + 10 * 24 * H + 120_000);
  check(c?.status === "ok", "an ack after the last hit closes it");
  io.hits = [hit("LoginAfterBruteForce", "critical", T + 11 * 24 * H)];
  c = run(io, T + 11 * 24 * H + 60_000);
  check(c?.status === "critical" && !c.acknowledged, "a new hit after the ack opens it again, unacknowledged");
}

console.log("== acks per finding (D12) ==");
{
  const io = fresh();
  io.hits = [hit("StoreVerifyFailed", "critical", T), hit("LoginAfterBruteForce", "critical", T + H)];
  let c = run(io, T + 2 * H);
  check(c?.status === "critical" && c.hits?.findings?.map((f) => f.alert).join() === "LoginAfterBruteForce,StoreVerifyFailed", "two rules' hits: one condition listing both findings");
  const o = io.items.find((x) => x.id === nc.id)!;
  const word = (at: number) => ({ ack: { by: "lars", note: "n", until: null, sticky: false, at: iso(at) }, at: iso(at) });
  o.attributes.acknowledgements = { "threat:StoreVerifyFailed": word(T + 3 * H) };
  c = run(io, T + 4 * H);
  check(c?.status === "critical" && c.hits?.findings?.map((f) => f.alert).join() === "LoginAfterBruteForce", "an ack of one finding leaves the other holding");
  o.attributes.acknowledgements = { ...o.attributes.acknowledgements as object, "threat:LoginAfterBruteForce": word(T + 5 * H) };
  c = run(io, T + 6 * H);
  check(c?.status === "ok", "both acknowledged: ok");
  io.hits = [hit("StoreVerifyFailed", "critical", T + 7 * H), hit("LoginAfterBruteForce", "critical", T + H)];
  c = run(io, T + 8 * H);
  check(c?.status === "critical" && c.hits?.findings?.map((f) => f.alert).join() === "StoreVerifyFailed", "a new hit opens only its own finding again");
}
{
  const io = fresh();
  io.hits = [hit("SshPasswordLogin", "warning", T), hit("StoreVerifyFailed", "critical", T)];
  const c = run(io, T + H);
  check(c?.status === "critical" && c.hits?.findings?.length === 2 && c.hits.findings[0].status === "critical" && c.hits.findings[1].heldUntil === iso(T + 24 * H), "a warning under a critical is listed too, with its own hold");
}

console.log("== an exploit attempt against an open CVE (D8, P4) ==");
{
  const scan = (state: string, kev?: string) => ({ schema: 1, generated: iso(T), sweep: null, scanners: {}, notes: [], targets: [{ id: "nextcloud", name: "nextcloud", module: "nextcloud", layer: "nix", host: "nextcloud", coverage: "ok", note: "", seen: 1, findings: 1, critical: 1, high: 0, fixable: null, critHighFixable: null, suppressed: 0, verdict: "act", act: [], critHighKeys: [], new: [], items: [{ id: "CVE-2021-41773", state, severity: "critical", pkg: "apache", version: "2.4.49", ...(kev ? { kev } : {}) }] }] });
  const ban = hit("CrowdSecBan", "info", T, { host: "network", module: "network", labels: { scenario: "crowdsecurity/http-cve-2021-41773", src_ip: "198.51.100.7" }, subject: { kind: "module", name: "network" } });
  const io = fresh();
  io.scan = scan("open") as never;
  io.hits = [ban];
  let c = run(io, T + H);
  check(c?.status === "critical" && c.reason === "siem-exploit-open-cve" && c.heldUntil === "ack" && c.message.includes("CVE-2021-41773") && c.message.includes("198.51.100.7"), "an info ban for an open CVE is a critical on the module that has it, until acknowledged");
  check(c?.hits?.findings?.[0].alert === "ExploitAttempt/CVE-2021-41773", "the finding an ack names is ExploitAttempt/<CVE>");
  const o = io.items.find((x) => x.id === nc.id)!;
  o.attributes.acknowledgements = { "threat:ExploitAttempt/CVE-2021-41773": { ack: { by: "lars", note: "patched", until: null, sticky: false, at: iso(T + 2 * H) }, at: iso(T + 2 * H) } };
  c = run(io, T + 3 * H);
  check(c?.status === "ok", "acknowledged: over");
  const io2 = fresh();
  io2.scan = scan("decided") as never;
  io2.hits = [ban];
  c = run(io2, T + H);
  check(!c || c.status === "ok", "a CVE analysed as not affecting it raises nothing");
  const io3 = fresh();
  io3.scan = scan("carried", "2021-11-03") as never;
  io3.hits = [ban];
  check(run(io3, T + H)?.status === "critical", "known exploited and not decided: critical");
  const io4 = fresh();
  io4.scan = scan("open") as never;
  io4.hits = [hit("IdsAlert", "info", T, { host: "network", module: "network", labels: { cve: "CVE_2021_41773", sid: "1" }, subject: { kind: "module", name: "network" } })];
  check(run(io4, T + H)?.status === "critical", "Suricata's CVE_2021_41773 is read as CVE-2021-41773");
  // A CVE of the shared NixOS baseline: one cause, not every guest.
  const io5 = fresh();
  const sc = scan("risk") as unknown as { targets: { items: { component?: string }[] }[] };
  sc.targets[0].items[0].component = "templates/nix:glibc";
  io5.scan = sc as never;
  io5.hits = [ban];
  const c5 = run(io5, T + H);
  const s5 = (io5.items.find((x) => x.class === "site")!.attributes.conditions ?? []) as Condition[];
  check((!c5 || c5.status === "ok") && s5.some((x) => x.type === "threat" && x.status === "critical"), "a baseline CVE raises once, on the baseline (the site until its CI exists), not on the guest");
}

console.log("== info, records, alerts ==");
{
  const io = fresh();
  io.hits = [hit("SudoUsed", "info", T)];
  const c = run(io, T + H);
  check(!c || c.status === "ok", "an info hit is no condition");
}
{
  const site12: HealthRecord = { id: "site.classify.ssh-12h", kind: "classify", when: { finding: { source: "siem", reason: "siem-ssh-brute-force" } }, overrides: ["core.classify.siem-warning"], hold: "12h" } as HealthRecord;
  check(checkRecord(site12, null).filter((x) => x.level === "error").length === 0, "a record that only holds is valid");
  check(checkRecord({ id: "site.classify.bad", kind: "classify", when: { finding: { source: "siem" } }, hold: "soon" }, null).some((x) => x.level === "error"), "a hold that is no duration is refused");
  const io = fresh([site12]);
  io.hits = [hit("SshBruteForce", "warning", T)];
  check(run(io, T + 11 * H)?.status === "warning", "a site's 12h hold holds at 11 h");
  check(run(io, T + 13 * H)?.status === "ok", "and ends at 13 h");
}
{
  const raise: HealthRecord = { id: "site.classify.ssh-critical", kind: "classify", when: { finding: { source: "siem", reason: "siem-ssh-brute-force" }, object: { name: "nextcloud" } }, set: { status: "critical" } } as HealthRecord;
  const io = fresh([raise]);
  io.hits = [hit("SshBruteForce", "warning", T)];
  const c = run(io, T + 30 * H);
  check(c?.status === "critical", "a record raising a hit to critical holds it until ack, past 24 h");
}
{
  const io = fresh();
  io.hits = [hit("LoginAfterBruteForce", "critical", T)];
  io.windows = () => [{ name: "update", scope: ["nextcloud"], until: Math.floor((T + 5 * H) / 1000), reason: "update" }];
  const c = run(io, T + H);
  check(c?.status === "critical" && !c.maintenance, "a security critical from a hit is not in maintenance");
  const io2 = fresh();
  io2.hits = [hit("SshBruteForce", "warning", T)];
  io2.windows = io.windows;
  const w = run(io2, T + H);
  check(w?.status === "warning" && !!w.maintenance, "a warning hit is, as any warning");
}
{
  const idx = new SiteIndex([site, node, nc], rels);
  const fs = fromAlerts([{ state: "recent", alertname: "SshBruteForce", host: "nextcloud", module: "nextcloud", kind: "event", labels: { type: "security", level: "warning" }, since: iso(T), subject: { kind: "module", name: "nextcloud" } }], idx);
  check(fs.length === 0, "a security alert is not also an operational alert finding");
}
{
  const dir = mkdtempSync(join(tmpdir(), "siem-"));
  const f = join(dir, "s.json");
  writeFileSync(f, JSON.stringify({ version: 1, findings: { a: { alertname: "SshBruteForce", host: "nextcloud", module: "nextcloud", level: "bogus", labels: {}, first: iso(T), last: iso(T), count: 3 }, b: { host: "x" } } }));
  const items = readSiem(f, () => null)!;
  check(items.length === 1 && items[0].level === "warning", "the state file is read; an unknown level reads as warning, a broken entry is skipped");
  writeFileSync(f, "{not json");
  check(readSiem(f, () => null) === null, "an unreadable file is null: the source has not looked");
  check(readSiem(join(dir, "none.json"), () => null)?.length === 0, "a missing file is no hit");
}

console.log(`\n${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
