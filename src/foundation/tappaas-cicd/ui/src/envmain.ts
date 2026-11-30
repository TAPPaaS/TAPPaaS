// envmain.ts — `console environment`: an Environment Console (ADR-054 D7) on
// its environment's env-control. See envserver.ts for what it serves, stack.ts
// for where its verbs come from.

import { AfterApply, envHealth, envHealthOpts } from "./envhealth";
import { join } from "path";
import { AccessConfig } from "./access";
import { EnvConsoleServer } from "./envserver";
import { EnvCmdbReads } from "./envcmdb";
import { EnvSiteReads, FOUNDATION } from "./envsite";
import { Cmdb } from "./cmdb";
import { GateKeys, fileKeyFetch } from "./gate";
import { Jobs } from "./jobs";
import { loadManifests } from "./manifest";
import { Runner, Streamer, runAsync, streamAsync } from "./run";
import { STACK_DIR, scanStack, stackRunner, stackStamp, stackStreamer } from "./stack";
import { die, info, warn } from "../../lib/ts/src/cli";

export const ENV_PORT = 9097;

export interface EnvOpts {
  environment: string;
  group: string; // the Environment administrators' Authentik group
  firewall: string[]; // the proxy whose X-Authentik-* headers are believed
  allow: string[];
  listen: { host: string; port: number }[];
  stackDir: string;
  stateDir: string;
  gateKeyFile: string;
  cmdbTokenFile: string; // the Environment CMDB's reader token; absent: no CMDB pages
  cmdbUrl: string;
}

const list = (v: string | undefined): string[] => (v ?? "").split(",").map((s) => s.trim()).filter((s) => s.length > 0);

export function parseEnvironment(args: string[], env: Record<string, string | undefined> = process.env): EnvOpts {
  const o: EnvOpts = {
    environment: env.CONSOLE_ENVIRONMENT ?? "",
    group: env.CONSOLE_GROUP ?? "",
    firewall: list(env.CONSOLE_FIREWALL),
    allow: env.CONSOLE_ALLOW ? list(env.CONSOLE_ALLOW) : ["127.0.0.1", "::1"],
    listen: [],
    stackDir: env.CONSOLE_STACK_DIR ?? STACK_DIR,
    stateDir: env.CONSOLE_STATE_DIR ?? "/var/lib/tappaas/env-console",
    gateKeyFile: env.CONSOLE_GATE_KEY_FILE ?? "/var/lib/tappaas/env-console/gate-key.json",
    cmdbTokenFile: env.CONSOLE_CMDB_TOKEN_FILE ?? "/var/lib/env-cmdb/reader-token",
    cmdbUrl: env.CONSOLE_CMDB_URL ?? "http://127.0.0.1:9098",
  };
  let listen = env.CONSOLE_LISTEN ?? `0.0.0.0:${ENV_PORT}`;
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    const next = (): string => {
      const v = args[++i];
      if (v === undefined) die(`${a} requires a value`);
      return v;
    };
    if (a === "--name") o.environment = next();
    else if (a === "--group") o.group = next();
    else if (a === "--firewall") o.firewall = list(next());
    else if (a === "--allow") o.allow = list(next());
    else if (a === "--listen") listen = next();
    else if (a === "--stack-dir") o.stackDir = next();
    else if (a === "--state-dir") o.stateDir = next();
    else if (a === "--gate-key-file") o.gateKeyFile = next();
    else die(`environment: unexpected argument ${a}`);
  }
  if (!o.environment) die("environment: --name <environment> is required");
  if (!o.group) die("environment: --group <the environment administrators' group> is required");
  if (o.firewall.length === 0) die("environment: --firewall <the proxy's address> is required: without it no sign-in is believed");
  o.listen = listen.split(",").map((l: string) => {
    const m = /^(.*):(\d+)$/.exec(l.trim());
    if (!m) die(`--listen ${l}: expected <addr>:<port>`);
    return { host: m![1], port: Number(m![2]) };
  });
  return o;
}

