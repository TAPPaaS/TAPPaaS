// stack-rules.test.ts — lib/ts stack-rules (ADR-055): the built-in rules, the
// drift --json version 2 document and the reading of version 1, templates
// rendered when read, a rules file's checks, a manager's finding refused for
// an undeclared rule or severity, the match language (negation, counts, edge
// attributes, dates), and the change fields a manager's report carries.

import { mkdtempSync, rmSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import {
  CmdbView, StackRule, anyHolds, builtinRules, checkFinding, checkRules, driftDocument, evaluateCmdbRule,
  loadRules, names, predHolds, readDriftOutput, render, sentence,
} from "../../../../lib/ts/src/stack-rules";
import { changeFields } from "../../../../lib/ts/src/job";

let passed = 0;
let failed = 0;
function check(c: boolean, name: string): void {
  if (c) { passed++; console.log(`  ✓ ${name}`); }
  else { failed++; console.log(`  ✗ ${name}`); }
}

console.log("== built-in rules and drift --json version 2 ==");
{
  const b = builtinRules("home");
  check(b.map((r) => r.id).join(",") === "home.drift,home.not-read,home.report-failed", "three built-in rules per Stack");
  const doc = driftDocument({ component: "household-manager", stack: "home", drift: ["films for anna: rating 12"],
    items: [{ object: { class: "home.account", name: "anna" }, change: "films for anna: rating 12" }], extra: { waiting: [] } });
  check(doc.version === 2 && doc.findings.length === 1 && doc.findings[0].rule === "home.drift" && doc.findings[0].severity === "warning", "a plan action is a finding of <stack>.drift");
  check(Array.isArray(doc.drift) && doc.drift[0] === "films for anna: rating 12" && Array.isArray(doc.waiting), "…and the version 1 items stay, with what else the manager says");
  check(checkFinding(doc.findings[0], b) === null, "…which the built-in rule accepts");
  const v1 = readDriftOutput({ component: "x-manager", drift: ["a", { says: "b", actual: 1, desired: 2 }] }, "x");
  check(v1?.version === 2 && v1.findings.length === 2 && v1.findings[0].cause?.kind === "unknown" && v1.findings[1].actual === "1", "version 1 output is read as findings of <stack>.drift with cause unknown");
  check(readDriftOutput({ component: "x", version: 3, drift: [] }, "x") === null, "a newer version is left out");
  check(readDriftOutput(doc, "home")?.findings.length === 1, "version 2 is read as it is");
}

console.log("== templates ==");
{
  check(render("{object.label} has {related.member-of.count} members: {related.member-of.names}.", { object: { name: "home-admins", label: "Administrators" }, related: { "member-of": ["anna"] } }) === "Administrators has 1 members: anna.", "placeholders filled from the object and its relations");
  check(names(["a", "b", "c", "d", "e", "f", "g", "h"]) === "a, b, c, d, e and 3 more" && names(["a", "b"]) === "a and b", "names: five, then and N more; the last two joined with and");
  const r: StackRule = { id: "x.t", kind: "sanity", type: "upkeep", on: "x.token", title: "t", says: "{object.name} ends {value.ends}; warn at {params.warnDays} days", severity: "warning", evaluate: "manager", params: { warnDays: { default: 30, about: "d" } } };
  check(sentence(r, { rule: "x.t", object: { class: "x.token", name: "ci" }, severity: "warning", values: { ends: "2026-12-12" } }, {}, { warnDays: 14 }) === "ci ends 2026-12-12; warn at 14 days", "the sentence is rendered when read, with the Environment's parameters");
}

console.log("== a rules file's checks ==");
{
  const ok = { schema: 1, rules: [{ id: "foundation.admins-single-person", kind: "sanity", type: "upkeep", on: "foundation.group", title: "one administrator", says: "{object.label} has one member, {related.member-of.names}.", severity: "warning", evaluate: "cmdb",
    match: { object: { name: { glob: "*-admins" } }, related: [{ relation: "member-of", walk: "inbound", count: { lte: 1 } }] }, fix: [{ operation: "user groups" }, { decision: "One person administers this environment." }] }] };
  const model = { classes: new Set(["foundation.group", "foundation.user"]), relations: new Set(["member-of"]), operations: new Set(["user groups"]) };
  check(checkRules(ok, "foundation", model).length === 0, "the ADR's example rule passes");
  const other = { schema: 1, rules: [{ ...ok.rules[0], id: "foundation.x", fix: [{ elsewhere: "devops", operation: "member remove" }] }] };
  check(checkRules(other, "foundation", model).length === 0, "…a fix that is another Stack's operation is one fix, not checked against this model");
  const bad = { schema: 1, rules: [
    { id: "home.x", kind: "odd", type: "impact", on: "home.nothing", title: "t", says: "{object.size} see ADR-055", evaluate: "cmdb", fix: [{ operation: "nope" }] },
    { id: "devops.y", kind: "security", type: "threat", on: "foundation.group", title: "t", says: "s", severity: "warning", evaluate: "manager" },
    { id: "home.drift", kind: "sanity", type: "drift", on: "foundation.group", title: "t", says: "s", severity: "warning", evaluate: "manager" },
  ] };
  const ps = checkRules(bad, "home", model).map((p) => p.message).join(" | ");
  for (const want of ["kind:", "type:", "no class home.nothing", "severity or levels", "a cmdb rule needs match", "{object.size}", "names no ADR", "no operation nope", "id: <home>", "built-in rules are not declared"]) check(ps.includes(want), `refused: ${want}`);
  check(checkRules({ schema: 2, rules: [] }, "home")[0].message.includes("schema 2"), "a newer schema is named, not read");
}

console.log("== a manager's findings at run time ==");
{
  const rules: StackRule[] = [...builtinRules("devops"), { id: "devops.k", kind: "security", type: "vulnerability", on: "devops.secret", title: "t", says: "s", severity: "critical", evaluate: "manager", keyed: true }];
  check(checkFinding({ rule: "devops.nope", object: { class: "devops.secret", name: "s" }, severity: "critical" }, rules)?.includes("not a rule") === true, "an undeclared rule is refused");
  check(checkFinding({ rule: "devops.k", object: { class: "devops.secret", name: "s" }, severity: "warning", key: "r" }, rules)?.includes("severity warning") === true, "an undeclared severity is refused");
  check(checkFinding({ rule: "devops.k", object: { class: "devops.secret", name: "s" }, severity: "critical" }, rules)?.includes("key") === true, "a keyed rule's finding without a key is refused");
}

console.log("== the match language ==");
{
  const now = Date.parse("2026-11-30T12:00:00Z");
  const view = new CmdbView([
    { id: "r1", class: "foundation.group", name: "home-admins", label: "Administrators", attributes: {} },
    { id: "r2", class: "foundation.group", name: "work-admins", attributes: {} },
    { id: "r3", class: "foundation.group", name: "home-kids", attributes: {} },
    { id: "u1", class: "foundation.user", name: "anna", attributes: { state: "active" } },
    { id: "u2", class: "foundation.user", name: "bo", attributes: { state: "disabled" } },
    { id: "u3", class: "foundation.user", name: "cy", attributes: { state: "active" } },
    { id: "t1", class: "x.token", name: "ci", attributes: { ends: "2026-12-05T00:00:00Z", scopes: ["write:repo"] } },
    { id: "t2", class: "x.token", name: "old", attributes: { ends: "2026-11-01T00:00:00Z", scopes: [] }, managedBy: "site" },
  ], [
    { type: "member-of", from: "u1", to: "r1", attributes: { roles: ["release-manager"] } },
    { type: "member-of", from: "u2", to: "r2" }, { type: "member-of", from: "u3", to: "r2", attributes: { roles: ["developer"] } },
  ]);
  const single: StackRule = { id: "foundation.admins-single-person", kind: "sanity", type: "upkeep", on: "foundation.group", title: "one administrator", says: "{object.label} has one member, {related.member-of.names}.", severity: "warning", evaluate: "cmdb",
    match: { object: { name: { glob: "*-admins" } }, related: [{ relation: "member-of", walk: "inbound", count: { lte: 1 } }] } };
  const f = evaluateCmdbRule(single, view, {}, now);
  check(f.length === 1 && f[0].object.name === "home-admins", "count lte 1 over inbound member-of: only the group with one person");
  check(sentence(single, f[0], { object: { label: "Administrators" }, related: { "member-of": f[0].values!["related.member-of"] as string[] } }) === "Administrators has one member, anna.", "…and its sentence");
  const empty: StackRule = { ...single, id: "foundation.empty", severity: "info", match: { related: [{ relation: "member-of", walk: "inbound", count: { eq: 0 } }] } };
  check(evaluateCmdbRule(empty, view, {}, now).map((x) => x.object.name).join() === "home-kids", "count eq 0: a group nobody is in");
  const disabled: StackRule = { ...single, id: "foundation.disabled-in", on: "foundation.user", match: { object: { attr: { state: "disabled" } }, related: [{ relation: "member-of" }] } };
  check(evaluateCmdbRule(disabled, view, {}, now).map((x) => x.object.name).join() === "bo", "an attribute and a relation: a disabled user still in groups");
  const noRole: StackRule = { ...single, id: "foundation.no-role", on: "foundation.group", match: { related: [{ relation: "member-of", walk: "inbound", edge: { attr: { roles: { contains: "release-manager" } } }, count: { eq: 0 } }], not: { related: [{ relation: "member-of", walk: "inbound", count: { eq: 0 } }] } } };
  check(evaluateCmdbRule(noRole, view, {}, now).map((x) => x.object.name).join() === "work-admins", "an edge attribute (roles on a membership) and not");
  const ends: StackRule = { id: "x.ends", kind: "sanity", type: "upkeep", on: "x.token", title: "t", says: "s", evaluate: "cmdb", params: { warnDays: { default: 30, about: "a" }, criticalDays: { default: 7, about: "b" } },
    match: { object: { attr: { ends: { exists: true } } } },
    levels: [{ severity: "warning", when: { object: { attr: { ends: { within: "{params.warnDays}d" } } } } }, { severity: "critical", when: { object: { attr: { ends: { within: "{params.criticalDays}d" } } } } }] };
  const e = evaluateCmdbRule(ends, view, {}, now);
  check(e.length === 1 && e[0].object.name === "ci" && e[0].severity === "critical", "levels: the most severe step that holds; another system's object left alone");
  check(evaluateCmdbRule({ ...ends, judgesManagedElsewhere: true, levels: undefined, severity: "warning", match: { object: { attr: { ends: { past: true } } } } }, view, {}, now).map((x) => x.object.name).join() === "old", "past, on an object managed elsewhere when the rule judges it");
  check(predHolds({ empty: true }, []) && predHolds({ param: "pats" }, "release-x", { pats: ["release-*"] }) && !predHolds({ contains: "a" }, ["b"]), "empty, param as globs, contains");
  check(anyHolds(view, "foundation.user", { object: { name: "anna" }, related: [{ relation: "member-of", to: { name: "home-admins" } }] }), "anyHolds: a wizard's done check");
}

console.log("== loading a manager's rules ==");
{
  const d = mkdtempSync(join(tmpdir(), "rules-"));
  try {
    check(loadRules(d, "home").rules.length === 3, "no descriptor: the built-in rules");
    writeFileSync(join(d, "descriptor.json"), JSON.stringify({ component: "household-manager", rules: "stack-rules.json" }));
    writeFileSync(join(d, "stack-rules.json"), JSON.stringify({ schema: 1, rules: [{ id: "home.a", kind: "improvement", type: "upkeep", on: "home.account", title: "t", says: "s", severity: "info", evaluate: "manager" }, { id: "home.b", kind: "odd" }] }));
    const l = loadRules(d, "home");
    check(l.rules.map((r) => r.id).join() === "home.drift,home.not-read,home.report-failed,home.a" && l.problems.length > 0, "the rules file, a bad rule left out and named");
  } finally {
    rmSync(d, { recursive: true, force: true });
  }
}

console.log("== a change report's fields ==");
{
  const c = changeFields("user add", { TAPPAAS_JOB_ID: "act-1", TAPPAAS_ACTOR: "lars" });
  check(c.kind === "change" && c.verb === "user add" && c.job === "act-1" && c.actor === "lars", "kind change, the verb, the console's job and actor");
  const s = changeFields("x", { USER: "tappaas" });
  check(s.kind === "change" && s.job === undefined && typeof s.actor === "string", "from a shell: no job, the OS user");
}

console.log(`\n${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
