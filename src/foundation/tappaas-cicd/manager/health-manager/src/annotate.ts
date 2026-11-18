// annotate.ts — CMDB changes as Grafana annotations (ADR-046 D4.2):
// `health-manager perf annotate`, run by perf-annotate.timer on the mothership.
//
// Every change that can move a CI's numbers (lib/ts perf-changes.ts, the same
// rule the console's charts use) on a CI that has a shipped dashboard becomes
// one organisation annotation in the logging VM's Grafana, at the change's
// time, tagged `tappaas`, `ci:<id>`, the verb's first word and `change:<id>`;
// the dashboards show the annotations tagged `ci:$ci`. The text says what
// changed, who changed it and from which source.
//
// Idempotent without a cursor of its own: Grafana is asked which (change, CI)
// pairs it already holds in the window, and only the others are written. A run
// that missed changes (Grafana down, the timer stopped) catches up from the
// history on the next; a Grafana that does not answer gets nothing, never
// duplicates. The mothership is the one writer that names other CIs (D4.1).
//
// Grafana is reached through the logging VM's nginx on the metrics query port
// (TLS), path /grafana/api/annotations, with a service account token of role
// Editor that the logging module makes (metrics_annotations_credential in
// lib/metrics-shipping.sh) and keeps in ~tappaas/.grafana-annotations-token.

import { existsSync, readFileSync } from "fs";
import { join } from "path";
import { CmdbChange, movesPerformance } from "../../../lib/ts/src/perf-changes";
import { cmdbQuery, cmdbRequest, objectPath } from "../../../lib/ts/src/cmdb";
import { spawnGuarded } from "../../../lib/ts/src/exec";

/** The classes with a shipped dashboard (logging/dashboards.nix). */
export const ANNOTATED_CLASSES = ["machine", "vm", "lxc", "storage-pool", "datastore", "proxy-route"];

export const DEFAULT_WINDOW_DAYS = 90; // the trends' horizon: older changes are on no chart

export interface CiRef {
  id: string;
  class: string;
  name: string;
}

export interface AttributePeriod {
  name: string;
  value: unknown;
  source?: string | null;
  change: number | null;
  from: string;
  to: string | null;
}

export interface RelationPeriod {
  type: string;
  direction: "in" | "out";
  other: { id: string; class: string; name: string };
  change: number | null;
  from: string;
  to: string | null;
}

export interface CiHistory {
  id: string;
  class: string;
  name: string;
  attributes: AttributePeriod[];
  relations: RelationPeriod[];
  changes: CmdbChange[];
}

export interface Annotation {
  key: string; // <change>/<ci>: what makes it the same annotation again
  time: number; // ms
  tags: string[];
  text: string;
}

export const keyOf = (change: number, ci: string): string => `${change}/${ci}`;

/** The pair an annotation stands for, from its tags; null for one we did not write. */
export function keyOfTags(tags: string[]): string | null {
  const change = tags.find((t) => /^change:\d+$/.test(t));
  const ci = tags.find((t) => t.startsWith("ci:"));
  return change && ci ? keyOf(Number(change.slice(7)), ci.slice(3)) : null;
}

/** The verb's tag: its first word ("update tappaas-cicd" → "update"). */
export function verbTag(verb: string): string {
  const w = verb.trim().split(/\s+/)[0] ?? "";
  return w.replace(/[^A-Za-z0-9_.:-]/g, "").slice(0, 40) || "change";
}

const MAX_VALUE = 40;
const MAX_ITEMS = 6;

function short(v: unknown): string {
  const s = v === null || v === undefined ? "none" : typeof v === "string" ? v : JSON.stringify(v);
  return s.length > MAX_VALUE ? `${s.slice(0, MAX_VALUE - 1)}…` : s;
}

const isObj = (v: unknown): v is Record<string, unknown> => typeof v === "object" && v !== null && !Array.isArray(v);

/** An object value as its keys that differ from the one before (all of them
 *  when it is new), "key=value", at most three. */
function objectChange(name: string, before: unknown, now: Record<string, unknown>): string {
  const old = isObj(before) ? before : {};
  const keys = Object.keys(now).filter((k) => JSON.stringify(now[k]) !== JSON.stringify(old[k]));
  const shown = keys.slice(0, 3).map((k) => `${k}=${short(now[k])}`);
  return `${name} ${shown.join(" ") || "unchanged"}${keys.length > 3 ? " …" : ""}`;
}

