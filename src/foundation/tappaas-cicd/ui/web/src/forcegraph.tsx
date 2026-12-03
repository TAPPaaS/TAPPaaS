// forcegraph.tsx — the canvas the Device view and the Functional CMDB share:
// one card per thing, one straight line per pair that is joined, laid out by
// force (physical/devicegraph.ts forceLayout), animated from where the cards
// were. With a centre the picked card moves to the middle, what it is joined
// to on a ring around it, the rest further out; without one the cards keep
// near their places and one of them can be held still. Cards can be dragged;
// Fit shows all. What a card holds, its colour and what a click on
// it does are the caller's.

import { BaseEdge, Background, Controls, ControlButton, Edge, EdgeProps, Handle, MarkerType, Node, NodeChange, NodeProps, Position, ReactFlow, ReactFlowProvider, applyNodeChanges, useInternalNode, useReactFlow, useStore } from "@xyflow/react";
import { ReactNode, useCallback, useEffect, useMemo, useRef, useState } from "react";
import { Pt, cardBox, centreZoom, forceLayout } from "./physical/devicegraph";

export interface FCard {
  id: string;
  w: number;
  h: number;
  className: string;
  content: ReactNode;
  onClick: () => void;
}

export interface FLine {
  id: string;
  a: string;
  b: string;
  label?: string;
  stroke: string;
  width: number;
  dash?: string;
  arrow?: "a" | "b" | null; // the end with an arrowhead
}

export interface ForceGraphProps {
  cards: FCard[];
  lines: FLine[];
  center: string | null; // the card the layout is centred on
  graph: unknown; // what is drawn: a new one is laid out again, from where the cards are
  ring?: number; // how far apart the rings are, and with it how long a line is (default: the Device view's)
  seed?: (id: string, at: Map<string, Pt>) => Pt | undefined; // where a card new to the picture starts from
  settle?: (at: Map<string, Pt>) => Map<string, Pt>; // a last pass over the layout
  anchor?: string | null; // without a centre: the card that keeps its place when the picture is laid out again
  focus?: string[] | null; // without a centre: the cards the view moves to after that (default: all)
  refit?: string; // the picture is fitted again when this changes (default: the cards' widths)
  onLine?: (id: string) => void;
  onPane: () => void;
  fitTitle: string;
}

type CardData = { c: FCard };

const hidden = { opacity: 0, width: 1, height: 1, minWidth: 0, minHeight: 0, border: 0, top: "50%", left: "50%" };

function Card({ data }: NodeProps<Node<CardData, "dev">>) {
  const c = data.c;
  return (
    <div className={c.className} style={{ width: c.w, height: c.h }} onClick={(e) => (e.stopPropagation(), c.onClick())}>
      <Handle type="target" position={Position.Top} style={hidden} />
      {c.content}
      <Handle type="source" position={Position.Bottom} style={hidden} />
    </div>
  );
}

// A line from the middle of one card to the middle of the other, cut at the
// cards' edges, wherever the cards are.
function cut(c: Pt, w: number, h: number, to: Pt): Pt {
  const dx = to.x - c.x;
  const dy = to.y - c.y;
  if (!dx && !dy) return c;
  const k = Math.min(Math.abs(dx) > 0 ? w / 2 / Math.abs(dx) : Infinity, Math.abs(dy) > 0 ? h / 2 / Math.abs(dy) : Infinity);
  return { x: c.x + dx * k, y: c.y + dy * k };
}

function FloatEdge({ id, source, target, style, label, labelStyle, labelBgStyle, markerStart, markerEnd }: EdgeProps) {
  const a = useInternalNode(source);
  const b = useInternalNode(target);
  if (!a || !b) return null;
  const ca = { x: a.internals.positionAbsolute.x + (a.measured.width ?? 0) / 2, y: a.internals.positionAbsolute.y + (a.measured.height ?? 0) / 2 };
  const cb = { x: b.internals.positionAbsolute.x + (b.measured.width ?? 0) / 2, y: b.internals.positionAbsolute.y + (b.measured.height ?? 0) / 2 };
  const p = cut(ca, a.measured.width ?? 0, a.measured.height ?? 0, cb);
  const q = cut(cb, b.measured.width ?? 0, b.measured.height ?? 0, ca);
  return <BaseEdge id={id} path={`M ${p.x},${p.y} L ${q.x},${q.y}`} style={style} label={label} labelX={(p.x + q.x) / 2} labelY={(p.y + q.y) / 2} labelStyle={labelStyle} labelBgStyle={labelBgStyle} markerStart={markerStart} markerEnd={markerEnd} interactionWidth={14} />;
}

const nodeTypes = { dev: Card };
const edgeTypes = { float: FloatEdge };

