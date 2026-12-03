// stepform.tsx — a step of a flow and its form, built from the verb's manifest
// (its positionals and declared options): what operate.tsx and flows.tsx show
// above the button. A disruption (--force, --allow-disruption, --yes) is a
// checkbox that names its consequence.

import { MouseEvent, ReactNode, createContext, useEffect, useMemo, useState } from "react";
import { useVerb } from "./api";
import { ArgvStep, FieldKind, Flow, Values, applyDerived, buildArgv, fieldKind, formParts, missingFields, placeholderOf, prefillValues, tomorrow, writeMarkOf } from "./argv";
import { Job, ManifestVerb } from "./types";

export interface Step extends ArgvStep {
  title: string;
  verb: string; // the manifest verb's name
  initial?: Values;
  hide?: string[]; // options (and disruptions) not offered here
  only?: string[]; // offer only these options (and the disruptions)
  choices?: Record<string, string[]>; // offered values, by "@name" or flag
  suggest?: Record<string, string[]>; // values offered beside free text, by "@name" or flag
  suggestNotes?: Record<string, Record<string, string>>; // a suggested or offered value's note, by "@name" or flag, then value
  multiple?: string[]; // of the fields with choices or suggestions, those where several may be picked: one value, joined with commas
  derive?: Record<string, string>; // a field proposed from another as it is typed (a display name from a name), by target then source
  labels?: Record<string, string>;
  plain?: boolean; // an operation in the operator's own words (the Environment Console's): its labels in the page's type, its title not repeated under the pop-up's
  descriptions?: Record<string, ReactNode>; // an option's text in the wizard's words, in place of the verb's help, by flag (by "@name": under a positional)
  placeholders?: Record<string, string>; // an example in place of the help's <arg>, by "@name" or flag
  kinds?: Record<string, FieldKind>; // a calendar in place of text, by "@name" or flag (an arg of <date> is one already)
  asides?: Record<string, ReactNode>; // shown under an option's input, by "@name" or flag (a link to add what the dropdown lacks)
  render?: (values: Values, set: (v: Values) => void, verb: ManifestVerb) => ReactNode; // a change form of its own, its name rows included
  note?: ReactNode;
  blocked?: string; // why the change cannot run yet (a name still missing): the button waits, and says this
  button?: string; // the button's words, in the wizard's own ("Declare tappaas4")
  failed?: string; // said before why it failed ("tappaas4 was not declared")
  flow?: Flow; // how it runs, where the verb's preview does not say it (argv.ts stepFlow)
  runOnOpen?: boolean; // a read that is this stage's result: it runs as the step opens
  previewOnOpen?: boolean; // false: a plan's preview waits for the form (it is the operator's to fill in first)
  // Above the button: what the change does (fields.tsx: the change classes of
  // the fields being changed, in the operator's words).
  previewNote?: (values: Values) => ReactNode;
  after?: (job: Job) => ReactNode; // shown once the step's job has finished (a config to download)
  // A bar over the apply while it runs, from the job's output so far (the
  // stick write's percent lines): null until the output says where it is.
  progress?: (output: string) => { pct: number; text: string } | null;
  // Values the assistant opened the form with (open_console): positionals and
  // options by name, merged in once the verb's manifest is read; a field form
  // takes the fields among them (PrefillContext).
  prefill?: Values;
}

// The assistant's values for the field form of the step that renders it.
export const PrefillContext = createContext<Values | null>(null);

// What Apply will run: the argv with the applying flag (or without the dry run).
export function applyForm(verb: ManifestVerb | null, argv: string[]): string[] {
  if (verb?.preview.kind === "apply-flag" && !writeMarkOf(verb, argv) && !argv.includes(verb.preview.flag)) return [...argv, verb.preview.flag];
  return argv;
}

// A calendar. A date box cannot show a placeholder, so one that has one stays a
// text box until it is focused and empty again; a click opens the calendar.
function DateField({ kind, hint, value, set }: { kind: FieldKind; hint?: string; value: string; set: (v: string) => void }) {
  const [focused, setFocused] = useState(false);
  const open = (e: MouseEvent<HTMLInputElement>) => {
    try {
      e.currentTarget.showPicker();
    } catch {
      // Not a date box yet, or a browser without it: the box itself still works.
    }
  };
  return <input type={hint && !focused && !value ? "text" : "date"} placeholder={hint} min={kind === "future-date" ? tomorrow(new Date()) : undefined} value={value} onFocus={() => setFocused(true)} onBlur={() => setFocused(false)} onClick={open} onChange={(e) => set(e.target.value)} />;
}