/** What the change did to the CI: its attributes' old → new values (the value
 *  before only when it ran up to this one), the ones it removed, and the
 *  relations it made ("runs-on tappaas2"). */
export function whatChanged(h: CiHistory, c: CmdbChange): string[] {
  const out: string[] = [];
  const at = Date.parse(c.time);
  const started = h.attributes.filter((a) => a.change === c.id);
  for (const a of started) {
    const before = h.attributes.find((p) => p.name === a.name && p !== a && p.to !== null && Date.parse(p.to) === Date.parse(a.from));
    if (isObj(a.value)) out.push(objectChange(a.name, before?.value, a.value));
    else out.push(before ? `${a.name} ${short(before.value)} → ${short(a.value)}` : `${a.name} ${short(a.value)}`);
  }
  const names = new Set(started.map((a) => a.name));
  for (const p of h.attributes) {
    if (p.to !== null && Date.parse(p.to) === at && !names.has(p.name)) {
      out.push(`${p.name} removed`);
      names.add(p.name);
    }
  }
  for (const r of h.relations.filter((x) => x.change === c.id)) {
    out.push(r.direction === "out" ? `${r.type} ${r.other.name}` : `${r.other.name} ${r.type} it`);
  }
  return out;
}

/** The annotation's text: what changed, who changed it and from which source. */
export function annotationText(h: CiHistory, c: CmdbChange): string {
  const who = [c.actor ? `by ${c.actor}` : null, c.source ? `via ${c.source}` : null].filter(Boolean).join(" ");
  const head = `${h.name}: ${c.verb}${who ? ` (${who})` : ""}`;
  const items = whatChanged(h, c);
  if (!items.length) return head;
  const shown = items.slice(0, MAX_ITEMS).join(", ");
  return `${head}: ${shown}${items.length > MAX_ITEMS ? ` and ${items.length - MAX_ITEMS} more` : ""}`;
}

/** The annotations a CI's history asks for, within [fromMs, toMs]. */
export function annotationsOfHistory(h: CiHistory, fromMs: number, toMs: number): Annotation[] {
  return h.changes
    .filter((c) => movesPerformance(c))
    .filter((c) => {
      const t = Date.parse(c.time);
      return t >= fromMs && t <= toMs;
    })
    .map((c) => ({
      key: keyOf(c.id, h.id),
      time: Date.parse(c.time),
      tags: ["tappaas", `ci:${h.id}`, verbTag(c.verb as string), `change:${c.id}`],
      text: annotationText(h, c),
    }));
}

/** What the run needs from outside: the CMDB and Grafana. */
export interface AnnotateDeps {
  cis(): CiRef[];
  history(id: string): CiHistory | null;
  /** The keys of the annotations Grafana holds in the window; null when it did not answer. */
  existing(fromMs: number, toMs: number): Set<string> | null;
  post(a: Annotation): boolean;
}

export interface AnnotateResult {
  cis: number;
  wanted: number;
  present: number;
  written: number;
  failed: number;
  unread: string[]; // CIs whose history could not be read
  grafana: "ok" | "unreachable";
}

export function runAnnotate(d: AnnotateDeps, o: { now: number; fromMs?: number; dryRun?: boolean }): AnnotateResult {
  const from = o.fromMs ?? o.now - DEFAULT_WINDOW_DAYS * 86400000;
  const cis = d.cis();
  const res: AnnotateResult = { cis: cis.length, wanted: 0, present: 0, written: 0, failed: 0, unread: [], grafana: "ok" };
  const have = d.existing(from, o.now);
  if (have === null) return { ...res, grafana: "unreachable" };
  const seen = new Set<string>();
  for (const ci of cis) {
    const h = d.history(ci.id);
    if (!h) {
      res.unread.push(ci.name);
      continue;
    }
    for (const a of annotationsOfHistory(h, from, o.now)) {
      if (seen.has(a.key)) continue;
      seen.add(a.key);
      res.wanted++;
      if (have.has(a.key)) {
        res.present++;
        continue;
      }
      if (o.dryRun) continue;
      if (d.post(a)) {
        res.written++;
        have.add(a.key);
      } else res.failed++;
    }
  }
  return res;
}

