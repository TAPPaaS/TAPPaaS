// console — the TAPPaaS console's backend (ADR-034).
//
// A service of the mothership, run as `tappaas` by tappaas-console.service
// (tappaas-cicd.nix). It reads the site only through the managers' --json
// (run.ts, reads.ts) and caches what they say; it changes the site only by
// running manager verbs as jobs (jobs.ts), each validated against the verb
// manifests (manifest.ts), previewed before it is applied and recorded in
// Activity. Its own files are the state directory's: jobs.jsonl and the health
// document it hands to `network-manager topology --health`.
//
//   console serve [--listen <addr:port>[,...]] [--allow <addr>[,...]] [--web <dir>]
//                 [--state-dir <dir>] [--config-dir DIR]
//
// Settings fall back to CONSOLE_* environment variables (the unit sets none, so
// the defaults below are the installed behaviour).

import { envHealth, envHealthOpts } from "./envhealth";
import { existsSync, readFileSync, watchFile } from "fs";
import { lookup } from "dns";
import { networkInterfaces } from "os";
import { join } from "path";
import { AccessConfig, Me, addrMatches, setupState } from "./access";
import { GateKeys, authentikKeyFetch } from "./gate";
import { Cmdb } from "./cmdb";
import { FoundationPeer, IdentityRecords, PEER_PORT } from "./peer";
import { HealthLive } from "./healthlive";
import { moduleHealth } from "./health";
import { Jobs, RESTART_MARKER, restartDue, takeRestartMarker } from "./jobs";
import { KEY_FILE, LiteLLM } from "./litellm";
import { Assistant } from "./assistant";
import { lokiConfig } from "./assistant-tools";
import { Perf } from "./perf";
import { perfDeps } from "./perfwire";
import { Conversations } from "./conversations";
import { loadManifests, registeredManagers } from "./manifest";
import { Reads } from "./reads";
import { FixtureMode, openFixtures, phaseFrom } from "./fixtures";
import { Runner, Streamer, runAsync, streamAsync } from "./run";
import { ConsoleServer } from "./server";
import { HelpSpec, checkArgs, renderHelp } from "../../lib/ts/src/help";
import { DieError, die, guarded, info, requireOperator, warn } from "../../lib/ts/src/cli";
import { defaultConfigDir } from "../../lib/ts/src/config-io";
import { mgmtDomain, queryClusterNodes } from "../../lib/ts/src/cluster";
import { recordSetupTest, setupCheckModules } from "./setup";
import { parseEnvironment, serveEnvironment } from "./envmain";

export const VERSION = "0.1.0";
export const DEFAULT_PORT = 9097;

