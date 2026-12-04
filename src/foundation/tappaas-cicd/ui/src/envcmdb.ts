// envcmdb.ts — what the Environment Console reads of the Environment CMDB on
// its env-control (ADR-054 D13), with the console's reader token, and of the
// Stack managers' models beside it. Nothing here knows a class: the model is
// the managers' data. Served:
//
//   the model     the classes each installed manager declares (its own, and
//                 the stubs it refers to), the relations between them, and the
//                 operations each offers on an object of a class (its
//                 cmdb-model.json's `operations`, which the CMDB does not read)
//                 and the lists it declares as menu entries of its own (`lists`)
//   the graph     every live object, with its attributes, and every relation
//   a record      one object's attributes, relations, events and history (the
//                 site console's CI panel shaping, cipanel.ts)
//   the sweep     the managers' last report and drift
//   the modules   foundation.module as last reported, with when (the Health page's fallback)
//
// Reads only; a change is a manager's verb, run as a job.

import type { Finding, NotDecided } from "../../lib/ts/src/stack-rules";
import { FindingView, findingViews, readManagers } from "./envhealth";
import { Answers, EnvWizard, WizardState, parseWizard, wizardState } from "./envwizard";
import { CmdbView } from "../../lib/ts/src/stack-rules";
import { existsSync, readFileSync, readdirSync } from "fs";
import { join } from "path";
import { CiHistoryRow, CiRecord, ciHistory, ciRecord } from "./cipanel";
import { Cmdb, CmdbClassRow, CmdbHealth, CmdbObject, CmdbRelationRow } from "./cmdb";

type Obj = Record<string, unknown>;

/** An Environment class name: the Stack, a dot, the class (`home.library`), or `object`. */
export const ENV_CLASS = /^[a-z][a-z0-9-]{0,31}(\.[a-z][a-z0-9-]{0,63})?$/;
export const OBJECT_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

export interface EnvSweepManager {
  component: string;
  time: string | null;
  report: { rc: number; output: string };
  drift: { rc: number; items: { instance?: string; item?: string; desired?: unknown; actual?: unknown }[] | null };
  /** From a manager whose drift --json is version 2 (ADR-055 D13): its findings,
   *  the rules it could not decide, what it could not reach. */
  findings?: Finding[];
  notDecided?: NotDecided[];
  unreached?: string[];
}

export interface EnvSweep {
  started: string | null;
  ended: string | null;
  failed: string[];
  managers: EnvSweepManager[];
}

export interface EnvGraphObject {
  id: string;
  class: string;
  name: string;
  displayName: string | null;
  placeholder: boolean;
  attributes: Obj; // as the CMDB answers them, without its placeholder mark
}

export interface EnvGraphRelation {
  id: string;
  type: string;
  from: string; // an object's id
  to: string;
  attributes?: Record<string, unknown>; // its own, where it has any (the roles held on a team membership)
}

// A relation a Stack manager's model declares: its type between two classes.
export interface EnvDeclared {
  type: string;
  from: string; // a class
  to: string;
  description: string | null;
  cardinality: string | null;
  manager: string;
}

export interface EnvGraph {
  objects: EnvGraphObject[];
  relations: EnvGraphRelation[];
  declared: EnvDeclared[];
}

// A class as the console shows it: its words, whose it is, what it holds.
export interface EnvModelClass {
  name: string;
  label: string | null;
  description: string | null;
  stack: string; // the prefix before the dot
  owner: string | null; // the Stack manager that declares it as its own; null: only a stub, its manager not installed
  fields: EnvClassField[]; // the attributes its owner's model declares
  objects: number; // live objects of it
  placeholders: number; // of which stand in for an object not reported yet
}

// An attribute a class's model declares, as the console shows it.
export interface EnvClassField {
  name: string;
  label?: string | null; // in plain words, where the name does not say it
  hidden?: boolean; // recorded, not shown
  unit?: "bytes" | null; // a size: shown as 20 GB (design §9)
  description: string | null;
}

// Where the value an operation changes is read, and how it reads (design §9).
export interface EnvNow {
  from: { relation: string; class: string; where: Record<string, string> } | null; // null: the opened object itself
  show: string | null; // each object's words: {name}, {label}, {attributes.<field>}
  fields: string[]; // in place of show: these attributes, each with its label
  none: string | null; // the words when there is nothing
  title: string | null; // the row's name, where not the operation's label; one title, one row
}

