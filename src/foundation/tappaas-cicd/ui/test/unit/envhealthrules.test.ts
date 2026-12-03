// envhealthrules.test.ts — env-health assess (ADR-055 D1), without a CMDB: the
// managers' findings from a sweep, the cmdb rules decided from the objects, a
// finding's cause from the store's drift mark, a drift folded into the finding
// it explains, since and hits kept, a finding gone only when its rule decided,
// one not decided ageing to unknown, conditions per type with info raising
// none, and a manager's finding for a rule it does not declare dropped.

import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { CmdbObject, CmdbRelationRow } from "../../src/cmdb";
import { AfterApply, ManagerInput, StoredFinding, assess, causeLine, findingViews, readManagers, sweepFindings } from "../../src/envhealth";
import { readFileSync } from "fs";
import { StackRule, builtinRules } from "../../../lib/ts/src/stack-rules";

let passed = 0;
let failed = 0;
function check(c: boolean, name: string): void {
  if (c) { passed++; console.log(`  ✓ ${name}`); }
  else { failed++; console.log(`  ✗ ${name}`); }
}

const T0 = Date.parse("2026-11-30T01:30:00Z");
const protect: StackRule = { id: "devops.lacks-protection", kind: "security", type: "vulnerability", on: "devops.repository", title: "lacks its protections", says: "{object.label} lacks {value.what}.", severity: "warning", evaluate: "manager", evidence: ["attr.protectedTags"], causes: ["drift", "changed"] };
const single: StackRule = { id: "foundation.admins-single-person", kind: "sanity", type: "upkeep", on: "foundation.group", title: "one administrator", says: "{object.label} has one member, {related.member-of.names}.", severity: "warning", evaluate: "cmdb",
  match: { object: { name: { glob: "*-admins" } }, related: [{ relation: "member-of", walk: "inbound", count: { lte: 1 } }] } };
const hint: StackRule = { id: "foundation.empty-group", kind: "improvement", type: "upkeep", on: "foundation.group", title: "nobody in it", says: "Nobody is in {object.label}.", severity: "info", evaluate: "cmdb", match: { related: [{ relation: "member-of", walk: "inbound", count: { eq: 0 } }] } };

const repo = (attrs: Record<string, unknown> = {}): CmdbObject => ({ id: "r1", class: "devops.repository", name: "Org/product", displayName: "Org/product", attributes: { protectedTags: [], ...attrs } });
const objs = (extra: CmdbObject[] = []): CmdbObject[] => [
  { id: "g1", class: "foundation.group", name: "home-admins", displayName: "Administrators", attributes: {} },
  { id: "g2", class: "foundation.group", name: "home-kids", attributes: {} },
  { id: "u1", class: "foundation.user", name: "anna", attributes: {} },
  { id: "m1", class: "foundation.module", name: "devops-manager", attributes: {} },
  ...extra,
];
const rels: CmdbRelationRow[] = [{ id: 1, type: "member-of", from: { id: "u1", class: "foundation.user", name: "anna" }, to: { id: "g1", class: "foundation.group", name: "home-admins" } }];
const sweep = (findings: unknown[], extra: Record<string, unknown> = {}) => ({ component: "devops-manager", time: "x", report: { rc: 0, output: "" }, drift: { rc: 0, items: [], version: 2, findings, notDecided: [], unreached: [], ...extra } });
const mgrs = (s: Record<string, unknown> | null): ManagerInput[] => [
  { component: "devops-manager", stack: "devops", module: "devops-manager", rules: [...builtinRules("devops"), protect], ruleProblems: [], sweep: s },
  { component: "foundation-manager", stack: "foundation", module: "foundation-manager", rules: [...builtinRules("foundation"), single, hint], ruleProblems: [], sweep: null },
];
const fOf = (r: ReturnType<typeof assess>, id: string): StoredFinding[] => r.writes.find((w) => w.id === id)?.findings ?? [];

