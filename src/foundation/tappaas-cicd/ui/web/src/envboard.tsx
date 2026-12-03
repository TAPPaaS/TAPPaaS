// envboard.tsx — a list a Stack manager declares, drawn as boards
// (envboardmodel.ts is the data): with nothing picked the whole list as a map, each
// object that belongs to nothing in the list holding those that belong to it
// (a project, its repositories and teams); with one picked its board: what it
// belongs to above it, then a column per kind of object joined to it, each
// card saying what hangs off it. Text at its own size on a page that wraps and
// scrolls: nothing is zoomed, on a phone the columns stand under each other.

import { useState } from "react";
import { EnvGraph, EnvGraphObject, objectLabel } from "./envcmdbgraph";
import { Board, BoardItem, Hang, ListMap, MapNode, board, hereWords, listMap, sectionWords } from "./envboardmodel";
import { EnvModel, EnvPage, ListPage, alternatives, classLabel, kindOf, objectPath, pageFrom, plural } from "./envmodel";
import { Link } from "./ui";

// A hang names this many of its objects; the rest behind "and N more".
export const HANG_NAMES = 6;

interface Ctx {
  page: EnvPage;
  pages: ListPage[];
  model: EnvModel | null;
}

const pathOf = (c: Ctx, o: EnvGraphObject): string => objectPath(pageFrom(o.class, c.page, c.pages), o.id);
const kind = (c: Ctx, cls: string): string => classLabel(c.model, cls);
const kindLower = (c: Ctx, cls: string): string => kind(c, cls).toLowerCase();

function Name({ c, o }: { c: Ctx; o: EnvGraphObject }) {
  return (
    <Link to={pathOf(c, o)} className={o.placeholder ? "bd-name bd-unreported" : "bd-name"}>
      {objectLabel(o)}
    </Link>
  );
}

// A hang of the card's own kind (a module's modules) says which way it goes.
function hangKind(c: Ctx, h: Hang, own: string): string {
  const n = h.objects.length;
  const one = kind(c, h.cls);
  if (h.others) return `Other ${n === 1 ? one.toLowerCase() : plural(one).toLowerCase()}`;
  if (h.cls === own) return h.dir === "out" ? h.type : `${n === 1 ? one : plural(one)} that ${h.type} it`;
  return n === 1 ? one : plural(one);
}

function HangLine({ c, h, twice, own }: { c: Ctx; h: Hang; twice: boolean; own: string }) {
  const [all, setAll] = useState(false);
  const n = h.objects.length;
  // All of them stand on the board as cards of their own: counted, not named again.
  if (h.here === n && n > 0) return <li className="bd-hang">{hereWords(h, plural(kind(c, h.cls)).toLowerCase(), kindLower(c, h.cls))}</li>;
  // A group's other members, on the board of one of them: counted until asked for.
  if (h.others && !all)
    return (
      <li className="bd-hang">
        <button className="hlink" onClick={() => setAll(true)}>
          {n === 1 ? `1 other ${kindLower(c, h.cls)}` : `${n} other ${plural(kind(c, h.cls)).toLowerCase()}`}
        </button>
      </li>
    );
  const shown = all ? h.objects : h.objects.slice(0, HANG_NAMES);
  return (
    <li className="bd-hang" title={h.type}>
      <span className="bd-hang-kind">
        {hangKind(c, h, own)}
        {twice && h.cls !== own ? ` (${h.type})` : ""}
      </span>
      <span className="bd-hang-names">
        {shown.map((x) => (
          <span key={x.object.id} className="bd-hang-name">
            <Name c={c} o={x.object} />
            {x.words ? <span className="muted"> {x.words}</span> : null}
          </span>
        ))}
        {n > shown.length ? (
          <button className="hlink" onClick={() => setAll(true)}>
            and {n - shown.length} more of {n}
          </button>
        ) : null}
      </span>
    </li>
  );
}

function Hangs({ c, hangs, own }: { c: Ctx; hangs: Hang[]; own: string }) {
  if (hangs.length === 0) return null;
  const seen = new Map<string, number>();
  for (const h of hangs) seen.set(h.cls, (seen.get(h.cls) ?? 0) + 1);
  return (
    <ul className="bd-hangs">
      {hangs.map((h) => (
        <HangLine key={`${h.cls}|${h.type}|${h.dir}`} c={c} h={h} twice={(seen.get(h.cls) ?? 0) > 1} own={own} />
      ))}
    </ul>
  );
}

function ItemCard({ c, item, mixed, state, light }: { c: Ctx; item: BoardItem; mixed: boolean; state: "" | "lit" | "dim"; light: (id: string | null) => void }) {
  const o = item.object;
  const words = item.via.map((v) => v.words).filter(Boolean);
  return (
    <li className={`bd-card${state ? ` bd-${state}` : ""}${o.placeholder ? " bd-card-unreported" : ""}`} onMouseEnter={() => light(o.id)} onMouseLeave={() => light(null)} onFocus={() => light(o.id)} onBlur={() => light(null)}>
      <div className="bd-card-head">
        <Name c={c} o={o} />
        {mixed ? [...new Set(item.via.map((v) => v.type))].map((type) => <span key={type} className="badge">{type}</span>) : null}
      </div>
      {words.length ? <div className="bd-words">{words.join("; ")}</div> : null}
      {o.placeholder ? <div className="bd-words">not reported yet</div> : null}
      <Hangs c={c} hangs={item.hangs} own={kindOf(o)} />
    </li>
  );
}