// An operation a manager offers on an object of a class (design §3).
export interface EnvOperation {
  manager: string;
  on: string; // the class
  verb: string; // the manager's verb, as its manifest names it
  label: string; // the button's words
  args: string[]; // leading positionals, from the object: {name}, {attributes.<field>}
  values: Record<string, string>; // other values from the object, by flag or @positional
  where: Record<string, string>; // offered only on objects whose attributes match
  new: boolean; // makes a new object of the class: offered on the list
  fields: Record<string, EnvField>; // its form's fields in words, and what to pick from (design §7), by flag or @positional
  now: EnvNow | null; // what it changes, as set now (design §9); null: a plain button
}

// Where a field's values come from: the objects of a class (design §7).
export interface EnvFieldSource {
  class: string;
  value: string; // what an object puts in the field: {name}, {attributes.<field>}, words around them
  related: string | null; // only objects joined to the object the operation is opened on by this relation, either way
  where: Record<string, string>; // only objects whose attributes match
}

// A field of an operation's form, as the manager names it.
export interface EnvField {
  label: string | null; // its name in words, in place of the verb's own
  hint: string | null; // an example or a short explanation under it
  choose: EnvFieldSource[];
  also: Record<string, string>; // fixed values offered beside the objects, each with its words
  multiple: boolean; // several may be picked, joined with commas
  free: boolean; // a value that is not offered may be typed too
  from: string | null; // proposed from another field as it is typed ("@name": a display name from a name), still editable
}

// A list a manager declares (design §11): a menu entry of its own, the page
// at /lists/<path> listing objects of these classes, in this order.
export interface EnvList {
  manager: string;
  stack: string | null; // the manager's Stack: the menu's heading where several managers declare lists
  title: string; // the menu entry and the page's heading
  path: string; // the address segment
  classes: string[];
  about: string | null; // one sentence under the heading
  where: Record<string, string>; // only objects whose attributes match (the groups of kind team)
}

// A role a Stack's model names (ADR-057 D3): two Stacks naming the same role
// mean the same role; the foundation-manager makes it, not the install.
export interface EnvStackRole {
  name: string;
  label: string | null;
  about: string | null;
  managers: string[]; // the managers whose models name it
}

export interface EnvModel {
  roles: EnvStackRole[]; // the roles the installed managers' models name
  wizards: EnvWizard[]; // the installed managers' wizards, in the managers' order, after their lists in the menu
  classes: EnvModelClass[];
  declared: EnvDeclared[];
  operations: EnvOperation[];
  lists: EnvList[]; // the installed managers' lists, checked against the model and each other
  managers: string[]; // the installed managers whose models were read
  problems: { component: string; error: string }[]; // the models (or parts of them) left out, and why
  objects: number;
  changes: number;
}

// One manager's model file, as read.
export interface ModelFile {
  manager: string;
  stack?: string | null; // its descriptor's Stack: a wizard's step of that Stack is run by this manager
  own: { name: string; label: string | null; description: string | null; fields: EnvClassField[] }[];
  stubs: string[];
  declared: EnvDeclared[];
  operations: EnvOperation[];
  lists: EnvList[]; // well formed; the classes and paths are checked against the others in envModel
  roles?: { name: string; label: string | null; about: string | null }[]; // the roles its Stack uses
  wizards?: EnvWizard[]; // its wizards (ADR-056), well formed; paths checked against the others in envModel
  skipped: string[]; // operations (or their fields) left out, and why
}

const isPlaceholder = (o: CmdbObject): boolean => o.attributes?.placeholder === true || o.attributes?.placeholder === "true";
const str = (v: unknown): string | null => (typeof v === "string" ? v : null);
const stackOf = (cls: string): string => (cls.includes(".") ? cls.slice(0, cls.indexOf(".")) : cls);

const VERB = /^[a-z][a-z0-9-]*( [a-z][a-z0-9-]*){0,3}$/;
const RELATION = /^[a-z][a-z0-9-]{0,63}$/;
const VALUE_KEY = /^(--[a-z0-9][a-z0-9-]*|@[A-Za-z0-9|:_-]+)$/;
// A template's only placeholders: the object's name, one of its attributes.
const TEMPLATE_HOLE = /\{([^{}]*)\}/g;
const HOLE = /^(name|attributes\.[A-Za-z0-9_-]+)$/;

function templateError(t: string): string | null {
  for (const m of t.matchAll(TEMPLATE_HOLE)) if (!HOLE.test(m[1])) return `{${m[1]}} is neither {name} nor {attributes.<field>}`;
  return null;
}