console.log("== a run: what the managers found and what the CMDB decides ==");
const mark = { since: "2026-11-30T01:30:00Z", source: "devops-manager", attributes: { protectedTags: { was: ["v*"], now: [] } } };
const found = [
  { rule: "devops.lacks-protection", object: { class: "devops.repository", name: "Org/product" }, key: null, severity: "warning", values: { what: "its tag protection" } },
  { rule: "devops.drift", object: { class: "devops.repository", name: "Org/product" }, key: "tags", severity: "warning", values: { change: "protect tags v*" } },
  { rule: "devops.nope", object: { class: "devops.repository", name: "Org/product" }, severity: "critical" },
];
let r = assess({ now: T0, managers: mgrs(sweep(found)), objects: objs([repo({ drift: mark })]), relations: rels });
let rf = fOf(r, "r1");
check(rf.length === 1 && rf[0].rule === "devops.lacks-protection", "a protection removed by hand: the rule's finding stands, the plan's drift item folded into it");
check(rf[0].cause.kind === "drift" && JSON.stringify(rf[0].cause.attributes?.protectedTags?.was) === '["v*"]' && rf[0].cause.since === mark.since, "…its cause is the drift mark: what it was, since when");
check(r.problems.some((p) => /devops\.nope: not a rule of this manager/.test(p.error)), "a finding for a rule the manager does not declare is dropped and named");
check(fOf(r, "g1")[0]?.rule === "foundation.admins-single-person" && fOf(r, "g2")[0]?.severity === "info", "the cmdb rules: one administrator (warning), an empty group (a suggestion)");
let cond = r.writes.find((w) => w.id === "r1")!.conditions;
check(cond.length === 1 && cond[0].type === "vulnerability" && cond[0].status === "warning" && cond[0].owner === "devops-manager" && cond[0].message === "Org/product lacks its tag protection.", "a condition per type, owned by the rule's manager, its message rendered");
check(r.writes.find((w) => w.id === "g2")!.conditions.length === 0, "…an info finding raises no condition");
check(r.events.filter((e) => e.event === "opened").length === 3, "one event per transition: three opened");

console.log("== the next run ==");
const stored = (rr: ReturnType<typeof assess>): CmdbObject[] => objs([repo({ drift: mark })]).concat([]).map((o) => {
  const w = rr.writes.find((x) => x.id === o.id);
  return w ? { ...o, attributes: { ...o.attributes, findings: w.findings, conditions: w.conditions } } : o;
}).concat(rr.writes.some((w) => w.id === "r1") ? [] : []);
const withRepo = (rr: ReturnType<typeof assess>, attrs: Record<string, unknown> = { drift: mark }): CmdbObject[] => {
  const w = rr.writes.find((x) => x.id === "r1");
  const base = stored(rr).filter((o) => o.id !== "r1");
  return [...base, { ...repo(attrs), attributes: { ...repo(attrs).attributes, ...(w ? { findings: w.findings, conditions: w.conditions } : {}) } }];
};
let r2 = assess({ now: T0 + 86400e3, managers: mgrs(sweep(found.slice(0, 2))), objects: withRepo(r), relations: rels });
rf = fOf(r2, "r1");
check(rf[0].since === "2026-11-30T01:30:00.000Z" && rf[0].hits === 2 && r2.events.length === 0, "seen again: the same finding, since kept, hits counted, nothing told");
// Put back: the manager no longer finds it, the drift mark is gone.
const r3 = assess({ now: T0 + 2 * 86400e3, managers: mgrs(sweep([])), objects: withRepo(r2, {}), relations: rels });
check(fOf(r3, "r1").length === 0 && r3.events.some((e) => e.event === "gone" && e.rule === "devops.lacks-protection"), "put back: its rule decided and no longer finds it, so it goes");
check(r3.writes.find((w) => w.id === "r1")!.conditions.length === 0, "…and its condition with it");
// Not decided: the sweep could not read the forge.
const r4 = assess({ now: T0 + 86400e3 + 60e3, managers: mgrs(sweep([], { rc: 1, unreached: ["the forge: no answer"], notDecided: [{ rule: "*", why: "the forge was not read" }] })), objects: withRepo(r), relations: rels });
rf = fOf(r4, "r1");
check(rf.length === 1 && rf[0].notCheckedSince === "2026-11-30T01:30:00.000Z" && rf[0].state === "open", "not decided: the finding stays, not checked since its last check");
check(fOf(r4, "m1").some((f) => f.rule === "devops.not-read" && f.values.why === "the forge: no answer"), "…and the manager's module has a not-read finding");
const r5 = assess({ now: T0 + 50 * 3600e3, managers: mgrs(sweep([], { rc: 1, unreached: ["the forge: no answer"], notDecided: [{ rule: "*", why: "x" }] })), objects: withRepo(r), relations: rels });
check(fOf(r5, "r1")[0].state === "unknown" && r5.writes.find((w) => w.id === "r1")!.conditions[0].status === "unknown" && r5.events.some((e) => e.event === "unknown"), "after 49 hours unconfirmed: unknown, never ok");
// The hourly pass: cmdb rules only; the manager's findings untouched.
const r6 = assess({ now: T0 + 3600e3, managers: mgrs(null), objects: withRepo(r), relations: rels, cmdbOnly: true });
check(fOf(r6, "r1").length === 1 && fOf(r6, "r1")[0].hits === 1 && fOf(r6, "g1")[0].hits === 2, "the hourly pass: the manager's findings kept as they were, the cmdb rules counted again");
// Only some objects.
const r7 = assess({ now: T0 + 3600e3, managers: mgrs(sweep(found.slice(0, 1))), objects: withRepo(r), relations: rels, objectIds: new Set(["r1"]) });
check(r7.writes.every((w) => w.id === "r1"), "--objects: only those objects are written");

