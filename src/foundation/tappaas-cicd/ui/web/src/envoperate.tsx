// envoperate.tsx — an operation a Stack manager offers on an object (its
// cmdb-model.json's `operations`), as a button: the shared OperateButton, the
// verb's own form with the object's values in it (envmodel.ts fillOperation:
// `args` fixed, `values` as the form opens), a preview first, then apply. A
// button that cannot run says why beside it. Closing it reads every page's
// data again (OperateButton), so the graph shows what the change did.

import { useRead } from "./api";
import { objectLabel } from "./envcmdbgraph";
import { EnvOperation, Fillable, fillOperation, operationBlocked } from "./envmodel";
import { OperateButton } from "./operate";
import { Manifest, ManifestVerb } from "./types";
import { canOperate, useMe } from "./ui";

/** The managers' manifests, by name, and whether they have been read. */
export function useManifests(): { byName: Map<string, Manifest>; read: boolean } {
  const m = useRead<{ manifests: Manifest[] }>("manifests", 60_000);
  const list = m.env?.data?.manifests ?? [];
  return { byName: new Map(list.map((x) => [x.name, x])), read: m.env?.data !== undefined && m.env?.data !== null };
}

export function verbOf(manifests: Map<string, Manifest>, bin: string, verb: string): ManifestVerb | null {
  return manifests.get(bin)?.verbs.find((v) => v.verb === verb) ?? null;
}

function Blocked({ label, why }: { label: string; why: string }) {
  return (
    <span className="envop-blocked">
      <button className="btn" disabled>{label}</button>
      <small className="muted">{why}</small>
    </span>
  );
}

// One operation, on an object (or, for a `new` one, on its list).
export function OperationButton({ op, object, manifests, read }: { op: EnvOperation; object: (Fillable & { displayName?: string | null }) | null; manifests: Map<string, Manifest>; read: boolean }) {
  const me = useMe();
  const verb = verbOf(manifests, op.manager, op.verb);
  if (!canOperate(me)) return <Blocked label={op.label} why="your sign-in may only read" />;
  const blocked = operationBlocked(op, verb, read);
  if (blocked) return <Blocked label={op.label} why={blocked} />;
  const filled = fillOperation(op, object, verb);
  if ("missing" in filled) return <Blocked label={op.label} why={filled.missing} />;
  const what = object ? objectLabel({ name: object.name, displayName: object.displayName ?? null }) : null;
  const title = what ? `${op.label}: ${what}` : op.label;
  return <OperateButton label={op.label} title={title} kind={verb?.destructive ? "danger" : undefined} steps={[{ title, bin: op.manager, verb: op.verb, fixed: filled.fixed, initial: filled.initial }]} />;
}

// A manager's verb no operation names, offered on the manager.
export function VerbButton({ component, verb }: { component: string; verb: ManifestVerb }) {
  const me = useMe();
  const label = verb.verb.charAt(0).toUpperCase() + verb.verb.slice(1);
  if (!canOperate(me)) return <Blocked label={label} why="your sign-in may only read" />;
  return <OperateButton label={label} title={`${component}: ${verb.verb}`} kind={verb.destructive ? "danger" : undefined} steps={[{ title: `${component}: ${verb.verb}`, bin: component, verb: verb.verb }]} />;
}
