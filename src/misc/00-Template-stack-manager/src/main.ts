// main.ts — the template Stack manager (ADR-054). Copy the directory, rename
// template-manager everywhere, and replace the three functions marked APP:
// probe (read what one managed module holds), apply (change one thing in it)
// and the CMDB report's classes. Everything else is the contract every Stack
// manager keeps, and the Environment Console relies on:
//
//   --help --json            its verbs, rendered from HELP (lib/ts help.ts): the console offers exactly these
//   status                   what it manages and in what state
//   report [--discover]      what the modules hold, sent to the Environment CMDB (D13); --json prints it
//   adopt <instance>         take what a module holds as its desired state (a plan; --apply writes it)
//   drift                    desired against what the modules hold
//   item set …               an example change: a plan by default, --apply makes it
//
// Where things are (ADR-054 D5, D12), each overridable for tests:
//   credentials  /var/lib/tappaas/stack/<component>/credentials/<instance>.json   (TEMPLATE_STACK_DIR)
//   desired      ~tappaas/config/<stack>/<component>.json                         (TEMPLATE_CONFIG_DIR)
//
// It runs as its own user on env-control, never as tappaas; the Environment
// Console runs it with sudo -u <component>.

import { existsSync, readdirSync, readFileSync } from "fs";
import { join } from "path";
import { DieError, die, info, warn } from "../../../lib/ts/src/cli";
import { HelpSpec, checkArgs, renderHelp } from "../../../lib/ts/src/help";
import { writeJsonAtomic } from "../../../lib/ts/src/config-io";

export const COMPONENT = "template-manager";
export const STACK = "template";
export const VERSION = "0.1.0";

export const HELP: HelpSpec = {
  name: COMPONENT,
  version: VERSION,
  tagline: "the template Stack manager: copy it to write one",
  verbs: [
    { usage: "status [--json]", note: "What it manages: each module it holds a credential for, and whether it is adopted.", options: [["--json", "Print it as JSON."]] },
    { usage: "report [--discover] [--json]", note: "Read what the modules hold and send it to the Environment CMDB.", options: [["--discover", "Read everything, at full depth."], ["--json", "Print the report instead of sending it."]] },
    { usage: "adopt <instance> [--apply]", note: "Take what a module holds now as its desired state.", options: [["--apply", "Write it (default: show what would be written)."]] },
    { usage: "drift [--json]", note: "What differs between the desired state and what the modules hold.", options: [["--json", "Print it as JSON."]] },
    { usage: "item set <instance> <name> <value> [--apply]", note: "Set one item in a module, and in its desired state.", options: [["--apply", "Make the change (default: show it)."]] },
  ],
};

// ── where things are ─────────────────────────────────────────────────────

const stackDir = (): string => process.env.TEMPLATE_STACK_DIR ?? join("/var/lib/tappaas/stack", COMPONENT);
const desiredFile = (): string => join(process.env.TEMPLATE_CONFIG_DIR ?? join("/home/tappaas/config", STACK), `${COMPONENT}.json`);

// A credential the module issued for this manager (stack-credential.sh issue).
export interface Credential {
  instance: string;
  kind: string;
  url?: string;
  header?: string;
  value?: string;
}

// The modules it may manage: exactly the ones it holds a credential for.
export function credentials(dir: string = join(stackDir(), "credentials")): Credential[] {
  if (!existsSync(dir)) return [];
  return readdirSync(dir)
    .filter((f) => f.endsWith(".json"))
    .sort()
    .map((f) => JSON.parse(readFileSync(join(dir, f), "utf8")) as Credential)
    .filter((c) => typeof c.instance === "string");
}

export type Items = Record<string, string>;
export interface Desired {
  instances: Record<string, { items: Items }>;
}

export function readDesired(file: string = desiredFile()): Desired {
  if (!existsSync(file)) return { instances: {} };
  return JSON.parse(readFileSync(file, "utf8")) as Desired;
}

// ── APP: replace these with your application's API ──────────────────────

// What one module holds now.
async function probe(c: Credential): Promise<Items> {
  if (!c.url) throw new Error(`${c.instance}: its credential names no url`);
  const r = await fetch(`${c.url}/items`, { headers: c.header && c.value ? { [c.header]: c.value } : {}, signal: AbortSignal.timeout(10_000) });
  if (!r.ok) throw new Error(`${c.instance}: GET /items answered ${r.status}`);
  return ((await r.json()) as { items?: Items }).items ?? {};
}

// Change one item in one module.
async function apply(c: Credential, name: string, value: string): Promise<void> {
  if (!c.url) throw new Error(`${c.instance}: its credential names no url`);
  const headers: Record<string, string> = { "Content-Type": "application/json" };
  if (c.header && c.value) headers[c.header] = c.value;
  const r = await fetch(`${c.url}/items/${encodeURIComponent(name)}`, { method: "PUT", headers, body: JSON.stringify({ value }), signal: AbortSignal.timeout(10_000) });
  if (!r.ok) throw new Error(`${c.instance}: PUT /items/${name} answered ${r.status}`);
}

// The report: the classes are this manager's (cmdb-model.json); a module is the
// foundation-manager's foundation.module, referred to by name (a placeholder
// until the foundation-manager reports it, ADR-054 D13).
export function reportOf(found: Record<string, Items>): { objects: unknown[]; relations: unknown[] } {
  const objects: unknown[] = [];
  const relations: unknown[] = [];
  for (const [inst, items] of Object.entries(found)) {
    for (const [name, value] of Object.entries(items)) {
      objects.push({ class: "template.item", name: `${inst}/${name}`, attributes: { value } });
      relations.push({ type: "part-of", from: { class: "template.item", name: `${inst}/${name}` }, to: { class: "foundation.module", name: inst } });
    }
  }
  return { objects, relations };
}

