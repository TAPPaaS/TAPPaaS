// assess-model.ts — what `assess` and the readers of its result share (ADR-041
// D1): a condition as stored, the CMDB's objects and relations as it reads them,
// and how an object is found from a gate's subject.

import { CheckSubject } from "./types";
import { ConditionStatus, ConditionType } from "../../../lib/ts/src/health-rules";

export interface Acknowledged { by: string; note: string; until: string | null; sticky: boolean; at?: string; via?: string[] }
export interface Maintenance { until: string | null; note: string; by?: string }
/** What a source that counts events saw (ADR-041 D1): how many, the first and the
 *  last, and the alert rules they came from. */
// One security finding (ADR-050 D12): a rule's hits on a CI, held at its status
// until heldUntil ("ack": until acknowledged). `alert` is what an ack names.
export interface HeldFinding { alert: string; status: "warning" | "critical"; count: number; first: string; last: string; heldUntil: string; query?: string; cve?: string }
export interface Hits { count: number; first: string; last: string; alerts?: string[]; query?: string; findings?: HeldFinding[] }

export interface Condition {
  type: ConditionType;
  status: ConditionStatus;
  reason: string;
  message: string;
  since: string;
  lastChecked: string;
  source: string;
  owner?: string; // the source that raised it and alone takes it back (a gate, alerts, sweep, …); "derive" for impact, roll-ups, follows
  derived: boolean;
  rootCause: string | null;
  acknowledged: Acknowledged | null;
  maintenance: Maintenance | null;
  flapping?: boolean; // emit's (its `flapping` attribute), projected by assess
  flappingHeld?: ConditionStatus;
  operatorAt?: string; // the operator's last word on it (acknowledgements) that assess took
  rule?: string; // the health record that decided a derived condition: the crossing, the explanation, the follow, the roll-up
  raw?: { status: ConditionStatus; since: string; rule: string }; // re-rated by a classify record: what the source said, since when
  quieted?: { rule: string; since: string; via?: string[] }; // quieted by a classify record (or with the only root it names)
  aggregate?: boolean; // a sum of others (a classify record): derived, never a root
  hits?: Hits; // the events behind it, from its source (the SIEM's hits)
  heldUntil?: string; // when its hold ends, or "ack": held until acknowledged
  heldBy?: string; // the classify record that set the hold
}

export interface CmdbItem {
  id: string;
  class: string;
  name: string;
  attributes: Record<string, unknown>;
  lastSeen?: string | null; // when any source last reported it
  seen?: Record<string, string>; // when each source last reported it
}

export interface CmdbEnd { id: string; class: string; name: string }

export interface CmdbRel {
  type: string;
  from: CmdbEnd;
  to: CmdbEnd;
  attributes?: Record<string, unknown> | null;
}

export interface RootCause { id: string; type: string; impactedCount: number }

export const SOURCE = "health-manager";

// The owner of what derive.ts computes whole every run: impact, roll-ups, follows.
export const DERIVED = "derive";

/** Computed by derive.ts, not raised by a source: dropped before each run. */
export const isDerivedKind = (c: { owner?: string; type: string; reason: string }): boolean =>
  c.owner === DERIVED || c.type === "impact" || c.reason === "roll-up" || c.reason === "follows";

// The order a colour is read in: unknown ranks between ok and warning (D1).
export const RANK: Record<ConditionStatus, number> = { ok: 0, unknown: 1, warning: 2, critical: 3 };

export const failing = (c: { status: ConditionStatus }): boolean => c.status === "critical" || c.status === "warning";

export const conditionsOf = (o: CmdbItem): Condition[] => (Array.isArray(o.attributes.conditions) ? (o.attributes.conditions as Condition[]) : []);

const running = (w: { until: string | null } | null, now: number): boolean => w !== null && (!w.until || Date.parse(w.until) > now);

/** Silenced by an operator: an acknowledgement or a maintenance window that holds. */
export const silenced = (c: Condition, now: number): boolean => running(c.acknowledged, now) || running(c.maintenance, now) || !!c.quieted;

/** What fails `validate` (D2): critical, neither derived, acknowledged, in maintenance nor quiet. */
export const counts = (c: Condition, now: number): boolean => c.status === "critical" && !c.derived && !silenced(c, now);

// A module is the node of its kind, or an app (ADR-040 D3).
const MODULE_CLASSES = ["vm", "lxc", "machine", "device", "app"];

/** Finds the object a gate's subject means. Only what the CMDB has: null when it does not. */
export class SiteIndex {
  readonly byId = new Map<string, CmdbItem>();
  private readonly byName = new Map<string, CmdbItem[]>();
  readonly site: CmdbItem | null;

  constructor(
    readonly objects: CmdbItem[],
    readonly relations: CmdbRel[],
  ) {
    for (const o of objects) {
      this.byId.set(o.id, o);
      this.byName.set(o.name, [...(this.byName.get(o.name) ?? []), o]);
    }
    this.site = objects.find((o) => o.class === "site") ?? null;
  }

  named(name: string, classes: string[]): CmdbItem | null {
    const hits = this.byName.get(name) ?? [];
    for (const c of classes) {
      const o = hits.find((x) => x.class === c);
      if (o) return o;
    }
    return null;
  }

  // The one object of `cls` by that name related to `other` by `type`.
  private on(cls: string, name: string, type: string, other: string): CmdbItem | null {
    const r = this.relations.find((x) => x.type === type && x.from.class === cls && x.from.name === name && x.to.id === other);
    return r ? this.byId.get(r.from.id) ?? null : null;
  }

  resolve(s: CheckSubject): CmdbItem | null {
    switch (s.kind) {
      case "module":
        return this.named(s.name, MODULE_CLASSES);
      case "node":
        return this.named(s.name, ["machine"]);
      case "disk":
        return this.named(s.name.split(":")[0], ["machine"]);
      case "switch":
        return this.named(s.name, ["device"]);
      case "peer":
        return this.named(s.name, ["backup-peer"]);
      case "site":
        return s.name === "quorum" ? this.objects.find((o) => o.class === "cluster") ?? this.site : this.site;
      case "pool": {
        const slash = s.name.indexOf("/");
        const node = this.named(s.name.slice(0, slash), ["machine"]);
        return node ? this.on("storage-pool", s.name.slice(slash + 1), "runs-on", node.id) : null;
      }
      case "port": {
        // <switch>:<port>: the switch is a device, its ports hang off its asset.
        const colon = s.name.lastIndexOf(":");
        const dev = this.named(s.name.slice(0, colon), ["device"]);
        if (!dev) return null;
        const asset = this.relations.find((r) => r.type === "allocated-to" && r.to.id === dev.id);
        const port = asset ? this.relations.find((r) => r.type === "part-of" && r.to.id === asset.from.id && r.from.name === s.name.slice(colon + 1)) : undefined;
        return (port && this.byId.get(port.from.id)) ?? dev;
      }
      default:
        return null;
    }
  }
}
