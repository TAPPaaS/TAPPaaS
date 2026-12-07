// wizardrun.test.ts — a wizard run in one go (web/src/wizardrun.ts): which run
// one Do it does next, from the wizard's state and the runs it has applied,
// where it stops (a step that waits, a missing manager, a missing answer), and
// what the summary says before it. Shaped like the devops Stack's Onboard and
// Offboard a contributor.

import { StepRun, StepState, WizardState, nextOf, summaryOf } from "../../web/src/wizardrun";

let passed = 0;
let failed = 0;
function check(c: boolean, name: string): void {
  if (c) { passed++; console.log(`  ✓ ${name}`); }
  else { failed++; console.log(`  ✗ ${name}`); }
}

const run = (values: Record<string, string> | null, makes: string | null, done: boolean | null = false, each: string | null = null): StepRun => ({ each, values, missing: values ? [] : ["answers.team"], done, makes });
const step = (id: string, over: Partial<StepState>): StepState => ({ id, title: id, about: null, stack: null, manager: "devops-manager", verb: null, waits: null, applies: true, optional: false, runs: [], done: false, ...over });
const fm = { stack: "foundation", manager: "foundation-manager" };

// Onboard a contributor, for Ron, nothing made yet.
function onboard(done: Partial<Record<string, boolean>> = {}): WizardState {
  const steps = [
    step("user", { ...fm, title: "Their user", verb: "user add", runs: [run({ "@name": "ron" }, "the user ron (Ron), in the environment's users", done.user ?? false)], done: done.user ?? false }),
    step("team", { ...fm, title: "Their team and roles", verb: "team member", runs: [run({ "@team": "tappaas-adm", "@person": "ron", "--roles": "reader" }, "ron in tappaas-adm as reader", done.team ?? false)], done: done.team ?? false }),
    step("gate", { title: "The team may sign in to the forge", manager: null, waits: "the site's administrator, who lets tappaas-adm sign in to the forge", runs: [run({}, null, done.gate ?? false)], done: done.gate ?? false }),
    step("signin", { ...fm, title: "Their first sign-in", verb: "user recovery-link", waits: "ron to open the link, set a password and sign in to the forge once", runs: [run({ "@name": "ron", "--valid-for": "3d" }, "a password link for ron, which works once", done.signin ?? false)], done: done.signin ?? false }),
    step("forge", { title: "Their forge teams", verb: "reconcile", runs: [run({}, "the forge teams of the products tappaas-adm develops", done.forge ?? false)], done: done.forge ?? false }),
  ];
  return { manager: "devops-manager", answered: true, missing: [], invalid: [], steps, next: steps.find((s) => !s.done)?.id ?? null, finished: steps.every((s) => s.done), problems: [] };
}

console.log("== one Do it: Onboard a contributor ==");
let st = onboard({ gate: true });
let n = nextOf(st, "devops-manager", new Set());
check(n.kind === "run" && n.step.id === "user" && n.bin === "foundation-manager" && n.key === "user:", "nothing made: their user first, run by the foundation's manager");
n = nextOf(st, "devops-manager", new Set(["user:"]));
check(n.kind === "run" && n.step.id === "team", "user add applied, not yet in the CMDB: their team next, not user add again");
n = nextOf(st, "devops-manager", new Set(["user:", "team:"]));
check(n.kind === "run" && n.step.id === "signin" && n.run.values?.["--valid-for"] === "3d", "the forge lets them in already: the password link next");
n = nextOf(st, "devops-manager", new Set(["user:", "team:", "signin:"]));
check(n.kind === "wait" && n.step.id === "signin" && n.who.startsWith("ron to open the link"), "the link made: it waits for ron's first sign-in, and does not reconcile yet");
st = onboard({ user: true, gate: true });
n = nextOf(st, "devops-manager", new Set());
check(n.kind === "run" && n.step.id === "team", "a person who exists already (Ron after a stop): Do it again starts at their team");
st = onboard();
n = nextOf(st, "devops-manager", new Set(["user:", "team:"]));
check(n.kind === "wait" && n.step.id === "gate" && n.who.includes("site's administrator"), "the forge does not let the team in: it stops there and says for whom");
st = onboard({ user: true, team: true, gate: true, signin: true });
n = nextOf(st, "devops-manager", new Set());
check(n.kind === "run" && n.step.id === "forge" && n.bin === "devops-manager", "after the first sign-in, Do it again: their forge teams, by the wizard's own manager");
n = nextOf(st, "devops-manager", new Set(["forge:"]));
check(n.kind === "finished", "…and with that applied, it is finished");
check(nextOf(onboard({ user: true, team: true, gate: true, signin: true, forge: true }), "devops-manager", new Set()).kind === "finished", "every step done: finished, nothing to run");

