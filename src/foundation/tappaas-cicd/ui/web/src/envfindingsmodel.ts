// envfindingsmodel.ts — the Stack rules' findings as the Health page shows them
// (ADR-055 D12): GET /api/v1/cmdb/findings answers them worst first, rendered
// by the server; this groups them per Stack manager and counts them in words.

export interface FindingView {
  object: { id: string; class: string; name: string; label: string };
  rule: string;
  title: string;
  kind: "sanity" | "security" | "improvement";
  type: string;
  severity: "critical" | "warning" | "info";
  state: "open" | "unknown";
  owner: string;
  key: string | null;
  says: string;
  since: string;
  notCheckedSince: string | null;
  cause: { kind: string; line: string | null };
  fixes: ({ label?: string; operation?: string; decision?: string; reconcile?: true; adopt?: true; module?: string; wizard?: string; elsewhere?: string } & Record<string, unknown>)[];
}

/** How a Stack's model says an object is kept in a module: hosted-by (a
 *  repository, by the module that serves it); part-of, by a model that says
 *  it that way still. */
export const KEPT_IN = ["hosted-by", "part-of"];

/** The findings on a module and on what is kept in it (its Drift tab). */
export function findingsOfModule(fs: FindingView[], relations: { type: string; from: string; to: string }[], moduleId: string): FindingView[] {
  const ids = new Set([moduleId, ...relations.filter((r) => KEPT_IN.includes(r.type) && r.to === moduleId).map((r) => r.from)]);
  return fs.filter((f) => ids.has(f.object.id));
}

export interface StackGroup {
  owner: string;
  open: FindingView[]; // critical and warning, worst first
  suggestions: FindingView[]; // info
}

export function stackGroups(fs: FindingView[]): StackGroup[] {
  const by = new Map<string, StackGroup>();
  for (const f of fs) {
    const g = by.get(f.owner) ?? by.set(f.owner, { owner: f.owner, open: [], suggestions: [] }).get(f.owner)!;
    (f.severity === "info" ? g.suggestions : g.open).push(f);
  }
  const worst = (g: StackGroup): number => Math.max(0, ...g.open.map((f) => (f.severity === "critical" ? 2 : 1)));
  return [...by.values()].sort((a, b) => worst(b) - worst(a) || a.owner.localeCompare(b.owner));
}

const n = (k: number, one: string, many: string): string => `${k} ${k === 1 ? one : many}`;

/** "2 findings need a look: 1 security finding critical, 1 warning. 4 suggestions." */
export function findingsSentence(fs: FindingView[]): string {
  const open = fs.filter((f) => f.severity !== "info");
  const crit = open.filter((f) => f.severity === "critical");
  const sec = crit.filter((f) => f.kind === "security").length;
  const sug = fs.length - open.length;
  if (!fs.length) return "The Stacks' rules find nothing.";
  const parts: string[] = [];
  if (crit.length) parts.push(sec ? `${n(sec, "security finding", "security findings")} critical${crit.length > sec ? `, ${crit.length - sec} other critical` : ""}` : `${crit.length} critical`);
  if (open.length > crit.length) parts.push(n(open.length - crit.length, "warning", "warnings"));
  const head = open.length ? `${n(open.length, "finding needs", "findings need")} a look: ${parts.join(", ")}.` : "No finding needs a look.";
  return sug ? `${head} ${n(sug, "suggestion", "suggestions")}.` : head;
}

/** What a fix says, as a line under the finding. */
export function fixWords(fx: FindingView["fixes"][number]): string {
  if (typeof fx.decision === "string") return `Or accept it: ${fx.decision}`;
  if (fx.reconcile) return fx.label ?? "Put it back";
  if (fx.adopt) return fx.label ?? "Keep the change";
  if (typeof fx.module === "string") return fx.label ?? `Ask the site's administrator to change ${String(fx.field ?? "a setting")} of ${fx.module}`;
  if (typeof fx.wizard === "string") return fx.label ?? "Open its guide";
  return fx.label ?? String(fx.operation ?? "");
}