// Several of the offered values, one checkbox each, kept as one value joined
// with commas (a verb's --groups a,b). `free`: others may be typed beside them.
function MultiPick({ offered, notes, free, value, set }: { offered: string[]; notes?: Record<string, string>; free: boolean; value: string; set: (v: string) => void }) {
  const parts = value.split(",").map((x) => x.trim()).filter(Boolean);
  const picked = parts.filter((p) => offered.includes(p));
  const typed = parts.filter((p) => !offered.includes(p));
  const join = (ps: string[], t: string[]) => set([...ps, ...t].join(","));
  return (
    <div className="form-pick">
      {offered.map((c) => (
        <label key={c} className="form-check">
          <input type="checkbox" checked={picked.includes(c)} onChange={(e) => join(e.target.checked ? offered.filter((x) => x === c || picked.includes(x)) : picked.filter((x) => x !== c), typed)} />
          <span>{notes?.[c] ?? c}</span>
        </label>
      ))}
      {free ? <input type="text" placeholder={offered.length ? "others, separated by commas" : "separated by commas"} value={typed.join(",")} onChange={(e) => join(picked, e.target.value.split(","))} /> : null}
    </div>
  );
}

// part: "all" is the positionals, the options and the disruptions. A step with
// a form of its own (fields.tsx: the name rows, then the fields) shows "bottom"
// below it: the verb's options that are not fields under "Options", then the
// disruptions.
function VerbForm({ step, verb, values, set: setRaw, part = "all" }: { step: Step; verb: ManifestVerb; values: Values; set: (v: Values) => void; part?: "all" | "bottom" }) {
  const set = (v: Values): void => setRaw(step.derive ? applyDerived(values, v, step.derive) : v);
  // A plain step names every value in words, an option it leaves unset too ("--valid-for": "Valid for").
  const words = (k: string) => { const w = k.replace(/^(--|@)/, "").replace(/-/g, " "); return w.charAt(0).toUpperCase() + w.slice(1); };
  const label = (k: string, fallback: string) => step.labels?.[k] ?? (step.plain ? words(k) : fallback);
  // A flag stands in the command font; a plain step's names are the page's own words.
  const named = (_k: string): string | undefined => (step.plain ? undefined : "mono");
  const { names: pos, options: opts, disruptions } = formParts(step, verb);
  const field = (key: string, arg0: string | null, choices: string[] | null, repeatable: boolean) => {
    const offered = step.choices?.[key] ?? choices;
    const arg = step.placeholders?.[key] ?? placeholderOf(arg0);
    const v = values[key];
    const kind = fieldKind(step.kinds, key, arg0);
    if (step.multiple?.includes(key) && (offered || step.suggest?.[key])) {
      return <MultiPick offered={offered ?? step.suggest![key]} notes={step.suggestNotes?.[key]} free={!offered} value={typeof v === "string" ? v : Array.isArray(v) ? v.join(",") : ""} set={(x) => set({ ...values, [key]: x })} />;
    }
    if (offered) {
      return (
        <select value={typeof v === "string" ? v : ""} onChange={(e) => set({ ...values, [key]: e.target.value })}>
          <option value="">{step.placeholders?.[key] ? `— ${step.placeholders[key]}` : "—"}</option>
          {offered.map((c) => (
            <option key={c} value={c}>{step.suggestNotes?.[key]?.[c] ?? c}</option>
          ))}
        </select>
      );
    }
    if (kind) return <DateField kind={kind} hint={step.placeholders?.[key]} value={typeof v === "string" ? v : ""} set={(d) => set({ ...values, [key]: d })} />;
    const hints = step.suggest?.[key];
    if (hints) {
      const id = `suggest-${key.replace(/[^a-z0-9]/gi, "")}`;
      return (
        <>
          <input type="text" list={id} placeholder={arg ? `${arg} — choose or type` : "choose or type"} value={typeof v === "string" ? v : ""} onChange={(e) => set({ ...values, [key]: e.target.value })} />
          <datalist id={id}>
            {hints.map((h) => (
              <option key={h} value={h} label={step.suggestNotes?.[key]?.[h]} />
            ))}
          </datalist>
        </>
      );
    }
    if (repeatable) {
      return (
        <textarea rows={2} placeholder={`${arg ?? "value"} — one per line`} value={Array.isArray(v) ? v.join("\n") : ""} onChange={(e) => set({ ...values, [key]: e.target.value.split("\n") })} />
      );
    }
    return <input type="text" placeholder={arg ?? ""} value={typeof v === "string" ? v : ""} onChange={(e) => set({ ...values, [key]: e.target.value })} />;
  };
  const top = part === "all";
  // A field of several checkboxes is a group of them, not one label's control.
  // (A call, not a component: a component made here would be new each render,
  // and the field typed in would lose its focus.)
  const row = (k: string, children: ReactNode) =>
    step.multiple?.includes(k) ? <div key={k} className="form-row" role="group" aria-label={label(k, k)}>{children}</div> : <label key={k} className="form-row">{children}</label>;
  const optionRows = opts.map((o) =>
    o.takesValue ? (
      row(o.flag, <>
        <span className={named(o.flag)}>{label(o.flag, o.flag)}</span>
        {field(o.flag, o.arg, o.choices, o.repeatable)}
        {(step.descriptions?.[o.flag] ?? o.description) ? <small className="muted">{step.descriptions?.[o.flag] ?? o.description}</small> : null}
        {step.asides?.[o.flag] ? <small>{step.asides[o.flag]}</small> : null}
      </>)
    ) : (
      <label key={o.flag} className="form-check">
        <input type="checkbox" checked={values[o.flag] === true} onChange={(e) => set({ ...values, [o.flag]: e.target.checked })} />
        <span className={named(o.flag)}>{label(o.flag, o.flag)}</span> <small className="muted">{step.descriptions?.[o.flag] ?? o.description}</small>
      </label>
    ),
  );
  return (
    <div className="form">
      {top && pos.map((p) => (
        row(`@${p.name}`, <>
          <span>{label(`@${p.name}`, p.name)}{p.optional ? "" : " *"}</span>
          {field(`@${p.name}`, `<${p.name}>`, null, false)}
          {step.descriptions?.[`@${p.name}`] ? <small className="muted">{step.descriptions[`@${p.name}`]}</small> : null}
        </>)
      ))}
      {part === "all" ? optionRows : null}
      {part === "bottom" && optionRows.length ? (
        <fieldset className="options">
          <legend>Options</legend>
          {optionRows}
        </fieldset>
      ) : null}
      {/* A field form (fields.tsx) lists the fields themselves. */}
      {part === "all" && verb.open && !step.render ? (
        <label className="form-row">
          <span>more options</span>
          <textarea rows={3} placeholder={"one per line: --flag value\n(see the verb's --help)"} value={Array.isArray(values["@extra"]) ? values["@extra"].join("\n") : ""} onChange={(e) => set({ ...values, "@extra": e.target.value.split("\n") })} />
          {verb.details ? <small className="muted mono wrap">{verb.details}</small> : null}
        </label>
      ) : null}
      {disruptions.length ? (
        <fieldset className="disruptions">
          <legend>Disruption — only if you mean it</legend>
          {disruptions.map((d) => (
            <label key={d.flag} className="form-check">
              <input type="checkbox" checked={values[d.flag] === true} onChange={(e) => set({ ...values, [d.flag]: e.target.checked })} />
              <span className="mono">{d.flag}</span> <small>{d.consequence}</small>
            </label>
          ))}
        </fieldset>
      ) : null}
    </div>
  );
}

