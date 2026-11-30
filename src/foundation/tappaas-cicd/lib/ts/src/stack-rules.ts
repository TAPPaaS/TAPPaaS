// stack-rules.ts — the Stack rules engine every Stack manager links (ADR-055):
// the rule record (D3), the finding and its cause (D6), the built-in rules
// (D7), the `drift --json` version 2 document (D13), the message templates,
// the checks a rules file must pass (D14), and the match language for rules
// the Environment CMDB alone decides (D4).
//
// A rule set is data: `stack-rules.json` in the manager's stack folder, named
// by its descriptor's `rules`. A manager reports findings for its `manager`
// rules; the engine decides the `cmdb` rules from what was reported.
//
// What env-health adds (since, hits, state, conditions) is not here: this file
// is pure, reads no CMDB and writes nothing.

import { existsSync, readFileSync } from "fs";
import { join } from "path";
import { durationMs, holds } from "./health-records";

export const RULES_SCHEMA = 1;
export const DRIFT_VERSION = 2;

export const RULE_KINDS = ["sanity", "security", "improvement"] as const;
export type RuleKind = (typeof RULE_KINDS)[number];
export const RULE_SEVERITIES = ["critical", "warning", "info"] as const;
export type RuleSeverity = (typeof RULE_SEVERITIES)[number];
/** ADR-041's condition types a rule may raise (never impact or performance). */
export const RULE_TYPES = ["operational", "drift", "capacity", "backup", "upkeep", "vulnerability", "threat"] as const;
export type RuleType = (typeof RULE_TYPES)[number];
export const CAUSE_KINDS = ["drift", "desired", "unmanaged", "missing", "changed", "time", "elsewhere", "upstream", "unknown"] as const;
export type CauseKind = (typeof CAUSE_KINDS)[number];
export const NOTIFY = ["at-once", "digest", "none"] as const;
export type Notify = (typeof NOTIFY)[number];

type Obj = Record<string, unknown>;

// ── the rule record (D3) ──────────────────────────────────────────────

export type Fix =
  | { operation: string; values?: Obj; label?: string }
  | { reconcile: true; label?: string }
  | { adopt: true; label?: string }
  | { module: string; field: string; value: unknown; label?: string }
  | { elsewhere: string; operation: string; label?: string }
  | { wizard: string; answers?: Obj; label?: string }
  | { decision: string };

export interface Param { default: unknown; about: string }
export interface Level { severity: RuleSeverity; when: Match }

export interface StackRule {
  id: string;
  kind: RuleKind;
  type: RuleType;
  on: string;
  title: string;
  says: string;
  why?: string;
  severity?: RuleSeverity;
  levels?: Level[];
  params?: Record<string, Param>;
  evaluate: "cmdb" | "manager";
  match?: Match;
  keyed?: boolean;
  evidence?: string[];
  causes?: CauseKind[];
  for?: string;
  judgesManagedElsewhere?: boolean;
  reopenOnChange?: boolean;
  dependants?: string[];
  missingOn?: string;
  upstreamOf?: string[];
  fix?: Fix[];
  notify?: Notify;
  enabled?: boolean;
  since?: string;
  replaces?: string[];
  builtin?: boolean;
}

export interface RulesFile { schema: number; rules: StackRule[] }

// ── the finding (D6) ──────────────────────────────────────────────────

export interface ObjectRef { class: string; name: string }

export interface Cause {
  kind: CauseKind;
  /** upstream: the finding that explains this one */
  rule?: string;
  object?: ObjectRef;
  /** the application's own record of who changed it, as it names the account */
  changedBy?: string;
}

export interface Finding {
  rule: string;
  object: ObjectRef;
  key?: string | null;
  severity: RuleSeverity;
  values?: Obj;
  actual?: string | null;
  desired?: string | null;
  cause?: Cause;
}

export interface NotDecided { rule: string; object?: ObjectRef; why: string }

/** `drift --json` and `check --json`, version 2 (D13). `drift` keeps the
 *  version 1 items, so an older console still reads it. */
export interface DriftDocument {
  component: string;
  version: 2;
  findings: Finding[];
  notDecided: NotDecided[];
  unreached: string[];
  drift: unknown[];
  [extra: string]: unknown;
}

