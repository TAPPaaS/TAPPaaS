// envwizard.test.ts — a Stack manager's wizards (ADR-056 D1): the template
// manager's example read from its own model file, its steps' state derived
// from a fixture CMDB as the steps' jobs would leave it (so it resumes after a
// reload from the answers alone), `each` and `when`, the templates, a malformed
// wizard left out and said, and paths checked against the console's pages and
// the managers' lists.

import { mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { CmdbView, CmdbObjectView, CmdbRelationView } from "../../../lib/ts/src/stack-rules";
import { envModel, readModelFiles } from "../../src/envcmdb";
import { EnvWizard, fill, parseWizard, wizardState } from "../../src/envwizard";

let passed = 0;
let failed = 0;
function check(c: boolean, name: string): void {
  if (c) { passed++; console.log(`  ✓ ${name}`); }
  else { failed++; console.log(`  ✗ ${name}`); }
}

// CONSOLE_FIXTURES is ui/test/fixtures (test.sh sets it): src/misc is five levels up.
const FIX = process.env.CONSOLE_FIXTURES ?? join(__dirname, "..", "fixtures");
const TEMPLATE = join(FIX, "..", "..", "..", "..", "..", "misc", "00-Template-stack-manager");
const model = JSON.parse(readFileSync(join(TEMPLATE, "cmdb-model.json"), "utf8")) as { wizards: unknown[] };

console.log("== the template manager's example ==");
const w = parseWizard("template-manager", "template", model.wizards[0]) as EnvWizard;
check(typeof w === "object" && w.path === "template-items" && w.steps.map((s) => s.id).join() === "adopt,items" && w.answers.map((a) => a.name).join() === "instance,names,value", "read from its model: its answers and its steps");
check(w.pages.length === 1 && w.pages[0].answers.length === 3 && w.answers.find((a) => a.name === "names")!.multiple, "…one page of answers; names may hold several");

const objs: CmdbObjectView[] = [{ id: "m1", class: "foundation.module", name: "app-1", attributes: {} }];
const rels: CmdbRelationView[] = [];
const answers = { instance: "app-1", names: ["colour", "size"], value: "blue" };
let st = wizardState(w, answers, "home", new CmdbView(objs, rels));
check(st.answered && st.next === "adopt" && !st.finished && st.steps[0].runs[0].values?.["@instance"] === "app-1", "nothing made: the first step is next, its values filled from the answers");
check(st.steps[1].runs.length === 2 && st.steps[1].runs[1].values?.["@name"] === "size" && st.steps[1].runs[0].makes === "colour = blue in app-1", "each: the second step runs once per item, each with what it will make");
// The adopt job ran: the module's items are reported, kept in it.
objs.push({ id: "i1", class: "template.item", name: "app-1/colour", attributes: { value: "red" } });
rels.push({ type: "hosted-by", from: "i1", to: "m1" });
st = wizardState(w, answers, "home", new CmdbView(objs, rels));
check(st.steps[0].done && st.next === "items" && st.steps[1].runs.every((r) => r.done === false), "after its job: the first step ticks from what the CMDB holds, the next is offered");
// One item set; a reload: the same answers (the browser's draft) give the same place.
objs[1].attributes.value = "blue";
st = wizardState(w, answers, "home", new CmdbView(objs, rels));
check(st.steps[1].runs.map((r) => r.done).join() === "true,false" && st.next === "items" && !st.finished, "halfway, after a reload: one item done, the other offered, nothing stored but the answers");
objs.push({ id: "i2", class: "template.item", name: "app-1/size", attributes: { value: "blue" } });
rels.push({ type: "hosted-by", from: "i2", to: "m1" });
st = wizardState(w, answers, "home", new CmdbView(objs, rels));
check(st.finished && st.next === null, "every step done: finished");

console.log("== answers ==");
st = wizardState(w, { instance: "app-1", names: ["Bad Name"] }, "home", new CmdbView(objs, rels));
check(!st.answered && st.missing.join() === "value" && st.invalid[0]?.answer === "names", "a required answer missing, and one that does not look right, said");
check(st.steps[1].runs[0].values === null && st.steps[1].runs[0].missing.includes("answers.value"), "…a step whose values need it is not ready, and says what it needs");
check(fill("{environment}-{answers.name}", { answers: { name: "web" }, environment: "home" }) === "home-web" && fill("{answers.x}", { answers: {}, environment: "home" }) === null, "templates: answers and the environment; one with nothing to fill is not filled");

console.log("== when, and what is left out ==");
const wiz = (o: Record<string, unknown>) => parseWizard("m", "s", { title: "T", path: "t", answers: { name: { label: "N" } }, steps: [{ id: "a", title: "A", verb: "x add", values: { "@name": "{answers.name}" } }], ...o });
const cond = parseWizard("m", "s", { title: "T", path: "t", answers: { name: { label: "N" }, extra: { kind: "switch", required: false } }, steps: [{ id: "a", title: "A", verb: "x add", values: { "@name": "{answers.name}" } }, { id: "b", title: "B", verb: "x more", when: { extra: "yes" }, values: { "@name": "{steps.a.name}" } }] }) as EnvWizard;
check(typeof cond === "object" && !wizardState(cond, { name: "n" }, "e", new CmdbView([], [])).steps[1].applies && wizardState(cond, { name: "n", extra: true }, "e", new CmdbView([], [])).steps[1].runs[0].values?.["@name"] === "n", "when: a step applies only with its answer; {steps.a.name} is what an earlier step made");
for (const [o, want] of [
  [{ path: "Bad" }, "path"],
  [{ answers: { name: { label: "N" }, x: { label: "X" } } }, "used by no step"],
  [{ steps: [{ id: "a", title: "A", verb: "x", values: { "@name": "{answers.nope}" } }] }, "{answers.nope}"],
  [{ steps: [{ id: "a", title: "A", verb: "x", stack: "other", values: { "@name": "{answers.name}" } }] }, "another Stack"],
  [{ answers: { name: { kind: "secret" } } }, "secret"],
  [{ steps: [{ id: "a", title: "A", verb: "x", each: "name", values: { "@name": "{each}" } }] }, "holds one value"],
  [{ bogus: 1 }, "bogus is not one of"],
] as [Record<string, unknown>, string][]) {
  const r = wiz(o);
  check(typeof r === "string" && r.includes(want), `left out, and why: ${want}`);
}

console.log("== in the model ==");
const d = mkdtempSync(join(tmpdir(), "wizards-"));
try {
  const put = (comp: string, m: Record<string, unknown>): void => {
    mkdirSync(join(d, comp), { recursive: true });
    writeFileSync(join(d, comp, "descriptor.json"), JSON.stringify({ component: comp, stack: comp.replace(/-manager$/, ""), cmdbModel: "m.json" }));
    writeFileSync(join(d, comp, "m.json"), JSON.stringify(m));
  };
  put("template-manager", { classes: { "template.item": { label: "Item" } }, lists: [{ title: "Items", path: "items", classes: ["template.item"] }], wizards: [model.wizards[0], { ...(model.wizards[0] as object), path: "items" }, { ...(model.wizards[0] as object), path: "health" }, { title: "Broken" }] });
  const em = envModel([], {} as Parameters<typeof envModel>[1], [], readModelFiles(d));
  const said = em.problems.map((p) => p.error).join("\n");
  check(em.wizards.map((x) => x.path).join() === "template-items", "the model's wizards: the template's example");
  check(/path items is taken/.test(said) && /path health is one of the console's own pages/.test(said) && /wizard 4 left out/.test(said), "…one whose path a list or a page of the console has, and a malformed one, left out and said");
} finally {
  rmSync(d, { recursive: true, force: true });
}

console.log(`\nenvwizard: ${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
