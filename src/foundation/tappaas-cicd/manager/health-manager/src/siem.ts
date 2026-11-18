// siem.ts — security findings that are events (ADR-050 D12).
//
// An alert whose rule says `security` (ADR-039, labels type=security and
// level=info|warning|critical; the rules keep that word, the condition it
// raises is a threat) is a hit, not a state: a brute force ends, a
// file changed once. The alert receiver folds every such hit into one entry
// per rule and CI (first, last, count) in its state file; this source turns
// each entry into a `threat` finding that *holds* its condition:
//
//   info      no condition (the line stays in Loki)
//   warning   held for 24 h from the last hit, then over
//   critical  held until acknowledged: an ack of the CI's threat condition
//             made after the last hit ends it; a new hit opens it again
//
// A classify record may re-rate a finding and set its `hold` ("12h", "7d",
// "until-ack"); without one the hold is the default for its status. The hold is
// decided here, by the source, because a record never makes a failure ok.

import { existsSync, readFileSync } from "fs";
import { CmdbItem, HeldFinding, SiteIndex } from "./assess-model";
import { Finding } from "./assess-sources";
import { CheckSubject } from "./types";
import { durationMs } from "../../../lib/ts/src/health-records";
import { ConditionStatus } from "../../../lib/ts/src/health-rules";

export const SIEM_STATE = process.env.TAPPAAS_SIEM_STATE ?? "/var/lib/tappaas/siem-findings.json";
export const SIEM_OWNER = "siem";
export const DEFAULT_HOLD: Record<"warning" | "critical", string> = { warning: "24h", critical: "until-ack" };
// An entry older than this is no longer read, whatever its hold: the receiver
// prunes it too.
export const SIEM_MAX_AGE_MS = 90 * 86_400_000;

export type SiemLevel = "info" | "warning" | "critical";
export interface SiemEntry {
  alertname: string;
  host: string;
  module: string;
  ci?: string; // the CI id label the line carried, when it carried one
  level: SiemLevel;
  labels: Record<string, string>; // the last hit's own labels (what it captured)
  first: string;
  last: string;
  count: number;
  query?: string; // the rule's Explore query (LogQL), as its mail links it
}
export interface SiemItem extends SiemEntry { subject: CheckSubject | null }

const LEVELS: SiemLevel[] = ["info", "warning", "critical"];
const kebab = (s: string): string => s.replace(/([a-z0-9])([A-Z])/g, "$1-$2").toLowerCase();

/** The receiver's state file, placed by `place` (alerts.ts's placeAlert). null
 *  when it cannot be read: the source has not looked. A missing file is no hit. */
export function readSiem(path: string, place: (host: string, module: string) => CheckSubject | null): SiemItem[] | null {
  if (!existsSync(path)) return [];
  let doc: { findings?: Record<string, Partial<SiemEntry>> };
  try {
    doc = JSON.parse(readFileSync(path, "utf8")) as typeof doc;
  } catch {
    return null;
  }
  const out: SiemItem[] = [];
  for (const e of Object.values(doc.findings ?? {})) {
    if (!e || typeof e.alertname !== "string" || !e.alertname || typeof e.last !== "string") continue;
    const level: SiemLevel = LEVELS.includes(e.level as SiemLevel) ? (e.level as SiemLevel) : "warning";
    const entry: SiemEntry = {
      alertname: e.alertname,
      host: String(e.host ?? ""),
      module: String(e.module ?? ""),
      ...(e.ci ? { ci: String(e.ci) } : {}),
      level,
      labels: (e.labels ?? {}) as Record<string, string>,
      first: String(e.first ?? e.last),
      last: e.last,
      count: Number(e.count ?? 1) || 1,
      ...(typeof e.query === "string" && e.query ? { query: e.query } : {}),
    };
    out.push({ ...entry, subject: place(entry.host, entry.module) });
  }
  return out;
}

/** The word an ack of one finding is kept under, in the object's
 *  acknowledgements beside the per-type words (ack.ts writes it). */
export const findingKey = (alert: string): string => `threat:${alert}`;

/** What an ack names: the rule, and the CVE when the hit is an exploit of one. */
export const findingId = (e: { alertname: string; labels: Record<string, string> }): string =>
  e.labels.cve ? `${e.alertname}/${e.labels.cve}` : e.alertname;

/** When the operator last acknowledged this finding on the object, in ms; null
 *  without a live ack. An ack of the object's whole threat condition from
 *  before acks were per finding still covers what it covered then. */
export function securityAckAt(o: CmdbItem, alert?: string): number | null {
  const words = (o.attributes.acknowledgements ?? {}) as Record<string, { ack: unknown; at: string } | undefined>;
  const at = (w: { ack: unknown; at: string } | undefined): number | null => {
    if (!w || !w.ack) return null;
    const t = Date.parse(w.at);
    return Number.isNaN(t) ? null : t;
  };
  const own = alert ? at(words[findingKey(alert)]) : null;
  const all = at(words.threat ?? words.security); // security: an ack written before the split
  return own === null ? all : all === null ? own : Math.max(own, all);
}

/** A CVE id in the hit's words: CrowdSec's scenario (crowdsecurity/CVE-2022-26134,
 *  http-cve-2021-41773) or Suricata's metadata (CVE_2021_44228). */
