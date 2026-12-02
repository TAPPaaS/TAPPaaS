// envoperate.tsx — an operation a Stack manager offers on an object (its
// cmdb-model.json's `operations`), as a button: the shared OperateButton, the
// verb's own form with the object's values in it (envmodel.ts fillOperation:
// `args` fixed, `values` as the form opens) and, as it opens, the fields in the
// manager's words with the Environment's objects to pick from (fieldForm,
// design §7); a preview first, then apply. A button that cannot run says why
// beside it; a reason that holds for every operation of an object (a sign-in
// that may only read) is said once above them (Operations). On an object, each
// manager's part is a short list first (design §9, envmodel.ts nowGroups): what
// is set, its value now, and the button that changes it; then the operations
// with no value of their own. Closing a form reads every page's data again
// (OperateButton), so the graph and the rows show what the change did.

import { ReactNode } from "react";
import { useRead } from "./api";
import { EnvGraph, objectLabel } from "./envcmdbgraph";
import { EnvModel, EnvOperation, Fillable, NowObject, NowRow, fieldForm, fillOperation, heldWords, nowGroups, operationDetail, operationReason, sharedReason, teamPeople } from "./envmodel";
import { EnvGraphObject } from "./envcmdbgraph";
import { Values } from "./argv";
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

type Opened = Fillable & { id?: string; displayName?: string | null; class?: string; placeholder?: boolean };

// An object of the graph, whose values its rows can read; not a list's `new` operations.
const isGraphObject = (o: Opened | null): o is NowObject => !!o && typeof o.id === "string" && typeof o.class === "string";

// A button that cannot run; `why`, in the operator's words, beside it unless
// it is said above (quiet). `detail` (the verb, the command) is for whoever
// looks closer: a tooltip, never on the page.
function Blocked({ label, why, detail, quiet, aria }: { label: string; why: string; detail?: string | null; quiet?: boolean; aria?: string }) {
  return (
    <span className="envop-blocked" title={quiet ? (detail ? `${why} (${detail})` : why) : (detail ?? undefined)}>
      <button className="btn" disabled aria-label={aria}>{label}</button>
      {quiet ? null : <small className="muted">{why}</small>}
    </span>
  );
}

// One operation, on an object (or, for a `new` one, on its list). Its form's
// fields are worked out as it opens, from the graph as it is then. `button`:
// the button's words where not the operation's label ("Change" in a row);
// `aria` its name for a screen reader where the words alone do not say it.
function OperationButton({ op, button, aria, object, g, model, manifests, read, reason, quiet }: { op: EnvOperation; button?: string; aria?: string; object: Opened | null; g: EnvGraph | null; model: EnvModel | null; manifests: Map<string, Manifest>; read: boolean; reason: string | null; quiet: boolean }) {
  const words = button ?? op.label;
  const verb = verbOf(manifests, op.manager, op.verb);
  if (reason) return <Blocked label={words} why={reason} detail={operationDetail(op, verb, read)} quiet={quiet} aria={aria} />;
  const filled = fillOperation(op, object, verb);
  if ("missing" in filled) return <Blocked label={words} why={filled.missing} aria={aria} />;
  const what = object ? objectLabel({ name: object.name, displayName: object.displayName ?? null }) : null;
  const title = what ? `${op.label}: ${what}` : op.label;
  const steps = () => {
    const opened = object && object.id ? { id: object.id, name: object.name, displayName: object.displayName ?? null } : null;
    const f = fieldForm(op, opened, g, model, filled.initial);
    // A form with fields is the administrator's to fill in first: its preview waits for them.
    const waits = Object.keys(f.labels).length > 0;
    return [{ title, bin: op.manager, verb: op.verb, fixed: filled.fixed, initial: filled.initial, plain: true, labels: f.labels, choices: f.choices, suggest: f.suggest, suggestNotes: f.suggestNotes, placeholders: f.placeholders, descriptions: f.descriptions, multiple: f.multiple, derive: f.derive, ...(waits ? { previewOnOpen: false } : {}) }];
  };
  return <OperateButton label={words} title={title} ariaLabel={aria} kind={verb?.destructive ? "danger" : undefined} steps={steps} />;
}

// A manager's rows: what is set, its value now, its button ("Change", or each
// operation's label where several share the row).
function NowRows({ rows, button }: { rows: NowRow[]; button: (op: EnvOperation, words?: string, aria?: string) => ReactNode }) {
  return (
    <ul className="env-now">
      {rows.map((r) => (
        <li key={r.title} className="env-now-row">
          <div className="env-now-what">
            <span className="env-now-title">{r.title}</span>
            {r.value.map((v, i) => (
              <span key={i} className={`env-now-value${r.unread ? " muted" : ""}`}>{v}</span>
            ))}
          </div>
          <div className="env-now-ops">{r.ops.map((op) => (r.ops.length === 1 ? button(op, "Change", `Change ${r.title.charAt(0).toLowerCase()}${r.title.slice(1)}`) : button(op)))}</div>
        </li>
      ))}
    </ul>
  );
}

const sentence = (why: string): string => `${why.charAt(0).toUpperCase()}${why.slice(1)}: none of these can run.`;

/** Operations on one object (null: the `new` ones of a list), by manager:
 *  on an object, the rows of what is set now with their buttons, then the
 *  plain buttons. A reason every one of them shares is said once at the top;
 *  one every operation of a manager shares, once under its name; any other
 *  beside its button. `wrap` draws a manager's group (a Section on a module's
 *  page); by default its name over its rows and buttons, or the buttons alone
 *  for one unnamed group. */
