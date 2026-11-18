// perf-changes.ts — which CMDB changes can move a CI's numbers (ADR-046 D4.2).
// One rule for both places that draw them: the console's charts
// (ui/src/perf.ts, annotationsOf) and the Grafana annotations health-manager
// writes (manager/health-manager/src/annotate.ts), so the two always agree.

/** A change as the CMDB's history lists it (GET /v1/objects/<id>/history). */
export interface CmdbChange {
  id: number;
  kind: string; // "change" | "observation"
  source: string | null;
  job?: string | null;
  verb: string | null;
  actor: string | null;
  time: string;
}

/** A manager's or an operator's write (an update, a modify, a reboot, a
 *  migration, a level change), not the sweep's observations. */
export function movesPerformance(c: Pick<CmdbChange, "kind" | "verb">): boolean {
  return c.kind === "change" && !!c.verb && c.verb !== "sweep";
}