export function annotateLines(r: AnnotateResult, dryRun: boolean): string[] {
  if (r.grafana === "unreachable") return ["perf annotate: Grafana did not answer; nothing written (the next run catches up)"];
  const todo = r.wanted - r.present;
  const lines = [
    dryRun
      ? `perf annotate: ${r.wanted} change marker(s) on ${r.cis} CIs, ${r.present} already in Grafana, ${todo} to write (dry run)`
      : `perf annotate: ${r.wanted} change marker(s) on ${r.cis} CIs, ${r.present} already in Grafana, ${r.written} written${r.failed ? `, ${r.failed} refused` : ""}`,
  ];
  if (r.unread.length) lines.push(`perf annotate: no history read for ${r.unread.join(", ")}`);
  return lines;
}

// ── live: the CMDB and Grafana on the logging VM ───────────────────────

export interface GrafanaEndpoint {
  url: string; // up to and including /grafana
  tokenFile: string;
}

export function grafanaEndpoint(configDir: string, env: Record<string, string | undefined> = process.env): GrafanaEndpoint | null {
  const home = env.HOME ?? "/home/tappaas";
  const tokenFile = env.HEALTH_GRAFANA_TOKEN_FILE ?? join(home, ".grafana-annotations-token");
  if (!existsSync(join(configDir, "logging.json")) || !existsSync(tokenFile)) return null;
  return { url: (env.HEALTH_GRAFANA_URL ?? "https://logging.mgmt.internal:3121/grafana").replace(/\/+$/, ""), tokenFile };
}

type Run = (args: string[], input: string) => { rc: number; stdout: string };

function curlRun(args: string[], input: string): { rc: number; stdout: string } {
  const r = spawnGuarded("curl", args, { encoding: "utf8", input, timeout: 60_000, maxBuffer: 64 * 1024 * 1024 });
  return { rc: r.status ?? 1, stdout: String(r.stdout ?? "") };
}

/** Grafana's annotation API, the token on stdin (curl -K -), never in argv. */
export function grafanaAnnotations(ep: GrafanaEndpoint, run: Run = curlRun): Pick<AnnotateDeps, "existing" | "post"> {
  const auth = (): string | null => {
    try {
      const t = readFileSync(ep.tokenFile, "utf8").trim();
      return t ? `header = "Authorization: Bearer ${t.replace(/["\\]/g, "\\$&")}"\n` : null;
    } catch {
      return null;
    }
  };
  return {
    existing(fromMs, toMs) {
      const cfg = auth();
      if (!cfg) return null;
      const q = `tags=tappaas&type=annotation&from=${fromMs}&to=${toMs}&limit=100000`;
      const r = run(["-sf", "--max-time", "30", "-K", "-", `${ep.url}/api/annotations?${q}`], cfg);
      if (r.rc !== 0) return null;
      try {
        const rows = JSON.parse(r.stdout) as { tags?: string[] }[];
        if (!Array.isArray(rows)) return null;
        return new Set(rows.map((x) => keyOfTags(Array.isArray(x.tags) ? x.tags : [])).filter((k): k is string => k !== null));
      } catch {
        return null;
      }
    },
    post(a) {
      const cfg = auth();
      if (!cfg) return false;
      const body = JSON.stringify({ time: a.time, tags: a.tags, text: a.text });
      const r = run(["-sf", "--max-time", "30", "-K", "-", "-X", "POST", "-H", "Content-Type: application/json", "--data-binary", body, `${ep.url}/api/annotations`], cfg);
      return r.rc === 0;
    },
  };
}

/** The CIs with a dashboard, each once (a class query includes its subclasses). */
export function liveCis(): CiRef[] {
  const out = new Map<string, CiRef>();
  for (const cls of ANNOTATED_CLASSES) {
    for (const o of cmdbQuery({ class: cls, limit: 100000 })) {
      const id = String(o.id);
      if (!out.has(id)) out.set(id, { id, class: String(o.class), name: String(o.name) });
    }
  }
  return [...out.values()];
}

export function liveHistory(id: string): CiHistory | null {
  try {
    const h = cmdbRequest("GET", objectPath(id, "history", {})) as Partial<CiHistory> | null;
    if (!h || !Array.isArray(h.changes)) return null;
    return {
      id: String(h.id ?? id),
      class: String(h.class ?? ""),
      name: String(h.name ?? id),
      attributes: Array.isArray(h.attributes) ? h.attributes : [],
      relations: Array.isArray(h.relations) ? h.relations : [],
      changes: h.changes,
    };
  } catch {
    return null;
  }
}
