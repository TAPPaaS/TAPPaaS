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
import { EnvAnswer, EnvWizard, fill, parseWizard, valueLabel, wizardState } from "../../src/envwizard";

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
  [{ steps: [{ id: "a", title: "A", verb: "x", stack: "Bad Stack", values: { "@name": "{answers.name}" } }] }, "stack is not"],
  [{ steps: [{ id: "a", title: "A", waits: "someone", values: { "@name": "{answers.name}" } }] }, "values without a verb"],
  [{ steps: [{ id: "a", title: "A", verb: "x", waits: "{answers.name}", values: { "@name": "{answers.name}" } }] }, "needs done"],
  [{ steps: [{ id: "a", title: "A", verb: "x", stdin: "{answers.name}", values: { "@name": "{answers.name}" } }] }, "stdin"],
  [{ steps: [{ id: "a", title: "A", verb: "x", values: { "@name": "{answers.name}" }, done: [] }] }, "up to four"],
  [{ answers: { name: { kind: "secret" } } }, "secret"],
  [{ steps: [{ id: "a", title: "A", verb: "x", each: "name", values: { "@name": "{each}" } }] }, "holds one value"],
  [{ bogus: 1 }, "bogus is not one of"],
] as [Record<string, unknown>, string][]) {
  const r = wiz(o);
  check(typeof r === "string" && r.includes(want), `left out, and why: ${want}`);
}

console.log("== another Stack's step, waits, and done by any of several ==");
const cross = parseWizard("devops-manager", "devops", {
  title: "Onboard", path: "onboard",
  answers: { name: { label: "User name" }, team: { label: "Team" } },
  steps: [
    { id: "user", title: "The user", stack: "foundation", verb: "user add", values: { "@name": "{answers.name}", "--groups": "{environment}-users" }, done: { class: "foundation.user", name: "{answers.name}" } },
    { id: "gate", title: "The team may sign in", waits: "the site's administrator, to let {answers.team} sign in",
      done: [{ class: "foundation.module", attr: { module: "forgejo", access: "everyone" } },
             { class: "foundation.group", name: "{answers.team}", related: [{ relation: "may-use", to: { class: "foundation.module", attr: { module: "forgejo" } } }] }] },
    { id: "own", title: "Own", stack: "devops", verb: "reconcile", done: { class: "devops.account", attr: { person: "{answers.name}" } } },
  ],
}) as EnvWizard;
check(typeof cross === "object", "a wizard with a step of another Stack, a step that waits and a done of two kinds is read");
check(cross.steps[0].stack === "foundation" && cross.steps[0].manager === null && cross.steps[2].stack === null && cross.steps[2].manager === "devops-manager", "…the foreign step names its Stack, its manager found later; a step naming its own Stack is the wizard's manager's");
check(cross.steps[1].verb === null && cross.steps[1].manager === null && cross.steps[1].waits !== null && cross.steps[1].done?.length === 2, "…a step that waits may have no verb, and is done by either match");
const cv: CmdbObjectView[] = [{ id: "u", class: "foundation.user", name: "andreas", attributes: {} }, { id: "t", class: "foundation.group", name: "home-web", attributes: {} }, { id: "f", class: "foundation.module", name: "forgejo", attributes: { module: "forgejo", access: "groups" } }];
const cr: CmdbRelationView[] = [];
const ca = { name: "andreas", team: "home-web" };
let cs = wizardState(cross, ca, "home", new CmdbView(cv, cr));
check(cs.steps[0].done && cs.next === "gate" && cs.steps[1].waits === "the site's administrator, to let home-web sign in" && cs.steps[1].runs[0].values !== null, "the user there: the step that waits is next, saying for whom");
check(cs.steps[0].labels["@name"] === "User name" && cs.steps[0].labels["--groups"] === "Groups", "a step's values carry words for the form: the answer's label, else the flag spelled out, never the flag");
check(valueLabel("--status-account", "{environment}-{answers.name}-status", [{ name: "name", label: "Name of the system" } as EnvAnswer]) === "Status account", "…a value built of more than the one answer is named by its key, not the answer's label");
check(cs.steps[0].runs.length === 1 && cs.steps[0].manager === null && cs.steps[0].verb === "user add", "…the foreign step's state carries its Stack and verb");
cr.push({ type: "may-use", from: "t", to: "f" });
cs = wizardState(cross, ca, "home", new CmdbView(cv, cr));
check(cs.steps[1].done && cs.next === "own", "the team may use the forge (related to a module by its attribute): it ticks, the steps after it go on");
cr.length = 0;
cv[2].attributes.access = "everyone";
cs = wizardState(cross, ca, "home", new CmdbView(cv, cr));
check(cs.steps[1].done, "…or the forge lets everyone in: the other match holds");
cv[2].attributes.module = "gitea";
cs = wizardState(cross, ca, "home", new CmdbView(cv, cr));
check(!cs.steps[1].done && cs.next === "gate", "neither holds: it still waits, and holds the steps after it");