const isMap = (v: unknown): v is Obj => !!v && typeof v === "object" && !Array.isArray(v);
const FIELD = /^[A-Za-z0-9_-]{1,64}$/;
// A `now`'s `show` may also name the object as people read it.
const SHOW_HOLE = /^(name|label|attributes\.[A-Za-z0-9_-]+)$/;

/** A `where`: attribute to value, each value as words; or why not. */
function parseWhere(raw: unknown, at: string): Record<string, string> | string {
  if (raw === undefined) return {};
  if (!isMap(raw)) return `${at} is not an object`;
  const where: Record<string, string> = {};
  for (const [k, v] of Object.entries(raw)) {
    if (!["string", "number", "boolean"].includes(typeof v)) return `${at}.${k} is not a value`;
    where[k] = String(v);
  }
  return where;
}

/** One entry of an operation's `fields` (design §7), checked: the field, or
 *  why it was left out. `isNew`: the operation makes a new object, so there
 *  is nothing for `related` to start from. */
export function parseField(raw: unknown, isNew = false): EnvField | string {
  if (!isMap(raw)) return "not an object";
  const text = (k: "label" | "hint", max: number): string | null | false => {
    if (raw[k] === undefined) return null;
    const t = str(raw[k])?.trim();
    return t && t.length <= max ? t : false;
  };
  const label = text("label", 60);
  if (label === false) return "label is not a short text";
  const hint = text("hint", 160);
  if (hint === false) return "hint is not a short text";
  const choose: EnvFieldSource[] = [];
  if (raw.choose !== undefined) {
    if (!Array.isArray(raw.choose)) return "choose is not a list";
    for (const [i, c] of raw.choose.entries()) {
      const at = `choose ${i + 1}`;
      if (!isMap(c)) return `${at} is not an object`;
      const cls = str(c.class);
      if (!cls || !ENV_CLASS.test(cls) || !cls.includes(".")) return `${at}: class ${JSON.stringify(c.class ?? null)} is not a class`;
      const value = c.value === undefined ? "{name}" : str(c.value);
      if (value === null || value === "") return `${at}: value is not a word`;
      const e = templateError(value);
      if (e) return `${at}: ${e}`;
      if (c.related !== undefined && (typeof c.related !== "string" || !RELATION.test(c.related))) return `${at}: related ${JSON.stringify(c.related)} is not a relation`;
      if (c.related !== undefined && isNew) return `${at}: a new object is joined to nothing yet (related)`;
      const where = parseWhere(c.where, `${at}: where`);
      if (typeof where === "string") return where;
      choose.push({ class: cls, value, related: typeof c.related === "string" ? c.related : null, where });
    }
  }
  const also: Record<string, string> = {};
  if (raw.also !== undefined) {
    if (!isMap(raw.also)) return "also is not an object";
    for (const [k, v] of Object.entries(raw.also)) {
      if (!k.trim() || typeof v !== "string" || !v.trim()) return `also.${k} is not a value with its words`;
      also[k] = v.trim();
    }
  }
  for (const k of ["multiple", "free"] as const) if (raw[k] !== undefined && typeof raw[k] !== "boolean") return `${k} is not true or false`;
  if (raw.from !== undefined && (typeof raw.from !== "string" || !/^(--[a-z][a-z0-9-]*|@[a-z][a-z0-9-]*)$/.test(raw.from))) return "from is not another field (a flag or @positional)";
  return { label, hint, choose, also, multiple: raw.multiple === true, free: raw.free === true, from: typeof raw.from === "string" ? raw.from : null };
}

/** An operation's `now` (design §9), checked: where the value it changes is
 *  read, or why it was left out. `isNew`: the object is not there yet, so
 *  nothing is set. Only `title` (no show, no fields): the operation joins the
 *  row of another with that title. */
