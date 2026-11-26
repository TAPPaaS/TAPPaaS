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