console.log("== done when nothing matches, and typed values ==");
const off = parseWizard("devops-manager", "devops", {
  title: "Offboard", path: "offboard", answers: { person: { label: "Person" }, team: { label: "Team" } },
  steps: [
    { id: "out", title: "Out of the team", stack: "foundation", verb: "team member", values: { "@team": "{answers.team}", "@person": "{answers.person}", "--remove": "true" },
      done: { class: "foundation.user", name: "{answers.person}", absent: true, related: [{ relation: "member-of", to: { class: "foundation.group", name: "{answers.team}" } }] } },
    { id: "bar", title: "Barred", waits: "you", done: [{ class: "devops.account", attr: { login: "{answers.person}", active: "false" } }, { class: "devops.account", absent: true, attr: { login: "{answers.person}" } }] },
  ],
}) as EnvWizard;
check(typeof off === "object" && off.steps[0].done![0].absent && !off.steps[1].done![0].absent, "absent is read on a done");
check(typeof parseWizard("m", "s", { title: "T", path: "t", answers: { name: {} }, steps: [{ id: "a", title: "A", verb: "x", values: { "@name": "{answers.name}" }, done: { class: "a.b", absent: "yes" } }] }) === "string", "…and only as true or false");
const ov: CmdbObjectView[] = [{ id: "u", class: "foundation.user", name: "bo", attributes: {} }, { id: "t", class: "foundation.group", name: "home-web", attributes: {} }, { id: "a", class: "devops.account", name: "forgejo/bo", attributes: { login: "bo", active: true } }];
const or: CmdbRelationView[] = [{ type: "member-of", from: "u", to: "t" }];
const oa = { person: "bo", team: "home-web" };
let os = wizardState(off, oa, "home", new CmdbView(ov, or));
check(!os.steps[0].done && os.next === "out", "still in the team: not done");
or.length = 0;
os = wizardState(off, oa, "home", new CmdbView(ov, or));
check(os.steps[0].done && os.next === "bar", "out of the team (the user still there): done");
ov[2].attributes.active = false;
os = wizardState(off, oa, "home", new CmdbView(ov, or));
check(os.steps[1].done && os.finished, "a value written as text, \"false\", matches the CMDB's false");
ov.splice(2, 1);
os = wizardState(off, oa, "home", new CmdbView(ov, or));
check(os.steps[1].done, "…or no account at all: the other match, absent, holds");