export async function serveEnvironment(o: EnvOpts, version: string): Promise<number> {
  const log = (l: string): void => console.log(`[env-console] ${l}`);
  let server: EnvConsoleServer | null = null;
  const components = () => server?.scan?.components ?? [];
  // Fixture mode (env-fixture-server.sh, development only): the components'
  // bins run as this user, without sudo, and X-Console-Actor says who is signed in.
  const fixtures = process.env.CONSOLE_RUNNER === "fixtures";
  const binOf = (name: string): string => components().find((c) => c.component === name)?.bin ?? name;
  const run: Runner = fixtures ? (b, a, t) => runAsync(binOf(b), a, t) : stackRunner(components, runAsync);
  const stream: Streamer = fixtures ? (b, a, on, t, ctl) => streamAsync(binOf(b), a, on, t, ctl) : stackStreamer(components, streamAsync);
  const access: AccessConfig = {
    firewall: o.firewall,
    allow: o.allow,
    setupAllow: [],
    tokenFile: join(o.stateDir, "no-setup-token"),
    identityFile: o.gateKeyFile,
    trustLocalHeaders: false,
    group: o.group,
    gate: new GateKeys(fileKeyFetch(o.gateKeyFile), log),
    fixtureActor: fixtures ? (process.env.CONSOLE_FIXTURE_ACTOR ?? "admin") : undefined,
  };
  // After a Stack manager's applied job, its drift is read again and the rules
  // assessed (ADR-055 D7), so the Health page shows the change's effect at once.
  const healthOpts = { ...envHealthOpts(), cmdbUrl: o.cmdbUrl, readerTokenFile: o.cmdbTokenFile, stackDir: o.stackDir, sweepDir: join(o.stateDir, "sweep"), out: (l: string) => log(l) };
  const afterApply = fixtures ? null : new AfterApply(run, join(o.stateDir, "sweep"), () => envHealth(["assess"], healthOpts), log);
  const jobs = new Jobs({ stateDir: o.stateDir, configDir: o.stateDir, manifests: () => server?.manifests ?? null, stream, run, log, group: o.group, onDone: (job) => afterApply?.done(job) });
  // The front end packaged with the console; it asks GET /environment and,
  // answered, shows the Environment Console's pages.
  const webDir = process.env.CONSOLE_WEB_DIR ?? join(__dirname, "..", "..", "..", "web", "dist");
  // The Environment CMDB on this VM (ADR-054 D13), read with the reader token;
  // its sweep's outcome is in the console's own state directory.
  const cmdb = new EnvCmdbReads(new Cmdb({ url: o.cmdbUrl, tokenFile: o.cmdbTokenFile, timeoutMs: 10_000 }), join(o.stateDir, "sweep"), Date.now, o.stackDir);
  // What the site knows of its modules (a module's page): the foundation-manager's
  // reads, run as that manager, when it is installed.
  const site = new EnvSiteReads({
    run,
    installed: () => components().some((c) => c.component === FOUNDATION),
    modules: async () => (await cmdb.graph()).objects.filter((x) => x.class === "foundation.module" && !x.placeholder).map((x) => x.name),
    recorded: () => cmdb.modules(),
  });
  server = new EnvConsoleServer({ environment: o.environment, access, version, log, webDir, cmdb, site }, jobs);
  const srv = server;
  // The stack directory is the registry: scanned at start and whenever a
  // manager's install, update or delete changes it (stackStamp: the directory,
  // each manager's own and its descriptor); the manifests follow.
  const rescan = (): void => {
    srv.scan = scanStack(o.stackDir);
    for (const e of srv.scan.errors) warn(`  ${e.component || o.stackDir}: ${e.error}`);
    void loadManifests(run, null, srv.scan.components.map((c) => c.component)).then((ms) => {
      srv.manifests = ms;
      info(`  Stack managers: ${ms.byBin.size} (${[...ms.byBin.keys()].join(", ") || "none"})`);
      for (const e of ms.errors) warn(`  no manifest from ${e.bin}: ${e.error}`);
    });
  };
  let stamp = stackStamp(o.stackDir);
  rescan();
  setInterval(() => {
    const now = stackStamp(o.stackDir);
    if (now === stamp) return;
    stamp = now;
    rescan();
  }, 5_000);
  for (const l of o.listen) {
    await server.listen(l.host, l.port).catch((e: Error) => die(`listen ${l.host}:${l.port}: ${e.message}`));
    info(`Environment Console ${version} for ${o.environment} listening on ${l.host}:${l.port}`);
  }
  info(`  sign-in believed from ${o.firewall.join(", ")}; group ${o.group}; stack directory ${o.stackDir}`);
  return new Promise<number>(() => undefined);
}
