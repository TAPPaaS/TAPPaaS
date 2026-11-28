// envhealthmodel.ts — the Environment Console's Health page (design: the
// Environment Console by relations, §10): every module of the Environment at a
// glance. The document GET /api/v1/health answers (envsite.ts builds it) and the
// page's pure parts: how bad each module is, what is open on it, its sections
// (what is open, known vulnerabilities, nothing open), the filter by kind and
// its address, and the sentence at the top. No React here, so the unit
// suite tests it.

export type HealthLevel = "fail" | "warn" | "pass" | "unknown";

// One condition on one of the module's objects, as the foundation peer tells it
// (peer.ts EnvConditionIssue): what it is about, never the site's object id.
export interface EnvHealthIssue {
  label: string;
  type: string;
  status: string;
  message: string | null;
  reason: string | null;
  since: string | null;
  acknowledged: boolean;
  maintenance: boolean;
}

export interface EnvHealthCondition {
  status: string;
  acknowledged: boolean;
  maintenance: boolean;
  flapping: boolean;
  objects: number;
  issues: EnvHealthIssue[];
}

export interface EnvHealthModule {
  name: string;
  kind: string | null;
  running: string; // running | stopped | none, or what the record says
  health: string; // fail | warn | pass | unknown
  backup: string;
  condition: EnvHealthCondition | null; // null: the site has no conditions for it (its checks' findings stand)
  findings: { gate: string; status: string; text: string }[];
  recordedAt: string | null; // only when read from the Environment's own records: when it was last reported
}

export interface EnvHealthDoc {
  source: "site" | "recorded"; // the site, live; or the Environment CMDB, as last recorded
  at: string | null; // when the site was read (source site)
  siteError: string | null; // why the site could not be asked, in words; with source site, why the last refresh failed
  modules: EnvHealthModule[];
}

// One line under a module: a condition, or a check's finding where the site
// has no conditions for it.
export type OpenItem =
  | { kind: "condition"; level: HealthLevel; issue: EnvHealthIssue }
  | { kind: "finding"; level: HealthLevel; finding: { gate: string; status: string; text: string } };

const RANK: Record<HealthLevel, number> = { fail: 0, warn: 1, pass: 2, unknown: 3 };

export function levelOfStatus(s: string | null | undefined): HealthLevel {
  switch (s) {
    case "fail":
    case "failed":
    case "critical":
    case "error":
    case "down":
      return "fail";
    case "warn":
    case "warning":
      return "warn";
    case "pass":
    case "ok":
      return "pass";
    default:
      return "unknown";
  }
}

const silenced = (i: EnvHealthIssue): boolean => i.acknowledged || i.maintenance;

// The kinds a condition is of, in the order the site's Health view filters
// them (healthwords.ts CONDITION_TYPES). A vulnerability score is the site
// operator's to triage: it has a section of its own and is counted apart.
export const VULNERABILITY = "vulnerability";

/** What is open on a module: its conditions that are not ok (the counting
 *  ones first, worst first; acknowledged and maintenance after), or, where the
 *  site has no conditions for it, the checks' findings that do not pass (the
 *  CVE scan's are the Security view's, as in the module's health badge). */
export function openItems(m: EnvHealthModule): OpenItem[] {
  if (m.condition) {
    return m.condition.issues
      .filter((i) => levelOfStatus(i.status) !== "pass")
      .map((issue) => ({ kind: "condition" as const, level: levelOfStatus(issue.status), issue }))
      .sort((a, b) => Number(silenced(a.issue)) - Number(silenced(b.issue)) || RANK[a.level] - RANK[b.level]);
  }
  return m.findings
    .filter((f) => f.gate !== "cve-status" && (levelOfStatus(f.status) === "fail" || levelOfStatus(f.status) === "warn"))
    .map((finding) => ({ kind: "finding" as const, level: levelOfStatus(finding.status), finding }))
    .sort((a, b) => RANK[a.level] - RANK[b.level]);
}

const isVulnerability = (o: OpenItem): boolean => o.kind === "condition" && o.issue.type === VULNERABILITY;
const counts = (o: OpenItem): boolean => o.kind === "finding" || !silenced(o.issue);

/** What is open on a module that is not a vulnerability score: what its
 *  administrator can act on. */
export const generalItems = (m: EnvHealthModule): OpenItem[] => openItems(m).filter((o) => !isVulnerability(o));
/** Its open vulnerability scores. */
export const vulnerabilityItems = (m: EnvHealthModule): OpenItem[] => openItems(m).filter(isVulnerability);
/** Its open conditions of one kind. */
export const itemsOfKind = (m: EnvHealthModule, kind: string): OpenItem[] => openItems(m).filter((o) => o.kind === "condition" && o.issue.type === kind);