console.log("== rows: a table, each row an object with its values ==");
const people = parseWizard("m", "s", {
  title: "T", path: "t",
  answers: {
    team: { label: "Team" },
    members: { label: "People and their roles", choose: [{ class: "foundation.user" }], rows: { with: { name: "roles", label: "Roles", multiple: true, also: { developer: "Writes", reviewer: "Approves" } } } },
  },
  steps: [
    { id: "team", title: "Team", verb: "team add", values: { "@name": "{answers.team}" } },
    { id: "members", title: "Its people", verb: "team member", each: "members", values: { "@team": "{answers.team}", "@user": "{each}", "--roles": "{each.roles}" },
      makes: "{each} as {each.roles}", done: { class: "foundation.user", name: "{each}", attr: { roles: "{each.roles}" } } },
  ],
}) as EnvWizard;
check(typeof people === "object" && people.answers[1].rows?.name === "roles" && people.answers[1].rows.multiple, "rows read: the column, its values, several per row");
const rowsAnswers = { team: "web", members: [{ value: "ann", with: ["developer", "reviewer"] }, { value: "bo", with: ["developer"] }] };
const userObjs: CmdbObjectView[] = [{ id: "u1", class: "foundation.user", name: "ann", attributes: { roles: "developer,reviewer" } }];
let rs = wizardState(people, rowsAnswers, "e", new CmdbView(userObjs, []));
check(rs.answered && rs.steps[1].runs.length === 2 && rs.steps[1].runs[0].values?.["--roles"] === "developer,reviewer" && rs.steps[1].runs[1].values?.["@user"] === "bo", "each over rows: once per row, {each} the object, {each.roles} its values");
check(rs.steps[1].runs[0].done === true && rs.steps[1].runs[1].done === false && rs.steps[1].runs[1].makes === "bo as developer", "…each row ticks on its own done, and says what it will make");
rs = wizardState(people, { team: "web", members: [{ value: "ann", with: [] }, { value: "bo", with: ["boss"] }] }, "e", new CmdbView([], []));
check(!rs.answered && rs.invalid.length === 2 && /ann has no roles/.test(rs.invalid[0].why) && /boss is not one of/.test(rs.invalid[1].why), "a row with no value, and one with a value not offered, said");
rs = wizardState(people, { team: "web" }, "e", new CmdbView([], []));
check(rs.missing.join() === "members", "a required rows answer with no row is missing");
check(fill("{answers.members}", { answers: rowsAnswers, environment: "e" }) === "ann,bo", "{answers.<rows>} is the objects picked");
// A membership ticks only when the relation carries exactly the row's roles.
const viaEdge = parseWizard("m", "s", {
  title: "T", path: "t",
  answers: { members: { choose: [{ class: "foundation.user" }], rows: { with: { name: "roles", multiple: true, also: { developer: "W", reviewer: "A", reader: "R" } } } } },
  steps: [{ id: "m", title: "M", verb: "team member", each: "members", values: { "@user": "{each}", "--roles": "{each.roles}" },
    done: { class: "foundation.user", name: "{each}", related: [{ relation: "member-of", to: { class: "foundation.group", name: "web" }, edge: { holds: { roles: "{each.roles}" } } }] } }],
}) as EnvWizard;
check(typeof viaEdge === "object", "done.related.edge.holds read");
const edgeObjs: CmdbObjectView[] = [{ id: "u1", class: "foundation.user", name: "ann", attributes: {} }, { id: "t1", class: "foundation.group", name: "web", attributes: {} }];
const edgeTicks = (roles: string[]): boolean => wizardState(viaEdge, { members: [{ value: "ann", with: ["developer", "reviewer"] }] }, "e", new CmdbView(edgeObjs, [{ type: "member-of", from: "u1", to: "t1", attributes: { roles } }])).steps[0].runs[0].done === true;
check(edgeTicks(["reviewer", "developer"]), "edge: the relation holds exactly the row's roles: ticked");
check(!edgeTicks(["developer"]), "edge: a role missing from the relation: not ticked");
check(!edgeTicks(["developer", "reviewer", "reader"]), "edge: a role the row does not give, still on the relation: not ticked");
check(/edge is/.test(String(wiz({ answers: { name: { label: "N" } }, steps: [{ id: "a", title: "A", verb: "x", values: { "@n": "{answers.name}" }, done: { class: "x.y", related: [{ relation: "r", edge: { attr: {} } }] } }] }))), "edge: only holds");
// A list as done.name: an object of every name must be there.
const allRoles = parseWizard("m", "s", { title: "T", path: "t", answers: { name: { label: "N" } },
  steps: [{ id: "r", title: "R", verb: "role make", values: { "--for": "{answers.name}" }, done: { class: "foundation.duty", name: ["reader", "developer", "reviewer"] } }] }) as EnvWizard;