// ── built-in rules (D7) ───────────────────────────────────────────────

/** The rules every manager has without declaring them. */
export function builtinRules(stack: string): StackRule[] {
  return [
    { id: `${stack}.drift`, kind: "sanity", type: "drift", on: "*", title: "differs from the desired state",
      says: "{value.change}", why: "What the manager would change to make the application hold its desired state.",
      severity: "warning", evaluate: "manager", keyed: true, causes: ["drift", "desired", "unmanaged", "missing", "unknown"],
      fix: [{ reconcile: true, label: "Put it back" }, { adopt: true, label: "Keep the change" }], builtin: true },
    { id: `${stack}.not-read`, kind: "sanity", type: "operational", on: "*", title: "could not be read",
      says: "{object.label} could not be read: {value.why}.", why: "A manager that cannot read an application cannot check it.",
      severity: "warning", evaluate: "manager", for: "24h", causes: ["unknown"], builtin: true },
    { id: `${stack}.report-failed`, kind: "sanity", type: "operational", on: "*", title: "its sweep failed",
      says: "The nightly check of {object.label} failed: {value.why}.", why: "A failed sweep leaves the Environment CMDB out of date.",
      severity: "warning", evaluate: "manager", causes: ["unknown"], builtin: true },
  ];
}

// ── drift --json version 2 ────────────────────────────────────────────

/** A plan action as a finding of `<stack>.drift`: the object it is about,
 *  a short phrase saying the change (the template is `{value.change}`), and
 *  the cause where the manager knows it (unmanaged, missing, desired). */
export interface DriftItem {
  object: ObjectRef;
  change: string;
  key?: string;
  actual?: string | null;
  desired?: string | null;
  cause?: CauseKind;
}

export function driftFinding(stack: string, it: DriftItem): Finding {
  return {
    rule: `${stack}.drift`,
    object: it.object,
    key: it.key ?? it.change,
    severity: "warning",
    values: { change: it.change },
    ...(it.actual !== undefined ? { actual: it.actual } : {}),
    ...(it.desired !== undefined ? { desired: it.desired } : {}),
    ...(it.cause ? { cause: { kind: it.cause } } : {}),
  };
}

export interface DriftDocumentInput {
  component: string;
  stack: string;
  /** the version 1 items, kept as they were */
  drift?: unknown[];
  /** each plan action, as a finding of the built-in drift rule */
  items?: DriftItem[];
  findings?: Finding[];
  notDecided?: NotDecided[];
  unreached?: string[];
  extra?: Obj;
}

export function driftDocument(i: DriftDocumentInput): DriftDocument {
  return {
    component: i.component,
    version: DRIFT_VERSION,
    findings: [...(i.findings ?? []), ...(i.items ?? []).map((x) => driftFinding(i.stack, x))],
    notDecided: i.notDecided ?? [],
    unreached: i.unreached ?? [],
    drift: i.drift ?? [],
    ...(i.extra ?? {}),
  };
}

/** Any manager's `drift --json` output as version 2: one with no `version` is
 *  version 1, whose items are findings of `<stack>.drift` with cause unknown,
 *  placed on the manager itself (its module). Null when it is not a document. */
export function readDriftOutput(raw: unknown, stack: string): DriftDocument | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  const d = raw as Obj;
  const component = typeof d.component === "string" ? d.component : `${stack}-manager`;
  const drift = Array.isArray(d.drift) ? d.drift : [];
  if (d.version === DRIFT_VERSION) {
    return { ...(d as DriftDocument), component, findings: Array.isArray(d.findings) ? (d.findings as Finding[]) : [], notDecided: Array.isArray(d.notDecided) ? (d.notDecided as NotDecided[]) : [], unreached: Array.isArray(d.unreached) ? (d.unreached as string[]) : [], drift };
  }
  if (d.version !== undefined) return null; // newer than this engine knows
  const findings = drift.map((x) => {
    const change = typeof x === "string" ? x : String((x as Obj)?.says ?? JSON.stringify(x));
    const f = driftFinding(stack, { object: { class: "module", name: component }, change, cause: "unknown" });
    if (x && typeof x === "object") {
      const o = x as Obj;
      if (o.actual !== undefined) f.actual = o.actual === null ? null : String(o.actual);
      if (o.desired !== undefined) f.desired = o.desired === null ? null : String(o.desired);
    }
    return f;
  });
  return { component, version: DRIFT_VERSION, findings, notDecided: [], unreached: [], drift };
}