export const HELP: HelpSpec = {
  name: "console",
  version: VERSION,
  tagline: "the TAPPaaS console backend",
  verbs: [
    {
      usage: "serve [--listen <addr:port>] [--allow <addr>] [--web <dir>] [--state-dir <dir>] [--trust-local-headers]",
      options: [
        ["--listen <addr:port>", `Where to listen, comma-separated (default: the mothership's mgmt address and 127.0.0.1, port ${DEFAULT_PORT}).`],
        ["--allow <addr>", "Peers accepted besides the firewall, comma-separated addresses or a.b.c.d/n (default: loopback)."],
        ["--web <dir>", "The built front end (default: the one packaged with the console)."],
        ["--state-dir <dir>", "Where Activity's jobs.jsonl and the health document for the topology are kept (default: /var/lib/tappaas/console)."],
        ["--trust-local-headers", "Development: believe X-Authentik-* from an --allow peer too, to try the roles."],
      ],
      details:
        "Accepts connections only from the firewall (where Caddy and the Authentik gate run) and from\n" +
        "--allow; the X-Authentik-* headers are believed only from the firewall. While the setup\n" +
        "token file exists, the mgmt and admin networks are accepted too, each request with the token;\n" +
        "the first installer through the gate deletes the file.",
    },
    {
      usage: "environment --name <env> --group <group> --firewall <addr> [--listen <addr:port>] [--allow <addr>] [--stack-dir <dir>] [--state-dir <dir>] [--gate-key-file <file>]",
      options: [
        ["--name <env>", "The environment this console serves."],
        ["--group <group>", "The Authentik group of the environment's administrators: the only people let in."],
        ["--firewall <addr>", "The proxy (Caddy and the Authentik gate) whose sign-in headers are believed, comma-separated."],
        ["--listen <addr:port>", "Where to listen, comma-separated (default 0.0.0.0:9097)."],
        ["--allow <addr>", "Peers accepted besides the proxy, comma-separated (default: loopback, which reads only)."],
        ["--stack-dir <dir>", "Where the Stack managers are (default /var/lib/tappaas/stack)."],
        ["--state-dir <dir>", "Where Activity is kept (default /var/lib/tappaas/env-console)."],
        ["--gate-key-file <file>", "The gate's key for the console's route, written by the foundation (default <state-dir>/gate-key.json)."],
      ],
      details:
        "An Environment Console, on the environment's control plane: the Stack managers found in the\n" +
        "stack directory and the verbs their --help --json declares, each run as the manager's own user,\n" +
        "every change a job with its preview. Nothing of the site.",
    },
    {
      usage: "gate-key <host>",
      options: [],
      details:
        "On the mothership: print, as JSON, the identity gate's key for the console route <host>\n" +
        "(console.<domain>), read from Authentik, for an Environment Console's --gate-key-file. It holds\n" +
        "a secret: env-control's update pipes it to the console's own file and never writes it here.",
    },
  ],
  common: [["--config-dir DIR", "Config root (default: $TAPPAAS_CONFIG, $CONFIG_DIR or /home/tappaas/config)."]],
  notes: [
    "Environment: CONSOLE_LISTEN, CONSOLE_ALLOW, CONSOLE_WEB_DIR, CONSOLE_STATE_DIR,\n" +
      "CONSOLE_MGMT_WAIT (seconds to wait at start for the mothership's mgmt address, then fail;\n" +
      "default 120),\n" +
      "CONSOLE_FIREWALL (the firewall's address; default the gateway of mgmt's network in zones.json),\n" +
      "CONSOLE_SETUP_ALLOW, CONSOLE_SETUP_TOKEN_FILE, CONSOLE_SECRETS_DIR (where the wizard's\n" +
      "credential files go; default $HOME), CONSOLE_MANIFEST_FILE\n" +
      "(default <config>/console-setup-token), CONSOLE_JOURNAL_DAYS (default 7),\n" +
      "CONSOLE_LITELLM_KEY_FILE (the assistant's LiteLLM key; default /etc/secrets/litellm-svckey.env),\n" +
      "CONSOLE_AUTHENTIK_CREDENTIALS (where the gate's provider keys are read; default\n" +
      "$HOME/.authentik-credentials.txt),\n" +
      "CMDB_URL, CMDB_TOKEN_FILE (the CMDB's API; default http://127.0.0.1:9098, /etc/secrets/cmdb-token),\n" +
      "CONSOLE_LOKI_URL, CONSOLE_LOKI_PASSWORD_FILE (its logs tool), CONSOLE_REPO (the managers' READMEs;\n" +
      "default /home/tappaas/TAPPaaS), TAPPAAS_WAN_ADDRESS_FILE (what the WAN held at the last\n" +
      "network update; default /var/lib/tappaas/wan-address.json).\n" +
      "Fixture mode, no live system (src/fixtures.ts, ui/fixture-server.sh): CONSOLE_RUNNER=fixtures with\n" +
      "CONSOLE_FIXTURES=<dir>, CONSOLE_FIXTURES_JOURNAL (default <dir>/journal.jsonl), CONSOLE_NOW=<iso>.",
  ],
};

export interface ServeOpts {
  configDir: string;
  listen: { host: string; port: number }[] | null; // null: the defaults
  allow: string[];
  webDir: string | null;
  stateDir: string;
  trustLocalHeaders: boolean;
}

const list = (v: string | undefined): string[] => (v ?? "").split(",").map((s) => s.trim()).filter((s) => s.length > 0);

// Where the console module published the console, for the refusal page.
export function publishedConsole(file: string): string | null {
  try {
    const m = JSON.parse(readFileSync(file, "utf8")) as { proxyDomain?: string; config?: Record<string, { proxyDomain?: string }> };
    const d = m.config?.["network:proxy"]?.proxyDomain ?? m.proxyDomain;
    return d ? `https://${d}/` : null;
  } catch {
    return null;
  }
}

