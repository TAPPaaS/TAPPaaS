// envwizard.ts — a Stack manager's wizards (ADR-056 D1): read from its model
// file (`wizards`), checked, and their state derived from the Environment CMDB.
// A wizard is an ordered checklist over Stack managers' verbs: its own manager's,
// and another Stack's where a step names it (`stack`, W2: the console orders
// the steps, no manager calls another). Each step is a job with its preview and
// apply, run by the console's operate flow. A step that `waits` is someone
// else's (the site's administrator, the person being set up): it says who, may
// offer a verb that helps meanwhile, and ticks when its `done` holds. Its answers
// are a draft in the browser until a step is applied; a step is done when its
// `done` holds in the CMDB (ADR-055 D4's match), so a wizard resumes after a
// reload with nothing stored here.
//
// Not yet: `makes` and reopening on an object, Run all, secrets, `rows`, asking
// the site for a module, the check at the end.

import { CmdbView, Match, anyHolds } from "../../lib/ts/src/stack-rules";
import { EnvField, parseField } from "./envcmdb";

type Obj = Record<string, unknown>;

export interface EnvAnswer extends EnvField {
  name: string;
  default: string | null; // may be a template over earlier answers
  pattern: string | null;
  required: boolean;
  kind: "text" | "choice" | "switch";
  when: Record<string, string> | null; // asked only when these answers have these values ("*": any value)
}

export interface EnvWizardDone {
  class: string;
  absent: boolean; // done when no object matches: a person gone, a membership ended
  name: string | null;
  attr: Record<string, string>;
  related: { relation: string; walk: "outbound" | "inbound"; to: { class: string | null; name: string | null; attr: Record<string, string> } }[];
}

export interface EnvWizardStep {
  id: string;
  title: string;
  about: string | null;
  stack: string | null; // another Stack whose manager has the verb; null: the wizard's own manager
  manager: string | null; // the manager that runs it: the wizard's, or the installed one of that Stack (null: none installed, or no verb)
  verb: string | null; // null only for a step that waits and offers nothing to do meanwhile
  waits: string | null; // whom the step waits for, a sentence template; it ticks when done holds
  values: Record<string, string>; // by flag or "@positional", templates
  each: string | null; // an answer with several values: the step runs once per value
  when: Record<string, string> | null;
  optional: boolean;
  done: EnvWizardDone[] | null; // done when any of these holds
  makes: string | null;
}

export interface EnvWizard {
  manager: string;
  stack: string | null;
  title: string;
  path: string;
  about: string | null;
  makes: string | null;
  answers: EnvAnswer[];
  pages: { title: string; answers: string[] }[];
  steps: EnvWizardStep[];
}

const WIZ_PATH = /^[a-z0-9][a-z0-9-]{0,40}$/;
const STEP_ID = /^[a-z][a-z0-9-]{0,30}$/;
const ANSWER = /^[a-z][A-Za-z0-9-]{0,30}$/;
const STACK = /^[a-z][a-z0-9-]{0,30}$/;
const CLASS = /^[a-z][a-z0-9-]*\.[a-z][a-z0-9-]*$/;
const PLACEHOLDER = /\{([A-Za-z0-9_.-]+)\}/g;
const isMap = (v: unknown): v is Obj => typeof v === "object" && v !== null && !Array.isArray(v);
const str = (v: unknown): string | null => (typeof v === "string" ? v : null);

/** The placeholders a template names. */
export const placeholdersOf = (t: string): string[] => [...t.matchAll(PLACEHOLDER)].map((m) => m[1]);

function whenOf(raw: unknown, at: string): Record<string, string> | null | string {
  if (raw === undefined) return null;
  if (!isMap(raw)) return `${at}: when is not an object of answers and values`;
  const out: Record<string, string> = {};
  for (const [k, v] of Object.entries(raw)) {
    if (typeof v !== "string") return `${at}: when.${k} is not a value`;
    out[k] = v;
  }
  return out;
}

