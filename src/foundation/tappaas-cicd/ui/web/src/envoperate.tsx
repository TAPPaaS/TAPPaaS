// envoperate.tsx — an operation a Stack manager offers on an object (its
// cmdb-model.json's `operations`), as a button: the shared OperateButton, the
// verb's own form with the object's values in it (envmodel.ts fillOperation:
// `args` fixed, `values` as the form opens) and, as it opens, the fields in the
// manager's words with the Environment's objects to pick from (fieldForm,
// design §7); a preview first, then apply. A button that cannot run says why
// beside it; a reason that holds for every operation of an object (a sign-in
// that may only read) is said once above them (Operations). Closing it reads
// every page's data again (OperateButton), so the graph shows what the change did.

import { ReactNode } from "react";
import { useRead } from "./api";
import { EnvGraph, objectLabel } from "./envcmdbgraph";
import { EnvModel, EnvOperation, Fillable, fieldForm, fillOperation, operationReason, sharedReason } from "./envmodel";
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

type Opened = Fillable & { id?: string; displayName?: string | null };

// A button that cannot run; `why` beside it unless it is said above (quiet).
function Blocked({ label, why, quiet }: { label: string; why: string; quiet?: boolean }) {
  return (
    <span className="envop-blocked">
      <button className="btn" disabled title={quiet ? why : undefined}>{label}</button>
      {quiet ? null : <small className="muted">{why}</small>}
    </span>
  );
}

// One operation, on an object (or, for a `new` one, on its list). Its form's
// fields are worked out as it opens, from the graph as it is then.
function OperationButton({ op, object, g, model, manifests, reason, quiet }: { op: EnvOperation; object: Opened | null; g: EnvGraph | null; model: EnvModel | null; manifests: Map<string, Manifest>; reason: string | null; quiet: boolean }) {
  if (reason) return <Blocked label={op.label} why={reason} quiet={quiet} />;
  const verb = verbOf(manifests, op.manager, op.verb);
  const filled = fillOperation(op, object, verb);
  if ("missing" in filled) return <Blocked label={op.label} why={filled.missing} />;
  const what = object ? objectLabel({ name: object.name, displayName: object.displayName ?? null }) : null;
  const title = what ? `${op.label}: ${what}` : op.label;
  const steps = () => {
    const opened = object && object.id ? { id: object.id, name: object.name, displayName: object.displayName ?? null } : null;
    const f = fieldForm(op, opened, g, model, filled.initial);
    // A form with fields is the administrator's to fill in first: its preview waits for them.
    const waits = Object.keys(f.labels).length > 0;
    return [{ title, bin: op.manager, verb: op.verb, fixed: filled.fixed, initial: filled.initial, labels: f.labels, choices: f.choices, suggest: f.suggest, suggestNotes: f.suggestNotes, placeholders: f.placeholders, descriptions: f.descriptions, multiple: f.multiple, ...(waits ? { previewOnOpen: false } : {}) }];
  };
  return <OperateButton label={op.label} title={title} kind={verb?.destructive ? "danger" : undefined} steps={steps} />;
}

const sentence = (why: string): string => `${why.charAt(0).toUpperCase()}${why.slice(1)}: none of these can run.`;

/** Operations on one object (null: the `new` ones of a list), by manager.
 *  A reason every one of them shares is said once at the top; one every
 *  operation of a manager shares, once under its name; any other beside its
 *  button. `wrap` draws a manager's group (a Section on a module's page);
 *  by default its name over its buttons, or the buttons alone for one
 *  unnamed group. */
export function Operations({ groups, object, g, model, wrap }: { groups: { manager: string; ops: EnvOperation[] }[]; object: Opened | null; g: EnvGraph | null; model: EnvModel | null; wrap?: (manager: string, body: ReactNode) => ReactNode }) {
  const me = useMe();
  const { byName, read } = useManifests();
  const may = canOperate(me);
  const reasons = new Map(groups.flatMap((grp) => grp.ops.map((op) => [op, operationReason(op, object, verbOf(byName, op.manager, op.verb), read, may)] as const)));
  const all = sharedReason([...reasons.values()]);
  const body = (grp: { manager: string; ops: EnvOperation[] }) => {
    const mine = all ? null : sharedReason(grp.ops.map((op) => reasons.get(op) ?? null));
    return (
      <>
        {mine && groups.length > 1 ? <p className="muted small env-opwhy">{sentence(mine)}</p> : null}
        <div className="toolbar env-ops">
          {grp.ops.map((op) => (
            <OperationButton key={`${op.manager} ${op.verb} ${op.label}`} op={op} object={object} g={g} model={model} manifests={byName} reason={reasons.get(op) ?? null} quiet={all !== null || (mine !== null && groups.length > 1)} />
          ))}
        </div>
      </>
    );
  };
  if (groups.length === 0) return null;
  return (
    <>
      {all ? <p className="muted small env-opwhy">{sentence(all)}</p> : null}
      {groups.map((grp) =>
        wrap ? (
          <div key={grp.manager}>{wrap(grp.manager, body(grp))}</div>
        ) : grp.manager ? (
          <div key={grp.manager} className="env-opgroup">
            <div className="muted small">{grp.manager}</div>
            {body(grp)}
          </div>
        ) : (
          <div key="ops">{body(grp)}</div>
        ),
      )}
    </>
  );
}

/** Said once above a list of operations none of which this sign-in may run. */
export function ReadOnlyLine() {
  return canOperate(useMe()) ? null : <p className="muted small env-opwhy">{sentence("your sign-in may only read")}</p>;
}

// A manager's verb no operation names, offered on the manager. A sign-in that
// may only read is told so once, above the list (ReadOnlyLine).
export function VerbButton({ component, verb }: { component: string; verb: ManifestVerb }) {
  const me = useMe();
  const label = verb.verb.charAt(0).toUpperCase() + verb.verb.slice(1);
  if (!canOperate(me)) return <Blocked label={label} why="your sign-in may only read" quiet />;
  return <OperateButton label={label} title={`${component}: ${verb.verb}`} kind={verb.destructive ? "danger" : undefined} steps={[{ title: `${component}: ${verb.verb}`, bin: component, verb: verb.verb }]} />;
}