// The networks install-access.sh added for the install LAN: one CIDR per line;
// anything else is ignored, a missing file adds nothing.
export function extraSetupAllow(file: string): string[] {
  let text = "";
  try {
    text = readFileSync(file, "utf8");
  } catch {
    return [];
  }
  return text.split("\n").map((l) => l.trim()).filter((l) => /^\d{1,3}(\.\d{1,3}){3}\/\d{1,2}$/.test(l));
}

export function parseListen(v: string): { host: string; port: number }[] {
  return list(v).map((e) => {
    const m = /^(.*):(\d+)$/.exec(e);
    if (!m) die(`--listen ${e}: expected <addr>:<port>`);
    const port = Number(m[2]);
    if (port < 1 || port > 65535) die(`--listen ${e}: port out of range`);
    return { host: m[1].replace(/^\[(.*)\]$/, "$1"), port };
  });
}

export function parseServe(args: string[]): ServeOpts {
  const env = process.env;
  const o: ServeOpts = {
    configDir: defaultConfigDir(),
    listen: env.CONSOLE_LISTEN ? parseListen(env.CONSOLE_LISTEN) : null,
    allow: env.CONSOLE_ALLOW ? list(env.CONSOLE_ALLOW) : ["127.0.0.1", "::1"],
    webDir: env.CONSOLE_WEB_DIR ?? null,
    stateDir: env.CONSOLE_STATE_DIR ?? (env.CONSOLE_RUNNER === "fixtures" ? "/tmp/tappaas-console-fixtures" : "/var/lib/tappaas/console"),
    trustLocalHeaders: env.CONSOLE_TRUST_LOCAL_HEADERS === "1",
  };
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    const next = (): string => {
      const v = args[++i];
      if (v === undefined) die(`${a} requires a value`);
      return v;
    };
    if (a === "--listen") o.listen = parseListen(next());
    else if (a === "--allow") o.allow = list(next());
    else if (a === "--web") o.webDir = next();
    else if (a === "--state-dir") o.stateDir = next();
    else if (a === "--config-dir") o.configDir = next();
    else if (a === "--trust-local-headers") o.trustLocalHeaders = true;
    else die(`serve: unexpected argument ${a}`);
  }
  return o;
}

// A zone's network from zones.json, e.g. mgmt → 10.0.0.0/24.
export function zoneNetwork(configDir: string, zone: string): string | null {
  try {
    const z = JSON.parse(readFileSync(join(configDir, "zones.json"), "utf8")) as Record<string, { ip?: unknown }>;
    const ip = z[zone]?.ip;
    return typeof ip === "string" && /^\d+\.\d+\.\d+\.\d+\/\d+$/.test(ip) ? ip : null;
  } catch {
    return null;
  }
}

// The mothership's own address on mgmt: the interface address inside mgmt's network.
export function mgmtAddress(net: string | null): string | null {
  if (!net) return null;
  for (const addrs of Object.values(networkInterfaces())) {
    for (const a of addrs ?? []) {
      if ((a.family === "IPv4" || a.family === 4) && !a.internal && addrMatches(a.address, net)) return a.address;
    }
  }
  return null;
}

// The address to listen on in mgmt, when the network has not brought it up yet
// (a network restart can start the console first, 2026-11-08): look again
// every intervalMs until timeoutMs has passed; null if it never came.
export async function waitForMgmtAddress(
  net: string,
  timeoutMs: number,
  opts: { intervalMs?: number; find?: (net: string) => string | null; sleep?: (ms: number) => Promise<void>; now?: () => number } = {},
): Promise<string | null> {
  const find = opts.find ?? mgmtAddress;
  const sleep = opts.sleep ?? ((ms: number) => new Promise<void>((r) => setTimeout(r, ms)));
  const now = opts.now ?? Date.now;
  const interval = opts.intervalMs ?? 1000;
  const end = now() + timeoutMs;
  for (;;) {
    const a = find(net);
    if (a) return a;
    if (now() >= end) return null;
    await sleep(Math.min(interval, Math.max(0, end - now())));
  }
}

// How long serve waits for that address: CONSOLE_MGMT_WAIT seconds, default 120.
export function mgmtWaitMs(env: Record<string, string | undefined> = process.env): number {
  const s = Number(env.CONSOLE_MGMT_WAIT);
  return (env.CONSOLE_MGMT_WAIT && Number.isFinite(s) && s >= 0 ? s : 120) * 1000;
}

