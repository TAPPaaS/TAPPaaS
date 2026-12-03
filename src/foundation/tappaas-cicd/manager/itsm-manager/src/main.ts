// main.ts — itsm-manager: the site's request queue. An Environment asks the
// site for something it cannot make itself (so far: a module whose definition
// says `environmentMayRequest`), through its foundation peer; the request is a
// record here, and a site administrator approves or refuses it. Approving
// installs the module in that Environment with module-manager, as a site job.
//
//   config/requests/<id>.json     one request: who asked, what, why, its state
//
// Its verbs are the only way the records change. The checks of what can never
// be granted are shared with the peer (lib/ts/src/requests.ts).

import { existsSync } from "fs";
import { join } from "path";
import { DieError, die, info } from "../../../lib/ts/src/cli";
import { HelpSpec, checkArgs, renderHelp } from "../../../lib/ts/src/help";
import { defaultConfigDir, mkdirGuarded, writeJsonAtomic } from "../../../lib/ts/src/config-io";
import { spawnGuarded } from "../../../lib/ts/src/exec";
import { currentJob } from "../../../lib/ts/src/job";
import { Ask, SiteRequest, installing, readRequests, refusal, requestId, requestsDir, withRequestLock } from "../../../lib/ts/src/requests";

export const VERSION = "0.1.0";

const HELP: HelpSpec = {
  name: "itsm-manager",
  version: VERSION,
  tagline: "the site's request queue: what an Environment asks the site for, approved or refused by a site administrator",
  verbs: [
    {
      usage: "request list [--environment <env>] [--json]",
      effect: "read",
      note: "The requests, waiting ones first: which Environment asked, for what, why, and where each stands.",
      options: [["--environment E", "Only this Environment's requests."], ["--json", "Print them as JSON."]],
    },
    { usage: "request show <id> [--json]", effect: "read", note: "One request in full.", options: [["--json", "Print it as JSON."]] },
    {
      usage: "request add <module> --environment <env> --name <instance> [--set <field>=<value>]... --why <sentence> [--by <name>] [--apply]",
      note: "Record what an Environment asks for; the foundation peer does this when an Environment asks. Refused at once when it can never be granted.",
      options: [
        ["--environment E", "The Environment that asks."],
        ["--name N", "The instance, named <environment>-<name>."],
        ["--set F=V", "A field the module lets an Environment set (repeatable)."],
        ["--why W", "One sentence: what it is for."],
        ["--by B", "Who asked, as the Environment names them (default: the console user)."],
        ["--apply", "Record it (default: show what would be recorded)."],
      ],
    },
    {
      usage: "request approve <id> [--apply]",
      note: "Approve a waiting request: install the module in the Environment that asked, with the fields it set. A request left approved by an install that stopped half-way is approved again the same way.",
      options: [["--apply", "Approve and install it (default: show what would be installed)."]],
    },
    {
      usage: "request refuse <id> --why <sentence> [--apply]",
      note: "Refuse a waiting request (or one left approved by an install that stopped), saying why; the Environment sees the reason.",
      options: [["--why W", "One sentence the Environment will read."], ["--apply", "Refuse it (default: show what would be recorded)."]],
    },
  ],
};

const opt = (args: string[], name: string): string | null => {
  const i = args.indexOf(name);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : null;
};
const opts = (args: string[], name: string): string[] => args.flatMap((a, i) => (a === name && i + 1 < args.length ? [args[i + 1]] : []));
const now = (): Date => (process.env.ITSM_NOW ? new Date(process.env.ITSM_NOW) : new Date());
const moduleManager = (): string => process.env.MODULE_MANAGER_BIN ?? "module-manager";

function line(r: SiteRequest): string {
  const set = Object.entries(r.set).map(([k, v]) => `${k}=${v}`).join(" ");
  const tail = r.state === "refused" || r.state === "failed" ? `: ${r.reason ?? ""}` : r.decidedBy ? ` by ${r.decidedBy}` : "";
  return `${r.id}  ${r.state}${tail}\n    ${r.environment} asks for ${r.module} as ${r.instance}${set ? ` (${set})` : ""}${r.by ? `, asked by ${r.by}` : ""}\n    why: ${r.why}`;
}

function find(cfg: string, id: string | undefined): SiteRequest {
  if (!id || id.startsWith("--")) die("a request's id (request list shows them)");
  const r = readRequests(cfg).find((x) => x.id === id);
  if (!r) die(`no request ${id}`);
  return r;
}

function save(cfg: string, r: SiteRequest): void {
  mkdirGuarded(requestsDir(cfg), { recursive: true });
  writeJsonAtomic(join(requestsDir(cfg), `${r.id}.json`), r);
}

function list(cfg: string, args: string[]): number {
  const env = opt(args, "--environment");
  const order: Record<string, number> = { waiting: 0, approved: 1, failed: 2, installed: 3, refused: 4 };
  const rs = readRequests(cfg)
    .filter((r) => !env || r.environment === env)
    .sort((a, b) => order[a.state] - order[b.state] || a.id.localeCompare(b.id));
  if (args.includes("--json")) {
    info(JSON.stringify({ requests: rs }, null, 2));
    return 0;
  }
  if (!rs.length) info("No requests.");
  for (const r of rs) info(line(r));
  return 0;
}