export function parseNow(raw: unknown, isNew = false): EnvNow | string {
  if (!isMap(raw)) return "not an object";
  if (isNew) return "a new object has nothing set yet";
  const known = new Set(["from", "show", "fields", "none", "title"]);
  const odd = Object.keys(raw).find((k) => !known.has(k));
  if (odd) return `${odd} is not one of from, show, fields, none, title`;
  let from: EnvNow["from"] = null;
  if (raw.from !== undefined) {
    if (!isMap(raw.from)) return "from is not an object";
    const relation = str(raw.from.relation);
    if (!relation || !RELATION.test(relation)) return `from: relation ${JSON.stringify(raw.from.relation ?? null)} is not a relation`;
    const cls = str(raw.from.class);
    if (!cls || !ENV_CLASS.test(cls) || !cls.includes(".")) return `from: class ${JSON.stringify(raw.from.class ?? null)} is not a class`;
    const where = parseWhere(raw.from.where, "from: where");
    if (typeof where === "string") return where;
    from = { relation, class: cls, where };
  }
  let show: string | null = null;
  if (raw.show !== undefined) {
    show = str(raw.show);
    if (!show || !show.trim() || show.length > 120) return "show is not a short text";
    for (const m of show.matchAll(TEMPLATE_HOLE)) if (!SHOW_HOLE.test(m[1])) return `show: {${m[1]}} is not {name}, {label} or {attributes.<field>}`;
  }
  const fields: string[] = [];
  if (raw.fields !== undefined) {
    if (!Array.isArray(raw.fields) || raw.fields.length === 0 || raw.fields.some((f) => typeof f !== "string" || !FIELD.test(f))) return "fields is not a list of attributes";
    fields.push(...(raw.fields as string[]));
  }
  if (show !== null && fields.length) return "show and fields both: one of them";
  const text = (k: "none" | "title", max: number): string | null | false => {
    if (raw[k] === undefined) return null;
    const t = str(raw[k])?.trim();
    return t && t.length <= max ? t : false;
  };
  const none = text("none", 80);
  if (none === false) return "none is not a short text";
  const title = text("title", 60);
  if (title === false) return "title is not a short text";
  if (show === null && !fields.length) {
    if (!title) return "neither show nor fields: nothing to read";
    if (from || none) return "from or none without show or fields: nothing to read";
  }
  return { from, show, fields, none, title };
}

/** A class field's `unit`: the ones the console can show; or why not. */
export function parseUnit(raw: unknown): "bytes" | null | string {
  if (raw === undefined || raw === null) return null;
  return raw === "bytes" ? "bytes" : `unit ${JSON.stringify(raw)} is not one the console knows (bytes)`;
}

/** One entry of a model's `operations`, checked: the operation, or why it
 *  was left out. A malformed field leaves the operation in, without that
 *  field's words: why goes to `notes`. */
export function parseOperation(manager: string, raw: unknown, notes: string[] = []): EnvOperation | string {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return "not an object";
  const r = raw as Obj;
  const on = str(r.on);
  if (!on || !ENV_CLASS.test(on) || !on.includes(".")) return `on: ${JSON.stringify(r.on ?? null)} is not a class`;
  const verb = str(r.verb);
  if (!verb || !VERB.test(verb)) return `verb: ${JSON.stringify(r.verb ?? null)} is not a verb`;
  const label = str(r.label)?.trim();
  if (!label || label.length > 60) return `${verb} on ${on}: no label`;
  const args: string[] = [];
  if (r.args !== undefined) {
    if (!Array.isArray(r.args) || r.args.some((a) => typeof a !== "string")) return `${verb} on ${on}: args is not a list of words`;
    args.push(...(r.args as string[]));
  }
  const values: Record<string, string> = {};
  if (r.values !== undefined) {
    if (!r.values || typeof r.values !== "object" || Array.isArray(r.values)) return `${verb} on ${on}: values is not an object`;
    for (const [k, v] of Object.entries(r.values as Obj)) {
      if (!VALUE_KEY.test(k) || typeof v !== "string") return `${verb} on ${on}: values.${k} is not a flag or @positional with a word`;
      values[k] = v;
    }
  }
  const where = parseWhere(r.where, "where");
  if (typeof where === "string") return `${verb} on ${on}: ${where}`;
  if (r.new !== undefined && typeof r.new !== "boolean") return `${verb} on ${on}: new is not true or false`;
  const isNew = r.new === true;
  for (const t of [...args, ...Object.values(values)]) {
    const e = templateError(t);
    if (e) return `${verb} on ${on}: ${e}`;
    if (isNew && t.includes("{")) return `${verb} on ${on}: a new object has nothing to fill ${t} from`;
  }
  const fields: Record<string, EnvField> = {};
  if (r.fields !== undefined && !isMap(r.fields)) notes.push(`${label} (${verb} on ${on}): fields is not an object, left out`);
  for (const [k, fv] of Object.entries(isMap(r.fields) ? r.fields : {})) {
    const f = VALUE_KEY.test(k) ? parseField(fv, isNew) : "not a flag or @positional";
    if (typeof f === "string") notes.push(`${label} (${verb} on ${on}): field ${k} left out: ${f}`);
    else fields[k] = f;
  }
  let now: EnvNow | null = null;
  if (r.now !== undefined) {
    const n = parseNow(r.now, isNew);
    if (typeof n === "string") notes.push(`${label} (${verb} on ${on}): now left out: ${n}`);
    else now = n;
  }
  return { manager, on, verb, label, args, values, where, new: isNew, fields, now };
}

