// envhealth.ts — `console env-health`: the one writer of findings and
// conditions in an Environment CMDB (ADR-055 D1, D8). It gathers what the
// Stack managers found in the last sweep (their drift --json, version 2 or
// 1), decides the rules the Environment CMDB alone can decide, finds each
// finding's cause from the store's drift mark (D6), keeps a finding's since
// and hits across runs (D10), lets only the rule that raised a finding take it
// back (D7), and writes `findings` and `conditions` on the objects with the
// health token, as an assessment. One event per transition goes to stdout,
// a line of JSON the journal keeps (identifier tappaas-env-health).
//
//   console env-health assess [--objects <id>[,<id>]] [--cmdb-only] [--json]
//   console env-health list [--json]
//   console env-health show <object id> [--json]
//
// Not here yet (designed with the Stack rules, not built): rule settings, accepted exceptions and the
// ack verbs, telling (notices, the digest, folding by cause, maintenance,
// flapping), the summary to the site.

import { createHash } from "crypto";
import { existsSync, readdirSync, readFileSync, renameSync, writeFileSync } from "fs";
import { join } from "path";
import { Cmdb, CmdbObject, CmdbRelationRow } from "./cmdb";
import {
  CmdbView, Finding, RuleKind, RuleSeverity, RuleType, StackRule, checkFinding, evaluateCmdbRule, loadRules, readDriftOutput, sentence,
} from "../../lib/ts/src/stack-rules";
import { durationMs } from "../../lib/ts/src/health-records";

type Obj = Record<string, unknown>;

export const HEALTH_COMPONENT = "env-health";
/** Unconfirmed for this long, a finding's status is unknown (ADR-041 D1, ADR-055 D7). */
export const STALE_MS = { manager: 49 * 3600e3, cmdb: 3 * 3600e3 };

/** A cause as stored: D6's kind, and what the drift mark said where it was one. */
export interface StoredCause {
  kind: string;
  since?: string; // the drift mark's: the first report that had the new value
  source?: string;
  attributes?: Record<string, { was: unknown; now: unknown }>;
  rule?: string;
  object?: { class: string; name: string };
  changedBy?: string;
}

/** A finding as env-health stores it on its object (`findings`, D8). */
export interface StoredFinding {
  rule: string;
  key: string | null;
  owner: string; // the manager whose rule it is
  kind: RuleKind;
  type: RuleType;
  severity: RuleSeverity;
  values: Obj;
  actual?: string | null;
  desired?: string | null;
  cause: StoredCause;
  since: string;
  lastChecked: string;
  hits: number;
  state: "open" | "unknown";
  notCheckedSince?: string;
}

export interface StoredCondition {
  type: string;
  status: "warning" | "critical" | "unknown";
  reason: string;
  message: string;
  since: string;
  lastChecked: string;
  owner: string;
  source: string;
  acknowledged?: unknown;
}

/** One manager, as env-health reads it: its rules and its last sweep. */
export interface ManagerInput {
  component: string;
  stack: string;
  module: string; // its foundation.module: where its built-in findings go
  rules: StackRule[];
  ruleProblems: string[];
  sweep: Obj | null; // its file in the sweep folder
}

export interface HealthEvent {
  event: "opened" | "severity" | "gone" | "unknown";
  rule: string;
  ruleKind: RuleKind;
  owner: string;
  object: { id: string; class: string; name: string };
  key: string | null;
  severity: RuleSeverity;
  was?: RuleSeverity;
  cause: string;
  why?: string;
}

export interface AssessResult {
  writes: { id: string; class: string; name: string; findings: StoredFinding[]; conditions: StoredCondition[] }[];
  events: HealthEvent[];
  problems: { component: string; error: string }[];
  notDecided: { component: string; rule: string; why: string }[];
  hash: string;
  counts: Record<string, { critical: number; warning: number; info: number; unknown: number }>;
}