function add(cfg: string, args: string[]): number {
  const module = args[2];
  if (!module || module.startsWith("--")) die("request add <module> --environment <env> --name <instance> --why <sentence>");
  const environment = opt(args, "--environment");
  const instance = opt(args, "--name");
  const why = opt(args, "--why");
  if (!environment || !instance || !why) die("request add needs --environment, --name and --why");
  const set: Record<string, string> = {};
  for (const s of opts(args, "--set")) {
    const i = s.indexOf("=");
    if (i < 1) die(`--set ${s}: field=value`);
    set[s.slice(0, i)] = s.slice(i + 1);
  }
  const ask: Ask = { environment, module, instance, set, why };
  const no = refusal(cfg, ask);
  if (no) die(no);
  const at = now();
  const r: SiteRequest = { id: requestId(at, instance), kind: "module", environment, module, instance, set, why, by: opt(args, "--by") ?? currentJob().actor, at: at.toISOString(), state: "waiting", decidedBy: null, decidedAt: null, reason: null };
  if (!args.includes("--apply")) {
    info(`Would record: ${environment} asks for ${module} as ${instance}; it waits for a site administrator.`);
    return 2;
  }
  save(cfg, r);
  info(`Recorded ${r.id}: waits for a site administrator to approve it.`);
  return 0;
}

/** A change holds the queue's lock (the peer and a direct run may both write); a preview writes nothing and takes none. */
function locked<T>(cfg: string, args: string[], fn: () => T): T {
  return args.includes("--apply") ? withRequestLock(cfg, fn) : fn();
}

function decidable(r: SiteRequest): void {
  // An approved request reads as approved only while its instance is not there; once its install's process is gone it stopped half-way.
  if (installing(r)) die(`${r.id} is being installed now`);
  if (r.state !== "waiting" && r.state !== "approved") die(`${r.id} is ${r.state}, not waiting`);
}

function approve(cfg: string, args: string[]): number {
  // The queue is locked while the request is checked and marked, and again for the outcome; not during the install.
  const start = locked(cfg, args, () => {
    const r = find(cfg, args[2]);
    decidable(r);
    // What could never be granted is checked again: the module, its fields, the name.
    const no = refusal(cfg, r, readRequests(cfg).filter((x) => x.id !== r.id));
    if (no) die(no);
    const argv = ["add", r.module, "--environment", r.environment, "--instance", r.instance, ...Object.entries(r.set).flatMap(([k, v]) => [`--${k}`, v])];
    if (!args.includes("--apply")) return { r, argv, decided: null };
    const decided = { decidedBy: currentJob().actor, decidedAt: now().toISOString() };
    save(cfg, { ...r, state: "approved", ...decided, installer: process.pid });
    return { r, argv, decided };
  });
  const { r, argv, decided } = start;
  if (!decided) {
    info(`Would install ${r.module} as ${r.instance} in ${r.environment}: module-manager ${argv.join(" ")}`);
    return 2;
  }
  info(`Approved ${r.id}; installing ${r.instance}.`);
  const p = spawnGuarded(moduleManager(), argv, { stdio: "inherit" });
  const ok = p.status === 0 && existsSync(join(cfg, `${r.instance}.json`));
  withRequestLock(cfg, () =>
    save(cfg, ok
      ? { ...r, state: "installed", ...decided, installer: null }
      : { ...r, state: "failed", ...decided, installer: null, reason: `module-manager add exited ${p.status ?? "?"}; see this job's output` }),
  );
  if (!ok) die(`installing ${r.instance} failed; the request is marked failed`);
  info(`Installed ${r.instance} in ${r.environment}.`);
  return 0;
}

function refuse(cfg: string, args: string[]): number {
  const r = find(cfg, args[2]);
  decidable(r);
  const why = opt(args, "--why");
  if (!why || !why.trim() || why.length > 200 || /[\n\r]/.test(why)) die("--why: one sentence, at most 200 characters");
  if (!args.includes("--apply")) {
    info(`Would refuse ${r.id}: ${why}`);
    return 2;
  }
  save(cfg, { ...r, state: "refused", decidedBy: currentJob().actor, decidedAt: now().toISOString(), reason: why });
  info(`Refused ${r.id}.`);
  return 0;
}

export function run(args: string[]): number {
  if (args.length === 0 || args[0] === "help" || ((args[0] === "--help" || args[0] === "-h") && !args.includes("--json"))) {
    info(renderHelp(HELP));
    return 0;
  }
  if (args[0] === "--version" || args[0] === "version") {
    info(`itsm-manager ${VERSION}`);
    return 0;
  }
  const rc = checkArgs(HELP, args);
  if (rc !== undefined) return rc;
  const cfg = defaultConfigDir();
  if (args[0] !== "request") die(`unknown verb '${args[0]}' — see 'itsm-manager --help'`);
  switch (args[1]) {
    case "list":
      return list(cfg, args);
    case "show": {
      const r = find(cfg, args[2]);
      info(args.includes("--json") ? JSON.stringify(r, null, 2) : line(r));
      return 0;
    }
    case "add":
      return locked(cfg, args, () => add(cfg, args));
    case "approve":
      return approve(cfg, args);
    case "refuse":
      return locked(cfg, args, () => refuse(cfg, args));
  }
  die(`unknown verb 'request ${args[1] ?? ""}' — see 'itsm-manager --help'`);
}

if (require.main === module) {
  try {
    process.exitCode = run(process.argv.slice(2));
  } catch (e) {
    if (e instanceof DieError) process.exitCode = 1;
    else if (e instanceof Error) {
      console.error(`[Error] ${e.message}`);
      process.exitCode = 1;
    } else throw e;
  }
}