/** A list's address segment: lower case letters, digits and hyphens. */
export const LIST_PATH = /^[a-z0-9](?:[a-z0-9-]{0,38}[a-z0-9])?$/;
/** The Environment Console's own pages: a list may not take their names. */
export const BUILT_IN_PAGES = ["stacks", "users", "modules", "health", "activity", "lists", "cmdb"];

/** One entry of a model's `lists` (design §11), checked on its own: the list,
 *  or why it was left out. Whether its classes are installed and its path is
 *  free of the other managers' is for envModel. */
export function parseList(manager: string, stack: string | null, raw: unknown): EnvList | string {
  if (!isMap(raw)) return "not an object";
  const title = str(raw.title)?.trim();
  if (!title || title.length > 40) return "title is not a short text";
  const path = str(raw.path);
  if (!path || !LIST_PATH.test(path)) return `"${title}": path ${JSON.stringify(raw.path ?? null)} is not lower case letters, digits and hyphens`;
  if (BUILT_IN_PAGES.includes(path)) return `"${title}": path ${path} is one of the console's own pages`;
  if (!Array.isArray(raw.classes) || raw.classes.length === 0) return `"${title}": classes is not a list of classes`;
  const classes: string[] = [];
  for (const c of raw.classes) {
    if (typeof c !== "string" || !ENV_CLASS.test(c) || !c.includes(".")) return `"${title}": ${JSON.stringify(c)} is not a class`;
    if (classes.includes(c)) return `"${title}": ${c} is listed twice`;
    classes.push(c);
  }
  let about: string | null = null;
  if (raw.about !== undefined) {
    about = str(raw.about)?.trim() || null;
    if (!about || about.length > 160) return `"${title}": about is not one short sentence`;
  }
  const where = parseWhere(raw.where, `"${title}": where`);
  if (typeof where === "string") return where;
  const odd = Object.keys(raw).find((k) => !["title", "path", "classes", "about", "where"].includes(k));
  if (odd) return `"${title}": ${odd} is not one of title, path, classes, about, where`;
  return { manager, stack, title, path, classes, about, where };
}

/** Each installed manager's model, from its descriptor.json and the
 *  cmdb-model.json it names. A manager whose files cannot be read has none
 *  here; an operation that is malformed is left out, and said. */