const SEV_ORDER: Record<string, number> = { critical: 3, warning: 2, info: 1 };
const keyOf = (f: { rule: string; key?: string | null }): string => `${f.rule}|${f.key ?? ""}`;
const isObj = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);
const iso = (t: number): string => new Date(t).toISOString();

/** The rule set's hash (ADR-055 D14): the active rules in canonical form. */
export function ruleSetHash(managers: ManagerInput[]): string {
  const canon = (v: unknown): string => (Array.isArray(v) ? `[${v.map(canon).join(",")}]` : isObj(v) ? `{${Object.keys(v).sort().map((k) => `${JSON.stringify(k)}:${canon(v[k])}`).join(",")}}` : JSON.stringify(v));
  return createHash("sha256").update(canon(managers.map((m) => m.rules).flat().sort((a, b) => a.id.localeCompare(b.id)))).digest("hex");
}

const lastLine = (s: unknown): string => String(s ?? "").trim().split("\n").filter(Boolean).pop()?.slice(0, 200) ?? "";

/** What a manager's sweep file says: its findings (built-in ones included),
 *  the rules it decided, and its problems. */
export function sweepFindings(m: ManagerInput): { findings: Finding[]; decided: Set<string>; notDecided: { rule: string; why: string }[]; problems: string[] } {
  const out: Finding[] = [];
  const decided = new Set<string>();
  const notDecided: { rule: string; why: string }[] = [];
  const problems: string[] = [];
  const mod = { class: "foundation.module", name: m.module };
  const own = m.rules.filter((r) => r.evaluate === "manager").map((r) => r.id);
  if (!m.sweep) {
    for (const r of own) notDecided.push({ rule: r, why: "no sweep yet" });
    return { findings: out, decided, notDecided, problems };
  }
  const rep = isObj(m.sweep.report) ? m.sweep.report : {};
  const dri = isObj(m.sweep.drift) ? m.sweep.drift : {};
  const rrc = Number(rep.rc ?? -1);
  const drc = Number(dri.rc ?? -1);
  decided.add(`${m.stack}.report-failed`);
  decided.add(`${m.stack}.not-read`);
  const doc = readDriftOutput({ component: m.component, ...(dri.version === 2 ? { version: 2, findings: dri.findings, notDecided: dri.notDecided, unreached: dri.unreached } : {}), drift: Array.isArray(dri.items) ? dri.items : [] }, m.stack);
  const unreached = doc?.unreached ?? [];
  if (rrc !== 0) out.push({ rule: `${m.stack}.report-failed`, object: mod, key: null, severity: "warning", values: { why: lastLine(rep.output) || `report exited ${rrc}` } });
  else if (drc !== 0 && !unreached.length) out.push({ rule: `${m.stack}.report-failed`, object: mod, key: null, severity: "warning", values: { why: `drift exited ${drc}` } });
  for (const u of unreached) out.push({ rule: `${m.stack}.not-read`, object: mod, key: u, severity: "warning", values: { why: u } });
  // The rules it decided: all of its own unless it said otherwise, when its drift ran.
  if (doc && (drc === 0 || (drc === 1 && unreached.length > 0)) && Array.isArray(dri.items)) {
    const every = (doc.notDecided ?? []).some((n) => n.rule === "*");
    for (const r of own) if (!every && !(doc.notDecided ?? []).some((n) => n.rule === r && !n.object)) decided.add(r);
    for (const n of doc.notDecided ?? []) notDecided.push({ rule: n.rule, why: n.why });
    for (const f of doc.findings) {
      const why = checkFinding(f, m.rules);
      if (why) problems.push(`a finding left out: ${why}`);
      else out.push(f);
    }
  } else {
    for (const r of own) notDecided.push({ rule: r, why: drc === -1 ? "its drift did not run" : `its drift exited ${drc}` });
  }
  return { findings: out, decided, notDecided, problems };
}

/** D6: the cause of a finding, from the manager's word, the store's drift mark
 *  on a field the rule judges, or the rule's one cause. */