/** One wizard of a manager's model (D1), checked; or why it is left out. */
export function parseWizard(manager: string, stack: string | null, raw: unknown): EnvWizard | string {
  if (!isMap(raw)) return "not an object";
  const title = str(raw.title)?.trim();
  if (!title || title.length > 60) return "title is not a short text";
  const path = str(raw.path);
  if (!path || !WIZ_PATH.test(path)) return `"${title}": path ${JSON.stringify(raw.path ?? null)} is not lower case letters, digits and hyphens`;
  const about = raw.about === undefined ? null : str(raw.about)?.trim() || null;
  if (raw.about !== undefined && (!about || about.length > 200)) return `"${title}": about is not one short sentence`;
  const makes = raw.makes === undefined ? null : str(raw.makes);
  if (raw.makes !== undefined && (!makes || !CLASS.test(makes))) return `"${title}": makes is not a class`;
  const odd = Object.keys(raw).find((k) => !["title", "path", "about", "makes", "answers", "pages", "steps", "check"].includes(k));
  if (odd) return `"${title}": ${odd} is not one of title, path, about, makes, answers, pages, steps, check`;

  // Answers (D2).
  if (!isMap(raw.answers)) return `"${title}": answers is not an object`;
  const answers: EnvAnswer[] = [];
  for (const [name, a] of Object.entries(raw.answers)) {
    const at = `"${title}": answer ${name}`;
    if (!ANSWER.test(name)) return `${at}: not a name`;
    if (!isMap(a)) return `${at}: not an object`;
    if (a.kind === "secret") return `${at}: a secret answer is not offered yet`;
    if (a.rows !== undefined) return `${at}: rows are not offered yet`;
    const kind = a.kind === undefined ? "text" : a.kind;
    if (kind !== "text" && kind !== "choice" && kind !== "switch") return `${at}: kind is text, choice or switch`;
    const { default: d, pattern, required, kind: _k, when, ...fieldRaw } = a;
    void _k;
    const f = parseField(fieldRaw, true);
    if (typeof f === "string") return `${at}: ${f}`;
    if (d !== undefined && typeof d !== "string") return `${at}: default is not a value`;
    if (pattern !== undefined) {
      if (typeof pattern !== "string") return `${at}: pattern is not a pattern`;
      try {
        new RegExp(`^(?:${pattern})$`);
      } catch {
        return `${at}: pattern is not a pattern`;
      }
    }
    if (required !== undefined && typeof required !== "boolean") return `${at}: required is not true or false`;
    const w = whenOf(when, at);
    if (typeof w === "string") return w;
    if (kind === "choice" && !Object.keys(f.also).length && !f.choose.length) return `${at}: a choice offers values (also) or objects (choose)`;
    answers.push({ ...f, name, default: typeof d === "string" ? d : null, pattern: typeof pattern === "string" ? pattern : null, required: required !== false, kind, when: w });
  }
  const names = new Set(answers.map((a) => a.name));
  for (const a of answers) for (const k of Object.keys(a.when ?? {})) if (!names.has(k)) return `"${title}": answer ${a.name}: when names no answer ${k}`;

  // Pages.
  const pages: EnvWizard["pages"] = [];
  if (raw.pages !== undefined) {
    if (!Array.isArray(raw.pages)) return `"${title}": pages is not a list`;
    for (const [i, p] of raw.pages.entries()) {
      if (!isMap(p) || !str(p.title)?.trim() || !Array.isArray(p.answers) || !p.answers.every((x) => typeof x === "string" && names.has(x))) return `"${title}": page ${i + 1} is not a title and answers of this wizard`;
      pages.push({ title: String(p.title).trim(), answers: p.answers as string[] });
    }
    const paged = new Set(pages.flatMap((p) => p.answers));
    const loose = [...names].filter((n) => !paged.has(n));
    if (loose.length) return `"${title}": ${loose.join(", ")} on no page`;
  } else pages.push({ title, answers: [...names] });

  // Steps (D4).
  if (!Array.isArray(raw.steps) || raw.steps.length === 0) return `"${title}": steps is not a list of steps`;
  const steps: EnvWizardStep[] = [];
  const used = new Set<string>();
  for (const [i, s] of raw.steps.entries()) {
    const at = `"${title}": step ${i + 1}`;
    if (!isMap(s)) return `${at}: not an object`;
    const id = str(s.id);
    if (!id || !STEP_ID.test(id)) return `${at}: id is not a name`;
    if (steps.some((x) => x.id === id)) return `${at}: id ${id} twice`;
    const st = str(s.title)?.trim();
    if (!st) return `${at}: title is not a text`;
    if (s.stack !== undefined && (typeof s.stack !== "string" || !STACK.test(s.stack))) return `${at}: stack is not a Stack's name`;
    const stepStack = s.stack === undefined || s.stack === stack ? null : String(s.stack);
    if (s.stdin !== undefined) return `${at}: stdin is not offered yet`;
    const waits = s.waits === undefined ? null : str(s.waits)?.trim() || null;
    if (s.waits !== undefined && (!waits || waits.length > 200)) return `${at}: waits is not one short sentence`;
    const verb = s.verb === undefined && waits ? null : str(s.verb)?.trim() || null;
    if (!verb && !waits) return `${at}: verb is not a verb`;
    if (!verb && s.values !== undefined) return `${at}: values without a verb`;
    const values: Record<string, string> = {};
    if (s.values !== undefined) {
      if (!isMap(s.values)) return `${at}: values is not an object`;
      for (const [k, v] of Object.entries(s.values)) {
        if (!/^(--[a-z][a-z0-9-]*|@[a-z][a-z0-9-]*)$/.test(k)) return `${at}: values.${k} is not a flag or @positional`;
        if (typeof v !== "string") return `${at}: values.${k} is not a template`;
        values[k] = v;
      }
    }
    const each = s.each === undefined ? null : str(s.each);
    if (s.each !== undefined && (!each || !names.has(each))) return `${at}: each names no answer`;
    if (each && !answers.find((a) => a.name === each)!.multiple) return `${at}: each names ${each}, which holds one value`;
    const w = whenOf(s.when, at);
    if (typeof w === "string") return w;
    for (const k of Object.keys(w ?? {})) if (!names.has(k)) return `${at}: when names no answer ${k}`;
    let done: EnvWizardDone[] | null = null;
    if (waits && s.done === undefined) return `${at}: a step that waits needs done, which ticks it`;
    const doneList = s.done === undefined ? [] : Array.isArray(s.done) ? s.done : [s.done];
    if (s.done !== undefined && (doneList.length === 0 || doneList.length > 4)) return `${at}: done is one match, or a list of up to four`;
    for (const d of doneList) {
      if (!isMap(d) || !str(d.class) || !CLASS.test(String(d.class))) return `${at}: done is not a class and what to match`;
      const attr: Record<string, string> = {};
      if (d.attr !== undefined) {
        if (!isMap(d.attr)) return `${at}: done.attr is not an object`;
        for (const [k, v] of Object.entries(d.attr)) {
          if (typeof v !== "string") return `${at}: done.attr.${k} is not a template`;
          attr[k] = v;
        }
      }
      const related: EnvWizardDone["related"] = [];
      for (const [j, r] of (Array.isArray(d.related) ? d.related : d.related === undefined ? [] : [null]).entries()) {
        if (!isMap(r) || !str(r.relation)) return `${at}: done.related ${j + 1} is not a relation`;
        const to = isMap(r.to) ? r.to : {};
        const toAttr: Record<string, string> = {};
        if (to.attr !== undefined) {
          if (!isMap(to.attr)) return `${at}: done.related ${j + 1}: to.attr is not an object`;
          for (const [k, v] of Object.entries(to.attr)) {
            if (typeof v !== "string") return `${at}: done.related ${j + 1}: to.attr.${k} is not a template`;
            toAttr[k] = v;
          }
        }
        related.push({ relation: String(r.relation), walk: r.walk === "inbound" ? "inbound" : "outbound", to: { class: str(to.class), name: str(to.name), attr: toAttr } });
      }
      if (d.absent !== undefined && typeof d.absent !== "boolean") return `${at}: done.absent is true or false`;
      (done ??= []).push({ class: String(d.class), absent: d.absent === true, name: d.name === undefined ? null : str(d.name), attr, related });
    }
    const makesT = s.makes === undefined ? null : str(s.makes);
    // Every template names known things: answers, the environment, {each} in a step that runs per value, an earlier step.
    const templates = [...Object.values(values), ...(done ?? []).flatMap((x) => [x.name ?? "", ...Object.values(x.attr), ...x.related.flatMap((r) => [r.to.name ?? "", ...Object.values(r.to.attr)])]), makesT ?? "", waits ?? ""];
    for (const t of templates) {
      for (const p of placeholdersOf(t)) {
        const [root, rest, tail] = p.split(".");
        if (root === "answers" && rest && names.has(rest) && tail === undefined) used.add(rest);
        else if (root === "environment" && rest === undefined) continue;
        else if (root === "each" && rest === undefined && each) continue;
        else if (root === "steps" && steps.some((x) => x.id === rest) && tail === "name") continue;
        else return `${at}: {${p}} is not an answer, {environment}, {each} or an earlier step`;
      }
    }
    if (each) used.add(each);
    for (const k of Object.keys(w ?? {})) used.add(k);
    steps.push({ id, title: st, about: str(s.about), stack: stepStack, manager: stepStack || !verb ? null : manager, verb, waits, values, each, when: w, optional: s.optional === true, done, makes: makesT });
  }
  for (const a of answers) for (const k of Object.keys(a.when ?? {})) used.add(k);
  const unused = [...names].filter((n) => !used.has(n));
  if (unused.length) return `"${title}": ${unused.join(", ")} used by no step`;
  return { manager, stack, title, path, about, makes, answers, pages, steps };
}