// A step's form values: its initial ones, then the assistant's (step.prefill)
// merged in once the verb's manifest says which are positionals and options.
export function useStepValues(step: Step, verb: ManifestVerb | null): [Values, (v: Values) => void, boolean] {
  const [values, setValues] = useState<Values>(step.initial ?? {});
  const [prefilled, setPrefilled] = useState(false);
  useEffect(() => {
    if (!verb || !step.prefill || prefilled) return;
    const pre = prefillValues(step, verb, step.prefill, step.render !== undefined, step.only);
    setValues((v) => ({ ...v, ...pre }));
    setPrefilled(true);
  }, [verb]);
  return [values, setValues, !step.prefill || prefilled];
}

// The change form of a step, from the verb's manifest: its own form
// (step.render) with the verb's other options below, or the verb's form.
// StepView's, and a wizard's that runs the step with one button (Add node's declare).
export function StepForm({ step, verb, values, set }: { step: Step; verb: ManifestVerb; values: Values; set: (v: Values) => void }) {
  return step.render ? (
    <>
      <PrefillContext.Provider value={step.prefill ?? null}>{step.render(values, set, verb)}</PrefillContext.Provider>
      <VerbForm step={step} verb={verb} values={values} set={set} part="bottom" />
    </>
  ) : (
    <VerbForm step={step} verb={verb} values={values} set={set} />
  );
}

// What a step's flow needs of its form: the verb's manifest (null until read),
// the values, the argv they make, and whether the operator has touched them.
export interface StepFormState {
  step: Step;
  verb: ManifestVerb | null;
  values: Values;
  set: (v: Values) => void;
  argv: string[];
  fresh: boolean; // as it opened: a preview or a check may run by itself
  waits: string | null; // why it cannot run yet
}
export function useStepForm(step: Step): StepFormState {
  const verb = useVerb(step.bin, step.verb);
  const [values, setValues, settled] = useStepValues(step, verb);
  const [touched, setTouched] = useState(false);
  const argv = useMemo(() => buildArgv(step, verb, values), [step, verb, values]);
  const lacks = verb && !step.render ? missingFields(step, verb, values, argv) : [];
  const set = (v: Values) => {
    setTouched(true);
    setValues(v);
  };
  return { step, verb, values, set, argv, fresh: settled && !touched, waits: step.blocked ?? (lacks.length ? `fill in ${lacks.join(", ")} first` : null) };
}