export function causeOf(f: Finding, rule: StackRule, obj: CmdbObject): StoredCause {
  const mark = isObj(obj.attributes.drift) ? (obj.attributes.drift as Obj) : null;
  const marked = isObj(mark?.attributes) ? (mark!.attributes as Record<string, { was: unknown; now: unknown }>) : {};
  const builtinDrift = rule.builtin === true && rule.id.endsWith(".drift");
  const judged = builtinDrift ? Object.keys(marked) : (rule.evidence ?? []).filter((e) => e.startsWith("attr.")).map((e) => e.slice(5)).filter((k) => k in marked);
  if (judged.length && (!f.cause || f.cause.kind === "unknown" || f.cause.kind === "drift" || f.cause.kind === "changed")) {
    const kind = builtinDrift || (rule.causes ?? []).includes("drift") ? "drift" : "changed";
    return { kind, ...(typeof mark?.since === "string" ? { since: mark.since } : {}), ...(typeof mark?.source === "string" ? { source: mark.source } : {}), attributes: Object.fromEntries(judged.map((k) => [k, marked[k]])), ...(f.cause?.changedBy ? { changedBy: f.cause.changedBy } : {}) };
  }
  if (f.cause && f.cause.kind !== "unknown") return { ...f.cause };
  if (rule.causes?.length === 1) return { kind: rule.causes[0] };
  return { kind: "unknown" };
}

