// annotate.test.ts — CMDB changes as Grafana annotations (ADR-046 D4.2): the
// console's filter (no sweep, no observation), the text (what, who, from
// where), idempotency (a rerun writes nothing, a gap is caught up), a Grafana
// that does not answer gets nothing, and the token never in argv.

import { mkdtempSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { Annotation, AnnotateDeps, CiHistory, annotationText, whatChanged, annotationsOfHistory, grafanaAnnotations, grafanaEndpoint, keyOfTags, runAnnotate, verbTag } from "../../src/annotate";
import { movesPerformance } from "../../../../lib/ts/src/perf-changes";

let passed = 0;
let failed = 0;
function check(cond: boolean, msg: string): void {
  if (cond) passed++;
  else {
    failed++;
    console.log(`  FAIL: ${msg}`);
  }
}
function eq<T>(got: T, want: T, msg: string): void {
  const g = JSON.stringify(got);
  const w = JSON.stringify(want);
  check(g === w, `${msg} (got ${g}, want ${w})`);
}

const NOW = Date.parse("2026-11-18T12:00:00Z");
const ID = "7fa7910d-f316-43b7-8660-7ec3e5a27831";

function identity(): CiHistory {
  return {
    id: ID,
    class: "vm",
    name: "identity",
    attributes: [
      { name: "version", value: "2.3", change: 90, from: "2026-11-01T10:00:00Z", to: "2026-11-17T09:00:00Z" },
      { name: "version", value: "2.4", change: 101, from: "2026-11-17T09:00:00Z", to: null },
      { name: "cores", value: 2, change: 90, from: "2026-11-01T10:00:00Z", to: "2026-11-17T10:00:00Z" },
      { name: "cores", value: 4, change: 102, from: "2026-11-17T10:00:00Z", to: null },
      { name: "investigation", value: { level: "trace", until: "2026-11-17T12:00:00Z" }, change: 99, from: "2026-11-17T11:00:00Z", to: "2026-11-17T12:00:00Z" },
      { name: "memory", value: 4096, change: 95, from: "2026-11-10T00:00:00Z", to: null },
    ],
    relations: [
      { type: "runs-on", direction: "out", other: { id: "n1", class: "machine", name: "tappaas1" }, change: 90, from: "2026-11-01T10:00:00Z", to: "2026-11-17T13:00:00Z" },
      { type: "runs-on", direction: "out", other: { id: "n2", class: "machine", name: "tappaas2" }, change: 104, from: "2026-11-17T13:00:00Z", to: null },
    ],
    changes: [
      { id: 90, kind: "change", source: "module-manager", verb: "install identity", actor: "lars", time: "2026-11-01T10:00:00Z" },
      { id: 95, kind: "observation", source: "site-manager", verb: null, actor: null, time: "2026-11-10T00:00:00Z" },
      { id: 96, kind: "change", source: "cmdb-controller", verb: "sweep", actor: null, time: "2026-11-11T00:00:00Z" },
      { id: 97, kind: "change", source: "site-manager", verb: null, actor: null, time: "2026-11-12T00:00:00Z" },
      { id: 101, kind: "change", source: "module-manager", verb: "update identity", actor: "lars", time: "2026-11-17T09:00:00Z" },
      { id: 102, kind: "change", source: "module-manager", verb: "modify identity", actor: "erik", time: "2026-11-17T10:00:00Z" },
      { id: 103, kind: "change", source: "health-manager", verb: "perf stop", actor: "lars", time: "2026-11-17T12:00:00Z" },
      { id: 104, kind: "change", source: "storage-manager", verb: "migrate-vm identity", actor: null, time: "2026-11-17T13:00:00Z" },
      { id: 50, kind: "change", source: "module-manager", verb: "update identity", actor: "lars", time: "2026-07-01T00:00:00Z" },
    ],
  };
}

// ── the filter: the console's ──────────────────────────────────────────
check(movesPerformance({ kind: "change", verb: "update identity" }), "a manager's change moves numbers");
check(!movesPerformance({ kind: "change", verb: "sweep" }), "the sweep's change does not");
check(!movesPerformance({ kind: "observation", verb: null }), "an observation does not");
check(!movesPerformance({ kind: "change", verb: null }), "a change without a verb does not");

const from = NOW - 90 * 86400000;
const anns = annotationsOfHistory(identity(), from, NOW);
eq(anns.map((a) => a.key), [`90/${ID}`, `101/${ID}`, `102/${ID}`, `103/${ID}`, `104/${ID}`], "only the writes in the window, one per change on the CI");
eq(anns[1].tags, ["tappaas", `ci:${ID}`, "update", "change:101"], "tagged tappaas, ci:<id>, the verb and change:<id>");
eq(anns[1].time, Date.parse("2026-11-17T09:00:00Z"), "at the change's time");
eq(verbTag("migrate-vm identity"), "migrate-vm", "the verb's tag is its first word");
eq(verbTag("  "), "change", "an empty verb tags as change");
eq(keyOfTags(anns[4].tags), `104/${ID}`, "the key reads back from the tags");
eq(keyOfTags(["tappaas", "deploy"]), null, "an annotation we did not write has no key");

// ── the text: what changed, who, from where ────────────────────────────
const h = identity();
const c = (id: number) => h.changes.find((x) => x.id === id)!;
eq(annotationText(h, c(101)), "identity: update identity (by lars via module-manager): version 2.3 → 2.4", "an update: old → new, who, from where");
eq(annotationText(h, c(102)), "identity: modify identity (by erik via module-manager): cores 2 → 4", "a modify");
eq(annotationText(h, c(103)), "identity: perf stop (by lars via health-manager): investigation removed", "a level change that ends a raise");
eq(annotationText(h, c(104)), "identity: migrate-vm identity (via storage-manager): runs-on tappaas2", "a migration names the new node; no actor, no 'by'");
eq(annotationText(h, c(90)).startsWith("identity: install identity (by lars via module-manager): version 2.3, cores 2, runs-on tappaas1"), true, "a first value has no arrow");
// A raise after an earlier one ended long ago (hrossen, 2026-11-18): the new
// value with its keys, not the old one's truncated JSON beside it.
const raised: CiHistory = {
  ...h,
  attributes: [
    { name: "investigation", value: { by: "lars", level: "trace", until: "2026-11-10T23:00:00Z" }, change: 80, from: "2026-11-10T22:00:00Z", to: "2026-11-10T23:00:00Z" },
    { name: "investigation", value: { by: "lars", level: "service", resolution: "fine", until: "2026-11-17T09:20:00Z" }, change: 101, from: "2026-11-17T09:00:00Z", to: null },
  ],
  relations: [],
};
eq(whatChanged(raised, c(101)), ["investigation by=lars level=service resolution=fine …"], "a new object value shows its keys; a period that ended earlier is not 'before'");
const extended: CiHistory = {
  ...raised,
  attributes: [
    { name: "investigation", value: { by: "lars", level: "service", until: "2026-11-17T09:20:00Z" }, change: 80, from: "2026-11-17T08:00:00Z", to: "2026-11-17T09:00:00Z" },
    { name: "investigation", value: { by: "lars", level: "service", until: "2026-11-17T12:00:00Z" }, change: 101, from: "2026-11-17T09:00:00Z", to: null },
  ],
};
eq(whatChanged(extended, c(101)), ["investigation until=2026-11-17T12:00:00Z"], "an object that changed shows only the keys that changed");
const long: CiHistory = { ...h, attributes: [{ name: "note", value: "x".repeat(100), change: 101, from: "2026-11-17T09:00:00Z", to: null }], relations: [] };
check(annotationText(long, c(101)).endsWith("x…"), "a long value is cut");
const many: CiHistory = { ...h, attributes: Array.from({ length: 9 }, (_, i) => ({ name: `a${i}`, value: i, change: 101, from: "2026-11-17T09:00:00Z", to: null })), relations: [] };
check(annotationText(many, c(101)).endsWith("a5 5 and 3 more"), "at most six items, then how many more");

// ── a run: idempotent, catches up, never duplicates ────────────────────
function grafana(): AnnotateDeps & { store: Annotation[]; up: boolean } {
  const g = {
    store: [] as Annotation[],
    up: true,
    cis: () => [{ id: ID, class: "vm", name: "identity" }, { id: "dead", class: "vm", name: "gone" }],
    history: (id: string) => (id === ID ? identity() : null),
    existing: (f: number, t: number) => (g.up ? new Set(g.store.filter((a) => a.time >= f && a.time <= t).map((a) => keyOfTags(a.tags)!)) : null),
    post: (a: Annotation) => {
      g.store.push(a);
      return true;
    },
  };
  return g;
}
const g = grafana();
let r = runAnnotate(g, { now: NOW, dryRun: true });
eq([r.wanted, r.written, g.store.length], [5, 0, 0], "a dry run writes nothing");
r = runAnnotate(g, { now: NOW });
eq([r.wanted, r.present, r.written, r.unread], [5, 0, 5, ["gone"]], "the first run writes each change once; an unreadable CI is named");
r = runAnnotate(g, { now: NOW });
eq([r.wanted, r.present, r.written, g.store.length], [5, 5, 0, 5], "a rerun writes nothing twice");
g.store.splice(1, 2); // Grafana lost two (a gap)
r = runAnnotate(g, { now: NOW });
eq([r.written, g.store.length], [2, 5], "a gap is caught up from the history");
g.up = false;
r = runAnnotate(g, { now: NOW });
eq([r.grafana, r.written, g.store.length], ["unreachable", 0, 5], "a Grafana that does not answer gets nothing");
const narrow = runAnnotate(grafana(), { now: NOW, fromMs: Date.parse("2026-11-17T09:30:00Z") });
eq(narrow.written, 3, "--since narrows the window");

// ── the live adapter: token on stdin, never in argv ────────────────────
const dir = mkdtempSync(join(tmpdir(), "annotate-test-"));
const tokenFile = join(dir, "token");
writeFileSync(tokenFile, "glsa_secret\n");
check(grafanaEndpoint(dir, { HOME: dir, HEALTH_GRAFANA_TOKEN_FILE: tokenFile }) === null, "no logging module: no endpoint");
writeFileSync(join(dir, "logging.json"), "{}");
const ep = grafanaEndpoint(dir, { HOME: dir, HEALTH_GRAFANA_TOKEN_FILE: tokenFile });
eq(ep?.url, "https://logging.mgmt.internal:3121/grafana", "TLS, through nginx on the query port");
const calls: { args: string[]; input: string }[] = [];
const api = grafanaAnnotations(ep!, (args, input) => {
  calls.push({ args, input });
  return args.includes("POST") ? { rc: 0, stdout: "{}" } : { rc: 0, stdout: JSON.stringify([{ tags: ["tappaas", `ci:${ID}`, "change:7"] }, { tags: ["other"] }]) };
});
eq([...(api.existing(1, 2) ?? [])], [`7/${ID}`], "existing reads the keys from the tags");
check(calls[0].args.some((a) => a.includes("/api/annotations?tags=tappaas&type=annotation&from=1&to=2")), "asks for our tag in the window");
check(api.post(anns[1]), "post answers its success");
check(calls.every((x) => !x.args.join(" ").includes("glsa_secret")), "the token is never in argv");
check(calls.every((x) => x.input === 'header = "Authorization: Bearer glsa_secret"\n'), "the token goes on stdin, as a curl config");
eq(JSON.parse(calls[1].args[calls[1].args.indexOf("--data-binary") + 1]), { time: anns[1].time, tags: anns[1].tags, text: anns[1].text }, "the body is time, tags and text");
const down = grafanaAnnotations(ep!, () => ({ rc: 22, stdout: "" }));
eq(down.existing(1, 2), null, "a refused read is 'did not answer'");

console.log(`annotate: ${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
