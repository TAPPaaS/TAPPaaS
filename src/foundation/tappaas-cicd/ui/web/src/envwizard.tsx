// envwizard.tsx — a wizard a Stack manager declares (ADR-056 D1), opened as a
// dialog from the Wizards page (envwizards.tsx; its address is
// /wizards/<path>): its answers, asked once, then what it will do.
// The answers are a draft in this browser until a step is applied; whether a
// step is done is read from the Environment CMDB every time (the server's
// GET /api/v1/cmdb/wizards/<path>), so the wizard resumes after a reload, or
// for anyone who opens it with the same answers. One Do it runs every step it
// can, in order, each an apply job (wizardrun.ts), and stops where a step
// waits for someone; what a step made to be shown once (a password link) is
// in a field of its own with Copy.

import { ChangeEvent, useEffect, useRef, useState } from "react";
import { applyNowJob, get, manifests, post, reloadAll, useJob, useRead } from "./api";
import { buildArgv, confirmMatches, confirmObject, isDestructiveCall } from "./argv";
import { EnvGraph, objectLabel } from "./envcmdbgraph";
import { EnvWizard, EnvWizardAnswer, fillTemplate } from "./envmodel";
import { JobOutput } from "./jobs";
import { Job } from "./types";
import { Dot, ReadState, Section, TypedConfirm, canOperate, useMe } from "./ui";
import { Wizard, jobLive, useReportJob } from "./wizard";
import { WizardState, nextOf, summaryOf } from "./wizardrun";

interface Row { value: string; with: string[] }
type Answer = string | string[] | boolean | Row[];
type Answers = Record<string, Answer>;

const rowsIn = (v: Answer | undefined): Row[] => (Array.isArray(v) ? v.filter((r): r is Row => typeof r === "object" && r !== null && "value" in r) : []);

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

// One job of a Do it: its line, and what it printed folded under it (open on a
// failure). It tells the wizard around it while it runs, so its × asks first.
function RunEntry({ e }: { e: RunLog }) {
  const job = useJob(e.jobId);
  useReportJob(job);
  const level = !job || jobLive(job) ? "running" : job.state === "done" && job.exit === 0 && !job.refused ? "pass" : "fail";
  return (
    <li>
      <span className="env-step-name">
        <Dot level={level === "running" ? "warn" : level} title={level === "running" ? "running" : level === "pass" ? "done" : "failed"} />
        <b>{e.says}</b>
      </span>
      {/* What it made to be shown once is in its own field below (DoIt), not offered here again. */}
      {job ? <JobOutput job={{ ...job, once: undefined }} fold={level === "fail" ? "tail" : "closed"} summary="What it printed" /> : <p className="muted small">starting…</p>}
    </li>
  );
}

interface RunLog { key: string; says: string; jobId: string }
type RunEnd = { kind: "finished" } | { kind: "wait"; who: string } | { kind: "failed"; why: string };
interface Shown { says: string; values: string[] }

const sleep = (ms: number): Promise<void> => new Promise((r) => setTimeout(r, ms));

// A job, read until it has ended.
async function ended(id: string): Promise<Job | null> {
  for (;;) {
    const r = await get<Job>(`jobs/${encodeURIComponent(id)}`).catch(() => null);
    const j = r?.data ?? null;
    if (j && !jobLive(j)) return j;
    await sleep(1500);
  }
}

const sentence = (s: string): string => s.charAt(0).toUpperCase() + s.slice(1);