function resolve4(host: string): Promise<string | null> {
  return new Promise((r) => lookup(host, { family: 4 }, (err, address) => r(err ? null : address)));
}

// A zone's gateway: the first address of its network, which is the firewall's
// interface on that zone (zones.json `ip`, e.g. 10.0.0.0/24 → 10.0.0.1).
export function zoneGateway(net: string | null): string | null {
  const m = net ? /^(\d+)\.(\d+)\.(\d+)\.(\d+)\/(\d+)$/.exec(net) : null;
  if (!m) return null;
  const bits = Number(m[5]);
  if (bits < 1 || bits > 30 || m.slice(1, 5).some((x) => Number(x) > 255)) return null;
  const ip = m.slice(1, 5).reduce((a, x) => a * 256 + Number(x), 0);
  const size = 2 ** (32 - bits);
  const first = ip - (ip % size) + 1;
  return [24, 16, 8, 0].map((s) => Math.floor(first / 2 ** s) % 256).join(".");
}

// The firewall's address: CONSOLE_FIREWALL, else the gateway of mgmt's network
// in zones.json (the record), and only when zones.json has no usable mgmt
// network, firewall.<mgmt domain> as DNS answers it.
export async function firewallAddress(net: string | null, resolve: (h: string) => Promise<string | null> = resolve4): Promise<string[]> {
  if (process.env.CONSOLE_FIREWALL) return list(process.env.CONSOLE_FIREWALL);
  const gw = zoneGateway(net);
  if (gw) return [gw];
  const a = await resolve(`firewall.${mgmtDomain()}`);
  return a ? [a] : [];
}

