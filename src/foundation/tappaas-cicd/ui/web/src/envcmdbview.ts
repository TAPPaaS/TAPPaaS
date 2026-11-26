// envcmdbview.ts — the Environment Console's CMDB pages, their pure part
// (envcmdb.tsx draws them): the shapes the server answers, a class's route,
// and the words a row says. Tested in ui/test/unit/envconsole.test.ts.

export interface EnvClass {
  name: string;
  label: string | null;
  description: string | null;
  stack: string;
  owner: string | null;
  objects: number;
  placeholders: number;
}

export interface EnvCmdbOverview {
  stacks: { stack: string; classes: EnvClass[] }[];
  models: string[];
  problems: { component: string; error: string }[];
  objects: number;
  changes: number;
}

export interface EnvObjectRow {
  id: string;
  name: string;
  displayName: string | null;
  placeholder: boolean;
  created: string | null;
}

export interface EnvSweep {
  started: string | null;
  ended: string | null;
  failed: string[];
  managers: { component: string; time: string | null; report: { rc: number; output: string }; drift: { rc: number; items: unknown[] | null } }[];
}

// A class's page: /cmdb/<stack>/<class>, no dot in the path (a dot would read
// as a file's extension to the server, which then answers 404).
export function classPath(name: string): string {
  const i = name.indexOf(".");
  return i < 0 ? `/cmdb/${encodeURIComponent(name)}` : `/cmdb/${encodeURIComponent(name.slice(0, i))}/${encodeURIComponent(name.slice(i + 1))}`;
}

export function classOfPath(path: string): string | null {
  const m = /^\/cmdb\/([^/]+)(?:\/([^/]+))?\/?$/.exec(path);
  if (!m) return null;
  return m[2] ? `${decodeURIComponent(m[1])}.${decodeURIComponent(m[2])}` : decodeURIComponent(m[1]);
}

// "2 objects, 1 not reported yet": the words a row says about its class.
export function classCounts(c: Pick<EnvClass, "objects" | "placeholders">): string {
  const n = `${c.objects} object${c.objects === 1 ? "" : "s"}`;
  return c.placeholders ? `${n}, ${c.placeholders} not reported yet` : n;
}

// Who a class is from: its manager, or the Stack whose manager is not here.
export function classOwner(c: Pick<EnvClass, "owner" | "stack">): string {
  return c.owner ? `from ${c.owner}` : `the ${c.stack} stack's: its manager is not installed in this environment`;
}

// A manager's last sweep, in a line.
export function sweepLine(m: EnvSweep["managers"][number]): string {
  const rep = m.report.rc === 0 ? (m.report.output.split("\n").filter(Boolean).pop() ?? "reported") : `report failed: ${m.report.output.split("\n").filter(Boolean).pop() ?? `exit ${m.report.rc}`}`;
  const d = m.drift.rc !== 0 ? "drift could not be read" : m.drift.items === null ? "no drift reported" : m.drift.items.length === 0 ? "no drift" : `${m.drift.items.length} difference${m.drift.items.length === 1 ? "" : "s"} from what is desired`;
  return `${rep} · ${d}`;
}