// After the answers: what is done, what Do it will do and where it stops; one
// Do it that runs every step it can (wizardrun.ts nextOf), each an apply job;
// what a step made to be shown once (a password link) in a field of its own
// with Copy; the jobs' output folded under them.
function DoIt({ w, path, answers, state, reread }: { w: EnvWizard; path: string; answers: Answers; state: WizardState; reread: () => void }) {
  const operator = canOperate(useMe());
  const [log, setLog] = useState<RunLog[]>([]);
  const [running, setRunning] = useState(false);
  const [end, setEnd] = useState<RunEnd | null>(null);
  const [shown, setShown] = useState<Shown[]>([]);
  const [copied, setCopied] = useState<string | null>(null);
  const [typed, setTyped] = useState("");
  const [confirms, setConfirms] = useState<{ object: string; label: string }[]>([]);
  // The runs applied in this dialog: done, even before their report reaches the CMDB.
  const ranRef = useRef(new Set<string>());
  const sum = summaryOf(state, w.manager);
  // The steps Do it runs that remove something: their object's name is typed once.
  useEffect(() => {
    let live = true;
    void manifests().then((ms) => {
      const out: { object: string; label: string }[] = [];
      let n = nextOf(state, w.manager, new Set());
      const seen = new Set<string>();
      while (n.kind === "run" && !seen.has(n.key)) {
        const r = n;
        seen.add(r.key);
        const verb = ms.find((m) => m.name === r.bin)?.verbs.find((v) => v.verb === r.step.verb) ?? null;
        if (verb) {
          const argv = buildArgv({ bin: r.bin }, verb, r.run.values!);
          if (isDestructiveCall(verb, argv)) {
            const c = confirmObject({ bin: r.bin }, verb, r.run.values!, argv);
            if (!out.some((x) => x.object === c.object)) out.push(c);
          }
        }
        n = nextOf(state, w.manager, seen);
      }
      if (live) setConfirms(out);
    }).catch(() => undefined);
    return () => {
      live = false;
    };
  }, [state, w.manager]);
  const confirmed = confirms.every((c) => confirmMatches(typed, c.object, c.label));

  const doIt = async () => {
    setRunning(true);
    setEnd(null);
    setLog([]);
    setShown([]);
    const ran = ranRef.current;
    let st = state;
    try {
      const ms = await manifests();
      for (;;) {
        const n = nextOf(st, w.manager, ran);
        if (n.kind === "finished") { setEnd({ kind: "finished" }); break; }
        if (n.kind === "wait") { setEnd({ kind: "wait", who: n.who }); break; }
        if (n.kind === "blocked") { setEnd({ kind: "failed", why: `${n.step.title}: ${n.why}` }); break; }
        const verb = ms.find((m) => m.name === n.bin)?.verbs.find((v) => v.verb === n.step.verb) ?? null;
        if (!verb) { setEnd({ kind: "failed", why: `${n.step.title}: ${n.bin} has no verb ${n.step.verb}` }); break; }
        const argv = buildArgv({ bin: n.bin }, verb, n.run.values!);
        const posted = await applyNowJob(argv, isDestructiveCall(verb, argv) ? typed : undefined);
        if (!posted.ok || !posted.data) { setEnd({ kind: "failed", why: `${n.step.title}: ${posted.error ?? "the console did not take it"}` }); break; }
        const says = n.run.makes ? sentence(n.run.makes) : n.run.each ? `${n.step.title}: ${n.run.each}` : n.step.title;
        setLog((l) => [...l, { key: n.key, says, jobId: posted.data!.id }]);
        const job = await ended(posted.data.id);
        if (!job || job.state !== "done" || job.exit !== 0 || job.refused) {
          setEnd({ kind: "failed", why: `${n.step.title} did not go through${job?.refused ? `: ${job.refused}` : ""}. What it printed is under it; Do it again starts from there.` });
          break;
        }
        ran.add(n.key);
        // What it made to be shown once: taken now, for whoever pressed Do it.
        if (job.once && !job.once.taken) {
          const r = await post<{ values: string[] }>(`jobs/${encodeURIComponent(job.id)}/once`, {});
          if (r.ok && r.data?.values.length) setShown((x) => [...x, { says, values: r.data!.values }]);
        }
        const fresh = await get<WizardState>(`cmdb/wizards/${path}?answers=${encodeURIComponent(JSON.stringify(answers))}`).catch(() => null);
        if (fresh?.data) st = fresh.data;
      }
    } finally {
      setRunning(false);
      reread();
    }
  };

  const ranAny = log.length > 0;
  return (
    <>
      {!ranAny && !running ? (
        <Section title={state.finished ? "Set up" : "What Do it does"}>
          {sum.done.length ? <p className="muted small">Already done: {sum.done.join(", ")}.</p> : null}
          {state.finished ? <p>Every step is done: it is set up.</p> : null}
          {sum.will.length ? (
            <ul className="attention">
              {sum.will.map((x, i) => <li key={i}>{sentence(x.says)}</li>)}
            </ul>
          ) : null}
          {sum.waits ? <p className="small">Then it waits for {sum.waits}{sum.later.length ? `; after that, Do it again does the rest: ${sum.later.join(", ")}` : ""}.</p> : null}
          {sum.blocked ? <p className="small ff-error">{sum.blocked}</p> : null}
        </Section>
      ) : null}
      {ranAny ? (
        <Section title={running ? "Doing it" : "Done"}>
          <ol className="env-health">
            {log.map((e) => <RunEntry key={e.jobId} e={e} />)}
          </ol>
        </Section>
      ) : null}
      {shown.map((x, i) => (
        <Section key={i} title={x.says}>
          {x.values.map((v) => (
            <div className="command" key={v}>
              <code className="mono">{v}</code>
              <button className="btn btn-small" onClick={() => void navigator.clipboard?.writeText(v).then(() => setCopied(v))}>{copied === v ? "Copied" : "Copy"}</button>
            </div>
          ))}
          <p className="muted small">Shown once: copy it now. The console keeps it nowhere, and this page forgets it when you close it. Hand it over the way you would a key.</p>
        </Section>
      ))}
      {end?.kind === "wait" ? <p className="small">Now waiting for {end.who}. Open this wizard again afterwards and press Do it: it goes on from there.</p> : null}
      {end?.kind === "finished" ? <p>Every step is done: it is set up.</p> : null}
      {end?.kind === "failed" ? <p className="readstate readstate-fail" role="status">{end.why}</p> : null}
      {!state.finished && operator ? (
        <div className="env-doit">
          {confirms.length && !running ? confirms.map((c) => <TypedConfirm key={c.object} object={c.object} label={c.label} value={typed} set={setTyped} />) : null}
          <button className="btn btn-primary" disabled={running || !state.answered || !sum.will.length || !!sum.blocked || !confirmed} onClick={() => void doIt()}>{running ? "Doing it…" : ranAny ? "Do it again" : "Do it"}</button>
          {!running && !state.answered ? <small className="muted"> once the answers are complete</small> : !running && !sum.will.length && sum.waits ? <small className="muted"> nothing to do until then</small> : !running && !confirmed ? <small className="muted"> type the name first</small> : null}
        </div>
      ) : null}
    </>
  );
}

// The wizard itself: what it asks, then one summary and one Do it.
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
      <ReadState env={st.env} failure={st.failure} what="what this wizard has made" />
      {state?.problems.length ? <div className="readstate readstate-warn" role="status">{state.problems.join(" ")}</div> : null}
      {state ? <DoIt w={w} path={path} answers={answers} state={state} reread={reloadAll} /> : null}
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