console.log("== where it cannot go on ==");
st = onboard({ gate: true });
st.steps[0].manager = null;
n = nextOf(st, "devops-manager", new Set());
check(n.kind === "blocked" && n.why.includes("foundation Stack's manager is not installed"), "the other Stack's manager not installed: blocked, and said");
st = onboard({ user: true, gate: true });
st.steps[1].runs[0] = run(null, null);
n = nextOf(st, "devops-manager", new Set());
check(n.kind === "blocked" && n.why.includes("answers.team"), "a value it needs has no answer: blocked, and said");
st = onboard({ gate: true });
st.steps[0].manager = undefined;
n = nextOf(st, "devops-manager", new Set());
check(n.kind === "run" && n.bin === "devops-manager", "a server older than steps of other Stacks: the wizard's own manager runs it");
st = onboard({ user: true, gate: true });
st.steps[1].optional = true;
n = nextOf(st, "devops-manager", new Set());
check(n.kind === "run" && n.step.id === "signin", "an optional step is left out");
st = onboard({ gate: true });
st.steps[1].applies = false;
n = nextOf(st, "devops-manager", new Set(["user:"]));
check(n.kind === "run" && n.step.id === "signin", "a step that does not apply to these answers is passed");
st = onboard({ gate: true });
st.steps[1].runs = [run({ "@person": "ron" }, "ron in a", false, "a"), run({ "@person": "ron" }, "ron in b", true, "b"), run({ "@person": "ron" }, "ron in c", false, "c")];
n = nextOf(st, "devops-manager", new Set(["user:", "team:a"]));
check(n.kind === "run" && n.key === "team:c", "a step run per value: the ones not done, each once");

console.log("== the summary before Do it ==");
let s = summaryOf(onboard({ gate: true }), "devops-manager");
check(s.done.join() === "The team may sign in to the forge" && s.will.map((x) => x.step).join("|") === "Their user|Their team and roles|Their first sign-in", "what is done already, and what Do it does, in order");
check(s.will[2].says === "a password link for ron, which works once" && s.waits?.startsWith("ron to open the link") === true && s.later.join() === "Their forge teams" && s.blocked === null, "…each in its own words, whom it then waits for, and what Do it again does after that");
s = summaryOf(onboard(), "devops-manager");
check(s.will.length === 2 && s.waits?.includes("site's administrator") === true && s.later.join("|") === "Their first sign-in|Their forge teams", "the forge does not let the team in: Do it stops at the gate, the link comes after");
st = onboard({ gate: true });
st.steps[0].manager = null;
check(summaryOf(st, "devops-manager").blocked?.startsWith("Their user: the foundation Stack's manager") === true, "a manager not installed is said before anything runs");

console.log("== Offboard a contributor ==");
const off = (scope: "team" | "environment", handedOver: boolean): WizardState => {
  const env = scope === "environment";
  const steps = [
    step("handover", { title: "What hangs on them", applies: env, waits: "you, to hand over what must keep working and revoke the tokens of ron", runs: [run({}, null, handedOver)], done: env && handedOver }),
    step("team", { ...fm, title: "Out of the team", applies: !env, verb: "team member", runs: [run({ "@team": "tappaas-adm", "@person": "ron", "--remove": "true" }, "ron out of tappaas-adm")] }),
    step("user", { ...fm, title: "Their user", applies: env, verb: "user remove", runs: [run({ "@name": "ron" }, "ron gone from the environment")] }),
    step("forge", { title: "Their forge teams", verb: "reconcile", runs: [run({}, "the forge teams without ron")] }),
    step("seats", { title: "Owner seats and lists", applies: env, waits: "you, to take ron off owner seats", runs: [run({}, null)] }),
  ];
  return { manager: "devops-manager", answered: true, missing: [], invalid: [], steps, next: null, finished: false, problems: [] };
};
n = nextOf(off("team", false), "devops-manager", new Set(["team:"]));
check(n.kind === "run" && n.step.id === "forge", "one team: out of it, then the forge teams");
s = summaryOf(off("environment", false), "devops-manager");
check(s.will.length === 0 && s.waits?.startsWith("you, to hand over") === true && s.later.join("|") === "Their user|Their forge teams|Owner seats and lists", "the environment, nothing handed over yet: Do it has nothing to do, and says what waits on you first");
n = nextOf(off("environment", true), "devops-manager", new Set(["user:", "forge:"]));
check(n.kind === "wait" && n.step.id === "seats", "handed over: user remove, the forge teams, then it waits for the owner seats");

console.log("== Reset a password: one step with nothing in the CMDB to tick it ==");
const reset: WizardState = { manager: "foundation-manager", answered: true, missing: [], invalid: [], next: "link", finished: false, problems: [],
  steps: [step("link", { title: "A new password link", manager: "foundation-manager", verb: "user recovery-link", runs: [run({ "@name": "anna", "--valid-for": "3d" }, "a password link for anna, which works once", null)] })] };
n = nextOf(reset, "foundation-manager", new Set());
check(n.kind === "run" && n.bin === "foundation-manager" && n.run.values?.["@name"] === "anna", "its link is what Do it runs");
check(nextOf(reset, "foundation-manager", new Set(["link:"])).kind === "finished", "…once applied, finished: no wait for a tick that never comes");
s = summaryOf(reset, "foundation-manager");
check(s.will.length === 1 && s.waits === null && s.done.length === 0, "…the summary: the link, and nothing it waits for");

console.log(`Results: ${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