// ── templates ─────────────────────────────────────────────────────────

const PLACEHOLDER = /\{([a-zA-Z0-9_.-]+)\}/g;

export function placeholders(t: string): string[] {
  return [...t.matchAll(PLACEHOLDER)].map((m) => m[1]);
}

/** The roots a placeholder may start with, and what follows each. */
export function placeholderProblem(p: string, rule: Pick<StackRule, "params">): string | null {
  const [root, ...rest] = p.split(".");
  switch (root) {
    case "object": return rest.length === 1 && ["label", "name"].includes(rest[0]) ? null : `{${p}}: object.label or object.name`;
    case "attr": return rest.length >= 1 ? null : `{${p}}: attr.<field>`;
    case "related": return rest.length === 2 && ["count", "names"].includes(rest[1]) ? null : `{${p}}: related.<relation>.count or .names`;
    case "params": return rest.length === 1 && rule.params && rest[0] in rule.params ? null : `{${p}}: no parameter ${rest[0] ?? ""}`;
    case "value": return rest.length >= 1 ? null : `{${p}}: value.<name>`;
    case "since": return rest.length === 0 ? null : `{${p}}: since takes nothing after it`;
    default: return `{${p}}: not a placeholder`;
  }
}

export interface RenderContext {
  object?: { label?: string; name?: string; attributes?: Obj };
  related?: Record<string, string[]>;
  params?: Obj;
  values?: Obj;
  since?: string;
}

const words = (v: unknown): string => {
  if (v === undefined || v === null) return "";
  if (Array.isArray(v)) return names(v.map(words));
  if (typeof v === "object") return JSON.stringify(v);
  return String(v);
};

/** Up to five, then "and 3 more"; the last two joined with "and". */
export function names(xs: string[]): string {
  const shown = xs.length > 5 ? xs.slice(0, 5) : xs;
  const more = xs.length - shown.length;
  if (more > 0) return `${shown.join(", ")} and ${more} more`;
  if (shown.length <= 1) return shown.join("");
  return `${shown.slice(0, -1).join(", ")} and ${shown[shown.length - 1]}`;
}

/** The sentence, rendered when it is read: placeholders and nothing else. */
export function render(t: string, c: RenderContext): string {
  return t.replace(PLACEHOLDER, (_, p: string) => {
    const [root, ...rest] = p.split(".");
    const tail = rest.join(".");
    switch (root) {
      case "object": return words(rest[0] === "label" ? c.object?.label ?? c.object?.name : c.object?.name);
      case "attr": return words(c.object?.attributes?.[tail]);
      case "related": {
        const xs = c.related?.[rest[0]] ?? [];
        return rest[1] === "count" ? String(xs.length) : names(xs);
      }
      case "params": return words(c.params?.[tail]);
      case "value": return words(c.values?.[tail]);
      case "since": return words(c.since);
      default: return `{${p}}`;
    }
  });
}

/** A rule's parameters: its defaults, under the Environment's settings. */
export function paramsOf(rule: StackRule, settings: Obj = {}): Obj {
  const out: Obj = {};
  for (const [k, p] of Object.entries(rule.params ?? {})) out[k] = k in settings ? settings[k] : p.default;
  return out;
}

/** A finding's sentence. */
export function sentence(rule: StackRule, f: Finding, ctx: Omit<RenderContext, "values" | "params"> = {}, settings: Obj = {}): string {
  return render(rule.says, { ...ctx, object: ctx.object ?? { name: f.object.name }, values: f.values ?? {}, params: paramsOf(rule, settings) });
}

// ── checks (D14) ──────────────────────────────────────────────────────

export interface RuleProblem { level: "error" | "warning"; rule: string; message: string }

/** What the checks may read from the installed models. */
export interface ModelView {
  classes?: Set<string>;
  relations?: Set<string>;
  operations?: Set<string>;
  wizards?: Set<string>;
}

const FIX_KEYS = ["operation", "reconcile", "adopt", "module", "elsewhere", "wizard", "decision"];

