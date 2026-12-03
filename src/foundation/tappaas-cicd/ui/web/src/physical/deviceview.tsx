// deviceview.tsx — the Device view's graph: one plain card per physical
// device (devicegraph.ts), one line per pair of devices a cable joins, laid
// out by force around the selected device (devicegraph.ts forceLayout): the
// selection moves to the middle, its neighbours on a ring around it, the rest
// further out, animated from where they were. Cards can be dragged; Fit shows
// all (the canvas is forcegraph.tsx, shared with the Environment Console's
// Functional CMDB). A server's card carries its bay row: a cell per disk in
// it, by bay, coloured by the disk's health (the Assets view's tree). A click
// on a card selects the device, on a line its link; the side panel has the
// rest.

import { useCallback, useMemo, useRef } from "react";
import { AssetTree, Topology } from "../types";
import { disksOf } from "../diskview";
import { FCard, FLine, ForceGraph } from "../forcegraph";
import { DevLabel, linkStyle, linkText } from "./devicecard";
import { BayRow } from "./disks";
import { CARD_H as H, DevNode, cardWidth, deviceGraph, deviceState, selectedDevice } from "./devicegraph";
import { Sel } from "./layout";
import { stateClass } from "./states";

export function DeviceGraph({ t, sel, pick, onPane, labels, tree }: { t: Topology; sel: Sel | null; pick: (s: Sel) => void; onPane: () => void; labels: boolean; tree?: AssetTree | null }) {
  const g = useMemo(() => deviceGraph(t), [t]);
  const bays = useMemo(() => new Map(g.nodes.map((d) => [d.id, disksOf(tree, d.name)])), [g, tree]);
  const wOf = useCallback((d: DevNode) => cardWidth(d, bays.get(d.id)?.length ?? 0), [bays]);
  const states = useMemo(() => new Map(g.nodes.map((d) => [d.id, deviceState(t, d)])), [g, t]);
  // The device the layout centres on: the selected one; a link or nothing
  // selected keeps the last centre.
  const last = useRef<string | null>(null);
  const picked = selectedDevice(g, sel);
  if (picked) last.current = picked;
  const center = picked ?? last.current;
  const cards: FCard[] = useMemo(() => g.nodes.map((d) => {
    const s = states.get(d.id)!;
    const disks = bays.get(d.id) ?? [];
    return {
      id: d.id,
      w: wOf(d),
      h: H,
      className: `card-flow gcard dev-node ${stateClass(s.state)}${d.id === picked ? " gcard-on" : ""}`,
      content: <DevLabel d={d} s={s} bays={disks.length ? <BayRow disks={disks} compact /> : null} />,
      onClick: () => pick(d.sel),
    };
  }), [g, states, picked, pick, wOf, bays]);
  const lines: FLine[] = useMemo(() => g.links.map((l) => {
    const st = linkStyle(l, t);
    const on = sel?.kind === "link" && sel.id === l.id;
    return { id: l.id, a: l.a, b: l.b, label: labels ? linkText(l) : undefined, stroke: on ? "var(--amber-500)" : st.stroke, width: on ? st.width + 2 : st.width, dash: st.dash };
  }), [g, t, sel, labels]);
  return <ForceGraph cards={cards} lines={lines} center={center} graph={g} onLine={(id) => pick({ kind: "link", id })} onPane={onPane} fitTitle="fit: see every device" />;
}