async function serve(o: ServeOpts): Promise<number> {
  requireOperator(); // as tappaas, never root (#533)
  let server: ConsoleServer | null = null;
  // Fixture mode: everything below reads the fixtures, and nothing runs.
  let fx: FixtureMode | null = null;
  if (process.env.CONSOLE_RUNNER === "fixtures") {
    try {
      fx = openFixtures(process.env, o.stateDir, (argv) => phaseFrom(server?.manifests ?? null, argv), __dirname);
    } catch (e) {
      die((e as Error).message);
    }
    o.configDir = fx.configDir;
    o.listen ??= [{ host: "127.0.0.1", port: DEFAULT_PORT }];
  }
  const run: Runner = fx?.site.run ?? runAsync;
  const stream: Streamer = fx?.site.stream ?? streamAsync;
  let mgmtNet = zoneNetwork(o.configDir, "mgmt");
  // A fresh install restarts the console before network-manager writes zones.json:
  // wait for the file as for the address below, never settle on loopback alone.
  if (!o.listen && !mgmtNet && !existsSync(join(o.configDir, "zones.json"))) {
    const ms = mgmtWaitMs();
    info(`no zones.json yet: waiting up to ${ms / 1000}s for it`);
    mgmtNet = await waitForMgmtAddress("", ms, { find: () => zoneNetwork(o.configDir, "mgmt") });
    if (!mgmtNet) die(`no zones.json with a mgmt network after ${ms / 1000}s: not serving on loopback alone`);
  }
  const adminNet = zoneNetwork(o.configDir, "admin");
  let listen = o.listen;
  if (!listen) {
    let own = mgmtAddress(mgmtNet);
    if (!mgmtNet) warn("zones.json has no mgmt network: listening on loopback only");
    else if (!own) {
      // Never settle on loopback alone while mgmt is configured: wait for the
      // address, then fail, and the unit's Restart= starts the console again.
      const ms = mgmtWaitMs();
      info(`no address in mgmt's network (${mgmtNet}) yet: waiting up to ${ms / 1000}s for it`);
      own = await waitForMgmtAddress(mgmtNet, ms);
      if (!own) die(`no address in mgmt's network (${mgmtNet}) after ${ms / 1000}s: not serving on loopback alone`);
    }
    listen = [...(own ? [{ host: own, port: DEFAULT_PORT }] : []), { host: "127.0.0.1", port: DEFAULT_PORT }];
  }
  const access: AccessConfig = {
    firewall: await firewallAddress(mgmtNet),
    allow: o.allow,
    // Until the gate is proven: mgmt, the admin VPN, and the install LAN install-access.sh
    // opened (config/console-setup-allow, a network per line; ADR-037 D3).
    setupAllow: process.env.CONSOLE_SETUP_ALLOW
      ? list(process.env.CONSOLE_SETUP_ALLOW)
      : [mgmtNet, adminNet, ...extraSetupAllow(join(o.configDir, "console-setup-allow"))].filter((x): x is string => !!x),
    tokenFile: process.env.CONSOLE_SETUP_TOKEN_FILE ?? join(o.configDir, "console-setup-token"),
    identityFile: join(o.configDir, "identity.json"),
    consoleUrl: () => publishedConsole(join(o.configDir, "console.json")),
    trustLocalHeaders: o.trustLocalHeaders,
    fixtureActor: fx?.actor,
    // The controllers' Authentik credentials (authentik-controller's default file).
    gate: new GateKeys(
      authentikKeyFetch(process.env.CONSOLE_AUTHENTIK_CREDENTIALS ?? join(process.env.HOME ?? "/home/tappaas", ".authentik-credentials.txt")),
      (m) => console.log(`[console] ${m}`),
    ),
  };
  const webDir = o.webDir ?? join(__dirname, "..", "..", "..", "web", "dist");
  const log = (l: string): void => console.log(`[console] ${l}`);
  const cmdb = fx?.cmdb.asCmdb() ?? new Cmdb({ run: runAsync, log });
  const reads = new Reads({
    cmdb,
    configDir: o.configDir,
    repoRoot: process.env.CONSOLE_REPO ?? "/home/tappaas/TAPPaaS",
    stateDir: o.stateDir,
    run,
    journalDays: Number(process.env.CONSOLE_JOURNAL_DAYS ?? 7) || 7,
    ...(fx ? { resolve: fx.resolve } : {}),
    // Membership through lib/ts (F12): the first declared node that answers.
    clusterNodes: (nodes) => {
      if (fx) return nodes;
      for (const n of nodes) {
        const r = queryClusterNodes(n);
        if (r) return r;
      }
      return null;
    },
  });
  const healthLive = new HealthLive(reads.healthGraph, cmdb, log);
  const perf = new Perf(perfDeps({ fx, configDir: o.configDir, stateDir: o.stateDir, home: process.env.HOME ?? "/home/tappaas", run, cmdb, reads, healthLive, manifests: () => server?.manifests ?? null, mgmtDomain: mgmtDomain() }));
  let assistant: Assistant | null = null;
  // This start runs the linked build under the unit's current definition: a
  // marker left for the previous process is spent.
  if (takeRestartMarker(o.stateDir)) log("a restart was pending: taken up by this start");
  const restartIfDue = (): void => {
    if (!restartDue(o.stateDir, jobs.busy())) return;
    log("a new build or unit definition is pending: restarting into it now that the runner is idle");
    process.exit(0);
  };
  const jobs = new Jobs({
    stateDir: o.stateDir,
    configDir: o.configDir,
    manifests: () => server?.manifests ?? null,
    stream,
    run,
    log,
    proposal: (me, c, p) => assistant?.proposal(me, c, p) ?? null,
    onWriteDone: (job) => {
      void reads.refreshAfterJob();
      perf.refresh();
      if (job.bin === "backup-manager" && job.verb === "key") void reads.backupKeysChanged();
    },
    // A foundation module's test run as a job counts for its Setup step.
    onDone: (job, tail) => {
      if (recordSetupTest(o.stateDir, job, tail)) void reads.setupTestRecorded();
      // Rest of foundation installed what was missing: their tests run now, as
      // Setup's Check runs them, so its step reads done without a second click.
      if (job.bin === "rest-of-foundation.sh" && job.exit === 0) {
        const me = { ...job.who, email: null, groups: [], route: "console" } as Me;
        for (const m of setupCheckModules(o.configDir, o.stateDir)) {
          const r = jobs.createRead(me, ["module-manager", "test", m]);
          if (r.job) log(`job ${r.job.id} read after rest-of-foundation: ${r.job.argv.join(" ")}`);
        }
      }
    },
    // A new build linked while a job ran (ui/install.sh left restart-pending),
    // or a switch changed the unit (its ExecReload did): now that nothing
    // runs, exit; the unit's Restart=always starts the new one.
    onIdle: restartIfDue,
  });
  // The assistant (D7): LiteLLM with the key litellm:models provisioned.
  const litellm = new LiteLLM({ keyFile: process.env.CONSOLE_LITELLM_KEY_FILE ?? KEY_FILE, configDir: o.configDir, run, log });
  const home = process.env.HOME ?? "/home/tappaas";
  assistant = new Assistant({
    status: () => litellm.status(),
    chat: litellm.chat,
    // Reads only: the jobs as Activity lists them, never the runner.
    tools: { reads, manifests: () => server?.manifests ?? null, jobs: () => jobs.list(), loki: lokiConfig(o.configDir, home), repoRoot: process.env.CONSOLE_REPO ?? "/home/tappaas/TAPPaaS" },
    store: new Conversations(join(o.stateDir, "assistant")),
    site: async () => {
      const s = (await reads.site.get()).value as { site?: { name?: string; displayName?: string } } | null;
      return { name: s?.site?.name ?? "this site", displayName: s?.site?.displayName ?? null };
    },
    log,
  });
  server = new ConsoleServer({ access, webDir: existsSync(webDir) ? webDir : null, mgmtDomain: mgmtDomain(), version: VERSION, log, home: process.env.CONSOLE_SECRETS_DIR ?? home, litellm, assistant, healthLive, perf, runStdin: fx?.site.runStdin, onSetupClosed: () => void run(join(home, "bin", "install-access.sh"), ["close"]).then((r) => { if (r.rc !== 0) warn(`install-access.sh close failed: run it on the mothership (${r.stderr.trim()})`); }) }, reads, jobs);
  for (const l of listen) {
    await server.listen(l.host, l.port).catch((e: Error) => die(`listen ${l.host}:${l.port}: ${e.message}`));
    info(`console ${VERSION} listening on ${l.host}:${l.port}`);
  }
  // The foundation peer (ADR-054 D14): an Environment's foundation-manager's
  // way to the foundation, on the mothership's mgmt address, by mutual TLS. It
  // runs once its certificate is there (ca-manager, from tappaas-cicd's update).
  const caDir = process.env.TAPPAAS_CA_DIR ?? join(home, ".tappaas-ca");
  const peerFiles = { key: join(caDir, "certs", "foundation-peer.key"), cert: join(caDir, "certs", "foundation-peer.pem"), ca: join(caDir, "ca", "internal.pem") };
  const peerHost = process.env.CONSOLE_PEER_LISTEN ?? listen.find((l) => l.host !== "127.0.0.1" && l.host !== "::1")?.host;
  if (!fx && peerHost && existsSync(peerFiles.key) && existsSync(peerFiles.cert) && existsSync(peerFiles.ca)) {
    const peer = new FoundationPeer({ configDir: o.configDir, ...peerFiles, log }, {
      identity: async () => ((await reads.identityRecords.get()).value ?? {}) as IdentityRecords,
      refreshIdentity: async () => {
        await reads.identity.refresh();
        await reads.identityRecords.refresh();
      },
      modules: async () => {
        const [m, h, b, g] = await Promise.all([reads.modules.get(), reads.health.get(), reads.backup.get(), healthLive.read()]);
        return { rows: m.value?.modules ?? [], health: h.value, backup: b.value, conditions: moduleHealth(g.value) };
      },
      // A module's page, as this console's own routes answer it; the peer
      // answers an Environment only for its own modules, with less of it.
      moduleDetail: (name) => server!.moduleDetail(name),
      moduleSections: (name) => server!.moduleSectionsDetail(name),
      perfLevels: () => perf.levels.get(),
      perfCi: (id, range) => perf.ci(id, range),
    }, jobs);
    await peer.listen(peerHost, PEER_PORT).then(
      () => info(`  foundation peer on ${peerHost}:${PEER_PORT} (client certificates of the internal CA)`),
      (e: Error) => warn(`the foundation peer did not start on ${peerHost}:${PEER_PORT}: ${e.message}`),
    );
  }
  const s = setupState(access);
  info(`  firewall ${access.firewall.join(", ") || "(unknown)"}; also accepted: ${access.allow.join(", ") || "-"}`);
  if (s.active) info(`  setup token active (${access.tokenFile}): also accepting ${access.setupAllow.join(", ")} with the token`);
  info(`  front end: ${existsSync(webDir) ? webDir : "not built (API only)"}`);
  reads.start();
  healthLive.start();
  fx?.cmdb.link(true);
  if (fx) info(`  fixture mode: ${fx.dir}, journal ${fx.journal}, nothing is executed`);
  void litellm.status();
  // What a job may run: every manager's `--help --json` and the declared bash verbs.
  const bashFile = process.env.CONSOLE_MANIFEST_FILE ?? join(__dirname, "..", "..", "..", "manifest", "bash-verbs.json");
  const srv = server;
  // Development: CONSOLE_EXTRA_MANAGERS loads managers the site's registry does not list yet.
  const extra = list(process.env.CONSOLE_EXTRA_MANAGERS ?? "");
  const reloadManifests = (): void => {
    void loadManifests(run, bashFile, [...new Set([...registeredManagers(o.configDir), ...extra])]).then((ms) => {
      srv.manifests = ms;
      info(`  verb manifests: ${ms.byBin.size} (${[...ms.byBin.keys()].join(", ")})`);
      for (const e of ms.errors) warn(`  no manifest from ${e.bin}: ${e.error}`);
    });
  };
  reloadManifests();
  // The registry is rewritten after the refresh has relinked the console (which
  // restarts it), so a manager linked in the same refresh — or one a module
  // contributes later — shows up only by reloading when the registry changes.
  watchFile(join(o.configDir, "control-plane.json"), { interval: 5_000, persistent: false }, (cur, prev) => {
    if (cur.mtimeMs !== prev.mtimeMs) {
      info("  control-plane.json changed: reloading the verb manifests");
      reloadManifests();
    }
  });
  // A marker left while the runner is already idle (the reload of a switch
  // from the nightly sweep or a shell): no job end will come to take it.
  watchFile(join(o.stateDir, RESTART_MARKER), { interval: 5_000, persistent: false }, (cur, prev) => {
    if (cur.mtimeMs > 0 && cur.mtimeMs !== prev.mtimeMs) restartIfDue();
  });
  return new Promise<number>(() => undefined); // serve until stopped
}