/** The objects and the stored state, the managers and their sweeps: what to write. */
export function assess(inp: { now: number; managers: ManagerInput[]; objects: CmdbObject[]; relations: CmdbRelationRow[]; cmdbOnly?: boolean; objectIds?: Set<string> }): AssessResult {
  const now = iso(inp.now);
  const problems: AssessResult["problems"] = [];
  const notDecided: AssessResult["notDecided"] = [];
  const events: HealthEvent[] = [];
  const view = new CmdbView(
    inp.objects.map((o) => ({ id: o.id, class: o.class, name: o.name, label: (o.displayName ?? (typeof o.attributes.displayName === "string" ? o.attributes.displayName : undefined)) ?? undefined, attributes: o.attributes })),
    inp.relations.map((r) => ({ type: r.type, from: r.from.id, to: r.to.id, attributes: r.attributes ?? {} })),
  );
  const byName = new Map(inp.objects.map((o) => [`${o.class}|${o.name}`, o]));
  const byId = new Map(inp.objects.map((o) => [o.id, o]));
  const rules = new Map<string, { rule: StackRule; owner: ManagerInput }>();
  for (const m of inp.managers) {
    for (const p of m.ruleProblems) problems.push({ component: m.component, error: p });
    for (const r of m.rules) if (!rules.has(r.id)) rules.set(r.id, { rule: r, owner: m });
  }

  // 1. What was found this run, and which rules decided.
  const fresh: { f: Finding; owner: ManagerInput; obj: CmdbObject }[] = [];
  const decided = new Set<string>();
  for (const m of inp.managers) {
    if (!inp.cmdbOnly) {
      const s = sweepFindings(m);
      s.decided.forEach((r) => decided.add(r));
      for (const n of s.notDecided) notDecided.push({ component: m.component, ...n });
      for (const p of s.problems) problems.push({ component: m.component, error: p });
      for (const f of s.findings) {
        const obj = byName.get(`${f.object.class}|${f.object.name}`);
        if (!obj) problems.push({ component: m.component, error: `${f.rule}: no ${f.object.class} ${f.object.name} in the Environment CMDB` });
        else fresh.push({ f, owner: m, obj });
      }
    }
    for (const r of m.rules) {
      if (r.evaluate !== "cmdb" || r.enabled === false) continue;
      decided.add(r.id);
      for (const f of evaluateCmdbRule(r, view, {}, inp.now)) {
        const obj = byName.get(`${f.object.class}|${f.object.name}`);
        if (obj) fresh.push({ f, owner: m, obj });
      }
    }
  }
  const inScope = (id: string): boolean => !inp.objectIds || inp.objectIds.has(id);

  // 2. Each finding with its cause; a drift folded into the finding it explains.
  const found = new Map<string, StoredFinding[]>(); // by object id
  for (const { f, owner, obj } of fresh) {
    if (!inScope(obj.id)) continue;
    const rule = rules.get(f.rule)!.rule;
    const sf: StoredFinding = {
      rule: f.rule, key: f.key ?? null, owner: owner.component, kind: rule.kind, type: rule.type, severity: f.severity, values: f.values ?? {},
      ...(f.actual !== undefined ? { actual: f.actual } : {}), ...(f.desired !== undefined ? { desired: f.desired } : {}),
      cause: causeOf(f, rule, obj), since: now, lastChecked: now, hits: 1, state: "open",
    };
    (found.get(obj.id) ?? found.set(obj.id, []).get(obj.id)!).push(sf);
  }
  for (const list of found.values()) {
    const explained = list.filter((x) => !x.rule.endsWith(".drift") && (x.cause.kind === "drift" || x.cause.kind === "changed"));
    if (!explained.length) continue;
    for (let i = list.length - 1; i >= 0; i--) {
      const x = list[i];
      if (x.rule.endsWith(".drift") && rules.get(x.rule)?.rule.builtin && explained.some((e) => e.owner === x.owner && Object.keys(e.cause.attributes ?? {}).some((k) => k in (x.cause.attributes ?? {})))) list.splice(i, 1);
    }
  }

  // 3. Against what was stored: since and hits kept; a finding goes only when
  //    its rule decided and no longer finds it, or its rule is gone.
  const writes: AssessResult["writes"] = [];
  const touched = new Set<string>([...found.keys(), ...inp.objects.filter((o) => Array.isArray(o.attributes.findings) && (o.attributes.findings as unknown[]).length).map((o) => o.id)]);
  const counts: AssessResult["counts"] = {};
  for (const id of touched) {
    if (!inScope(id)) continue;
    const obj = byId.get(id)!;
    const prev = (Array.isArray(obj.attributes.findings) ? (obj.attributes.findings as StoredFinding[]) : []).filter((p) => p && typeof p.rule === "string");
    const next: StoredFinding[] = [];
    const ev = (e: Omit<HealthEvent, "object">): void => void events.push({ ...e, object: { id, class: obj.class, name: obj.name } });
    for (const f of found.get(id) ?? []) {
      const p = prev.find((x) => keyOf(x) === keyOf(f));
      if (p) {
        f.since = p.since;
        f.hits = (p.hits ?? 0) + 1;
        if (p.severity !== f.severity) ev({ event: "severity", rule: f.rule, ruleKind: f.kind, owner: f.owner, key: f.key, severity: f.severity, was: p.severity, cause: f.cause.kind });
        if (p.cause.kind !== "unknown" && f.cause.kind === "unknown") f.cause = p.cause; // what was known stays known
      } else ev({ event: "opened", rule: f.rule, ruleKind: f.kind, owner: f.owner, key: f.key, severity: f.severity, cause: f.cause.kind });
      next.push(f);
    }
    for (const p of prev) {
      if (next.some((x) => keyOf(x) === keyOf(p))) continue;
      const r = rules.get(p.rule);
      if (!r) {
        ev({ event: "gone", rule: p.rule, ruleKind: p.kind, owner: p.owner, key: p.key, severity: p.severity, cause: p.cause?.kind ?? "unknown", why: "rule removed" });
        continue;
      }
      if (decided.has(p.rule)) {
        ev({ event: "gone", rule: p.rule, ruleKind: p.kind, owner: p.owner, key: p.key, severity: p.severity, cause: p.cause?.kind ?? "unknown" });
        continue;
      }
      // Not decided this run: it stays, not checked since, and ages to unknown.
      const kept: StoredFinding = { ...p, notCheckedSince: p.notCheckedSince ?? p.lastChecked };
      const stale = inp.now - Date.parse(p.lastChecked) > (r.rule.evaluate === "cmdb" ? STALE_MS.cmdb : STALE_MS.manager);
      if (stale && p.state !== "unknown") {
        kept.state = "unknown";
        ev({ event: "unknown", rule: p.rule, ruleKind: p.kind, owner: p.owner, key: p.key, severity: p.severity, cause: p.cause?.kind ?? "unknown" });
      }
      next.push(kept);
    }
    const conditions = conditionsOf(obj, next, rules, inp.now, new Set(inp.managers.map((m) => m.component)));
    for (const f of next) {
      const c = (counts[f.owner] ??= { critical: 0, warning: 0, info: 0, unknown: 0 });
      if (f.state === "unknown") c.unknown++;
      else c[f.severity]++;
    }
    const same = JSON.stringify(next) === JSON.stringify(prev) && JSON.stringify(conditions) === JSON.stringify(obj.attributes.conditions ?? []);
    if (!same || next.length || prev.length) writes.push({ id, class: obj.class, name: obj.name, findings: next, conditions });
  }
  return { writes, events, problems, notDecided, hash: ruleSetHash(inp.managers), counts };
}