/** How a module stands, the worst of: what is open on it that someone has not
 *  acknowledged, stopped, and, where the site has no conditions for it (or
 *  only its record is read), its health. With conditions its health is not
 *  used: the site's badge counts the vulnerability scores too. */
export type Standing = "failing" | "stopped" | "warning" | "acknowledged" | "fine" | "unknown";

export function standingFrom(items: OpenItem[], m: Pick<EnvHealthModule, "condition" | "health" | "running"> | null): Standing {
  const counting = items.filter(counts);
  const health = m && m.condition === null ? levelOfStatus(m.health) : null;
  if (health === "fail" || counting.some((o) => o.level === "fail")) return "failing";
  if (m?.running === "stopped") return "stopped";
  if (health === "warn" || counting.some((o) => o.level === "warn")) return "warning";
  if (items.length > 0) return "acknowledged";
  return health === "unknown" ? "unknown" : "fine";
}

/** How a module stands apart from its vulnerability scores (What is open). */
export const standingOf = (m: EnvHealthModule): Standing => standingFrom(generalItems(m), m);

const STANDING_RANK: Record<Standing, number> = { failing: 0, stopped: 1, warning: 2, acknowledged: 3, unknown: 4, fine: 5 };

export const needsLook = (s: Standing): boolean => s === "failing" || s === "stopped" || s === "warning";

// A module in a section, with the lines it shows there and how it stands by them.
export interface HealthRow {
  m: EnvHealthModule;
  items: OpenItem[];
  standing: Standing;
  vulnerabilities: number; // under What is open: its open vulnerability scores, said in one short line
}

export interface HealthSections {
  open: HealthRow[]; // What is open: what is not a vulnerability score, worst first
  vulnerable: HealthRow[]; // Known vulnerabilities: critical first
  quiet: EnvHealthModule[]; // Nothing open, by name
}

const worstFirst = (a: HealthRow, b: HealthRow): number =>
  STANDING_RANK[a.standing] - STANDING_RANK[b.standing] || b.items.filter(counts).length - a.items.filter(counts).length || a.m.name.localeCompare(b.m.name);

/** The page's sections. Every kind: What is open (each module with an open
 *  condition that is not a vulnerability score, or stopped, or failing or
 *  warning by its health where the site has no conditions for it); Known
 *  vulnerabilities (each module with an open vulnerability score, one with
 *  both is in each); Nothing open (the rest, a health not known among them).
 *  One kind: only the modules with a condition of that kind open, and only
 *  those conditions, in its section. */
export function healthSections(modules: EnvHealthModule[], kind = ""): HealthSections {
  if (kind) {
    const rows = modules
      .map((m) => {
        const items = itemsOfKind(m, kind);
        return { m, items, standing: standingFrom(items, null), vulnerabilities: 0 };
      })
      .filter((r) => r.items.length > 0)
      .sort(worstFirst);
    return kind === VULNERABILITY ? { open: [], vulnerable: rows, quiet: [] } : { open: rows, vulnerable: [], quiet: [] };
  }
  const open: HealthRow[] = [];
  const vulnerable: HealthRow[] = [];
  const quiet: EnvHealthModule[] = [];
  for (const m of modules) {
    const items = generalItems(m);
    const standing = standingFrom(items, m);
    const vuln = vulnerabilityItems(m);
    if (standing !== "fine" && standing !== "unknown") open.push({ m, items, standing, vulnerabilities: vuln.filter(counts).length });
    if (vuln.length) vulnerable.push({ m, items: vuln, standing: standingFrom(vuln, null), vulnerabilities: 0 });
    if ((standing === "fine" || standing === "unknown") && !vuln.length) quiet.push(m);
  }
  return { open: open.sort(worstFirst), vulnerable: vulnerable.sort(worstFirst), quiet: quiet.sort((a, b) => a.name.localeCompare(b.name)) };
}

/** The kinds the filter offers: each kind open on some module (acknowledged
 *  conditions too: picking it shows them), in the site's order, a kind it
 *  does not know after, with how many modules it is open on. */