export function readModelFiles(stackDir: string | null): ModelFile[] {
  if (!stackDir || !existsSync(stackDir)) return [];
  const out: ModelFile[] = [];
  for (const comp of readdirSync(stackDir).sort()) {
    let d: Obj;
    let m: Obj;
    try {
      d = JSON.parse(readFileSync(join(stackDir, comp, "descriptor.json"), "utf8")) as Obj;
      if (typeof d.cmdbModel !== "string" || d.cmdbModel.includes("..")) continue;
      m = JSON.parse(readFileSync(join(stackDir, comp, d.cmdbModel), "utf8")) as Obj;
    } catch {
      continue; // not a manager's directory, or its model unreadable: nothing declared
    }
    const manager = String(d.component ?? comp);
    const f: ModelFile = { manager, stack: str(d.stack), own: [], stubs: [], declared: [], operations: [], lists: [], skipped: [] };
    const classes = m.classes && typeof m.classes === "object" ? (m.classes as Record<string, unknown>) : {};
    for (const [name, raw] of Object.entries(classes)) {
      if (!ENV_CLASS.test(name) || !raw || typeof raw !== "object") continue;
      const c = raw as Obj;
      if (c.stub !== undefined) {
        f.stubs.push(name);
        continue;
      }
      const fields = c.fields && typeof c.fields === "object" ? Object.entries(c.fields as Record<string, unknown>) : [];
      f.own.push({
        name,
        label: str(c.label),
        description: str(c.description),
        fields: fields.map(([fname, raw]): EnvClassField => {
          const fv = isMap(raw) ? raw : {};
          let unit = parseUnit(fv.unit);
          if (unit !== null && unit !== "bytes") {
            f.skipped.push(`class ${name}, field ${fname}: ${unit}, left out`);
            unit = null;
          }
          return { name: fname, label: str(fv.label), hidden: fv.hidden === true, unit, description: str(fv.description) };
        }),
      });
    }
    const relations = m.relations && typeof m.relations === "object" ? (m.relations as Record<string, Obj>) : {};
    for (const [type, r] of Object.entries(relations)) {
      for (const e of Array.isArray(r?.ends) ? (r.ends as unknown[]) : []) {
        if (!Array.isArray(e) || typeof e[0] !== "string" || typeof e[1] !== "string") continue;
        f.declared.push({ type, from: e[0], to: e[1], description: str(r.description), cardinality: str(r.cardinality), manager });
      }
    }
    for (const [i, raw] of (Array.isArray(m.operations) ? (m.operations as unknown[]) : []).entries()) {
      const notes: string[] = [];
      const op = parseOperation(manager, raw, notes);
      if (typeof op === "string") f.skipped.push(`operation ${i + 1} left out: ${op}`);
      else f.operations.push(op);
      f.skipped.push(...notes.map((n) => `operation ${i + 1}, ${n}`));
    }
    if (m.lists !== undefined && !Array.isArray(m.lists)) f.skipped.push("lists is not a list, left out");
    for (const [i, raw] of (Array.isArray(m.lists) ? (m.lists as unknown[]) : []).entries()) {
      const l = parseList(manager, str(d.stack), raw);
      if (typeof l === "string") f.skipped.push(`list ${i + 1} left out: ${l}`);
      else f.lists.push(l);
    }
    if (m.wizards !== undefined && !Array.isArray(m.wizards)) f.skipped.push("wizards is not a list, left out");
    for (const [i, raw] of (Array.isArray(m.wizards) ? (m.wizards as unknown[]) : []).entries()) {
      const w = parseWizard(manager, str(d.stack), raw);
      if (typeof w === "string") f.skipped.push(`wizard ${i + 1} left out: ${w}`);
      else (f.wizards ??= []).push(w);
    }
    if (m.roles !== undefined && !Array.isArray(m.roles)) f.skipped.push("roles is not a list, left out");
    for (const [i, raw] of (Array.isArray(m.roles) ? (m.roles as unknown[]) : []).entries()) {
      const r = isMap(raw) ? raw : {};
      if (typeof r.name !== "string" || !/^[a-z0-9][a-z0-9-]{0,40}$/.test(r.name)) f.skipped.push(`role ${i + 1} left out: a name in small letters, digits and dashes`);
      else (f.roles ??= []).push({ name: r.name, label: str(r.label), about: str(r.about) });
    }
    out.push(f);
  }
  return out;
}

/** The relations the installed Stack managers' models declare. */
export function readDeclared(stackDir: string | null): EnvDeclared[] {
  return readModelFiles(stackDir).flatMap((f) => f.declared);
}

/** The model as the console shows it: the CMDB's classes and who owns each,
 *  joined with what the managers' model files declare. A manager whose model
 *  the CMDB left out contributes nothing here: it is among the problems. */