// ── the contract ────────────────────────────────────────────────────────

export function driftOf(desired: Desired, found: Record<string, Items>): { instance: string; item: string; desired: string | null; actual: string | null }[] {
  const out: { instance: string; item: string; desired: string | null; actual: string | null }[] = [];
  for (const [inst, d] of Object.entries(desired.instances)) {
    const a = found[inst] ?? {};
    for (const name of new Set([...Object.keys(d.items), ...Object.keys(a)])) {
      const want = d.items[name] ?? null;
      const have = a[name] ?? null;
      if (want !== have) out.push({ instance: inst, item: name, desired: want, actual: have });
    }
  }
  return out;
}

async function findAll(): Promise<Record<string, Items>> {
  const found: Record<string, Items> = {};
  for (const c of credentials()) {
    try {
      found[c.instance] = await probe(c);
    } catch (e) {
      warn(`${(e as Error).message}`);
    }
  }
  return found;
}

function credentialOf(inst: string): Credential {
  const c = credentials().find((x) => x.instance === inst);
  if (!c) die(`${COMPONENT} holds no credential for '${inst}': it manages only the modules that issued it one`);
  return c;
}

export async function run(args: string[]): Promise<number> {
  if (args.length === 0 || ((args[0] === "--help" || args[0] === "-h") && !args.includes("--json"))) {
    info(renderHelp(HELP));
    return 0;
  }
  const rc = checkArgs(HELP, args);
  if (rc !== undefined) return rc;
  const json = args.includes("--json");
  const applyIt = args.includes("--apply");
  const pos = args.filter((a) => !a.startsWith("--"));

  if (args[0] === "status") {
    const desired = readDesired();
    const rows = credentials().map((c) => ({ instance: c.instance, adopted: c.instance in desired.instances }));
    if (json) info(JSON.stringify({ component: COMPONENT, instances: rows }, null, 2));
    else if (rows.length === 0) info(`${COMPONENT} holds no credential yet: no module of the ${STACK} stack offers one in this environment.`);
    else for (const r of rows) info(`${r.instance}: ${r.adopted ? "adopted" : "found, not adopted (adopt it to manage it)"}`);
    return 0;
  }

  if (args[0] === "report") {
    const doc = reportOf(await findAll());
    if (json) {
      info(JSON.stringify(doc, null, 2));
      return 0;
    }
    // The Environment CMDB's API on env-control (ADR-054 D13), with the token
    // stackHost put in its credentials: the token says who reports, and the CMDB
    // takes objects of this manager's own classes only.
    const url = process.env.CMDB_URL ?? "http://127.0.0.1:9098";
    const tokenFile = join(stackDir(), "credentials", "cmdb-token");
    try {
      if (!existsSync(tokenFile)) throw new Error(`no token at ${tokenFile} yet`);
      const token = readFileSync(tokenFile, "utf8").trim();
      const r = await fetch(`${url}/v1/report`, { method: "POST", headers: { "Content-Type": "application/json", Authorization: `Bearer ${token}` }, body: JSON.stringify({ source: COMPONENT, ...doc }), signal: AbortSignal.timeout(15_000) });
      if (!r.ok) throw new Error(`answered ${r.status}: ${((await r.json().catch(() => ({}))) as { error?: string }).error ?? ""}`);
      info(`reported ${doc.objects.length} object(s) to the Environment CMDB`);
      return 0;
    } catch (e) {
      warn(`the Environment CMDB at ${url} did not take the report (${(e as Error).message}); --json prints it`);
      return 1;
    }
  }

  if (args[0] === "adopt") {
    const inst = pos[1] ?? die("adopt <instance>");
    const items = await probe(credentialOf(inst));
    const desired = readDesired();
    const next: Desired = { instances: { ...desired.instances, [inst]: { items } } };
    if (!applyIt) {
      info(`would adopt ${inst}: ${Object.keys(items).length} item(s) become its desired state`);
      return 2; // a plan with changes pending (the console's apply-flag preview)
    }
    writeJsonAtomic(desiredFile(), next);
    info(`adopted ${inst}`);
    return 0;
  }

  if (args[0] === "drift") {
    const d = driftOf(readDesired(), await findAll());
    if (json) info(JSON.stringify({ component: COMPONENT, drift: d }, null, 2));
    else if (d.length === 0) info("no drift: every adopted module holds what is desired");
    else for (const x of d) info(`${x.instance}: ${x.item} is ${x.actual ?? "absent"}, desired ${x.desired ?? "absent"}`);
    return 0;
  }

  if (args[0] === "item" && args[1] === "set") {
    const [, , inst, name, value] = pos;
    if (!inst || !name || value === undefined) die("item set <instance> <name> <value>");
    const c = credentialOf(inst);
    const desired = readDesired();
    if (!(inst in desired.instances)) die(`${inst} is not adopted yet: adopt it first, so its present state is kept`);
    if (!applyIt) {
      info(`would set ${name} = ${value} in ${inst}`);
      return 2;
    }
    await apply(c, name, value);
    desired.instances[inst].items[name] = value;
    writeJsonAtomic(desiredFile(), desired);
    info(`set ${name} = ${value} in ${inst}`);
    return 0;
  }

  return die(`unknown verb: ${args.join(" ")}`);
}

if (require.main === module) {
  void run(process.argv.slice(2)).then(
    (rc) => process.exit(rc),
    (e: Error) => {
      // die() has said why already; anything else is said here.
      if (!(e instanceof DieError)) console.error(`[Error] ${e.message}`);
      process.exit(1);
    },
  );
}
