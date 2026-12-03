// envwizard.tsx — a wizard a Stack manager declares (ADR-056 D1), opened as a
// dialog from the Wizards page (envwizards.tsx; its address is
// /wizards/<path>): its answers, asked once, then the checklist of its steps.
// The answers are a draft in this browser until a step is applied; whether a
// step is done is read from the Environment CMDB every time (the server's
// GET /api/v1/cmdb/wizards/<path>), so the wizard resumes after a reload, or
// for anyone who opens it with the same answers. Each step's run is a job: the
// shared operate flow with its preview, then apply.

import { ChangeEvent, useEffect, useState } from "react";
import { useRead } from "./api";
import { EnvGraph, objectLabel } from "./envcmdbgraph";
import { EnvWizard, EnvWizardAnswer, fillTemplate, stackLabel } from "./envmodel";
import { OperateButton } from "./operate";
import { Dot, ReadState, Section } from "./ui";
import { Wizard } from "./wizard";

interface Row { value: string; with: string[] }
type Answer = string | string[] | boolean | Row[];
type Answers = Record<string, Answer>;

const rowsIn = (v: Answer | undefined): Row[] => (Array.isArray(v) ? v.filter((r): r is Row => typeof r === "object" && r !== null && "value" in r) : []);

interface StepRun { each: string | null; values: Record<string, string> | null; missing: string[]; done: boolean | null; makes: string | null; waits?: string | null }
// stack, manager, waits: absent from a server older than steps of other Stacks.
interface StepState { id: string; title: string; about: string | null; stack?: string | null; manager?: string | null; verb: string | null; waits?: string | null; labels?: Record<string, string>; applies: boolean; optional: boolean; runs: StepRun[]; done: boolean }
interface WizardState { manager: string; answered: boolean; missing: string[]; invalid: { answer: string; why: string }[]; steps: StepState[]; next: string | null; finished: boolean; problems: string[] }

const draftKey = (path: string): string => `tappaas-wizard:${path}`;

function loadDraft(path: string): Answers {
  try {
    const raw = window.localStorage.getItem(draftKey(path));
    return raw ? (JSON.parse(raw) as Answers) : {};
  } catch {
    return {};
  }
}

// The values an answer may pick from: the objects of its classes, and its fixed values.
function choicesOf(a: EnvWizardAnswer, g: EnvGraph | null): { value: string; label: string }[] {
  const out: { value: string; label: string }[] = Object.entries(a.also).map(([value, label]) => ({ value, label }));
  for (const c of a.choose) {
    for (const o of g?.objects ?? []) {
      if (o.class !== c.class || o.placeholder) continue;
      if (!Object.entries(c.where).every(([k, v]) => String(o.attributes[k] ?? "") === v)) continue;
      const value = fillTemplate(c.value, o);
      if (value !== null) out.push({ value, label: objectLabel(o) });
    }
  }
  return out;
}

const asked = (a: EnvWizardAnswer, answers: Answers): boolean =>
  !a.when || Object.entries(a.when).every(([k, want]) => {
    const v = answers[k];
    const vs = v === true ? ["yes"] : Array.isArray(v) ? v.map((x) => (typeof x === "string" ? x : x.value)) : v ? String(v).split(",") : [];
    return want === "*" ? vs.length > 0 : vs.includes(want);
  });

// A rows answer (ADR-056 D2): one line per object it may pick, and for each the
// column's values; an object with none is not in the answer.
function RowsField({ a, value, set, g }: { a: EnvWizardAnswer; value: Answer | undefined; set: (v: Answer) => void; g: EnvGraph | null }) {
  const col = a.rows!;
  const label = a.label ?? a.name;
  const rows = rowsIn(value);
  const choices = choicesOf(a, g);
  const has = (obj: string, v: string): boolean => rows.find((r) => r.value === obj)?.with.includes(v) ?? false;
  const put = (obj: string, vs: string[]): void => {
    const rest = rows.filter((r) => r.value !== obj);
    const at = rows.findIndex((r) => r.value === obj);
    if (!vs.length) return set(rest);
    const next = [...rest];
    next.splice(at < 0 ? next.length : at, 0, { value: obj, with: vs });
    set(next);
  };
  const toggle = (obj: string, v: string, on: boolean): void => {
    const cur = rows.find((r) => r.value === obj)?.with ?? [];
    const next = on ? [...cur, v] : cur.filter((x) => x !== v);
    put(obj, Object.keys(col.also).filter((x) => next.includes(x))); // in the column's order
  };
  // A value in words for its checkbox: release-manager → Release manager.
  const said = (v: string): string => (v.charAt(0).toUpperCase() + v.slice(1)).replace(/-/g, " ");
  return (
    <div className="form-row" role="group" aria-label={label}>
      <span>{label}</span>
      {choices.length ? (
        <div className="env-rows">
          {choices.map((c) => (
            <div key={c.value} className="env-row" role="group" aria-label={`${c.label}: ${col.label ?? col.name}`}>
              <b className="env-row-name">{c.label}</b>
              {col.multiple ? (
                <div className="form-pick">
                  {Object.entries(col.also).map(([v, words]) => (
                    <label key={v} className="form-check" title={words}>
                      <input type="checkbox" checked={has(c.value, v)} onChange={(e: ChangeEvent<HTMLInputElement>) => toggle(c.value, v, e.target.checked)} />
                      <span>{said(v)}</span>
                    </label>
                  ))}
                </div>
              ) : (
                <select aria-label={`${c.label}: ${col.label ?? col.name}`} value={rows.find((r) => r.value === c.value)?.with[0] ?? ""} onChange={(e: ChangeEvent<HTMLSelectElement>) => put(c.value, e.target.value ? [e.target.value] : [])}>
                  <option value="">not in it</option>
                  {Object.entries(col.also).map(([v, words]) => (
                    <option key={v} value={v}>
                      {words}
                    </option>
                  ))}
                </select>
              )}
            </div>
          ))}
        </div>
      ) : (
        <small className="muted">Nothing to pick from yet.</small>
      )}
      {a.hint ? <small className="muted">{a.hint}</small> : null}
      {col.multiple ? <small className="muted">{Object.entries(col.also).map(([v, words]) => `${said(v)}: ${words.charAt(0).toLowerCase()}${words.slice(1)}`).join(" · ")}</small> : null}
    </div>
  );
}