export function Operations({ groups, object, g, model, wrap }: { groups: { manager: string; ops: EnvOperation[] }[]; object: Opened | null; g: EnvGraph | null; model: EnvModel | null; wrap?: (manager: string, body: ReactNode) => ReactNode }) {
  const me = useMe();
  const { byName, read } = useManifests();
  const may = canOperate(me);
  const reasons = new Map(groups.flatMap((grp) => grp.ops.map((op) => [op, operationReason(op, object, verbOf(byName, op.manager, op.verb), read, may, model)] as const)));
  // What is behind a reason said once over several buttons: each one's, for the tooltip.
  const behind = (ops: EnvOperation[]): string | undefined => [...new Set(ops.map((op) => (may ? operationDetail(op, verbOf(byName, op.manager, op.verb), read) : null)).filter((d): d is string => !!d))].join("; ") || undefined;
  const all = sharedReason([...reasons.values()]);
  const body = (grp: { manager: string; ops: EnvOperation[] }) => {
    const mine = all ? null : sharedReason(grp.ops.map((op) => reasons.get(op) ?? null));
    const quiet = all !== null || (mine !== null && groups.length > 1);
    const now = isGraphObject(object) ? nowGroups([grp], object, g, model)[0] : { rows: [], plain: grp.ops };
    const button = (op: EnvOperation, words?: string, aria?: string) => (
      <OperationButton key={`${op.manager} ${op.verb} ${op.label}`} op={op} button={words} aria={aria} object={object} g={g} model={model} manifests={byName} read={read} reason={reasons.get(op) ?? null} quiet={quiet} />
    );
    return (
      <>
        {mine && groups.length > 1 ? <p className="muted small env-opwhy" title={behind(grp.ops)}>{sentence(mine)}</p> : null}
        {now.rows.length ? <NowRows rows={now.rows} button={button} /> : null}
        {now.plain.length ? <div className="toolbar env-ops">{now.plain.map((op) => button(op))}</div> : null}
      </>
    );
  };
  if (groups.length === 0) return null;
  return (
    <>
      {all ? <p className="muted small env-opwhy" title={behind(groups.flatMap((grp) => grp.ops))}>{sentence(all)}</p> : null}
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
  return <OperateButton label={label} title={`${component}: ${verb.verb}`} kind={verb.destructive ? "danger" : undefined} steps={[{ title: `${component}: ${verb.verb}`, plain: true, bin: component, verb: verb.verb }]} />;
}

// ── a team's people with their roles (ADR-057 T2) ───────────────────────

/** A team's page: a table of its people with the roles they hold there, each
 *  with Change roles and Take out of the team, the manager's own `team member`
 *  verb filled in for that person. Adding someone is the operation of the
 *  model ("Add a member with roles") above it. */
export function TeamPeople({ team, g, model }: { team: Opened & { id: string; class: string }; g: EnvGraph; model: EnvModel | null }) {
  const { byName } = useManifests();
  const people = teamPeople(g, team.id);
  const op = model?.operations.find((x) => x.on === team.class && x.verb === "team member") ?? null;
  const verb = op ? verbOf(byName, op.manager, op.verb) : null;
  const steps = (title: string, initial: Values) => () => {
    if (!op) return [];
    const opened = { id: team.id, name: team.name, displayName: team.displayName ?? null };
    const filled = fillOperation(op, team, verb);
    const f = fieldForm(op, opened, g, model, "missing" in filled ? {} : filled.initial);
    return [{ title, bin: op.manager, verb: op.verb, fixed: "missing" in filled ? [team.name] : filled.fixed, initial, plain: true, labels: f.labels, choices: f.choices, suggest: f.suggest, suggestNotes: f.suggestNotes, placeholders: f.placeholders, descriptions: f.descriptions, multiple: f.multiple, hide: ["--remove"] }];
  };
  return (
    <>
      <h3>People and their roles</h3>
      {people.length === 0 ? <p className="muted small">Nobody is in this team yet.</p> : null}
      {people.length ? (
      <div className="table-scroll">
      <table className="table compact small">
        <thead>
          <tr>
            <th>Person</th>
            <th>Roles here</th>
            <th />
          </tr>
        </thead>
        <tbody>
          {people.map(({ person, roles }) => {
            const who = objectLabel(person);
            const names = roles.map((r) => (typeof r === "string" ? r : r.role));
            const part = roles.find((r): r is { role: string; for: string } => typeof r !== "string")?.for;
            return (
              <tr key={person.id}>
                <td>{who}</td>
                <td>{heldWords(roles)}</td>
                <td>
                  {op ? (
                    <>
                      <OperateButton label="Change roles" title={`Roles of ${who} in ${objectLabel(team as EnvGraphObject)}`} ariaLabel={`Change the roles of ${who}`} steps={steps(`Roles of ${who}`, { "@person": person.name, "--roles": names.length ? names.join(",") : "none", ...(part ? { "--for": part } : {}) })} />{" "}
                      <OperateButton label="Take out of the team" kind="danger" title={`Take ${who} out of ${objectLabel(team as EnvGraphObject)}`} ariaLabel={`Take ${who} out of the team`} steps={() => steps(`Take ${who} out`, { "@person": person.name, "--remove": true })().map((s) => ({ ...s, hide: [] }))} />
                    </>
                  ) : null}
                </td>
              </tr>
            );
          })}
        </tbody>
      </table>
      </div>
      ) : null}
    </>
  );
}
