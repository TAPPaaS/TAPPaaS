// graphline.ts — the curve of a line that runs down from one card to another,
// and a point on it: where the line's name stands when it is not midway.
// Pure, so the page that places the names and the graph that draws them agree.

export interface Pt { x: number; y: number }

// Out of the upper card's foot and into the lower card's head, each straight for half the drop.
const controls = (s: Pt, t: Pt): [Pt, Pt] => {
  const d = Math.abs(t.y - s.y) / 2;
  return [{ x: s.x, y: s.y + d }, { x: t.x, y: t.y - d }];
};

/** The line from s down to t, as an SVG path. */
export function curvePath(s: Pt, t: Pt): string {
  const [a, b] = controls(s, t);
  return `M ${s.x},${s.y} C ${a.x},${a.y} ${b.x},${b.y} ${t.x},${t.y}`;
}

/** The point a share of the way along it (0: at s, 1: at t). */
export function curvePoint(s: Pt, t: Pt, at: number): Pt {
  const [a, b] = controls(s, t);
  const u = 1 - at;
  const mix = (p0: number, p1: number, p2: number, p3: number): number => u * u * u * p0 + 3 * u * u * at * p1 + 3 * u * at * at * p2 + at * at * at * p3;
  return { x: mix(s.x, a.x, b.x, t.x), y: mix(s.y, a.y, b.y, t.y) };
}