export function kindsOpen(modules: EnvHealthModule[], order: string[]): { kind: string; modules: number }[] {
  const by = new Map<string, number>();
  for (const m of modules) {
    const kinds = new Set(openItems(m).flatMap((o) => (o.kind === "condition" && o.issue.type ? [o.issue.type] : [])));
    for (const k of kinds) by.set(k, (by.get(k) ?? 0) + 1);
  }
  const rank = (k: string): number => (order.includes(k) ? order.indexOf(k) : order.length);
  return [...by].sort(([a], [b]) => rank(a) - rank(b) || a.localeCompare(b)).map(([kind, n]) => ({ kind, modules: n }));
}

/** The filter's words for a kind: "upkeep, on 2 modules". */
export const kindLabel = (k: { kind: string; modules: number }): string => `${k.kind}, on ${k.modules} module${k.modules === 1 ? "" : "s"}`;

/** The kind an address picks (/health?kind=upkeep): "" is every kind. */
export function kindOf(search: string): string {
  for (const part of search.replace(/^\?/, "").split("&")) {
    const [k, v = ""] = part.split("=");
    if (k === "kind") {
      try {
        return decodeURIComponent(v.replace(/\+/g, " "));
      } catch {
        return v;
      }
    }
  }
  return "";
}

/** The Health page's address for a kind. */
export const kindPath = (kind: string): string => (kind ? `/health?kind=${encodeURIComponent(kind)}` : "/health");

const count = (n: number, one: string, many: string): string => `${n} ${n === 1 ? one : many}`;

/** The sentence at the top, in words, of every kind whatever the filter:
 *  "2 of 21 modules need a look: 2 with a warning. 17 have known
 *  vulnerabilities, 4 of them critical." What needs a look leaves out the
 *  vulnerability scores, which are said apart; acknowledged conditions count
 *  in neither, and a module whose only open conditions are acknowledged is
 *  said after. */
export function healthSentence(modules: EnvHealthModule[]): string {
  const total = modules.length;
  if (total === 0) return "This environment has no modules yet.";
  const by: Record<Standing, number> = { failing: 0, stopped: 0, warning: 0, acknowledged: 0, unknown: 0, fine: 0 };
  let vulnerable = 0;
  let critical = 0;
  for (const m of modules) {
    by[standingOf(m)]++;
    const v = vulnerabilityItems(m).filter(counts);
    if (v.length) vulnerable++;
    if (v.some((o) => o.level === "fail")) critical++;
  }
  const look = by.failing + by.stopped + by.warning;
  const parts = [
    by.failing ? `${by.failing} failing` : "",
    by.stopped ? `${by.stopped} stopped` : "",
    by.warning ? `${by.warning} with a warning` : "",
  ].filter(Boolean);
  const head =
    look === 0
      ? total === 1
        ? "The environment's one module needs no look"
        : `None of the ${total} modules needs a look`
      : `${look} of ${count(total, "module", "modules")} ${look === 1 ? "needs" : "need"} a look: ${parts.join(", ")}`;
  const tail = [
    by.acknowledged ? `what is open on ${count(by.acknowledged, "other module", "others")} is acknowledged` : "",
    by.unknown ? `the health of ${count(by.unknown, "module", "modules")} is not known` : "",
  ].filter(Boolean);
  const vuln = vulnerable === 0 ? "" : ` ${vulnerable} ${vulnerable === 1 ? "has" : "have"} known vulnerabilities${critical === 0 ? "" : vulnerable === 1 ? ", critical" : critical === vulnerable ? ", all critical" : `, ${critical} of them critical`}.`;
  return `${head}${tail.length ? `; ${tail.join("; ")}` : ""}.${vuln}`;
}

/** The words for a module's run state, health and backup, as the page shows
 *  them beside its name. */
export function runWords(running: string): string {
  return running === "none" ? "not a machine" : running === "-" || !running ? "state not known" : running;
}

export function backupWords(backup: string): string {
  switch (backup) {
    case "covered":
    case "ok":
      return "backed up";
    case "disabled":
      return "backup off";
    case "not-in-job":
      return "in no backup job";
    case "not-opted":
      return "not backed up by choice";
    case "missing":
      return "no backup";
    case "unknown":
    case "":
      return "backup not known";
    default:
      return `backup ${backup}`;
  }
}

/** A module's health in words, by the lines its row shows (under What is
 *  open: the worst of what is not a vulnerability score), and, with `m`, its
 *  health where the site has no conditions for it. Stopped is said apart. */
export function healthWords(items: OpenItem[], m: Pick<EnvHealthModule, "condition" | "health"> | null): string {
  const s = standingFrom(items, m ? { condition: m.condition, health: m.health, running: "running" } : null);
  return s === "failing" || s === "warning" ? s : s === "acknowledged" ? "healthy, what is open is acknowledged" : s === "fine" ? "healthy" : "health not known";
}