// ── its state, from the CMDB ────────────────────────────────────────────

export type Answers = Record<string, string | string[] | boolean>;

/** The values an answer holds, as a list. */
export function valuesOf(v: string | string[] | boolean | undefined): string[] {
  if (v === undefined || v === false || v === "") return [];
  if (v === true) return ["yes"];
  return Array.isArray(v) ? v.filter((x) => x !== "") : String(v).split(",").map((s) => s.trim()).filter(Boolean);
}

export interface FillContext {
  answers: Answers;
  environment: string;
  each?: string;
  steps?: Record<string, string>; // the name each earlier step made
}

/** A template filled in; null when something it names has no value yet. */
export function fill(t: string, c: FillContext): string | null {
  let missing = false;
  const out = t.replace(PLACEHOLDER, (_, p: string) => {
    const [root, rest] = p.split(".");
    let v: string | undefined;
    if (root === "answers") {
      const a = c.answers[rest];
      v = a === undefined ? undefined : typeof a === "boolean" ? (a ? "yes" : "no") : Array.isArray(a) ? a.join(",") : a;
    } else if (root === "environment") v = c.environment;
    else if (root === "each") v = c.each;
    else if (root === "steps") v = c.steps?.[rest];
    if (v === undefined || v === "") missing = true;
    return v ?? "";
  });
  return missing ? null : out;
}