/** D8: one condition per type, the worst of the object's open warning and
 *  critical findings of that type that have stood for their rule's `for`; an
 *  info finding raises none. Conditions another owner wrote are kept. */
export function conditionsOf(obj: CmdbObject, findings: StoredFinding[], rules: Map<string, { rule: StackRule }>, now: number, managers: Set<string>): StoredCondition[] {
  const prev = Array.isArray(obj.attributes.conditions) ? (obj.attributes.conditions as StoredCondition[]) : [];
  const out: StoredCondition[] = prev.filter((c) => !managers.has(c.owner));
  const groups = new Map<string, StoredFinding[]>();
  for (const f of findings) {
    if (f.severity === "info") continue;
    const r = rules.get(f.rule)?.rule;
    if (r?.for && now - Date.parse(f.since) < durationMs(r.for)) continue;
    const k = `${f.owner}|${f.type}`;
    (groups.get(k) ?? groups.set(k, []).get(k)!).push(f);
  }
  for (const [k, fs] of groups) {
    const [owner, type] = k.split("|");
    const known = fs.filter((f) => f.state === "open");
    const worst = (known.length ? known : fs).slice().sort((a, b) => SEV_ORDER[b.severity] - SEV_ORDER[a.severity] || a.since.localeCompare(b.since))[0];
    const status: StoredCondition["status"] = known.length ? (worst.severity as "warning" | "critical") : "unknown";
    const p = prev.find((c) => c.owner === owner && c.type === type);
    const rule = rules.get(worst.rule)?.rule;
    const label = obj.displayName ?? (typeof obj.attributes.displayName === "string" ? obj.attributes.displayName : null) ?? obj.name;
    const related: Record<string, string[]> = {};
    for (const [vk, vv] of Object.entries(worst.values)) if (vk.startsWith("related.") && Array.isArray(vv)) related[vk.slice(8)] = vv.map(String);
    const message = rule ? sentence(rule, { rule: worst.rule, object: { class: obj.class, name: obj.name }, severity: worst.severity, values: worst.values }, { object: { label, name: obj.name, attributes: obj.attributes }, related }) : worst.rule;
    out.push({
      type, status, reason: worst.rule, message,
      since: p && p.status === status && p.reason === worst.rule ? p.since : iso(now),
      lastChecked: iso(now), owner, source: HEALTH_COMPONENT,
      ...(p?.acknowledged !== undefined ? { acknowledged: p.acknowledged } : {}),
    });
  }
  return out.sort((a, b) => a.type.localeCompare(b.type) || a.owner.localeCompare(b.owner));
}

// ── reading the Environment ─────────────────────────────────────────────