export function run(argv: string[]): Promise<number> | number {
  if (argv.length === 0) {
    info(renderHelp(HELP));
    return 0;
  }
  if (argv[0] === "--version") {
    info(VERSION);
    return 0;
  }
  const gate = checkArgs(HELP, argv);
  if (gate !== undefined) return gate;
  if (argv[0] === "gate-key") {
    const host = (argv[1] ?? "").toLowerCase();
    if (!/^console(-[a-z0-9-]+)?\.[a-z0-9.-]+$/.test(host)) return guarded(() => die("gate-key <host>: a console route, console.<domain> or console-<env>.<domain>"));
    const creds = process.env.CONSOLE_AUTHENTIK_CREDENTIALS ?? join(process.env.HOME ?? "/home/tappaas", ".authentik-credentials.txt");
    return authentikKeyFetch(creds)(host).then(
      (k) => {
        if (!k) {
          console.error(`[Error] no proxy provider for https://${host} in Authentik`);
          return 1;
        }
        process.stdout.write(`${JSON.stringify({ [host]: k })}\n`);
        return 0;
      },
      (e: Error) => {
        console.error(`[Error] ${e.message}`);
        return 1;
      },
    );
  }
  if (argv[0] === "env-health") {
    return envHealth(argv.slice(1), envHealthOpts()).catch((e: Error) => {
      console.error(`[Error] ${e.message}`);
      return 1;
    });
  }
  if (argv[0] === "environment") {
    try {
      return serveEnvironment(parseEnvironment(argv.slice(1)), VERSION).catch((e: Error) => {
        if (!(e instanceof DieError)) console.error(`[Error] ${e.message}`);
        return 1;
      });
    } catch (e) {
      if (e instanceof DieError) return 1;
      throw e;
    }
  }
  if (argv[0] !== "serve") {
    info(renderHelp(HELP));
    return guarded(() => die(`Unknown command: ${argv[0]}`));
  }
  let opts: ServeOpts;
  try {
    opts = parseServe(argv.slice(1));
  } catch (e) {
    if (e instanceof DieError) return 1;
    throw e;
  }
  return serve(opts).catch((e: Error) => {
    if (!(e instanceof DieError)) console.error(`[Error] ${e.message}`);
    return 1;
  });
}

if (require.main === module) {
  void Promise.resolve(run(process.argv.slice(2))).then((rc) => {
    process.exitCode = rc;
    if (rc !== 0) process.exit(rc);
  });
}