const duty = (n: string): CmdbObjectView => ({ id: n, class: "foundation.duty", name: n, attributes: {} });
check(typeof allRoles === "object" && !wizardState(allRoles, { name: "x" }, "e", new CmdbView([duty("reader"), duty("developer")], [])).steps[0].done, "done.name as a list: two of three there, not ticked");
check(wizardState(allRoles, { name: "x" }, "e", new CmdbView([duty("reader"), duty("developer"), duty("reviewer")], [])).steps[0].done === true, "…every one there: ticked");
check(typeof parseWizard("m", "s", { title: "T", path: "t", answers: { name: {} }, steps: [{ id: "a", title: "A", verb: "x", values: { "@name": "{answers.name}" }, done: { class: "a.b", name: [] } }] }) === "string", "…an empty list is refused");
// A done name that is not text would match any object of the class: refused.
for (const [done, why] of [
  [{ class: "a.b", name: 3 }, "done.name is a template"],
  [{ class: "a.b", name: { x: 1 } }, "done.name is a template"],
  [{ class: "a.b", name: true }, "done.name is a template"],
  [{ class: "a.b", name: ["x", 2] }, "done.name is a template"],
  [{ class: "a.b", related: [{ relation: "r", to: { name: 7 } }] }, "to.name is not a template"],
  [{ class: "a.b", related: [{ relation: "r", to: { class: 7 } }] }, "to.class is not a class"],
] as [Record<string, unknown>, string][]) {
  const r = parseWizard("m", "s", { title: "T", path: "t", answers: { name: { label: "N" } }, steps: [{ id: "a", title: "A", verb: "x", values: { "@n": "{answers.name}" }, done }] });
  check(typeof r === "string" && r.includes(why), `done refused: ${JSON.stringify(done)}`);
}
const one = parseWizard("m", "s", { title: "T", path: "t", answers: { m: { choose: [{ class: "foundation.user" }], rows: { with: { name: "role", also: { a: "A", b: "B" } } } } }, steps: [{ id: "x", title: "X", verb: "x", each: "m", values: { "@n": "{each}", "--r": "{each.role}" } }] }) as EnvWizard;
check(/holds one role, not 2/.test(wizardState(one, { m: [{ value: "ann", with: ["a", "b"] }] }, "e", new CmdbView([], [])).invalid[0]?.why ?? ""), "one value per row unless the column is multiple");
for (const [o, want] of [
  [{ answers: { name: { label: "N", rows: { with: { name: "r", also: { a: "A" } } } } } }, "rows pick objects"],
  [{ answers: { name: { choose: [{ class: "foundation.user" }], rows: { with: { name: "r" } } } } }, "rows.with.also"],
  [{ answers: { name: { choose: [{ class: "foundation.user" }], rows: { with: { name: "r", also: { a: "A" } } }, default: "x" } } }, "multiple and default do not apply"],
  [{ answers: { name: { choose: [{ class: "foundation.user" }], rows: { with: { name: "r", also: { a: "A" } } } } }, steps: [{ id: "a", title: "A", verb: "x", each: "name", values: { "@name": "{each.other}" } }] }, "{each.r}"],
] as [Record<string, unknown>, string][]) {
  const r = wiz(o);
  check(typeof r === "string" && r.includes(want), `rows left out, and why: ${want}`);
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
  put("foundation-manager", { classes: { "foundation.user": { label: "User" } } });
  put("devops-manager", { classes: { "devops.account": { label: "Account" } }, wizards: [{ title: "Onboard", path: "onboard", answers: { name: {} }, steps: [{ id: "user", title: "U", stack: "foundation", verb: "user add", values: { "@name": "{answers.name}" } }, { id: "s", title: "S", stack: "security", verb: "x y", values: { "@name": "{answers.name}" } }] }] });
  const em2 = envModel([], {} as Parameters<typeof envModel>[1], [], readModelFiles(d));
  const ob = em2.wizards.find((x) => x.path === "onboard");
  check(ob?.steps[0].manager === "foundation-manager" && ob.steps[1].manager === null, "a step of another Stack is run by that Stack's installed manager; with none installed it has none");
  check(/path items is taken/.test(said) && /path health is one of the console's own pages/.test(said) && /wizard 4 left out/.test(said), "…one whose path a list or a page of the console has, and a malformed one, left out and said");
} finally {
  rmSync(d, { recursive: true, force: true });
}

console.log(`\nenvwizard: ${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