/** The installed managers: each descriptor with a stack, its rules, its sweep file. */
export function readManagers(stackDir: string, sweepDir: string): ManagerInput[] {
  const out: ManagerInput[] = [];
  let dirs: string[] = [];
  try {
    dirs = readdirSync(stackDir).sort();
  } catch {
    return out;
  }
  for (const d of dirs) {
    let desc: Obj;
    try {
      desc = JSON.parse(readFileSync(join(stackDir, d, "descriptor.json"), "utf8")) as Obj;
    } catch {
      continue;
    }
    const component = typeof desc.component === "string" ? desc.component : d;
    const stack = typeof desc.stack === "string" && desc.stack ? desc.stack : component.replace(/-manager$/, "");
    const { rules, problems } = loadRules(join(stackDir, d), stack);
    let sweep: Obj | null = null;
    const sf = join(sweepDir, `${component}.json`);
    if (existsSync(sf)) {
      try {
        sweep = JSON.parse(readFileSync(sf, "utf8")) as Obj;
      } catch {
        sweep = null;
      }
    }
    out.push({ component, stack, module: typeof desc.module === "string" && desc.module ? desc.module : component, rules, ruleProblems: problems.map((p) => `${p.rule}: ${p.message}`), sweep });
  }
  return out;
}

// ── the command ─────────────────────────────────────────────────────────

export interface EnvHealthOpts {
  cmdbUrl: string;
  readerTokenFile: string;
  healthTokenFile: string;
  stackDir: string;
  sweepDir: string;
  now?: () => number;
  out?: (line: string) => void;
}

export function envHealthOpts(env: Record<string, string | undefined> = process.env): EnvHealthOpts {
  return {
    cmdbUrl: env.CMDB_URL ?? "http://127.0.0.1:9098",
    readerTokenFile: env.ENV_HEALTH_READER_TOKEN ?? "/var/lib/env-cmdb/reader-token",
    healthTokenFile: env.ENV_HEALTH_TOKEN ?? "/var/lib/env-cmdb/health-token",
    stackDir: env.ENV_HEALTH_STACK_DIR ?? "/var/lib/tappaas/stack",
    sweepDir: env.ENV_HEALTH_SWEEP_DIR ?? "/var/lib/tappaas/env-console/sweep",
  };
}

const flag = (args: string[], n: string): string | undefined => {
  const i = args.indexOf(n);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : undefined;
};

export async function envHealth(args: string[], o: EnvHealthOpts): Promise<number> {
  const out = o.out ?? ((l: string) => process.stdout.write(`${l}\n`));
  const reader = new Cmdb({ url: o.cmdbUrl, tokenFile: o.readerTokenFile, timeoutMs: 30_000 });
  const json = args.includes("--json");
  const [verb] = args;
  if (verb === "assess") {
    const ids = flag(args, "--objects");
    const [objects, relations] = await Promise.all([reader.query({}), reader.relations({})]);
    const r = assess({ now: (o.now ?? Date.now)(), managers: readManagers(o.stackDir, o.sweepDir), objects, relations, cmdbOnly: args.includes("--cmdb-only"), objectIds: ids ? new Set(ids.split(",").filter(Boolean)) : undefined });
    if (r.writes.length) {
      const writer = new Cmdb({ url: o.cmdbUrl, tokenFile: o.healthTokenFile, timeoutMs: 60_000 });
      await writer.report({ source: HEALTH_COMPONENT, kind: "observation", assessment: true, objects: r.writes.map((w) => ({ id: w.id, class: w.class, name: w.name, attributes: { findings: w.findings, conditions: w.conditions } })) });
    }
    for (const e of r.events) out(JSON.stringify({ identifier: "tappaas-env-health", ...e }));
    if (json) out(JSON.stringify({ hash: r.hash, written: r.writes.length, counts: r.counts, notDecided: r.notDecided, problems: r.problems }));
    else {
      out(`assessed: ${r.writes.length} object(s) with findings; ${Object.entries(r.counts).map(([m, c]) => `${m}: ${c.critical} critical, ${c.warning} warning, ${c.info} suggestion(s)${c.unknown ? `, ${c.unknown} not checked lately` : ""}`).join("; ") || "nothing found"}`);
      for (const p of r.problems) out(`[Warning] ${p.component}: ${p.error}`);
    }
    return 0;
  }
  if (verb === "list" || verb === "show") {
    const objects = await reader.query({});
    const id = args[1];
    if (verb === "show" && (!id || id.startsWith("--"))) {
      out("env-health show <object id>");
      return 1;
    }
    const rows = objects
      .filter((x) => (verb === "list" || x.id === id) && Array.isArray(x.attributes.findings))
      .flatMap((x) => (x.attributes.findings as StoredFinding[]).map((f) => ({ object: { id: x.id, class: x.class, name: x.name }, ...f })));
    if (json) out(JSON.stringify(rows, null, 1));
    else if (!rows.length) out(verb === "show" ? `no findings on ${id}` : "no findings");
    else for (const f of rows) out(`${f.severity.padEnd(8)} ${f.object.class} ${f.object.name}: ${f.rule}${f.key ? ` (${f.key})` : ""}, since ${f.since}, cause ${f.cause.kind}${f.state === "unknown" ? ", not checked lately" : ""}`);
    return 0;
  }
  out("console env-health assess [--objects <id>[,<id>]] [--cmdb-only] [--json] | list [--json] | show <object id> [--json]");
  return verb ? 1 : 0;
}