function Inner({ cards, lines, center, graph, ring, seed, settle, anchor, focus, refit, onLine, onPane, fitTitle }: ForceGraphProps) {
  const rf = useReactFlow();
  const byId = useMemo(() => new Map(cards.map((c) => [c.id, c])), [cards]);
  // Where each card's middle is now.
  const pos = useRef(new Map<string, Pt>());
  const [nodes, setNodes] = useState<Node<CardData, "dev">[]>([]);
  const place = useCallback((at: Map<string, Pt>) => cards.map((c): Node<CardData, "dev"> => {
    return { id: c.id, type: "dev", data: { c }, ...cardBox(at.get(c.id) ?? { x: 0, y: 0 }, c.w, c.h) };
  }), [cards]);
  // The latest: a frame of the move below may come after the cards changed.
  const placeNow = useRef(place);
  placeNow.current = place;

  // The centre in the middle, zoomed so the farthest card still shows;
  // without one, everything fitted.
  const paneW = useStore((s) => s.width);
  const paneH = useStore((s) => s.height);
  const centre = (at: Map<string, Pt>, duration: number) => {
    if (!center && focus?.length) return void rf.fitView({ nodes: focus.map((id) => ({ id })), padding: 0.3, maxZoom: 1, duration });
    if (!center) return void rf.fitView({ padding: 0.18, duration });
    const zoom = centreZoom(cards.map((c) => ({ at: at.get(c.id) ?? { x: 0, y: 0 }, w: c.w, h: c.h })), paneW, paneH);
    void rf.setCenter(0, 0, { zoom, duration });
  };
  // A new centre (or a new graph): lay out from where the cards are, and
  // move them there.
  useEffect(() => {
    const ids = cards.map((c) => c.id);
    const now = new Map(pos.current);
    if (seed && now.size) {
      for (const i of ids) {
        if (now.has(i)) continue;
        const p = seed(i, now);
        if (p) now.set(i, p);
      }
    }
    const laid = forceLayout(ids, lines, center, now.size ? now : undefined, ring);
    const to = settle ? settle(laid) : laid;
    // The anchor stays where it is: the rest of the picture moves around it.
    const was = anchor ? now.get(anchor) : undefined;
    const is = anchor ? to.get(anchor) : undefined;
    if (was && is) {
      const dx = was.x - is.x;
      const dy = was.y - is.y;
      for (const p of to.values()) (p.x += dx), (p.y += dy);
    }
    const from = now;
    const t0 = performance.now();
    const ms = from.size ? 550 : 0;
    let frame = 0;
    const ease = (x: number) => 1 - Math.pow(1 - x, 3);
    const step = (t: number) => {
      const k = ms ? ease(Math.min(1, (t - t0) / ms)) : 1;
      const at = new Map([...to].map(([id, p]) => {
        const f = from.get(id) ?? p;
        return [id, { x: f.x + (p.x - f.x) * k, y: f.y + (p.y - f.y) * k }];
      }));
      pos.current = at;
      setNodes(placeNow.current(at));
      if (k < 1) frame = requestAnimationFrame(step);
      else if (ms) requestAnimationFrame(() => centre(at, 350));
    };
    frame = requestAnimationFrame(step);
    return () => cancelAnimationFrame(frame);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [graph, center]);
  // What the cards hold (the pick's highlight, the states): the cards stay
  // where they are. A card's width may come after the layout: it stays
  // centred on its point.
  useEffect(() => setNodes((ns) => ns.map((n) => {
    const c = byId.get(n.id);
    if (!c) return n;
    const p = pos.current.get(n.id);
    return { ...n, data: { c }, ...(p ? cardBox(p, c.w, c.h) : {}) };
  })), [byId]);
  // The picture is fitted to what it holds whichever came last: the cards, their
  // widths, the pane's size. It stands at once (only a new centre moves); a
  // poll's new read with the same widths changes nothing.
  const widths = refit ?? cards.map((c) => c.w).join();
  const drawn = nodes.length > 0;
  useEffect(() => {
    if (drawn && rf.viewportInitialized && paneW > 0 && paneH > 0) centre(pos.current, 0);
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [drawn, rf.viewportInitialized, widths, paneW, paneH]);

  const onNodesChange = useCallback((ch: NodeChange<Node<CardData, "dev">>[]) => {
    setNodes((ns) => {
      const next = applyNodeChanges(ch, ns);
      for (const c of ch) {
        if (c.type !== "position" || !c.position) continue;
        const n = next.find((x) => x.id === c.id);
        if (n) pos.current.set(n.id, { x: c.position.x + n.data.c.w / 2, y: c.position.y + n.data.c.h / 2 });
      }
      return next;
    });
  }, []);

  const edges: Edge[] = useMemo(() => lines.map((l) => {
    const head = l.arrow ? { type: MarkerType.ArrowClosed, color: l.stroke, width: 16, height: 16 } : undefined;
    return {
      id: l.id,
      source: l.a,
      target: l.b,
      type: "float",
      label: l.label,
      style: { stroke: l.stroke, strokeWidth: l.width, strokeDasharray: l.dash },
      labelStyle: { fontSize: 11, fill: "var(--slate-600)" },
      labelBgStyle: { fill: "var(--slate-50)" },
      ...(l.arrow === "b" ? { markerEnd: head } : l.arrow === "a" ? { markerStart: head } : {}),
    };
  }), [lines]);

  return (
    <div className="dev-flow">
    <ReactFlow
      nodes={nodes}
      edges={edges}
      nodeTypes={nodeTypes}
      edgeTypes={edgeTypes}
      onNodesChange={onNodesChange}
      onEdgeClick={(_: unknown, e: Edge) => onLine?.(e.id)}
      onPaneClick={onPane}
      minZoom={0.2}
      maxZoom={2}
      nodesDraggable
      nodesConnectable={false}
      elementsSelectable={false}
      proOptions={{ hideAttribution: true }}
    >
      <Background gap={24} color="var(--gray-200)" />
      <Controls showInteractive={false} showFitView={false}>
        <ControlButton onClick={() => void rf.fitView({ padding: 0.18, duration: 350 })} title={fitTitle} aria-label="fit">
          <span className="fit-label">Fit</span>
        </ControlButton>
      </Controls>
    </ReactFlow>
    </div>
  );
}

export function ForceGraph(props: ForceGraphProps) {
  return (
    <ReactFlowProvider>
      <Inner {...props} />
    </ReactFlowProvider>
  );
}