export function envModel(rows: (CmdbClassRow & { label?: string | null; description?: string | null })[], health: CmdbHealth, objects: CmdbObject[], files: ModelFile[]): EnvModel {
  const owners = health.owners ?? {};
  const refused = new Set((health.modelProblems ?? []).map((p) => p.component));
  const used = files.filter((f) => !refused.has(f.manager));
  const count = new Map<string, { n: number; p: number }>();
  for (const o of objects) {
    const c = count.get(o.class) ?? { n: 0, p: 0 };
    c.n++;
    if (isPlaceholder(o)) c.p++;
    count.set(o.class, c);
  }
  const ownBy = new Map<string, { manager: string; c: ModelFile["own"][number] }>();
  for (const f of used) for (const c of f.own) if (!ownBy.has(c.name)) ownBy.set(c.name, { manager: f.manager, c });
  const row = new Map(rows.map((r) => [r.name, r]));
  // A class the CMDB keeps for its history and no installed model has any more
  // (a manager renamed or dropped it) is left out once no object of it is live.
  const stubbed = new Set(used.flatMap((f) => f.stubs));
  const dropped = (name: string): boolean => !ownBy.has(name) && !stubbed.has(name) && !count.has(name);
  const names = new Set([...rows.map((r) => r.name).filter((n) => !dropped(n)), ...ownBy.keys(), ...stubbed]);
  names.delete("object");
  const classes = [...names]
    .map((name): EnvModelClass => {
      const r = row.get(name);
      const own = ownBy.get(name);
      const c = count.get(name) ?? { n: 0, p: 0 };
      return {
        name,
        label: r?.label ?? own?.c.label ?? null,
        description: r?.description ?? own?.c.description ?? null,
        stack: stackOf(name),
        owner: owners[name] ?? own?.manager ?? null,
        fields: own?.c.fields ?? [],
        objects: c.n,
        placeholders: c.p,
      };
    })
    .sort((a, b) => a.name.localeCompare(b.name));
  const problems = [...(health.modelProblems ?? []), ...used.flatMap((f) => f.skipped.map((error) => ({ component: f.manager, error })))];
  // The lists: a class no installed model has is left out of its list (a list
  // left with none is left out), as is a path an earlier manager's list took.
  const known = new Set(used.flatMap((f) => [...f.own.map((c) => c.name), ...f.stubs]));
  const taken = new Map<string, string>();
  const lists: EnvList[] = [];
  for (const l of used.flatMap((f) => f.lists)) {
    const say = (error: string): number => problems.push({ component: l.manager, error });
    const classes = l.classes.filter((c) => known.has(c) || !say(`list "${l.title}": ${c} left out, no installed Stack manager's model has it`));
    const other = taken.get(l.path);
    if (other) say(`list "${l.title}" left out: its path ${l.path} is taken by ${other === l.manager ? "another of its lists" : `a list of ${other}`}`);
    else if (!classes.length) say(`list "${l.title}" left out: none of its classes is installed`);
    else {
      taken.set(l.path, l.manager);
      lists.push({ ...l, classes });
    }
  }
  // The wizards: a path one of the console's pages, a list or an earlier wizard took is left out.
  // A step of another Stack is run by that Stack's installed manager (the first, as for
  // lists); with none installed the step names the Stack and still ticks from its done.
  const stackManager = new Map<string, string>();
  for (const f of used) if (f.stack && !stackManager.has(f.stack)) stackManager.set(f.stack, f.manager);
  const wizards: EnvWizard[] = [];
  for (const w0 of used.flatMap((f) => f.wizards ?? [])) {
    const w: EnvWizard = { ...w0, steps: w0.steps.map((s) => (s.stack ? { ...s, manager: stackManager.get(s.stack) ?? null } : s)) };
    const say = (error: string): number => problems.push({ component: w.manager, error });
    if (BUILT_IN_PAGES.includes(w.path) || w.path === "wizards") say(`wizard "${w.title}" left out: its path ${w.path} is one of the console's own pages`);
    else if (taken.has(w.path) || wizards.some((x) => x.path === w.path)) say(`wizard "${w.title}" left out: its path ${w.path} is taken`);
    else wizards.push(w);
  }
  const roles = new Map<string, EnvStackRole>();
  for (const f of used) for (const r of f.roles ?? []) {
    const had = roles.get(r.name) ?? { name: r.name, label: r.label, about: r.about, managers: [] };
    had.managers.push(f.manager);
    had.label ??= r.label;
    had.about ??= r.about;
    roles.set(r.name, had);
  }
  return {
    roles: [...roles.values()].sort((a, b) => a.name.localeCompare(b.name)),
    wizards,
    classes,
    declared: used.flatMap((f) => f.declared),
    operations: used.flatMap((f) => f.operations),
    lists,
    managers: used.map((f) => f.manager),
    problems,
    objects: Number(health.objects ?? objects.length),
    changes: Number(health.changes ?? 0),
  };
}

/** Every live object and relation. A relation whose end is not among the
 *  objects (ended between the two reads) is left out. */
export function envGraph(objects: CmdbObject[], relations: CmdbRelationRow[], declared: EnvDeclared[]): EnvGraph {
  const objs = objects.map((o): EnvGraphObject => {
    const { placeholder: _p, ...attributes } = o.attributes ?? {};
    return { id: o.id, class: o.class, name: o.name, displayName: o.displayName ?? null, placeholder: isPlaceholder(o), attributes };
  });
  const ids = new Set(objs.map((o) => o.id));
  const rels = relations
    .filter((r) => ids.has(r.from?.id) && ids.has(r.to?.id))
    .map((r) => ({ id: String(r.id), type: r.type, from: r.from.id, to: r.to.id, ...(r.attributes && Object.keys(r.attributes).length ? { attributes: r.attributes } : {}) }));
  return { objects: objs, relations: rels, declared };
}

/** The last sweep, from the files env-stack-sweep writes. A manager's file
 *  that cannot be read is left out; no sweep yet is all nulls. */