// ── what the Environment Console shows (ADR-055 D12) ────────────────────

/** A finding as the Health page shows it: the sentence rendered now from the
 *  rule's template, the cause in words, the fixes the rule names. */
export interface FindingView {
  object: { id: string; class: string; name: string; label: string };
  rule: string;
  title: string;
  kind: RuleKind;
  type: RuleType;
  severity: RuleSeverity;
  state: "open" | "unknown";
  owner: string;
  key: string | null;
  says: string;
  since: string;
  notCheckedSince: string | null;
  cause: { kind: string; line: string | null };
  fixes: StackRule["fix"];
}

const shortTime = (t: string): string => {
  const d = new Date(t);
  return Number.isNaN(d.getTime()) ? t : `${d.getUTCDate()} ${["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"][d.getUTCMonth()]} ${String(d.getUTCHours()).padStart(2, "0")}:${String(d.getUTCMinutes()).padStart(2, "0")}`;
};
const valueWords = (v: unknown): string => (Array.isArray(v) ? (v.length ? v.map(String).join(", ") : "none") : v === null || v === undefined || v === "" ? "nothing" : typeof v === "object" ? JSON.stringify(v) : String(v));

/** D6's cause, as the console says it. Never a guess at who. */
export function causeLine(c: StoredCause): string | null {
  const changes = Object.entries(c.attributes ?? {}).map(([k, x]) => `${k} was ${valueWords(x.was)}, now ${valueWords(x.now)}`).join("; ");
  const when = c.since ? ` (seen by the check of ${shortTime(c.since)})` : "";
  const who = c.changedBy ? `, by ${c.changedBy}` : ", by whom is not recorded";
  switch (c.kind) {
    case "drift": return `Changed outside the manager${when}${who}: ${changes || "it differs from its desired state"}.`;
    case "changed": return `Changed since it last passed this check${when}${who}${changes ? `: ${changes}` : ""}.`;
    case "desired": return "This is how its desired state sets it up.";
    case "unmanaged": return "Made outside the manager: no desired state declares it.";
    case "missing": return "The desired state declares it, and it is not there.";
    case "elsewhere": return "Another system or Stack is the reason.";
    case "upstream": return c.rule ? `Because of another finding: ${c.rule}${c.object ? ` on ${c.object.name}` : ""}.` : "Because of another finding.";
    default: return null;
  }
}

