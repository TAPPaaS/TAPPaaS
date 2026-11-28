// envhealthmodel.ts — the Environment Console's Health page (design: the
// Environment Console by relations, §10): every module of the Environment at a
// glance. The document GET /api/v1/health answers (envsite.ts builds it) and the
// page's pure parts: how bad each module is, what is open on it, the order the
// page lists them in, and the sentence at the top. No React here, so the unit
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

/** How a module stands, the worst of: its health, stopped, and what is open on
 *  it that someone has not acknowledged. */
export type Standing = "failing" | "stopped" | "warning" | "acknowledged" | "fine" | "unknown";

export function standingOf(m: EnvHealthModule): Standing {
  const open = openItems(m);
  const counting = open.filter((o) => o.kind === "finding" || !silenced(o.issue));
  const health = levelOfStatus(m.health);
  if (health === "fail" || counting.some((o) => o.level === "fail")) return "failing";
  if (m.running === "stopped") return "stopped";
  if (health === "warn" || counting.some((o) => o.level === "warn")) return "warning";
  if (open.length > 0) return "acknowledged";
  return health === "unknown" ? "unknown" : "fine";
}

const STANDING_RANK: Record<Standing, number> = { failing: 0, stopped: 1, warning: 2, acknowledged: 3, unknown: 4, fine: 5 };

export const needsLook = (s: Standing): boolean => s === "failing" || s === "stopped" || s === "warning";

/** The page's two lists: the modules with something open, worst first (then
 *  the one with more open, then by name); then those with nothing open, by
 *  name. A module whose health is unknown and has nothing open is in the
 *  second list. */
export function healthLists(modules: EnvHealthModule[]): { open: EnvHealthModule[]; quiet: EnvHealthModule[] } {
  const rows = modules.map((m) => ({ m, s: standingOf(m), n: openItems(m).length }));
  const open = rows
    .filter((r) => r.s !== "fine" && r.s !== "unknown")
    .sort((a, b) => STANDING_RANK[a.s] - STANDING_RANK[b.s] || b.n - a.n || a.m.name.localeCompare(b.m.name))
    .map((r) => r.m);
  const quiet = rows
    .filter((r) => r.s === "fine" || r.s === "unknown")
    .sort((a, b) => a.m.name.localeCompare(b.m.name))
    .map((r) => r.m);
  return { open, quiet };
}

const count = (n: number, one: string, many: string): string => `${n} ${n === 1 ? one : many}`;

/** The sentence at the top, in words: "2 of 21 modules need a look: 1
 *  failing, 1 with a warning". What only has acknowledged conditions does not
 *  need a look, and is said after. */
export function healthSentence(modules: EnvHealthModule[]): string {
  const total = modules.length;
  if (total === 0) return "This environment has no modules yet.";
  const by: Record<Standing, number> = { failing: 0, stopped: 0, warning: 0, acknowledged: 0, unknown: 0, fine: 0 };
  for (const m of modules) by[standingOf(m)]++;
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
  return `${head}${tail.length ? `; ${tail.join("; ")}` : ""}.`;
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

export function healthWords(m: EnvHealthModule): string {
  const s = standingOf(m);
  if (s === "failing" || s === "warning") return s;
  if (s === "acknowledged") return "healthy, what is open is acknowledged";
  const h = levelOfStatus(m.health);
  return h === "pass" ? "healthy" : h === "warn" ? "warning" : h === "fail" ? "failing" : "health not known";
}