console.log("== what the Health page shows ==");
{
  const views = findingViews(withRepo(r), mgrs(null));
  const pv = views.find((v) => v.rule === "devops.lacks-protection")!;
  check(views[0].severity === "warning" && views[views.length - 1].severity === "info", "findings worst first, suggestions last");
  check(pv.says === "Org/product lacks its tag protection." && pv.title === "lacks its protections" && pv.object.id === "r1", "…each with its sentence rendered now from the rule, its title and object");
  check(pv.cause.line === 'Changed outside the manager (seen by the check of 30 Nov 01:30), by whom is not recorded: protectedTags was v*, now none.', "…its cause in words: what it was, what it is, when, never a guess at who");
  check(views.find((v) => v.rule === "foundation.admins-single-person")!.says === "Administrators has one member, anna.", "…a cmdb rule's sentence with the names it found");
  check(causeLine({ kind: "drift", changedBy: "ci-bot", attributes: {} })!.includes("by ci-bot") && causeLine({ kind: "unknown" }) === null && causeLine({ kind: "missing" }) === "The desired state declares it, and it is not there.", "cause lines: who only when recorded; unknown says nothing");
}

console.log("== a failed sweep, and reading the stack folder ==");
const sf = sweepFindings(mgrs({ component: "devops-manager", report: { rc: 2, output: "boom\nrefused: 403" }, drift: { rc: 0, items: [] } })[0]);
check(sf.findings.some((f) => f.rule === "devops.report-failed" && f.values?.why === "refused: 403"), "report failed: a built-in finding on the manager's module, with its last line");
check(sweepFindings(mgrs({ component: "x", report: { rc: 0 }, drift: { rc: 0, items: ["films for carl"] } })[0]).findings[0]?.rule === "devops.drift", "a version 1 sweep: its items are drift findings");
const d = mkdtempSync(join(tmpdir(), "envhealth-"));
try {
  mkdirSync(join(d, "stack", "household-manager"), { recursive: true });
  mkdirSync(join(d, "sweep"));
  writeFileSync(join(d, "stack", "household-manager", "descriptor.json"), JSON.stringify({ component: "household-manager", stack: "home", module: "household-manager" }));
  writeFileSync(join(d, "sweep", "household-manager.json"), JSON.stringify({ component: "household-manager", report: { rc: 0 }, drift: { rc: 0, items: [] } }));
  const ms = readManagers(join(d, "stack"), join(d, "sweep"));
  check(ms.length === 1 && ms[0].stack === "home" && ms[0].rules.length === 3 && ms[0].sweep !== null, "the stack folder: each manager with its Stack, its rules (the built-in ones here), its last sweep");
} finally {
  rmSync(d, { recursive: true, force: true });
}

console.log("== after an applied change ==");
void (async () => {
  const d2 = mkdtempSync(join(tmpdir(), "afterapply-"));
  try {
    writeFileSync(join(d2, "devops-manager.json"), JSON.stringify({ component: "devops-manager", time: "old", report: { rc: 0, output: "r" }, drift: { rc: 0, items: ["old"] } }));
    const calls: string[] = [];
    let assessed = 0;
    const aa = new AfterApply(async (bin, args) => { calls.push(`${bin} ${args.join(" ")}`); return { rc: 0, stdout: JSON.stringify({ component: bin, version: 2, findings: [], notDecided: [], unreached: [], drift: [] }) }; }, d2, async () => { assessed++; });
    aa.done({ kind: "preview", state: "done", exit: 0, bin: "devops-manager" });
    aa.done({ kind: "apply", state: "done", exit: 1, bin: "devops-manager" });
    aa.done({ kind: "apply", state: "done", exit: 0, bin: "unknown-manager" });
    await new Promise<void>((r) => setTimeout(() => r(), 20));
    check(calls.length === 0 && assessed === 1, "a preview, a failed apply: nothing; an unknown bin: assessed, not read");
    aa.done({ kind: "apply", state: "done", exit: 0, bin: "devops-manager" });
    await new Promise<void>((r) => setTimeout(() => r(), 20));
    const f = JSON.parse(readFileSync(join(d2, "devops-manager.json"), "utf8"));
    check(calls.join() === "devops-manager drift --json" && f.drift.version === 2 && f.drift.items.length === 0 && f.report.output === "r" && assessed === 2, "an applied job of a manager: its drift read again into its sweep file, its report kept, then assessed");
  } finally {
    rmSync(d2, { recursive: true, force: true });
  }
  console.log(`\nenvhealthrules: ${passed} passed, ${failed} failed`);
  if (failed) process.exit(1);
})();