/** The board of one object. */
export function ObjectBoard({ g, centre, page, pages, model }: { g: EnvGraph; centre: string; page: EnvPage; pages: ListPage[]; model: EnvModel | null }) {
  const c: Ctx = { page, pages, model };
  const list = pages.find((p) => p.page === page);
  const [lit, setLit] = useState<string | null>(null);
  const b: Board | null = board(g, centre, list?.classes ?? []);
  if (!b) return null;
  const centreKind = kindLower(c, kindOf(b.centre));
  const near = lit ? new Set(b.near[lit] ?? []) : null;
  const stateOf = (id: string): "" | "lit" | "dim" => (!lit || !near || near.size === 0 ? "" : id === lit || near.has(id) ? "lit" : "dim");
  return (
    <div className="bd bd-scroll">
      {b.above.length ? (
        <ul className="bd-above">
          {b.above.map((a) => (
            <li key={`${a.type}|${a.object.id}`} className="bd-up">
              <span className="muted">{a.type}</span>
              <Name c={c} o={a.object} />
              <span className="muted">{kind(c, kindOf(a.object))}</span>
            </li>
          ))}
        </ul>
      ) : null}
      <div className={`bd-centre${b.above.length ? " bd-under" : ""}`}>
        <span className="bd-kind">{kind(c, kindOf(b.centre))}</span>
        <span className="bd-centre-name">{objectLabel(b.centre)}</span>
      </div>
      {b.sections.length === 0 ? <p className="muted small bd-none">Nothing is joined to this {centreKind}.</p> : null}
      {b.sections.length ? (
        <div className="bd-sections">
          {b.sections.map((s) => {
            const said = sectionWords(s, centreKind);
            return (
              <section key={s.cls} className="bd-section" aria-label={plural(kind(c, s.cls))}>
                <h3 className="bd-section-head">
                  {s.items.length === 1 ? kind(c, s.cls) : plural(kind(c, s.cls))}
                  <span className="hc-count">{s.items.length}</span>
                  {said ? <span className="bd-said muted">{said}</span> : null}
                </h3>
                <ul className="bd-cards">
                  {s.items.map((i) => (
                    <ItemCard key={i.object.id} c={c} item={i} mixed={!said} state={stateOf(i.object.id)} light={setLit} />
                  ))}
                </ul>
              </section>
            );
          })}
        </div>
      ) : null}
      {b.missing.length ? (
        <p className="muted small bd-missing">
          Declared for {alternatives([centreKind])} and recorded for none here:{" "}
          {b.missing.map((m) => `${m.type} (${m.classes.map((x) => kind(c, x)).join(" or ")})`).join(", ")}
        </p>
      ) : null}
    </div>
  );
}

function MapKids({ c, n }: { c: Ctx; n: MapNode }) {
  return (
    <>
      {n.kids.map((k) => (
        <div key={k.cls} className="bd-kids">
          <h4 className="bd-kids-head">
            {k.nodes.length === 1 ? kind(c, k.cls) : plural(kind(c, k.cls))}
            <span className="ht-count">{k.nodes.length}</span>
          </h4>
          <ul className="bd-kid-list">
            {k.nodes.map((x) => (
              <li key={x.object.id}>
                <Name c={c} o={x.object} />
                {x.kids.length ? (
                  <div className="bd-kid-under">
                    <MapKids c={c} n={x} />
                  </div>
                ) : null}
              </li>
            ))}
          </ul>
        </div>
      ))}
    </>
  );
}

/** A whole list as a map. */
export function ListBoard({ g, list, pages, model, text = "" }: { g: EnvGraph; list: ListPage; pages: ListPage[]; model: EnvModel | null; text?: string }) {
  const c: Ctx = { page: list.page, pages, model };
  const m: ListMap = listMap(g, list, text);
  if (m.count === 0) return <p className="muted env-hint">{text.trim() ? "None matches." : "None recorded."}</p>;
  return (
    <div className="bd bd-scroll">
      {m.groups.map((grp) => (
        <section key={grp.cls} className="bd-group" aria-label={list.heading ?? plural(kind(c, grp.cls))}>
          <h3 className="bd-group-head">
            {grp.other ? `Other ${plural(kind(c, grp.cls)).toLowerCase()}` : (list.heading ?? plural(kind(c, grp.cls)))}
            <span className="hc-count">{grp.nodes.length}</span>
          </h3>
          <ul className={`bd-map${grp.nodes.every((n) => n.kids.length === 0 && n.hangs.length === 0) ? " bd-map-plain" : ""}`}>
            {grp.nodes.map((n) => (
              <li key={n.object.id} className={`bd-card bd-root${n.object.placeholder ? " bd-card-unreported" : ""}`}>
                <div className="bd-card-head">
                  <Name c={c} o={n.object} />
                </div>
                <MapKids c={c} n={n} />
                <Hangs c={c} hangs={n.hangs} own={kindOf(n.object)} />
              </li>
            ))}
          </ul>
        </section>
      ))}
    </div>
  );
}