/** Every finding in the Environment CMDB, worst first, as the Health page shows them. */
export function findingViews(objects: CmdbObject[], managers: ManagerInput[]): FindingView[] {
  const rules = new Map(managers.flatMap((m) => m.rules.map((r) => [r.id, r] as const)));
  const out: FindingView[] = [];
  for (const o of objects) {
    if (!Array.isArray(o.attributes.findings)) continue;
    const label = o.displayName ?? (typeof o.attributes.displayName === "string" ? o.attributes.displayName : null) ?? o.name;
    for (const f of o.attributes.findings as StoredFinding[]) {
      const r = rules.get(f.rule);
      const related: Record<string, string[]> = {};
      for (const [k, v] of Object.entries(f.values ?? {})) if (k.startsWith("related.") && Array.isArray(v)) related[k.slice(8)] = v.map(String);
      out.push({
        object: { id: o.id, class: o.class, name: o.name, label },
        rule: f.rule, title: r?.title ?? f.rule, kind: f.kind, type: f.type, severity: f.severity, state: f.state, owner: f.owner, key: f.key,
        says: r ? sentence(r, { rule: f.rule, object: { class: o.class, name: o.name }, severity: f.severity, values: f.values }, { object: { label, name: o.name, attributes: o.attributes }, related }) : f.rule,
        since: f.since, notCheckedSince: f.notCheckedSince ?? null,
        cause: { kind: f.cause?.kind ?? "unknown", line: causeLine(f.cause ?? { kind: "unknown" }) },
        fixes: r?.fix ?? [],
      });
    }
  }
  return out.sort((a, b) => SEV_ORDER[b.severity] - SEV_ORDER[a.severity] || a.since.localeCompare(b.since) || a.object.name.localeCompare(b.object.name));
}

// ── after an applied change (ADR-055 D7) ────────────────────────────────

/** A manager's drift --json, as the sweep keeps it in its file: what the
 *  sweep's own step writes (env-control.nix), for one manager, now. */
export function sweepDriftOf(rc: number, stdout: string): Obj {
  let doc: Obj | null = null;
  try {
    doc = JSON.parse(stdout) as Obj;
  } catch {
    doc = null;
  }
  const items = doc && Array.isArray(doc.drift) ? doc.drift : null;
  return { rc, items, ...(doc && doc.version === 2 ? { version: 2, findings: doc.findings ?? [], notDecided: doc.notDecided ?? [], unreached: doc.unreached ?? [] } : {}) };
}

/** After a manager's job applied: its drift read again into its sweep file,
 *  then the rules assessed, so a fix clears its finding at once and a change
 *  that opened a weakness shows at once. Runs one at a time; a job that
 *  finishes meanwhile is taken by the next run. */
export class AfterApply {
  private running = false;
  private pending = new Set<string>();
  constructor(
    private readonly run: (bin: string, args: string[], timeoutMs?: number) => Promise<{ rc: number; stdout: string; ran?: boolean }>,
    private readonly sweepDir: string,
    private readonly assessNow: () => Promise<unknown>,
    private readonly log: (line: string) => void = () => undefined,
  ) {}

  /** A finished job: only an applied one of a Stack manager that succeeded counts. */
  done(job: { kind?: string; state?: string; exit?: number | null; bin?: string }): void {
    if (job.kind !== "apply" || job.state !== "done" || job.exit !== 0 || !job.bin) return;
    this.pending.add(job.bin);
    void this.drain();
  }

  private async drain(): Promise<void> {
    if (this.running) return;
    this.running = true;
    try {
      while (this.pending.size) {
        const bins = [...this.pending];
        this.pending.clear();
        for (const bin of bins) {
          const f = join(this.sweepDir, `${bin}.json`);
          if (!existsSync(f)) continue; // not a manager the sweep knows
          const r = await this.run(bin, ["drift", "--json"], 30 * 60_000);
          try {
            const cur = JSON.parse(readFileSync(f, "utf8")) as Obj;
            writeFileSync(`${f}.new`, JSON.stringify({ ...cur, time: new Date().toISOString(), drift: sweepDriftOf(r.rc, r.stdout) }));
            renameSync(`${f}.new`, f);
          } catch (e) {
            this.log(`after ${bin}'s change: its sweep file could not be updated: ${(e as Error).message}`);
          }
        }
        await this.assessNow().catch((e: Error) => this.log(`after a change: env-health assess failed: ${e.message}`));
      }
    } finally {
      this.running = false;
    }
  }
}
