// evacuate — clear a node for maintenance (ADR-019 scenario C).
//
// Fleet orchestration lives in site-manager, and it drives module-manager per
// module — never the controller directly. That layering is not ceremony:
// module-manager owns the module's config and the HA-rule reconciliation a move
// implies, so a controller called straight from a fleet loop would move guests
// while leaving their rules and config behind. (migrate-node.sh, which this
// supersedes, called migrate-vm.sh directly and did exactly that.)
//
// Each guest goes through `module migrate`, which realizes the module's OWN
// declared placement rather than a destination this loop picked. That covers
// the awkward case the ADR names — a guest sitting on its HANode while that
// node is the one being evacuated — because migrate reads the direction from
// where the guest currently is, and sends it back to .node.
//
// Kept apart from main.ts so it is testable without a cluster or a CLI.

import { SiteClient } from "./types";

export interface EvacuateResult {
  // Guests the cluster reported on the node (empty when it had none).
  considered: string[];
  // Moved successfully.
  moved: string[];
  // Refused for want of downtime authorization (module-manager rc 10).
  deferred: string[];
  // Failed for any other reason, as "<module> (rc N)".
  failed: string[];
  // null when the cluster could not be asked at all.
  unreachable: boolean;
  // The firewall would land on a node that cannot carry the WAN: nothing moved.
  wanBlocked?: { module: string; target: string; why: string };
}

// ── the firewall's WAN ──────────────────────────────────────────────────
// The firewall is the module with a NIC on the wan bridge (a bridgeN of
// "wan" in its config). module migrate sends a guest on its .node to its
// HANode, else back to .node: that node must carry the WAN — a port in its wan
// bridge with a link — or the internet is down until the firewall is back.

type Obj = Record<string, unknown>;
const isObj = (v: unknown): v is Obj => v !== null && typeof v === "object" && !Array.isArray(v);

function deepFind(o: unknown, hit: (k: string, v: unknown) => boolean): unknown[] {
  if (!isObj(o)) return [];
  return Object.entries(o).flatMap(([k, v]) => [...(hit(k, v) ? [v] : []), ...deepFind(v, hit)]);
}

/** Where `module migrate` sends the firewall from <from>; null when the module
 *  has no NIC on wan, or declares no second node. */
export function wanTargetOf(raw: Obj | null, from: string): string | null {
  if (!raw || !deepFind(raw, (k, v) => /^bridge\d*$/.test(k) && v === "wan").length) return null;
  const node = typeof raw.node === "string" ? raw.node : "";
  const ha = deepFind(raw, (k, v) => k === "HANode" && typeof v === "string" && v !== "")[0] as string | undefined;
  const to = from === node ? ha : node;
  return to && to !== from ? to : null;
}

/** Whether a node carries the WAN, from its `node network show --json`: null
 *  when it does, else why not, in plain words. */
export function wanNotReady(network: Obj | null): string | null {
  const live = network && isObj(network.live) ? network.live : null;
  if (!live) return "it did not say whether it has a WAN cable";
  const members = (isObj(live.wan) && Array.isArray(live.wan.members) ? live.wan.members : []).filter(isObj);
  if (!members.length) return "its WAN bridge has no port";
  const up = members.some((m) => (typeof m.carrier === "boolean" ? m.carrier : m.state === "up"));
  return up ? null : `no cable with a link on ${members.map((m) => String(m.name)).join(", ")}`;
}

export interface WanCheck {
  readModule: (name: string) => Obj | null;
  // The operator said the internet may be down (a flag, or typed at a terminal).
  confirm: (module: string, target: string, why: string) => boolean;
}

export function evacuateNode(
  node: string,
  client: SiteClient,
  force: boolean,
  wan?: WanCheck,
): EvacuateResult {
  const r: EvacuateResult = {
    considered: [],
    moved: [],
    deferred: [],
    failed: [],
    unreachable: false,
  };

  const guests = client.guestsOn(node);
  if (guests === null) {
    r.unreachable = true;
    return r;
  }

  // Before anything moves: the firewall must land where the WAN is.
  for (const g of wan ? guests : []) {
    const target = wanTargetOf(wan!.readModule(g.name), node);
    if (!target) continue;
    const why = wanNotReady(client.nodeNetwork(target));
    if (why && !wan!.confirm(g.name, target, why)) {
      r.considered = guests.map((x) => x.name);
      r.wanBlocked = { module: g.name, target, why };
      return r;
    }
  }

  for (const g of guests) {
    r.considered.push(g.name);
    const rc = client.migrateModule(g.name, force);
    if (rc === 0) r.moved.push(g.name);
    else if (rc === 10) r.deferred.push(g.name);
    else r.failed.push(`${g.name} (rc ${rc})`);
  }
  return r;
}

// The exit code for a result.
//
// "Not clear" is NOT success: ADR-017's reboot pass calls this before rebooting
// a node, and reporting 0 over a half-done evacuation would reboot a node with
// guests still running on it. Deferred (downtime unauthorized) is distinct from
// failed, so a caller can tell "you need to decide" from "something broke".
export function evacuateExitCode(r: EvacuateResult): number {
  if (r.unreachable) return 1;
  if (r.wanBlocked) return 3;
  if (r.failed.length > 0) return 1;
  if (r.deferred.length > 0) return 10;
  return 0;
}
