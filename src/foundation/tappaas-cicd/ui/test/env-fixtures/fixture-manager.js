// fixture-manager.js — a fixture Stack manager for env-fixture-server.sh
// (development only), copied beside each fixture's bin wrapper. It answers
// from the files in its manager's directory: `--help --json` with
// manifest.json (rendered from the real manager's help), a read with
// answers.json's text for the verb, a change as the real ones do: without
// --apply the plan, exit 2; with --apply what was done. A verb that reads a
// secret from stdin refuses without one.
//   <manager dir>/bin/fixture-manager.js <verb words> <args…> [--apply]
const fs = require("fs");
const path = require("path");
const dir = path.join(__dirname, "..");
const manifest = JSON.parse(fs.readFileSync(path.join(dir, "manifest.json"), "utf8"));
let answers = {};
try {
  answers = JSON.parse(fs.readFileSync(path.join(dir, "answers.json"), "utf8"));
} catch {
  // no answers: the generic words
}
const args = process.argv.slice(2);
if (args.includes("--help") && args.includes("--json")) {
  process.stdout.write(JSON.stringify(manifest) + "\n");
  process.exit(0);
}
// The longest verb whose words start the call.
const verb = manifest.verbs
  .filter((v) => v.keys.some((k) => k.every((w, i) => args[i] === w)))
  .sort((a, b) => b.keys[0].length - a.keys[0].length)[0];
if (!verb) {
  process.stderr.write(`${manifest.name}: unknown verb: ${args.join(" ")}\n`);
  process.exit(1);
}
const rest = args.slice(verb.keys[0].length).filter((a) => a !== "--apply" && a !== "--json");
const said = (answers[verb.verb] ?? {});
const fill = (t) => t.replace(/\{(\d+)\}/g, (_, i) => rest[Number(i)] ?? "").replace(/\{args\}/g, rest.join(" "));
const optOf = (name) => {
  const i = args.indexOf(name);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : (said.defaults ?? {})[name];
};
const positional = args.slice(verb.keys[0].length).filter((a, i, all) => !a.startsWith("--") && !(i > 0 && all[i - 1].startsWith("--") && all[i - 1] !== "--json" && all[i - 1] !== "--apply"));
const fillFile = (t) => t.replace(/\{(\d+)\}/g, (_, i) => positional[Number(i)] ?? "").replace(/\{(--[a-z-]+)\}/g, (_, o) => optOf(o) ?? "");
// A performance answer captured at another time, moved so its last point is now.
function shifted(doc) {
  const ts = (doc.series ?? []).flatMap((s) => s.points.map((p) => p.t));
  if (!ts.length) return doc;
  const by = Date.now() - Math.max(...ts);
  return {
    ...doc,
    series: doc.series.map((s) => ({ ...s, points: s.points.map((p) => ({ ...p, t: p.t + by })) })),
    annotations: (doc.annotations ?? []).map((a) => ({ ...a, at: new Date(Date.parse(a.at) + by).toISOString() })),
  };
}
// The site cannot be reached (env-fixture-server.sh --site-unreachable, or the
// file touched in the copied stack): every read that asks the site fails as the
// real manager's does.
if (verb.preview.kind === "read" && said.missing && fs.existsSync(path.join(dir, "site-unreachable"))) {
  process.stderr.write(fillFile(said.missing) + "\n");
  process.exit(1);
}
const withOpt = Object.keys(said.fileWith ?? {}).find((o) => args.includes(o));
if (verb.preview.kind === "read" && (said.file || withOpt)) {
  const rel = fillFile(withOpt ? said.fileWith[withOpt] : said.file);
  const file = path.join(dir, rel);
  if (rel.split("/").includes("..") || !fs.existsSync(file)) {
    process.stderr.write(fillFile(said.missing ?? `${verb.verb}: nothing in the fixture`) + "\n");
    process.exit(1);
  }
  const doc = JSON.parse(fs.readFileSync(file, "utf8"));
  // Written at once: a large answer through a pipe is cut short by exit otherwise.
  fs.writeSync(1, JSON.stringify(said.shiftTime && doc ? shifted(doc) : doc) + "\n");
  process.exit(0);
}
if (verb.preview.kind === "read") {
  process.stdout.write(fill(said.read ?? `${verb.verb}: nothing to show in the fixture`) + "\n");
  process.exit(0);
}
if (verb.preview.kind === "none") {
  const input = (() => {
    try {
      return fs.readFileSync(0, "utf8").split("\n")[0];
    } catch {
      return "";
    }
  })();
  if (!input) {
    process.stderr.write(`${manifest.name} ${verb.verb}: no password on the first line of stdin\n`);
    process.exit(1);
  }
  process.stdout.write(fill(said.apply ?? `${verb.verb} ${rest.join(" ")}: done`) + "\n");
  process.exit(0);
}
if (args.includes("--apply")) {
  process.stdout.write(fill(said.apply ?? `${verb.verb} ${rest.join(" ")}: done; reported to the Environment CMDB`) + "\n");
  process.exit(0);
}
process.stdout.write(fill(said.preview ?? `would ${verb.verb} ${rest.join(" ")}`) + "\n");
process.exit(2);