/** The schema of a rules file, and what it names against the models. */
export function checkRules(file: unknown, stack: string, model: ModelView = {}): RuleProblem[] {
  const out: RuleProblem[] = [];
  const err = (rule: string, message: string) => out.push({ level: "error", rule, message });
  if (!file || typeof file !== "object" || Array.isArray(file)) return [{ level: "error", rule: "-", message: "not a rules file: an object with schema and rules" }];
  const f = file as Obj;
  if (f.schema !== RULES_SCHEMA) return [{ level: "error", rule: "-", message: `schema ${String(f.schema)}: this engine reads schema ${RULES_SCHEMA}` }];
  if (!Array.isArray(f.rules)) return [{ level: "error", rule: "-", message: "rules: a list" }];
  const seen = new Set<string>();
  for (const [i, x] of (f.rules as Obj[]).entries()) {
    const r = x as unknown as StackRule;
    const id = typeof r?.id === "string" ? r.id : `rules[${i}]`;
    if (typeof r?.id !== "string" || !r.id.startsWith(`${stack}.`) || r.id.length <= stack.length + 1) err(id, `id: <${stack}>.<name>`);
    if (seen.has(id)) err(id, "id used twice");
    seen.add(id);
    if (builtinRules(stack).some((b) => b.id === id)) err(id, "the built-in rules are not declared");
    if (!RULE_KINDS.includes(r.kind)) err(id, `kind: ${RULE_KINDS.join(", ")}`);
    if (!RULE_TYPES.includes(r.type)) err(id, `type: ${RULE_TYPES.join(", ")}`);
    if (typeof r.on !== "string" || !r.on) err(id, "on: the class a finding is about");
    else if (model.classes && !model.classes.has(r.on)) err(id, `on: no class ${r.on} in the installed models`);
    for (const k of ["title", "says"] as const) if (typeof r[k] !== "string" || !r[k]) err(id, `${k}: words`);
    if (r.severity === undefined && !r.levels) err(id, "severity or levels");
    if (r.severity !== undefined && !RULE_SEVERITIES.includes(r.severity)) err(id, `severity: ${RULE_SEVERITIES.join(", ")}`);
    for (const l of r.levels ?? []) if (!RULE_SEVERITIES.includes(l?.severity)) err(id, `levels: severity ${RULE_SEVERITIES.join(", ")}`);
    if (r.evaluate !== "cmdb" && r.evaluate !== "manager") err(id, "evaluate: cmdb or manager");
    if (r.evaluate === "cmdb" && !r.match) err(id, "a cmdb rule needs match");
    if (r.evaluate === "cmdb" && r.match) for (const m of checkMatch(r.match, model)) err(id, `match: ${m}`);
    for (const c of r.causes ?? []) if (!CAUSE_KINDS.includes(c)) err(id, `causes: ${c} is not one of ${CAUSE_KINDS.join(", ")}`);
    if (r.notify !== undefined && !NOTIFY.includes(r.notify)) err(id, `notify: ${NOTIFY.join(", ")}`);
    if (r.for !== undefined && Number.isNaN(durationMs(r.for))) err(id, `for: ${r.for} is not a period (24h, 7d)`);
    for (const t of [r.title, r.says, r.why ?? ""]) {
      if (typeof t !== "string") continue;
      for (const p of placeholders(t)) {
        const m = placeholderProblem(p, r);
        if (m) err(id, m);
        else if (p.startsWith("related.") && r.evaluate === "cmdb" && model.relations && !model.relations.has(p.split(".")[1])) err(id, `{${p}}: no relation ${p.split(".")[1]}`);
      }
    }
    if (/\bADR-\d+|#\d{2,}\b/.test(`${r.title} ${r.says}`)) err(id, "what a person reads names no ADR or issue");
    for (const fx of r.fix ?? []) {
      // {elsewhere, operation} is one fix: another Stack's operation.
      const keys = Object.keys(fx ?? {}).filter((k) => FIX_KEYS.includes(k) && !(k === "operation" && "elsewhere" in (fx as Obj)));
      if (keys.length !== 1) { err(id, `fix: one of ${FIX_KEYS.join(", ")}`); continue; }
      const o = fx as Obj;
      if (typeof o.operation === "string" && !("elsewhere" in o) && model.operations && !model.operations.has(o.operation)) err(id, `fix: no operation ${o.operation} in the manager's model`);
      if (typeof o.wizard === "string" && model.wizards && !model.wizards.has(o.wizard)) err(id, `fix: no wizard ${o.wizard} in the manager's model`);
    }
    for (const e of r.evidence ?? []) if (typeof e !== "string" || !/^(attr|related|value)\.[A-Za-z0-9_.-]+$/.test(e)) err(id, `evidence ${String(e)}: attr.<field>, related.<relation> or value.<name>`);
  }
  return out;
}

/** A finding a manager reports, against its rules (D14 at run time): an
 *  undeclared rule or severity is dropped and named as the manager's problem. */
export function checkFinding(f: Finding, rules: StackRule[]): string | null {
  const r = rules.find((x) => x.id === f?.rule);
  if (!r) return `${String(f?.rule)}: not a rule of this manager`;
  if (r.evaluate !== "manager") return `${r.id}: decided from the CMDB, not reported`;
  if (!f.object || typeof f.object.class !== "string" || typeof f.object.name !== "string") return `${r.id}: a finding names its object`;
  const allowed = new Set<RuleSeverity>([...(r.severity ? [r.severity] : []), ...(r.levels ?? []).map((l) => l.severity)]);
  if (!allowed.has(f.severity)) return `${r.id}: severity ${f.severity} is not one the rule declares`;
  if (r.keyed && (f.key === undefined || f.key === null)) return `${r.id}: a keyed rule's finding carries a key`;
  return null;
}

/** A manager's rules file, as its descriptor names it, with the built-in
 *  rules. A missing file is the built-in rules alone; a file of a newer
 *  schema is left out and named. */
export function loadRules(stackDir: string, stack: string): { rules: StackRule[]; problems: RuleProblem[] } {
  const builtin = builtinRules(stack);
  const descFile = join(stackDir, "descriptor.json");
  let name: string | undefined;
  try {
    name = (JSON.parse(readFileSync(descFile, "utf8")) as { rules?: string }).rules;
  } catch {
    return { rules: builtin, problems: [] };
  }
  if (!name) return { rules: builtin, problems: [] };
  const file = join(stackDir, name);
  if (!existsSync(file)) return { rules: builtin, problems: [{ level: "error", rule: "-", message: `the descriptor names ${name}, which is not there` }] };
  let doc: unknown;
  try {
    doc = JSON.parse(readFileSync(file, "utf8"));
  } catch (e) {
    return { rules: builtin, problems: [{ level: "error", rule: "-", message: `${name}: ${(e as Error).message}` }] };
  }
  const problems = checkRules(doc, stack);
  if (problems.some((p) => p.rule === "-")) return { rules: builtin, problems };
  const bad = new Set(problems.filter((p) => p.level === "error").map((p) => p.rule));
  return { rules: [...builtin, ...((doc as RulesFile).rules.filter((r) => !bad.has(r.id)))], problems };
}

// ── the match language (D4) ───────────────────────────────────────────

export type Pred =
  | string | number | boolean | (string | number | boolean)[]
  | { exists: true } | { glob: string } | { over: string } | { gte?: number | string; lte?: number | string }
  | { within: string } | { past: true } | { empty: true } | { contains: unknown } | { param: string };

export interface ObjectMatch { attr?: Record<string, Pred>; name?: Pred; managedBy?: Pred; class?: string | string[] }
export interface RelatedMatch {
  relation: string | string[];
  walk?: "outbound" | "inbound";
  to?: ObjectMatch;
  edge?: { attr?: Record<string, Pred> };
  count?: { eq?: number; gte?: number; lte?: number };
  via?: Omit<RelatedMatch, "count" | "via">;
}
export interface Match { object?: ObjectMatch; related?: RelatedMatch[]; not?: Match; any?: Match[]; all?: Match[] }

function checkMatch(m: Match, model: ModelView, at = ""): string[] {
  const out: string[] = [];
  const known = ["object", "related", "not", "any", "all"];
  for (const k of Object.keys(m ?? {})) if (!known.includes(k)) out.push(`${at}${k}: not part of a match`);
  for (const r of m?.related ?? []) {
    for (const t of [r.relation, r.via?.relation].flat()) if (typeof t === "string" && model.relations && !model.relations.has(t)) out.push(`${at}related: no relation ${t}`);
    if (r.walk && r.walk !== "inbound" && r.walk !== "outbound") out.push(`${at}related: walk inbound or outbound`);
  }
  if (m?.not) out.push(...checkMatch(m.not, model, `${at}not.`));
  for (const x of m?.any ?? []) out.push(...checkMatch(x, model, `${at}any.`));
  for (const x of m?.all ?? []) out.push(...checkMatch(x, model, `${at}all.`));
  return out;
}

/** The Environment CMDB as a rule reads it: objects and relations as last reported. */
export interface CmdbObjectView { id: string; class: string; name: string; label?: string; managedBy?: string; attributes: Obj }
export interface CmdbRelationView { type: string; from: string; to: string; attributes?: Obj }

export class CmdbView {
  private readonly byId = new Map<string, CmdbObjectView>();
  private readonly out = new Map<string, CmdbRelationView[]>();
  private readonly in = new Map<string, CmdbRelationView[]>();
  constructor(readonly objects: CmdbObjectView[], readonly relations: CmdbRelationView[]) {
    for (const o of objects) this.byId.set(o.id, o);
    for (const r of relations) {
      (this.out.get(r.from) ?? this.out.set(r.from, []).get(r.from)!).push(r);
      (this.in.get(r.to) ?? this.in.set(r.to, []).get(r.to)!).push(r);
    }
  }
  get(id: string): CmdbObjectView | undefined { return this.byId.get(id); }
  ofClass(cls: string): CmdbObjectView[] { return this.objects.filter((o) => o.class === cls); }
  step(id: string, types: string[], walk: "outbound" | "inbound"): { rel: CmdbRelationView; other: CmdbObjectView }[] {
    const rows = (walk === "outbound" ? this.out : this.in).get(id) ?? [];
    return rows.filter((r) => types.includes(r.type)).map((r) => ({ rel: r, other: this.byId.get(walk === "outbound" ? r.to : r.from)! })).filter((x) => x.other);
  }
}

const isObj = (p: unknown): p is Obj => typeof p === "object" && p !== null && !Array.isArray(p);
const dateMs = (v: unknown): number => (typeof v === "string" || typeof v === "number" ? new Date(v).getTime() : NaN);

/** Does a value hold a predicate? `param` resolves to the rule's parameters. */
export function predHolds(p: Pred, v: unknown, params: Obj = {}, now = Date.now()): boolean {
  if (isObj(p)) {
    if ("param" in p) {
      const pv = params[String(p.param)];
      if (Array.isArray(pv)) return pv.some((x) => (typeof x === "string" && x.includes("*") ? holds({ glob: x }, v, {}) : x === v));
      return pv === v;
    }
    if ("within" in p) {
      const t = dateMs(v), d = durationMs(subst(String(p.within), params));
      return !Number.isNaN(t) && !Number.isNaN(d) && t >= now && t <= now + d;
    }
    if ("past" in p) { const t = dateMs(v); return !Number.isNaN(t) && t < now; }
    if ("empty" in p) return v === undefined || v === null || v === "" || (Array.isArray(v) && v.length === 0);
    if ("contains" in p) {
      const want = Array.isArray(p.contains) ? p.contains : [p.contains];
      return Array.isArray(v) && want.some((w) => v.includes(w));
    }
    if ("over" in p && typeof v === "string") {
      const t = dateMs(v), d = durationMs(subst(String(p.over), params));
      return !Number.isNaN(t) && !Number.isNaN(d) && now - t > d;
    }
    if ("gte" in p || "lte" in p) {
      const q = p as { gte?: number | string; lte?: number | string };
      const n = (x: number | string | undefined) => (typeof x === "string" ? Number(subst(x, params)) : x);
      return typeof v === "number" && (q.gte === undefined || v >= n(q.gte)!) && (q.lte === undefined || v <= n(q.lte)!);
    }
  }
  return holds(p as never, v, {});
}

const subst = (s: string, params: Obj): string => s.replace(/\{params\.([A-Za-z0-9_-]+)\}/g, (_, k: string) => String(params[k] ?? ""));

function objectHolds(o: CmdbObjectView, m: ObjectMatch | undefined, params: Obj, now: number): boolean {
  if (!m) return true;
  if (m.class !== undefined && ![m.class].flat().includes(o.class)) return false;
  if (m.name !== undefined && !predHolds(m.name, o.name, params, now)) return false;
  if (m.managedBy !== undefined && !predHolds(m.managedBy, o.managedBy ?? o.attributes.managedBy, params, now)) return false;
  for (const [k, p] of Object.entries(m.attr ?? {})) if (!predHolds(p, o.attributes[k], params, now)) return false;
  return true;
}

/** The objects a related clause reaches from one object. */
export function relatedOf(view: CmdbView, o: CmdbObjectView, r: RelatedMatch, params: Obj = {}, now = Date.now()): CmdbObjectView[] {
  const types = [r.relation].flat();
  let reached = view.step(o.id, types, r.walk ?? "outbound")
    .filter((x) => objectHolds(x.other, r.to, params, now))
    .filter((x) => Object.entries(r.edge?.attr ?? {}).every(([k, p]) => predHolds(p, x.rel.attributes?.[k], params, now)))
    .map((x) => x.other);
  if (r.via) {
    const v = r.via;
    reached = reached.flatMap((x) => relatedOf(view, x, { ...v, count: undefined } as RelatedMatch, params, now));
  }
  const seen = new Set<string>();
  return reached.filter((x) => (seen.has(x.id) ? false : (seen.add(x.id), true)));
}

export function matchHolds(view: CmdbView, o: CmdbObjectView, m: Match, params: Obj = {}, now = Date.now()): boolean {
  if (!objectHolds(o, m.object, params, now)) return false;
  for (const r of m.related ?? []) {
    const n = relatedOf(view, o, r, params, now).length;
    const c = r.count ?? { gte: 1 };
    if (c.eq !== undefined && n !== c.eq) return false;
    if (c.gte !== undefined && n < c.gte) return false;
    if (c.lte !== undefined && n > c.lte) return false;
  }
  if (m.not && matchHolds(view, o, m.not, params, now)) return false;
  if (m.any && !m.any.some((x) => matchHolds(view, o, x, params, now))) return false;
  if (m.all && !m.all.every((x) => matchHolds(view, o, x, params, now))) return false;
  return true;
}

/** A `cmdb` rule over the CMDB: one finding per object it matches. Objects
 *  another system owns are left alone unless the rule judges them. A rule
 *  with `levels` takes the most severe step that holds, and raises nothing
 *  where none does. */
export function evaluateCmdbRule(rule: StackRule, view: CmdbView, settings: Obj = {}, now = Date.now()): Finding[] {
  if (rule.evaluate !== "cmdb" || !rule.match || rule.enabled === false) return [];
  const params = paramsOf(rule, settings);
  const order: RuleSeverity[] = ["critical", "warning", "info"];
  const out: Finding[] = [];
  for (const o of view.ofClass(rule.on)) {
    if ((o.managedBy ?? o.attributes.managedBy) && !rule.judgesManagedElsewhere) continue;
    if (!matchHolds(view, o, rule.match, params, now)) continue;
    let sev = rule.severity;
    if (rule.levels) {
      const held = rule.levels.filter((l) => matchHolds(view, o, l.when, params, now)).map((l) => l.severity);
      sev = order.find((s) => held.includes(s));
      if (!sev) continue;
    }
    const values: Obj = {};
    for (const r of rule.match.related ?? []) for (const t of [r.relation].flat()) values[`related.${t}`] = relatedOf(view, o, r, params, now).map((x) => x.label ?? x.name);
    out.push({ rule: rule.id, object: { class: o.class, name: o.name }, key: null, severity: sev!, values });
  }
  return out;
}

/** Does any object of the class hold the match: the `done` of a wizard step
 *  (ADR-056), and a scenario's check. */
export function anyHolds(view: CmdbView, cls: string, m: Match, params: Obj = {}, now = Date.now()): boolean {
  return view.ofClass(cls).some((o) => matchHolds(view, o, m, params, now));
}