export function cveOf(labels: Record<string, string>): string | null {
  for (const v of [labels.cve, labels.scenario, labels.signature]) {
    const m = /cve[-_](\d{4})[-_](\d{4,})/i.exec(v ?? "");
    if (m) return `CVE-${m[1]}-${m[2]}`;
  }
  return null;
}

/** Where a CVE is open: the CIs whose scan holds it open or at risk, or on the
 *  known-exploited list unless analysed as not affecting them (ADR-050 D8). */
export type CveTargets = (cve: string) => { object: CmdbItem; state: string }[];

/** Is a finding with this hold and this last hit still held? An ack after
 *  the last hit ends any hold: it covers the finding (D12). */
export function held(hold: string, lastMs: number, nowMs: number, ackAt: number | null): boolean {
  if (ackAt !== null && ackAt >= lastMs) return false;
  if (hold === "until-ack") return true;
  const d = durationMs(hold);
  return Number.isFinite(d) && nowMs - lastMs <= d;
}

/** One finding per entry: held at its status, or ok once its hold is over.
 *  `rate` applies the classify records to a finding (classify.ts) and returns
 *  what it became, with the record's hold if it gave one. */
export function fromSiem(items: SiemItem[], idx: SiteIndex, nowMs: number, rate: (f: Finding) => Finding & { hold?: string; quieted?: string }, cveTargets?: CveTargets): Finding[] {
  const out: Finding[] = [];
  for (const e of [...items].sort((a, b) => a.alertname.localeCompare(b.alertname) || a.host.localeCompare(b.host))) {
    const lastMs = Date.parse(e.last);
    if (Number.isNaN(lastMs) || nowMs - lastMs > SIEM_MAX_AGE_MS) continue;
    // An exploit attempt for a CVE that is open where it may land is a
    // critical there, whatever the hit's own level (ADR-050 D8, P4).
    const cve = cveTargets ? cveOf(e.labels) : null;
    if (cve) out.push(...exploitFindings(e, cve, cveTargets!(cve), lastMs, nowMs));
    if (e.level === "info") continue;
    const o = (e.ci ? idx.byId.get(e.ci) : undefined) ?? (e.subject ? idx.resolve(e.subject) : null) ?? idx.site;
    if (!o) continue;
    const extra = Object.entries(e.labels).filter(([k]) => k !== "type" && k !== "level").map(([k, v]) => `${k} ${v}`).join(", ");
    const base: Finding = {
      object: o.id,
      type: "threat",
      status: e.level as ConditionStatus,
      reason: `siem-${kebab(e.alertname)}`,
      // The count, first and last hit are fields (hits), not words here.
      message: `${e.alertname}${e.host ? ` on ${e.host}` : ""}${extra ? ` (${extra})` : ""}`,
      owner: SIEM_OWNER,
      labels: { ...e.labels, alertname: e.alertname, level: e.level, count: String(e.count), first: e.first, last: e.last },
    };
    const r = rate(base);
    const status = r.status === "critical" || r.status === "warning" ? r.status : null;
    const hold = r.hold ?? (status ? DEFAULT_HOLD[status] : DEFAULT_HOLD.warning);
    const id = findingId(e);
    const still = held(hold, lastMs, nowMs, securityAckAt(o, id));
    // The hits and the hold as fields: the message keeps what it said when the
    // condition opened, these move with every hit.
    const heldUntil = hold === "until-ack" ? "ack" : new Date(lastMs + durationMs(hold)).toISOString();
    const finding: HeldFinding = { alert: id, status: status ?? "warning", count: e.count, first: e.first, last: e.last, heldUntil, ...(e.query ? { query: e.query } : {}), ...(e.labels.cve ? { cve: e.labels.cve } : {}) };
    out.push(still ? { ...base, hits: { count: e.count, first: e.first, last: e.last, alerts: [e.alertname], ...(e.query ? { query: e.query } : {}), findings: [finding] }, heldUntil } : { ...base, status: "ok", reason: "ok", message: "" });
  }
  return out;
}

/** The criticals an exploit attempt raises: one on each CI where its CVE is
 *  open, held until acknowledged there (the ack names ExploitAttempt/<CVE>). */
function exploitFindings(e: SiemItem, cve: string, targets: { object: CmdbItem; state: string }[], lastMs: number, nowMs: number): Finding[] {
  const alert = `ExploitAttempt/${cve}`;
  const how = `${e.alertname}${e.labels.src_ip ? ` from ${e.labels.src_ip}` : ""}`;
  return targets.map(({ object, state }) => {
    const base: Finding = {
      object: object.id, type: "threat", status: "critical", reason: "siem-exploit-open-cve",
      message: `an exploit attempt for ${cve} (${how}); ${cve} is ${state} on ${object.name}`,
      owner: SIEM_OWNER,
      labels: { alertname: alert, level: "critical", cve, count: String(e.count), first: e.first, last: e.last },
    };
    if (!held("until-ack", lastMs, nowMs, securityAckAt(object, alert))) return { ...base, status: "ok" as const, reason: "ok", message: "" };
    const finding: HeldFinding = { alert, status: "critical", count: e.count, first: e.first, last: e.last, heldUntil: "ack", cve, ...(e.query ? { query: e.query } : {}) };
    return { ...base, hits: { count: e.count, first: e.first, last: e.last, alerts: [alert], ...(e.query ? { query: e.query } : {}), findings: [finding] }, heldUntil: "ack" };
  });
}