export function readSweep(dir: string): EnvSweep {
  const read = (f: string): Obj | null => {
    try {
      return JSON.parse(readFileSync(join(dir, f), "utf8")) as Obj;
    } catch {
      return null;
    }
  };
  const s = read("sweep.json");
  const files = existsSync(dir) ? readdirSync(dir).filter((f) => f.endsWith(".json") && f !== "sweep.json").sort() : [];
  const managers = files
    .map(read)
    .filter((m): m is Obj => m !== null && typeof m.component === "string")
    .map((m) => {
      const rep = (m.report ?? {}) as Obj;
      const dri = (m.drift ?? {}) as Obj;
      return {
        component: String(m.component),
        time: typeof m.time === "string" ? m.time : null,
        report: { rc: Number(rep.rc ?? -1), output: String(rep.output ?? "") },
        drift: { rc: Number(dri.rc ?? -1), items: Array.isArray(dri.items) ? (dri.items as EnvSweepManager["drift"]["items"]) : null },
        ...(dri.version === 2
          ? { findings: Array.isArray(dri.findings) ? (dri.findings as Finding[]) : [], notDecided: Array.isArray(dri.notDecided) ? (dri.notDecided as NotDecided[]) : [], unreached: Array.isArray(dri.unreached) ? (dri.unreached as unknown[]).map(String) : [] }
          : {}),
      };
    });
  return {
    started: typeof s?.started === "string" ? s.started : null,
    ended: typeof s?.ended === "string" ? s.ended : null,
    failed: Array.isArray(s?.failed) ? (s!.failed as unknown[]).map(String) : [],
    managers,
  };
}

/** The reads, against the Environment CMDB and the stack directory. */
export class EnvCmdbReads {
  constructor(
    private readonly cmdb: Cmdb,
    private readonly sweepDir: string,
    private readonly now: () => number = Date.now,
    private readonly stackDir: string | null = null,
  ) {}

  async model(): Promise<EnvModel> {
    const [rows, health, objects] = await Promise.all([this.cmdb.classes(), this.cmdb.health(), this.cmdb.query({})]);
    return envModel(rows, health, objects, readModelFiles(this.stackDir));
  }

  async graph(): Promise<EnvGraph> {
    const [objects, relations] = await Promise.all([this.cmdb.query({}), this.cmdb.relations({})]);
    return envGraph(objects, relations, readDeclared(this.stackDir));
  }

  async record(id: string): Promise<CiRecord> {
    return ciRecord(await this.cmdb.show(id), this.now());
  }

  async history(id: string): Promise<CiHistoryRow[]> {
    return ciHistory(await this.cmdb.history(id));
  }

  sweep(): EnvSweep {
    return readSweep(this.sweepDir);
  }

  /** A wizard's state (ADR-056 D3): with these answers, what is made. */
  async wizard(path: string, answers: Answers, environment: string, verbs: (manager: string) => string[] | null): Promise<(WizardState & { manager: string; problems: string[] }) | null> {
    const [objects, relations, health] = await Promise.all([this.cmdb.query({}), this.cmdb.relations({}), this.cmdb.health()]);
    const w = envModel([], health, objects, readModelFiles(this.stackDir)).wizards.find((x) => x.path === path);
    if (!w) return null;
    const view = new CmdbView(
      objects.map((o) => ({ id: o.id, class: o.class, name: o.name, label: o.displayName ?? undefined, attributes: o.attributes ?? {} })),
      relations.map((r) => ({ type: r.type, from: r.from.id, to: r.to.id, attributes: r.attributes ?? {} })),
    );
    const problems: string[] = [];
    for (const s of w.steps) {
      if (!s.verb || !s.manager) continue;
      const known = verbs(s.manager);
      if (known && !known.includes(s.verb)) problems.push(`step ${s.id}: ${s.manager} has no verb ${s.verb}`);
    }
    return { ...wizardState(w, answers, environment, view), manager: w.manager, problems };
  }

  /** The Stack rules' findings (ADR-055 D12), worst first, rendered now. */
  async findings(): Promise<FindingView[]> {
    return findingViews(await this.cmdb.query({}), this.stackDir ? readManagers(this.stackDir, this.sweepDir) : []);
  }

  /** The Environment's modules as the foundation-manager last reported them
   *  (foundation.module), with when: what the Health page shows when the site
   *  cannot be asked. Placeholders are left out. */
  async modules(): Promise<RecordedModule[]> {
    return (await this.cmdb.query({ class: "foundation.module" }))
      .filter((o) => o.class === "foundation.module" && !isPlaceholder(o))
      .map((o) => ({ name: o.name, attributes: o.attributes ?? {}, lastSeen: o.lastSeen ?? null }));
  }
}

export interface RecordedModule {
  name: string;
  attributes: Obj;
  lastSeen: string | null;
}