function AnswerField({ a, value, set, g }: { a: EnvWizardAnswer; value: Answer | undefined; set: (v: Answer) => void; g: EnvGraph | null }) {
  const label = a.label ?? a.name;
  const id = `wz-${a.name}`;
  const choices = choicesOf(a, g);
  if (a.rows) return <RowsField a={a} value={value} set={set} g={g} />;
  if (a.kind === "switch") {
    return (
      <label className="form-check">
        <input type="checkbox" checked={value === true} onChange={(e: ChangeEvent<HTMLInputElement>) => set(e.target.checked)} />
        <span>{label}</span>
        {a.hint ? <small className="muted">{a.hint}</small> : null}
      </label>
    );
  }
  if (a.multiple && choices.length && !a.free) {
    const picked = new Set(Array.isArray(value) ? (value as unknown[]).filter((x): x is string => typeof x === "string") : []);
    return (
      <div className="form-row" role="group" aria-label={label}>
        <span>{label}</span>
        <div className="form-pick">
          {choices.map((c) => (
            <label key={c.value} className="form-check">
              <input type="checkbox" checked={picked.has(c.value)} onChange={(e: ChangeEvent<HTMLInputElement>) => set(e.target.checked ? [...picked, c.value] : [...picked].filter((x) => x !== c.value))} />
              <span>{c.label}</span>
            </label>
          ))}
        </div>
        {a.hint ? <small className="muted">{a.hint}</small> : null}
      </div>
    );
  }
  if (choices.length && !a.free) {
    return (
      <label className="form-row" htmlFor={id}>
        <span>{label}</span>
        <select id={id} value={typeof value === "string" ? value : ""} onChange={(e: ChangeEvent<HTMLSelectElement>) => set(e.target.value)}>
          <option value="">choose…</option>
          {choices.map((c) => (
            <option key={c.value} value={c.value}>
              {c.label}
            </option>
          ))}
        </select>
        {a.hint ? <small className="muted">{a.hint}</small> : null}
      </label>
    );
  }
  const text = Array.isArray(value) ? value.map((x) => (typeof x === "string" ? x : x.value)).join(", ") : typeof value === "string" ? value : "";
  return (
    <label className="form-row" htmlFor={id}>
      <span>{label}</span>
      <input id={id} type="text" value={text} list={choices.length ? `${id}-list` : undefined}
        onChange={(e: ChangeEvent<HTMLInputElement>) => set(a.multiple ? e.target.value.split(",").map((s) => s.trim()).filter(Boolean) : e.target.value)} />
      {choices.length ? (
        <datalist id={`${id}-list`}>
          {choices.map((c) => (
            <option key={c.value} value={c.value}>
              {c.label}
            </option>
          ))}
        </datalist>
      ) : null}
      {a.hint ? <small className="muted">{a.multiple ? `${a.hint} (several: separate them with commas)` : a.hint}</small> : null}
    </label>
  );
}

// A step's button: its verb, run by its own Stack's manager (the wizard's, or
// another Stack's), or why there is none.
function RunButton({ w, s, r, label }: { w: EnvWizard; s: StepState; r: StepRun; label: (a: string) => string }) {
  if (!s.verb) return null;
  const bin = s.manager === undefined ? w.manager : s.manager;
  if (!bin) return <small className="muted">The {stackLabel(s.stack ?? "")} Stack's manager is not installed in this environment: this step is done there, and ticks here once it is.</small>;
  if (r.values === null) return <small className="muted">needs {r.missing.map((m) => label(m.replace(/^answers\./, ""))).join(", ")} first</small>;
  const title = r.each ? `${s.title}: ${r.each}` : s.title;
  return <OperateButton label={r.each ? `Do it for ${r.each}` : "Do it"} title={title} steps={[{ title, bin, verb: s.verb, fixed: [], initial: r.values, labels: s.labels, plain: true }]} />;
}