const applies = (when: Record<string, string> | null, answers: Answers): boolean =>
  !when || Object.entries(when).every(([k, want]) => (want === "*" ? valuesOf(answers[k]).length > 0 : valuesOf(answers[k]).includes(want)));

// A value a wizard writes as text, matched as the CMDB may hold it: "false"
// also matches false, "3" also 3.
const lit = (v: string): string | (string | number | boolean)[] =>
  v === "true" ? [v, true] : v === "false" ? [v, false] : /^-?[0-9]+(\.[0-9]+)?$/.test(v) ? [v, Number(v)] : v;

/** A step's `done`, filled in, as ADR-055 D4's match over its class. */
export function doneMatch(d: EnvWizardDone, c: FillContext): Match | null {
  const name = d.name === null ? null : fill(d.name, c);
  if (d.name !== null && name === null) return null;
  const attr: Record<string, string | (string | number | boolean)[]> = {};
  for (const [k, t] of Object.entries(d.attr)) {
    const v = fill(t, c);
    if (v === null) return null;
    attr[k] = lit(v);
  }
  const related = [];
  for (const r of d.related) {
    const to = r.to.name === null ? null : fill(r.to.name, c);
    if (r.to.name !== null && to === null) return null;
    const toAttr: Record<string, string | (string | number | boolean)[]> = {};
    for (const [k, t] of Object.entries(r.to.attr)) {
      const v = fill(t, c);
      if (v === null) return null;
      toAttr[k] = lit(v);
    }
    related.push({ relation: r.relation, walk: r.walk, to: { ...(r.to.class ? { class: r.to.class } : {}), ...(to !== null ? { name: to } : {}), ...(Object.keys(toAttr).length ? { attr: toAttr } : {}) } });
  }
  return { object: { ...(name !== null ? { name } : {}), attr }, related };
}

export interface StepRun {
  each: string | null;
  values: Record<string, string> | null; // the verb's values, filled; null: an answer it needs is missing
  missing: string[]; // what it still needs
  done: boolean | null; // null: it has no done, the console tracks its job
  makes: string | null;
  waits: string | null; // whom it waits for, filled
}

