// wizardrun.ts — a Stack manager's wizard run in one go (envwizard.tsx): after
// its answers, one summary and one Do it that runs every step it can, in
// order, each as an apply job, and stops where a step waits for someone (the
// site's administrator, the person being set up) or a job fails. Which run is
// next is read from the wizard's state (the server's, from the Environment
// CMDB) and the runs this Do it has applied: a job that applied cleanly counts
// as done even before the manager's report reaches the CMDB.

// The wizard's state as the server gives it (GET cmdb/wizards/<path>, src/envwizard.ts).
export interface StepRun { each: string | null; values: Record<string, string> | null; missing: string[]; done: boolean | null; makes: string | null; waits?: string | null }
// stack, manager, waits: absent from a server older than steps of other Stacks.
export interface StepState { id: string; title: string; about: string | null; stack?: string | null; manager?: string | null; verb: string | null; waits?: string | null; labels?: Record<string, string>; applies: boolean; optional: boolean; runs: StepRun[]; done: boolean }
export interface WizardState { manager: string; answered: boolean; missing: string[]; invalid: { answer: string; why: string }[]; steps: StepState[]; next: string | null; finished: boolean; problems: string[] }

/** A run's key among those a Do it applied: the step and the value it ran for. */
export const runKey = (s: StepState, r: StepRun): string => `${s.id}:${r.each ?? ""}`;

/** The manager that runs a step: its own Stack's, else the wizard's (null: not installed). */
export const managerOf = (s: StepState, wizardManager: string): string | null => (s.manager === undefined ? wizardManager : s.manager);

export type Next =
  | { kind: "run"; step: StepState; run: StepRun; bin: string; key: string }
  | { kind: "wait"; step: StepState; who: string }
  | { kind: "blocked"; step: StepState; why: string }
  | { kind: "finished" };

const ranOrDone = (s: StepState, r: StepRun, ran: ReadonlySet<string>): boolean => r.done === true || ran.has(runKey(s, r));

/** What a Do it does next: the first run of the first step not done, or the
 *  step that holds it. A step that waits ticks only when its `done` holds (its
 *  verb, if any, helps meanwhile: run once, then wait); an optional step is
 *  left out. */
export function nextOf(state: WizardState, wizardManager: string, ran: ReadonlySet<string>): Next {
  for (const s of state.steps) {
    if (!s.applies || s.done || s.optional) continue;
    if (s.verb) {
      for (const r of s.runs) {
        if (ranOrDone(s, r, ran)) continue;
        const bin = managerOf(s, wizardManager);
        if (!bin) return { kind: "blocked", step: s, why: `the ${s.stack ?? "other"} Stack's manager is not installed in this environment` };
        if (r.values === null) return { kind: "blocked", step: s, why: `it needs ${r.missing.join(", ")} first` };
        return { kind: "run", step: s, run: r, bin, key: runKey(s, r) };
      }
    }
    if (s.waits) return { kind: "wait", step: s, who: s.waits };
    // Every run applied, not yet in the CMDB: the next step.
  }
  return { kind: "finished" };
}

export interface Summary {
  done: string[]; // the steps already done, by title
  will: { step: string; says: string }[]; // what Do it does, in order
  waits: string | null; // whom it then waits for
  later: string[]; // the steps after that wait, by title: Do it again does them
  blocked: string | null; // why it cannot start
}

/** What the summary says before Do it: what is done, what it will do, where it stops. */
export function summaryOf(state: WizardState, wizardManager: string): Summary {
  const out: Summary = { done: [], will: [], waits: null, later: [], blocked: null };
  let stopped = false;
  for (const s of state.steps) {
    if (!s.applies || s.optional) continue;
    if (s.done) {
      if (!stopped) out.done.push(s.title);
      continue;
    }
    if (stopped) {
      out.later.push(s.title);
      continue;
    }
    if (s.verb) {
      for (const r of s.runs) {
        if (r.done === true) continue;
        if (!managerOf(s, wizardManager)) out.blocked ??= `${s.title}: the ${s.stack ?? "other"} Stack's manager is not installed in this environment`;
        out.will.push({ step: s.title, says: r.makes ?? (r.each ? `${s.title}: ${r.each}` : s.title) });
      }
    }
    if (s.waits) {
      out.waits = s.waits;
      stopped = true;
    }
  }
  return out;
}