// The wizard itself: what it asks, then its steps, each ticked from the CMDB.
function EnvWizardBody({ w }: { w: EnvWizard }) {
  const path = w.path;
  const g = useRead<EnvGraph>("cmdb/graph", 60_000).env?.data ?? null;
  const [answers, setAnswers] = useState<Answers>(() => loadDraft(path));
  // Defaults, once, where nothing was typed.
  useEffect(() => {
    const missing = w.answers.filter((a) => a.default !== null && !a.rows && answers[a.name] === undefined);
    if (missing.length) setAnswers((cur) => ({ ...cur, ...Object.fromEntries(missing.map((a) => [a.name, a.multiple ? a.default!.split(",") : a.default!])) }));
  }, [w]); // eslint-disable-line react-hooks/exhaustive-deps
  useEffect(() => {
    try {
      window.localStorage.setItem(draftKey(path), JSON.stringify(answers));
    } catch {
      // a browser that keeps nothing asks again
    }
  }, [path, answers]);
  const st = useRead<WizardState>(`cmdb/wizards/${path}?answers=${encodeURIComponent(JSON.stringify(answers))}`, 15_000);
  const state = st.env?.data ?? null;
  const set = (name: string) => (v: Answer) => setAnswers((cur) => ({ ...cur, [name]: v }));
  const byName = new Map(w.answers.map((a) => [a.name, a]));
  return (
    <div className="env-wizard">
      {w.about ? <p>{w.about}</p> : null}
      {w.pages.map((p) => (
        // A page the wizard names is headed by its title ("Who leaves"); its answers on no page of their own: "What to set up".
        <Section key={p.title} title={w.pages.length > 1 || p.title !== w.title ? p.title : "What to set up"}>
          <div className="form env-answers">
            {p.answers.map((n) => byName.get(n)).filter((a): a is EnvWizardAnswer => !!a && asked(a, answers)).map((a) => (
              <AnswerField key={a.name} a={a} value={answers[a.name]} set={set(a.name)} g={g} />
            ))}
          </div>
          {state && !state.answered ? (
            <p className="muted small">
              {state.missing.length ? `Still to answer: ${state.missing.map((m) => byName.get(m)?.label ?? m).join(", ")}. ` : ""}
              {state.invalid.map((x) => x.why).join(" ")}
            </p>
          ) : null}
        </Section>
      ))}
      <Section title={state?.finished ? "Set up" : "The steps"}>
        <ReadState env={st.env} failure={st.failure} what="what this wizard has made" />
        {state?.problems.length ? <div className="readstate readstate-warn" role="status">{state.problems.join(" ")}</div> : null}
        {state ? (
          <ol className="env-health">
            {state.steps.map((s) => (
              <li key={s.id}>
                <div className="env-health-head">
                  <span className="env-step-name">
                    <Dot level={!s.applies ? "skip" : s.done ? "pass" : s.id === state.next ? "warn" : "unknown"} title={s.done ? "done" : s.applies ? "not done yet" : "does not apply"} />
                    <b>{s.title}</b>
                  </span>
                  <span className="muted">{!s.applies ? "does not apply to these answers" : s.done ? "done" : s.waits && s.id === state.next ? "waiting" : s.runs.length > 1 ? `${s.runs.filter((r) => r.done).length} of ${s.runs.length} done` : "not done yet"}{s.optional ? " · may be left out" : ""}</span>
                </div>
                {s.about ? <p className="muted small">{s.about}</p> : null}
                {s.applies && !s.done && s.waits ? <p className="small">Waiting for {s.waits}.</p> : null}
                {s.applies && !s.done && s.verb ? (
                  <ul className="attention">
                    {s.runs.filter((r) => r.done !== true).map((r, i) => (
                      <li key={r.each ?? i}>
                        {r.makes ? <span>Will make: {r.makes}. </span> : null}
                        {s.id === state.next && state.answered ? <RunButton w={w} s={s} r={r} label={(n) => byName.get(n)?.label ?? n} /> : <small className="muted">{state.answered ? "after the steps before it" : "once the answers are complete"}</small>}
                      </li>
                    ))}
                  </ul>
                ) : null}
              </li>
            ))}
          </ol>
        ) : null}
        {state?.finished ? <p>Every step is done: it is set up.</p> : null}
      </Section>
    </div>
  );
}

// The dialog: the wizard keeps its answers in this browser and reads what is
// done from the CMDB, so closing it loses nothing. A step runs in its own
// pop-up over this one (operate.tsx), which asks before it closes on a job.
export function EnvWizardDialog({ w, onClose }: { w: EnvWizard; onClose: () => void }) {
  return (
    <Wizard title={w.title} onClose={onClose}>
      <EnvWizardBody key={w.path} w={w} />
    </Wizard>
  );
}