export interface StepState {
  id: string;
  title: string;
  about: string | null;
  stack: string | null;
  manager: string | null;
  verb: string | null;
  waits: string | null; // whom it waits for, filled (the first run's)
  labels: Record<string, string>; // each value's label in words: the answer it is filled from, else its flag or positional spelled out
  applies: boolean;
  optional: boolean;
  runs: StepRun[];
  done: boolean;
}

export interface WizardState {
  path: string;
  title: string;
  answered: boolean; // every answer that is asked and required has a value
  missing: string[]; // the required answers without one
  invalid: { answer: string; why: string }[];
  steps: StepState[];
  next: string | null; // the first step that applies and is not done
  finished: boolean;
}

/** A step's value in words, for its form: the label of the one answer its
 *  template names, else the flag or positional spelled out ("--valid-for":
 *  "Valid for"). A wizard shows no flag. */
export function valueLabel(key: string, template: string, answers: EnvAnswer[]): string {
  // An answer's label only for a value that is that answer alone: "{environment}-{answers.name}-status"
  // is named by its key.
  const m = /^\{answers\.([A-Za-z0-9_]+)\}$/.exec(template.trim());
  const a = m ? answers.find((x) => x.name === m[1]) : undefined;
  if (a) return a.label ?? a.name;
  const words = key.replace(/^(--|@)/, "").replace(/-/g, " ");
  return words.charAt(0).toUpperCase() + words.slice(1);
}

/** What a wizard has made, as the CMDB says now (D3). */
export function wizardState(w: EnvWizard, answers: Answers, environment: string, view: CmdbView): WizardState {
  const asked = w.answers.filter((a) => applies(a.when, answers));
  const missing = asked.filter((a) => a.required && a.kind !== "switch" && valuesOf(answers[a.name]).length === 0).map((a) => a.name);
  const invalid: WizardState["invalid"] = [];
  for (const a of asked) {
    if (!a.pattern) continue;
    for (const v of valuesOf(answers[a.name])) if (!new RegExp(`^(?:${a.pattern})$`).test(v)) invalid.push({ answer: a.name, why: `${v} does not look like ${a.hint ?? a.pattern}` });
  }
  const made: Record<string, string> = {};
  const steps: StepState[] = w.steps.map((s) => {
    const ok = applies(s.when, answers);
    const eachValues = s.each ? valuesOf(answers[s.each]) : [null];
    const runs: StepRun[] = eachValues.map((e) => {
      const c: FillContext = { answers, environment, ...(e !== null ? { each: e } : {}), steps: made };
      const values: Record<string, string> = {};
      const lacking: string[] = [];
      for (const [k, t] of Object.entries(s.values)) {
        const v = fill(t, c);
        if (v === null) lacking.push(...placeholdersOf(t).filter((p) => fill(`{${p}}`, c) === null));
        else values[k] = v;
      }
      const done = s.done ? s.done.some((d) => {
        const m = doneMatch(d, c);
        if (!m) return false;
        return d.absent ? !anyHolds(view, d.class, m) : anyHolds(view, d.class, m);
      }) : null;
      return { each: e, values: lacking.length ? null : values, missing: [...new Set(lacking)], done, makes: s.makes ? fill(s.makes, c) : null, waits: s.waits ? fill(s.waits, c) : null };
    });
    // The name an earlier step made, for {steps.<id>.name}: its @name value.
    const first = runs[0]?.values?.["@name"];
    if (first) made[s.id] = first;
    const done = ok && runs.length > 0 && runs.every((r) => r.done === true);
    return { id: s.id, title: s.title, about: s.about, stack: s.stack, manager: s.manager, verb: s.verb, waits: runs[0]?.waits ?? null, labels: Object.fromEntries(Object.entries(s.values).map(([k, t]) => [k, valueLabel(k, t, w.answers)])), applies: ok, optional: s.optional, runs, done };
  });
  // A step that waits holds the steps after it: a wizard puts what does not
  // need the wait before it.
  const next = steps.find((s) => s.applies && !s.done && !(s.optional && s.runs.every((r) => r.done !== false)))?.id ?? null;
  return {
    path: w.path, title: w.title, answered: missing.length === 0 && invalid.length === 0, missing, invalid, steps, next,
    finished: steps.filter((s) => s.applies && !s.optional).every((s) => s.done),
  };
}
