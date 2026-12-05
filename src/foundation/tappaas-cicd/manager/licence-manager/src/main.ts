// licence-manager — the site's key, and its call home for the licence that says
// which paid modules it may install, and the tokens it reads them with.
//
// A site registers once with a unique name and a key it makes itself; TAPPaaS
// attaches that pair to the customer's record. From then on `sync` (run by the
// nightly update before it fetches) brings the licence and keeps the tokens
// fresh: a new token is stored, tested and acknowledged, and home deletes the
// old one. `check <module>` is what module-manager asks before it installs a
// paid module. Home being out of reach never stops a running site.
//
// Calls home: register, sync, rotate-key, leave, name-available (unsigned:
// is a name free?), and check when the stored
// licence is missing or more than a day old. Nothing else; a site that never
// registered never calls.
//
// Exit codes: ok=0, refused or error=1.

import { existsSync, readdirSync, readFileSync } from "fs";
import { createHash, KeyObject } from "crypto";
import { join, basename } from "path";
import { spawnGuarded } from "../../../lib/ts/src/exec";
import { CL, GN, YW, info, warn, die, DieError } from "../../../lib/ts/src/cli";
import { HelpSpec, checkArgs, renderHelp } from "../../../lib/ts/src/help";
import { defaultConfigDir, readJsonObject, simulating } from "../../../lib/ts/src/config-io";
import { runningVersion } from "../../../lib/ts/src/version";
import * as S from "./sigs";
import { homeUrl, PLATFORM_REPOSITORY, signersFor, trustedKeys } from "./home";
import { checkInstall, checkUpdate, expired, Known, Licence, licenceSummary, openLicence, openRevoked, productText, renewalText, stale } from "./licence";
import { postJson, probe, Unreachable } from "./http";
import { HeldToken, State, Store, System } from "./store";
import * as G from "./git";
import * as M from "./move";

const VERSION = "0.2.0";
export const NAME_RE = /^[a-z0-9]([a-z0-9-]{0,30}[a-z0-9])?$/;
export const EMAIL_RE = /^[^@\s]+@[^@\s]+\.[^@\s]+$/;
const NAME_RULE = "lower-case letters, digits and dashes, 1 to 32, starting and ending with a letter or digit";

export const HELP: HelpSpec = {
  name: "licence-manager",
  version: VERSION,
  tagline: "the site key, the licence from home, and the paid modules' tokens",
  verbs: [
    {
      usage: "register --name <name> [--email <addr>]",
      effect: { noPreview: "makes the site key (once) and sends home the name, the key's public part and the contact e-mail" },
      options: [
        ["--name N", "The site's name: lower-case letters, digits and dashes. Unique among TAPPaaS sites; a taken name is refused."],
        ["--email A", "Where TAPPaaS can reach the person asking for the licence (default: the site owner's e-mail)."],
      ],
      details:
        "Makes the site key if there is none (it never leaves this mothership) and registers the name\n" +
        "and the key with home. Then send TAPPaaS the name or the key's fingerprint, with your order.\n" +
        "Until TAPPaaS attaches the site, sync answers 'registered, waiting for TAPPaaS'.",
    },
    {
      usage: "sync [--nightly] [--no-repositories]",
      effect: { noPreview: "calls home; stores the licence and new tokens, tests and acknowledges them, sets the repositories' credentials" },
      options: [
        ["--nightly", "As the nightly update runs it: never fails the night; a site that never registered makes no call."],
        ["--no-repositories", "Leave the site's repository registrations as they are (credentials are still set)."],
        ["--no-switch", "A site that follows TAPPaaS main on Codeberg registers and syncs, but its TAPPaaS repository is not moved to the forge in this run."],
      ],
      details: "Sends home exactly what `show --last-call` prints: the site's name, its TAPPaaS version and line,\nthe paid modules installed with their versions, a fingerprint of the cluster, and the names (never\nthe values) of the tokens it holds.\n\n" +
        "A site whose TAPPaaS repository follows main on Codeberg registers with home under its own site\n" +
        "name, and once TAPPaaS approves it, is moved to the platform's repository on the forge. Where that\n" +
        "stands is in config/platform-move.json and on the Health page.",
    },
    {
      usage: "subscribe [--name <name>] [--email <addr>] [--apply]",
      effect: { apply: "--apply" },
      options: [
        ["--name N", "The site's name, when it is not registered yet and its own name cannot be used or is taken."],
        ["--email A", "Where TAPPaaS can reach the person asking for the licence (default: the site owner's e-mail)."],
        ["--apply", "Register if needed, sync, and move the repositories. Without it: what would happen, and which repositories would move where."],
      ],
      details:
        "Gets this site's licence and moves the repositories TAPPaaS controls onto what it gives: the\n" +
        "platform to the line the licence names (with the platform subscription, TAPPaaSBiz/TAPPaaS on the\n" +
        "site's line; on unstable, tappaas/TAPPaaS main), and the other repositories of TAPPaaS on Codeberg\n" +
        "to their tappaas/<name> counterpart on the forge. The operator's own repositories, and those of\n" +
        "other forges and organisations, are never touched. The licence's credential is used; no token is\n" +
        "copied by hand. While TAPPaaS has not approved the site, nothing moves: the nightly update\n" +
        "finishes the move once it has. Without --apply nothing is changed and home is not called; the\n" +
        "plan is from the licence held (apply syncs first).",
    },
    {
      usage: "name-available <name> [--json]",
      effect: "read",
      options: [["--json", "The answer as JSON: name, available (true, false, or null when home could not say), and why."]],
      details: "Asks home whether a site name is free. The question is not signed and tells nothing about who holds a name.",
    },
    { usage: "show [--json] [--last-call]", effect: "read", options: [["--json", "The state as JSON (never a token)."], ["--last-call", "Exactly what the last call home sent, and its result."]] },
    {
      usage: "check <module> [--for install|update] [--no-sync]",
      effect: "read",
      options: [
        ["--for W", "install (the default): the module must be in a valid licence. update: refused only when a valid licence leaves it out, or the key is revoked."],
        ["--no-sync", "Do not call home, even when the stored licence is missing or more than a day old."],
      ],
    },
    { usage: "rotate-key", effect: { noPreview: "makes a new site key and replaces the old one at home, in one call signed by the old one" } },
    {
      usage: "leave --confirm",
      effect: { noPreview: "tells home (if it can) and forgets the key, the licence and the tokens" },
      destructive: true,
      options: [["--confirm", "Leaving cannot be undone: the site registers again under a new key."]],
    },
    { usage: "credential <get|store|erase>", effect: "read", note: "(git's credential helper; answers only for the repositories in the licence)" },
  ],
};

// ── what the site knows ──────────────────────────────────────────────

function known(store: Store): Known & { why?: string } {
  const st = store.state();
  const fp = store.hasKey() ? S.fingerprint(store.key()) : "";
  const trusted = trustedKeys();
  const revoked = st.revoked ? openRevoked(st.revoked, trusted, fp) : null;
  const doc = store.licenceDoc();
  if (!doc || !fp) return { registered: store.hasKey() && !!st.name, licence: null, revoked };
  const o = openLicence(doc, trusted, fp);
  return { registered: true, licence: o.ok ? o.licence : null, revoked, why: o.ok ? undefined : o.why };
}

function siteRepos(cfg: string): { name?: string; url?: string; path?: string; branch?: string }[] {
  const site = readJsonObject(join(cfg, "site.json")) as { repositories?: { name?: string; url?: string; path?: string; branch?: string }[] } | null;
  return site?.repositories ?? [];
}

// The paid modules installed here: an installed module's JSON says "licence": "tappaas".
export function installedPaid(cfg: string): { name: string; module: string; version: string | null }[] {
  if (!existsSync(cfg)) return [];
  const out: { name: string; module: string; version: string | null }[] = [];
  for (const f of readdirSync(cfg).filter((x) => x.endsWith(".json")).sort()) {
    let j: Record<string, unknown> | null = null;
    try {
      j = readJsonObject(join(cfg, f));
    } catch {
      continue;
    }
    if (!j || j.licence !== "tappaas") continue;
    const name = basename(f, ".json");
    out.push({ name, module: typeof j.moduleName === "string" ? j.moduleName : typeof j.moduleSource === "string" ? basename(j.moduleSource) : name, version: typeof j.version === "string" ? j.version : null });
  }
  return out;
}

function clusterFingerprint(cfg: string): string {
  let id = "";
  for (const f of ["/etc/machine-id", "/var/lib/dbus/machine-id"]) {
    if (existsSync(f)) {
      id = readFileSync(f, "utf8").trim();
      break;
    }
  }
  const site = readJsonObject(join(cfg, "site.json")) as { name?: string } | null;
  return createHash("sha256").update(`${process.env.TAPPAAS_LICENCE_CLUSTER_ID ?? id}:${site?.name ?? ""}`).digest("hex").slice(0, 32);
}

// ── calling home ─────────────────────────────────────────────────────

class HomeRefusal extends Error {
  constructor(readonly status: number, readonly code: string, message: string, readonly json: Record<string, unknown>) {
    super(message);
  }
}

function callHome(store: Store, key: KeyObject, call: string, body: Record<string, unknown>, extra?: (h: S.SignedHeaders) => Record<string, unknown>): Record<string, unknown> {
  const url = `${homeUrl()}${call}`;
  const path = new URL(url).pathname;
  // rotate-key's proof signs the request's own time and nonce, so the headers come first.
  const pre = S.signRequest(key, "POST", path, "");
  const full = extra ? { ...body, ...extra(pre) } : body;
  const text = JSON.stringify(full);
  const h = extra ? resign(key, path, text, pre) : S.signRequest(key, "POST", path, text);
  const record = (ok: boolean, result: string): void => {
    store.updateState((s) => {
      s.lastCall = { at: new Date().toISOString(), call, sent: redact(full), ok, result };
      if (ok) s.lastSuccess = s.lastCall.at;
    });
  };
  let a;
  try {
    a = postJson(url, h as unknown as Record<string, string>, text);
  } catch (e) {
    record(false, `home did not answer: ${(e as Error).message}`);
    throw e;
  }
  if (a.status !== 200) {
    const msg = typeof a.json.message === "string" ? a.json.message : `HTTP ${a.status}`;
    record(false, `${a.status} ${String(a.json.error ?? "")}: ${msg}`);
    throw new HomeRefusal(a.status, String(a.json.error ?? ""), msg, a.json);
  }
  record(true, String(a.json.state ?? "ok"));
  return a.json;
}

// The same headers' time and nonce, signed over the final body.
function resign(key: KeyObject, path: string, text: string, pre: S.SignedHeaders): S.SignedHeaders {
  const fp = pre["X-Tappaas-Key"];
  return { ...pre, "X-Tappaas-Signature": S.signText(key, S.canonical("POST", path, text, pre["X-Tappaas-Time"], pre["X-Tappaas-Nonce"], fp)) };
}

function redact(b: Record<string, unknown>): Record<string, unknown> {
  const { proof: _p, ...rest } = b;
  void _p;
  return rest;
}

function handleRevoked(store: Store, e: HomeRefusal): void {
  if (e.status === 403 && e.code === "revoked" && e.json.notice) {
    const fp = S.fingerprint(store.key());
    const n = openRevoked(e.json.notice, trustedKeys(), fp);
    if (n) {
      store.updateState((s) => {
        s.revoked = e.json.notice;
        s.homeState = "revoked";
      });
    }
  }
}

// ── register ─────────────────────────────────────────────────────────

type Registered = { ok: true; name: string; state: string } | { ok: false; code: "name-taken" | "refused" | "unreachable"; why: string };

// The call itself: makes the key once, registers the name with home.
function registerCall(store: Store, name: string, email?: string | null): Registered {
  if (!store.hasKey()) {
    store.saveKey(S.newPrivateKey());
    info(`made the site key in ${store.keyFile} (it never leaves this mothership)`);
  }
  const key = store.key();
  let r;
  try {
    r = callHome(store, key, "register", { name, publicKey: S.publicKeyB64(key), ...(email ? { email } : {}) });
  } catch (e) {
    if (e instanceof HomeRefusal && e.code === "name-taken") return { ok: false, code: "name-taken", why: `the name ${name} is taken` };
    if (e instanceof HomeRefusal) return { ok: false, code: "refused", why: e.message };
    if (e instanceof Unreachable) return { ok: false, code: "unreachable", why: e.message };
    throw e;
  }
  store.updateState((s) => {
    s.name = String(r.name ?? name);
    if (email) s.email = email;
    s.registeredAt = s.registeredAt ?? new Date().toISOString();
    s.homeState = r.state === "attached" ? "licensed" : "pending";
  });
  return { ok: true, name: String(r.name ?? name), state: String(r.state ?? "pending") };
}

function register(store: Store, cfg: string, name: string, emailIn: string | undefined): number {
  if (!homeConfigured()) die(`${NO_HOME}: update TAPPaaS, then register`);
  if (!NAME_RE.test(name)) die(`--name: ${NAME_RULE}`);
  const email = contactEmail(cfg, emailIn);
  const st = store.state();
  if (st.revoked) die("this site's key is revoked: leave (licence-manager leave --confirm) and register again");
  const r = registerCall(store, name, email);
  if (!r.ok) {
    if (r.code === "name-taken") die(`the name ${name} is taken: pick another`);
    die(`home refused or did not answer: ${r.why}`);
  }
  if (M.followsCodebergMain(cfg)) M.writeMove(cfg, "pending", M.WORDS.pending(r.name), r.name);
  info(`${GN}registered${CL} as ${r.name} (${r.state})`);
  info(`Send TAPPaaS this name: ${r.name}`);
  info(`             or this key fingerprint: ${S.fingerprint(store.key())}`);
  info("Once TAPPaaS has attached the site, `licence-manager sync` (and every nightly update) brings the licence.");
  return 0;
}

// The contact e-mail sent with a request: the one given, else the site owner's.
export function ownerEmail(cfg: string): string | null {
  const site = readJsonObject(join(cfg, "site.json")) as { email?: unknown; owner?: unknown } | null;
  for (const v of [site?.email, site?.owner]) if (typeof v === "string" && EMAIL_RE.test(v.trim())) return v.trim();
  return null;
}

function contactEmail(cfg: string, given: string | undefined): string | null {
  if (given === undefined) return ownerEmail(cfg);
  const e = given.trim();
  if (!e) return null;
  if (e.length > 254 || !EMAIL_RE.test(e)) die("--email: an e-mail address, as name@example.org");
  return e;
}

// ── name-available ───────────────────────────────────────────────────

export interface NameAnswer {
  name: string;
  available: boolean | null; // null: home could not say
  why: string;
}

export function nameAvailable(store: Store, nameIn: string): NameAnswer {
  const name = nameIn.trim().toLowerCase().replace(/^site-/, "");
  if (!NAME_RE.test(name)) return { name, available: false, why: `not a site name: ${NAME_RULE}` };
  const st = store.state();
  if (store.hasKey() && st.name === name) return { name, available: true, why: "this site asked for it already" };
  if (!homeConfigured()) return { name, available: null, why: NO_HOME };
  let a;
  try {
    a = postJson(`${homeUrl()}name-available`, {}, JSON.stringify({ name }), 20);
  } catch (e) {
    return { name, available: null, why: `home did not answer: ${(e as Error).message}` };
  }
  if (a.status === 200 && typeof a.json.available === "boolean") return { name, available: a.json.available, why: a.json.available ? "free" : "taken: pick another" };
  if (a.status === 404) return { name, available: null, why: "home cannot check names yet: sending the request tells you if it is taken" };
  if (a.status === 429) return { name, available: null, why: "too many checks from here: try again in an hour" };
  return { name, available: null, why: typeof a.json.message === "string" ? a.json.message : `home answered HTTP ${a.status}` };
}

function nameAvailableCmd(store: Store, name: string, json: boolean): number {
  const r = nameAvailable(store, name);
  if (json) info(JSON.stringify(r));
  else info(`${r.name}: ${r.available === true ? `${GN}free${CL}` : r.available === false ? `${YW}taken${CL}` : "unknown"}${r.why && r.why !== "free" ? ` (${r.why})` : ""}`);
  return 0;
}

// ── sync ─────────────────────────────────────────────────────────────

interface IssuedToken {
  system: System;
  host: string;
  account: string;
  name: string;
  value: string;
}

function testUrlBase(host: string): string {
  return `${process.env.TAPPAAS_LICENCE_TEST_HTTP === "1" ? "http" : "https"}://${host}`;
}

// Does the token work? The forge: read a repository of the licence. Artifact Keeper: who am I.
function testToken(t: IssuedToken, l: Licence): boolean {
  if (t.system === "forge") {
    const r = l.repositories.find((x) => new URL(x.url).host === t.host) ?? l.repositories[0];
    if (!r) return false;
    const u = new URL(r.url);
    const base = process.env.TAPPAAS_LICENCE_TEST_HTTP === "1" ? `http://${u.host}` : u.origin;
    return probe(`${base}/api/v1/repos${u.pathname.replace(/\.git$/, "")}`, `Authorization: token ${t.value}`) === 200;
  }
  const code = probe(`${testUrlBase(t.host)}/api/v1/auth/me`, `Authorization: Bearer ${t.value}`);
  return code >= 200 && code < 300;
}

// A new token is stored as pending, tested, then acknowledged; home deletes the
// old one when the acknowledgement lands. One that does not work is dropped (not
// reported, so home deletes it and issues another). One whose acknowledgement
// was lost is used, and stays pending until the ack is sent again.
function promote(store: Store, system: System, held: HeldToken, acked: boolean): void {
  const now = store.tokens();
  if (system === "forge") now.forge = held;
  else {
    store.saveAk(held);
    store.updateState((s) => {
      s.akWritten = true;
    });
  }
  if (acked) {
    if (system === "forge") delete now.forgePending;
    else delete now.akPending;
  }
  store.saveTokens(now);
}

function dropPending(store: Store, system: System): void {
  const now = store.tokens();
  if (system === "forge") delete now.forgePending;
  else delete now.akPending;
  store.saveTokens(now);
}

function sendAck(store: Store, key: KeyObject, system: System, name: string): string | null {
  try {
    callHome(store, key, "ack", { system, name });
    return null;
  } catch (e) {
    return (e as Error).message;
  }
}

function takeTokens(store: Store, key: KeyObject, l: Licence, issued: IssuedToken[]): string[] {
  const notes: string[] = [];
  for (const t of issued) {
    const held: HeldToken = { name: t.name, value: t.value, account: t.account, host: t.host, since: new Date().toISOString() };
    const toks = store.tokens();
    if (t.system === "forge") toks.forgePending = held;
    else toks.akPending = held;
    store.saveTokens(toks);
    if (!testToken(t, l)) {
      dropPending(store, t.system);
      notes.push(`${t.system}: the new token ${t.name} did not work; the one held is kept, and the next sync asks for another`);
      continue;
    }
    const err = sendAck(store, key, t.system, t.name);
    promote(store, t.system, held, err === null);
    notes.push(err === null ? `${t.system}: new token ${t.name} stored, tested and acknowledged` : `${t.system}: new token ${t.name} stored and tested; home did not take the acknowledgement (${err}), the next sync sends it again`);
  }
  return notes;
}

// Before a sync: the acknowledgements still owed. A pending token that is
// already in use was tested; one that is not is tested first (a sync that
// stopped half-way), and dropped when it does not work.
function resendAcks(store: Store, key: KeyObject, l: Licence | null): void {
  const t = store.tokens();
  const ak = store.akToken() as { name?: string } | null;
  for (const [system, p] of [["forge", t.forgePending], ["artifact-keeper", t.akPending]] as [System, HeldToken | undefined][]) {
    if (!p) continue;
    const inUse = system === "forge" ? t.forge?.name === p.name : ak?.name === p.name;
    if (!inUse && !(l && testToken({ system, host: p.host, account: p.account, name: p.name, value: p.value }, l))) {
      dropPending(store, system);
      continue;
    }
    if (sendAck(store, key, system, p.name) === null) promote(store, system, p, true);
  }
}

function heldNames(store: Store): { system: System; name: string }[] {
  const t = store.tokens();
  const out: { system: System; name: string }[] = [];
  if (t.forge) out.push({ system: "forge", name: t.forge.name });
  if (t.forgePending) out.push({ system: "forge", name: t.forgePending.name });
  const st = store.state();
  const ak = store.akToken() as { name?: string } | null;
  if (st.akWritten && ak?.name) out.push({ system: "artifact-keeper", name: ak.name });
  if (t.akPending) out.push({ system: "artifact-keeper", name: t.akPending.name });
  return out.filter((x, i) => out.findIndex((y) => y.system === x.system && y.name === x.name) === i);
}

function repoPath(url: string): string {
  try {
    return new URL(url).pathname.replace(/^\/+/, "").replace(/\/+$/, "").replace(/\.git$/, "");
  } catch {
    return "";
  }
}

// The platform's own repository, in either of its places: never registered by
// sync (the site's TAPPaaS repository is moved, not added).
function isPlatform(path: string): boolean {
  return path === PLATFORM_REPOSITORY || path === M.MAIN_PLATFORM_PATH;
}

function applyRepositories(store: Store, cfg: string, l: Licence, register: boolean): string[] {
  const notes: string[] = [];
  const st = store.state();
  // The platform's own line keeps the subscription's credential (site-manager
  // subscription): moving a site between lines stays its operator's act. The
  // one exception is the move off Codeberg main (move.ts): once that pointed the
  // site at the forge, the helper for that repository is this manager's.
  const want = l.repositories.map((r) => r.url).filter((u) => !isPlatform(repoPath(u)) || u === st.platformHelper);
  for (const u of want) G.setHelper(u);
  for (const u of st.helpers ?? []) if (!want.includes(u)) G.removeHelper(u);
  const added = new Set(st.repositoriesAdded ?? []);
  if (register) {
    const have = siteRepos(cfg).map((r) => (r.url ?? "").replace(/^https?:\/\//, "").replace(/\/+$/, ""));
    for (const r of l.repositories) {
      const u = new URL(r.url);
      const path = u.pathname.replace(/^\/+/, "").replace(/\.git$/, "");
      const bare = `${u.host}/${path}`;
      if (isPlatform(path) || have.includes(bare)) continue;
      const signers = signersFor(path);
      if (!signers.length) {
        notes.push(`${path}: not registered, this release names no signers for it`);
        continue;
      }
      const args = ["repository", "add", r.url, "--branch", r.branch, "--catalog", "module-catalog.json", ...signers.flatMap((s) => ["--signer", s])];
      const res = spawnGuarded(process.env.SITE_MANAGER_BIN || "site-manager", args, { encoding: "utf8", stdio: "inherit" });
      if (res.status === 0) {
        added.add(r.url);
        notes.push(`${path}: registered on ${r.branch}`);
      } else notes.push(`${path}: site-manager repository add failed (exit ${res.status})`);
    }
    for (const u of [...added]) {
      if (want.includes(u)) continue;
      const name = basename(new URL(u).pathname).replace(/\.git$/, "");
      const res = spawnGuarded(process.env.SITE_MANAGER_BIN || "site-manager", ["repository", "delete", name, "--force"], { encoding: "utf8", stdio: "inherit" });
      if (res.status === 0) {
        added.delete(u);
        notes.push(`${name}: unregistered, the licence no longer names it`);
      }
    }
  }
  // A repository the licence no longer names, that site.json still lists (its
  // operator added it): its credential is gone, so its nightly pull fails. Said
  // every night until the operator removes it; removing it is theirs to do.
  const bare = (u: string): string => u.replace(/^https?:\/\//, "").replace(/\.git$/, "").replace(/\/+$/, "");
  const dropped = new Set([...(st.helpers ?? []), ...(st.dropped ?? [])].filter((u) => !want.includes(u)));
  const listed = siteRepos(cfg);
  for (const u of [...dropped]) {
    const e = listed.find((r) => bare(r.url ?? "") === bare(u));
    if (!e || added.has(u)) {
      dropped.delete(u);
      continue;
    }
    const name = e.name ?? basename(bare(u));
    warn(`  ${name}: no longer licensed; its credential is removed, so its pull fails until it is removed: site-manager repository delete ${name}`);
  }
  store.updateState((s) => {
    s.helpers = want;
    s.repositoriesAdded = [...added];
    s.dropped = [...dropped];
  });
  return notes;
}

export function syncBody(store: Store, cfg: string): Record<string, unknown> {
  const repos = siteRepos(cfg);
  const platform = repos.find((r) => r.name === "TAPPaaS");
  return {
    site: store.state().name ?? "",
    version: runningVersion(platform?.path ?? "/home/tappaas/TAPPaaS") ?? "unknown",
    line: platform?.branch ?? "unknown",
    modules: installedPaid(cfg).map((m) => ({ name: m.name, module: m.module, version: m.version })),
    cluster: clusterFingerprint(cfg),
    tokens: heldNames(store),
  };
}

// A release made before home's licence key exists carries none: there is no
// licence service to call, and nothing it sent could be checked.
const NO_HOME = "this release names no licence service yet (no key of home's in it)";
function homeConfigured(): boolean {
  return trustedKeys().size > 0;
}

// ── the move off Codeberg main (move.ts) ─────────────────────────────

// A site that follows Codeberg main and never registered: register it under its
// own site name. True when it is registered now. Never fails the night.
function startMove(store: Store, cfg: string): boolean {
  const name = M.siteName(cfg);
  if (!NAME_RE.test(name)) {
    M.writeMove(cfg, "bad-name", M.WORDS.badName(name), name);
    info(`this site follows TAPPaaS main on Codeberg; its name "${name}" cannot be a TAPPaaS site name: register it with licence-manager register --name <name>`);
    return false;
  }
  if (store.state().revoked) return false;
  info(`this site follows TAPPaaS main on Codeberg, which no longer changes: registering it with TAPPaaS as ${name}`);
  const r = registerCall(store, name);
  if (r.ok) {
    M.writeMove(cfg, "pending", M.WORDS.pending(r.name), r.name);
    info(`  registered as ${r.name} (${r.state}); key ${S.fingerprint(store.key())}`);
    return true;
  }
  if (r.code === "name-taken") M.writeMove(cfg, "name-taken", M.WORDS.nameTaken(name), name);
  else if (r.code === "refused") M.writeMove(cfg, "refused", M.WORDS.refused(name, r.why), name);
  else M.writeMove(cfg, "unreachable", M.WORDS.unreachable(r.why), name);
  info(`  not registered: ${r.why}; the site stays on Codeberg main`);
  return false;
}

// The licence is in: point the site's TAPPaaS repository at the platform's
// repository on the forge, once the licence names it. Returns notes.
function movePlatform(store: Store, cfg: string, l: Licence, switchNow: boolean): string[] {
  const name = store.state().name ?? M.siteName(cfg);
  const repo = M.platformRepo(l);
  const doc = M.readMove(cfg);
  if (!M.followsCodebergMain(cfg)) {
    // Moved (here, or by hand) since: say so once.
    if (doc && doc.state !== "moved" && repo && M.followsRepo(cfg, repo)) M.writeMove(cfg, "moved", M.WORDS.moved(repo.url), name, repo.url);
    return [];
  }
  if (!repo || repo.branch !== "main") {
    M.writeMove(cfg, "waiting-platform", M.WORDS.waitingPlatform(name), name);
    return ["approved; the licence does not name the platform's repository on the forge yet: the site stays on Codeberg main"];
  }
  if (!store.tokens().forge) {
    M.writeMove(cfg, "waiting-platform", M.WORDS.waitingPlatform(name), name, repo.url);
    return ["approved; no forge token yet: the site stays on Codeberg main"];
  }
  if (!switchNow) {
    M.writeMove(cfg, "approved", M.WORDS.approved(name, repo.url), name, repo.url);
    return [`approved; TAPPaaS moves to ${repo.url} (${repo.branch}) in the next nightly update`];
  }
  G.setHelper(repo.url);
  store.updateState((s) => {
    s.platformHelper = repo.url;
    s.helpers = [...new Set([...(s.helpers ?? []), repo.url])];
  });
  info(`moving TAPPaaS from Codeberg main to ${repo.url} (${repo.branch})`);
  const res = spawnGuarded(process.env.SITE_MANAGER_BIN || "site-manager", ["repository", "modify", "TAPPaaS", "--url", M.bareUrl(repo.url), "--branch", repo.branch], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
  if (res.stdout) process.stdout.write(res.stdout);
  if (res.stderr) process.stderr.write(res.stderr);
  if (res.status === 0 && !M.followsCodebergMain(cfg)) {
    M.writeMove(cfg, "moved", M.WORDS.moved(repo.url), name, repo.url);
    return [`TAPPaaS now follows ${repo.url} (${repo.branch}); the next update comes from there`];
  }
  const why = res.status === 0 ? "site.json still names Codeberg" : M.modifyError(`${res.stdout ?? ""}\n${res.stderr ?? ""}`) || `site-manager repository modify exit ${res.status ?? "signal"}`;
  M.writeMove(cfg, "switch-failed", M.WORDS.switchFailed(repo.url, why), name, repo.url);
  return [`moving TAPPaaS to ${repo.url} failed (${why}); the site stays on Codeberg main and the next nightly update tries again`];
}

// What home answered, for a site that is moving: pending, refused.
function noteMove(cfg: string, store: Store, state: "pending" | "refused", why = ""): void {
  if (!M.followsCodebergMain(cfg)) return;
  const name = store.state().name ?? M.siteName(cfg);
  M.writeMove(cfg, state, state === "pending" ? M.WORDS.pending(name) : M.WORDS.refused(name, why), name);
}

// ── subscribe: the licence, and the repositories TAPPaaS controls onto it ──

// Moves what the plan says (move.ts planRepositories), with the licence's
// credential for the platform's line. Once nothing is left to move the
// operator's request is done. Never moves a repository TAPPaaS does not control.
function moveRepositories(store: Store, cfg: string, l: Licence): { notes: string[]; failed: number; waiting: number } {
  const notes: string[] = [];
  let failed = 0;
  let waiting = 0;
  const name = store.state().name ?? M.siteName(cfg);
  for (const p of M.planRepositories(cfg, l)) {
    if (p.action === "waits") {
      waiting++;
      notes.push(M.planLine(p));
      continue;
    }
    if (p.action !== "move") continue;
    const url = p.platform ? M.licencePlatform(l)!.url : `https://${p.to}`;
    if (p.platform) {
      if (!store.tokens().forge) {
        waiting++;
        notes.push(`${p.name}: waits for the forge token; the next sync brings it`);
        continue;
      }
      G.setHelper(url);
      store.updateState((s) => {
        s.platformHelper = url;
        s.helpers = [...new Set([...(s.helpers ?? []), url])];
      });
    }
    info(`moving ${p.name} from ${p.from} (${p.fromBranch}) to ${p.to} (${p.toBranch})`);
    const res = spawnGuarded(process.env.SITE_MANAGER_BIN || "site-manager", ["repository", "modify", p.name, "--url", p.to!, "--branch", p.toBranch!], { encoding: "utf8", stdio: ["ignore", "pipe", "pipe"] });
    if (res.stdout) process.stdout.write(res.stdout);
    if (res.stderr) process.stderr.write(res.stderr);
    const now = siteRepos(cfg).find((r) => r.name === p.name);
    const done = res.status === 0 && !!now && M.bareUrl(now.url ?? "") === p.to && now.branch === p.toBranch;
    const from = `https://${p.from} (${p.fromBranch})`;
    if (done) {
      if (p.platform) M.writeMove(cfg, "moved", M.WORDS.moved(url), name, url, from);
      notes.push(`${p.name} now follows ${p.to} (${p.toBranch}); the next update comes from there`);
    } else {
      failed++;
      const why = res.status === 0 ? "the site's repositories still name the old place" : M.modifyError(`${res.stdout ?? ""}\n${res.stderr ?? ""}`) || `site-manager repository modify exit ${res.status ?? "signal"}`;
      if (p.platform) M.writeMove(cfg, "switch-failed", M.WORDS.switchFailed(url, why), name, url, from);
      notes.push(`moving ${p.name} to ${p.to} failed (${why}); it stays where it is and the next nightly update tries again`);
    }
  }
  if (!failed && !waiting && store.state().subscribe) {
    store.updateState((s) => {
      delete s.subscribe;
    });
  }
  return { notes, failed, waiting };
}

function subscribe(store: Store, cfg: string, name: string | undefined, emailIn: string | undefined, apply: boolean): number {
  const st = store.state();
  const email = contactEmail(cfg, emailIn);
  const registered = store.hasKey() && !!st.name;
  const want = (name ?? M.siteName(cfg)).trim().toLowerCase();
  if (!homeConfigured()) die(`${NO_HOME}: update TAPPaaS, then subscribe`);
  if (st.revoked) die(`this site's key is revoked (${known(store).revoked?.reason ?? "see show"}): ask TAPPaaS, or leave (licence-manager leave --confirm) and subscribe again`);
  if (!registered && !NAME_RE.test(want)) die(`${name ? "--name" : `this site's name "${want}"`} cannot be a TAPPaaS site name (lower-case letters, digits and dashes, up to 32): give one with --name`);
  if (!apply) {
    const k = known(store);
    let changes = !registered;
    info(registered ? `Registered as ${st.name}${k.licence ? `; licence issued ${k.licence.issued.slice(0, 10)}` : st.homeState === "pending" ? "; waiting for TAPPaaS to approve it" : ""}.` : `Not registered: apply registers this site with TAPPaaS as ${want}, then syncs.`);
    if (registered) info("Apply syncs with TAPPaaS, then moves the repositories as below.");
    const plan = M.planRepositories(cfg, k.licence);
    if (!k.licence) info("No licence yet: the repositories TAPPaaS controls move once TAPPaaS approves the site; the nightly update finishes it.");
    info("");
    info("Repositories:");
    for (const p of plan) {
      info(`  ${M.planLine(p)}`);
      if (p.action === "move" || p.action === "waits") changes = true;
    }
    if (!plan.length) info("  (none)");
    return changes ? 2 : 0;
  }
  if (!registered) {
    info(`registering this site with TAPPaaS as ${want}`);
    const r = registerCall(store, want, email);
    if (!r.ok) {
      if (r.code === "name-taken") die(`the name ${want} is taken at TAPPaaS: give another with --name`);
      die(`not registered: ${r.why}`);
    }
    info(`  registered as ${r.name} (${r.state}); key ${S.fingerprint(store.key())}`);
  } else if (email && email !== st.email && st.homeState === "pending" && st.name) {
    // Asked before without this address: home keeps it with the pending request.
    const r = registerCall(store, st.name, email);
    info(r.ok ? `  contact e-mail sent: ${email}` : `  the contact e-mail was not sent: ${r.why}`);
  }
  store.updateState((s) => {
    s.subscribe = true;
  });
  const rc = sync(store, cfg, { nightly: false, registerRepos: true, move: true, switchNow: false });
  if (rc !== 0) return rc;
  const lic = known(store).licence;
  if (store.state().homeState !== "licensed" || !lic) {
    info(`${YW}Waiting for TAPPaaS${CL} to approve ${store.state().name}: nothing moves yet. Send TAPPaaS the name, or the key ${S.fingerprint(store.key())}. Once approved, the nightly update moves the repositories.`);
    return 0;
  }
  const r = moveRepositories(store, cfg, lic);
  for (const n of r.notes) info(`  ${n}`);
  for (const p of M.planRepositories(cfg, lic).filter((x) => x.action === "stays")) info(`  ${M.planLine(p)}`);
  if (r.failed) {
    warn(`${r.failed} repositor${r.failed === 1 ? "y" : "ies"} did not move (see above); the nightly update tries again`);
    return 1;
  }
  info(`${GN}done${CL}: the repositories TAPPaaS controls follow the licence${r.waiting ? `; ${r.waiting} wait${r.waiting === 1 ? "s" : ""} for what the licence does not name yet` : ""}`);
  return 0;
}

interface SyncOpts {
  nightly: boolean;
  registerRepos: boolean;
  move: boolean; // may register a site that follows Codeberg main, and record the move
  switchNow: boolean; // may point its TAPPaaS repository at the forge
}

function sync(store: Store, cfg: string, o: SyncOpts): number {
  const { nightly, registerRepos } = o;
  if (!homeConfigured()) {
    if (!nightly) info(`${NO_HOME}: nothing to sync`);
    return 0;
  }
  const soft = (msg: string): number => {
    if (nightly) {
      warn(`licence: ${msg}; the night goes on`);
      return 0;
    }
    die(msg);
  };
  const moving = o.move && M.followsCodebergMain(cfg);
  if (!store.hasKey() || !store.state().name) {
    if (moving) {
      if (!startMove(store, cfg)) return 0;
    } else {
      if (nightly) return 0; // never registered: never calls
      die("this site is not registered: licence-manager register --name <site name>");
    }
  }
  if (store.state().revoked) {
    if (moving) noteMove(cfg, store, "refused", known(store).revoked?.reason ?? "the registration is revoked");
    return soft(`this site's key is revoked (${known(store).revoked?.reason ?? "see show"}): nothing is fetched from home`);
  }
  const key = store.key();
  resendAcks(store, key, known(store).licence);
  let r: Record<string, unknown>;
  try {
    r = callHome(store, key, "sync", syncBody(store, cfg));
  } catch (e) {
    if (e instanceof HomeRefusal) {
      handleRevoked(store, e);
      if (moving && (e.code === "revoked" || e.code === "unknown-key" || e.code === "retired")) {
        noteMove(cfg, store, "refused", e.code === "unknown-key" ? "home no longer knows this registration; it lapses when not approved within 30 days" : e.message);
      }
      return soft(`home refused: ${e.message}`);
    }
    if (e instanceof Unreachable) return soft(`home did not answer (${e.message}); the licence held stays as it is`);
    throw e;
  }
  if (r.state === "pending") {
    store.updateState((s) => {
      s.homeState = "pending";
    });
    if (moving) noteMove(cfg, store, "pending");
    info(`registered as ${store.state().name}, waiting for TAPPaaS (send them the name or the fingerprint ${S.fingerprint(key)})`);
    return 0;
  }
  const lic = openLicence(r.licence, trustedKeys(), S.fingerprint(key));
  if (!lic.ok) return soft(`the licence home sent is refused: ${lic.why}; the licence held stays as it is`);
  store.saveLicence(r.licence);
  store.updateState((s) => {
    s.homeState = "licensed";
    delete s.revoked;
  });
  const notes = takeTokens(store, key, lic.licence, Array.isArray(r.tokens) ? (r.tokens as IssuedToken[]) : []);
  notes.push(...applyRepositories(store, cfg, lic.licence, registerRepos));
  if (o.move && o.switchNow && store.state().subscribe) notes.push(...moveRepositories(store, cfg, lic.licence).notes);
  else if (o.move) notes.push(...movePlatform(store, cfg, lic.licence, o.switchNow));
  for (const e of Array.isArray(r.errors) ? (r.errors as string[]) : []) notes.push(`home: ${e}`);
  info(`${GN}licensed${CL}: ${licenceSummary(lic.licence.products)}`);
  for (const p of lic.licence.products) info(`  ${p.module}: ${productText(p)}`);
  info(`  ${renewalText(lic.licence)}`);
  for (const n of notes) info(`  ${n}`);
  return 0;
}

// ── show / check ─────────────────────────────────────────────────────

export function showDoc(store: Store, cfg: string): Record<string, unknown> {
  const st: State = store.state();
  const k = known(store);
  const installed = installedPaid(cfg);
  const l = k.licence;
  const now = new Date();
  const toks = store.tokens();
  const ak = store.akToken() as { name?: string; user?: string; since?: string } | null;
  return {
    registered: k.registered,
    name: st.name ?? null,
    fingerprint: store.hasKey() ? S.fingerprint(store.key()) : null,
    home: homeUrl(),
    state: k.revoked ? "revoked" : !k.registered ? "not-registered" : st.homeState === "pending" && !l ? "pending" : !l ? "no-licence" : expired(l, now) ? "expired" : "licensed",
    revoked: k.revoked ? { reason: k.revoked.reason, at: k.revoked.at } : null,
    licence: l ? { issued: l.issued, validUntil: l.validUntil, expired: expired(l, now), line: l.line, products: l.products, repositories: l.repositories, accounts: l.accounts } : null,
    licenceProblem: k.why ?? null,
    tokens: {
      forge: toks.forge ? { name: toks.forge.name, account: toks.forge.account, since: toks.forge.since } : null,
      "artifact-keeper": st.akWritten && ak ? { name: ak.name ?? null, account: ak.user ?? null, since: ak.since ?? null } : null,
      pending: [toks.forgePending ? "forge" : null, toks.akPending ? "artifact-keeper" : null].filter(Boolean),
    },
    installed: installed.map((m) => ({ ...m, licensed: !!l && !expired(l, now) && checkInstall(k, m.module, now).ok })),
    unlicensed: installed.filter((m) => !checkUpdate(k, m.module, now).ok).map((m) => m.name),
    lastCall: st.lastCall ? { at: st.lastCall.at, call: st.lastCall.call, ok: st.lastCall.ok, result: st.lastCall.result } : null,
    lastSuccess: st.lastSuccess ?? null,
    // What the console's request form starts from, and what moves once TAPPaaS approves.
    request: { name: st.name ?? M.siteName(cfg) ?? null, email: st.email ?? ownerEmail(cfg) },
    plan: M.planRepositories(cfg, l).map((p) => ({ name: p.name, action: p.action, line: M.planLine(p) })),
  };
}

function show(store: Store, cfg: string, json: boolean, lastCall: boolean): number {
  if (lastCall) {
    const c = store.state().lastCall;
    if (json) info(JSON.stringify(c ?? null, null, 2));
    else if (!c) info("no call home yet");
    else info(`${c.at} ${c.call}: ${c.ok ? "ok" : "failed"}, ${c.result}\nsent:\n${JSON.stringify(c.sent, null, 2)}`);
    return 0;
  }
  const d = showDoc(store, cfg);
  if (json) {
    info(JSON.stringify(d, null, 2));
    return 0;
  }
  info(`site ${d.name ?? "(not registered)"}: ${d.state === "expired" ? "licensed, signed copy not renewed" : d.state}${d.fingerprint ? `, key ${d.fingerprint}` : ""}`);
  const l = d.licence as { issued: string; validUntil: string; products: { module: string; state: "active" | "grace"; paidUntil: string }[] } | null;
  if (l) {
    info(`licence: ${licenceSummary(l.products)}`);
    for (const p of l.products) info(`  ${p.module.padEnd(22)} ${productText(p)}`);
    info(renewalText(l));
  }
  if (d.revoked) info(`${YW}revoked${CL}: ${(d.revoked as { reason: string }).reason}`);
  for (const n of d.unlicensed as string[]) warn(`${n} is installed and unlicensed: it keeps running at its version, without updates`);
  const lc = d.lastCall as { at: string; call: string; ok: boolean; result: string } | null;
  info(lc ? `last call home ${lc.at} (${lc.call}): ${lc.ok ? "ok" : "failed"}, ${lc.result}` : "no call home yet");
  if (d.lastSuccess) info(`last successful call ${d.lastSuccess}`);
  return 0;
}

function check(store: Store, cfg: string, module: string, forWhat: string, mayCall: boolean): number {
  let k = known(store);
  if (mayCall && k.registered && !k.revoked && stale(k.licence)) {
    try {
      sync(store, cfg, { nightly: true, registerRepos: false, move: false, switchNow: false });
    } catch (e) {
      if (!(e instanceof DieError)) throw e;
    }
    k = known(store);
  }
  const v = forWhat === "update" ? checkUpdate(k, module) : checkInstall(k, module);
  if (v.ok) {
    info(v.message);
    return 0;
  }
  console.error(`[refused] ${v.message}`);
  return 1;
}

// ── rotate-key / leave ───────────────────────────────────────────────

function rotateKey(store: Store): number {
  if (!store.hasKey()) die("this site has no key: register first");
  const old = store.key();
  const next = S.newPrivateKey();
  try {
    callHome(store, old, "rotate-key", { publicKey: S.publicKeyB64(next) }, (h) => ({ proof: S.rotateProof(next, S.fingerprint(old), h) }));
  } catch (e) {
    if (e instanceof HomeRefusal) handleRevoked(store, e);
    die(`the key was not replaced: ${(e as Error).message}`);
  }
  store.replaceKey(next);
  info(`${GN}new site key${CL} ${S.fingerprint(next)}; home knows it, the old one is revoked`);
  return 0;
}

function leave(store: Store): number {
  if (store.hasKey()) {
    try {
      callHome(store, store.key(), "leave", {});
      info("home is told: the key is revoked and the site's tokens are deleted there");
    } catch (e) {
      warn(`home could not be told (${(e as Error).message}); the key is forgotten here anyway`);
    }
  }
  const st = store.state();
  for (const u of st.helpers ?? []) G.removeHelper(u);
  if (st.akWritten) store.forgetAk();
  store.forget();
  info("the key, the licence and the tokens are forgotten; the site follows what it had before");
  return 0;
}

// ── the git credential helper ────────────────────────────────────────

function credential(store: Store, op: string): number {
  if (op !== "get") return 0;
  let input = "";
  try {
    input = readFileSync(0, "utf8");
  } catch {
    return 0;
  }
  const k = known(store);
  if (!k.licence || k.revoked) return 0;
  const repo = G.repositoryFor(k.licence, G.parseRequest(input));
  const t = store.tokens().forge;
  if (!repo || !t) return 0;
  process.stdout.write(`username=${t.account}\npassword=${t.value}\n`);
  return 0;
}

// ── dispatch ─────────────────────────────────────────────────────────

const opt = (args: string[], name: string): string | undefined => {
  const i = args.indexOf(name);
  return i >= 0 ? args[i + 1] : undefined;
};

export function run(argv: string[]): number {
  const args = argv;
  if (args.length === 0 || args[0] === "help" || ((args[0] === "--help" || args[0] === "-h") && !args.includes("--json"))) {
    info(renderHelp(HELP));
    return 0;
  }
  if (args[0] === "--version" || args[0] === "version") {
    info(`licence-manager ${VERSION}`);
    return 0;
  }
  const rc = checkArgs(HELP, args);
  if (rc !== undefined) return rc;
  const store = new Store();
  const cfg = defaultConfigDir();
  // A call home changes home (a registration, tokens issued, a key revoked):
  // simulated, it is said and not made.
  if (simulating() && (["register", "sync", "rotate-key", "leave"].includes(args[0]) || (args[0] === "subscribe" && args.includes("--apply")))) {
    console.error(`[simulate] licence-manager ${args.join(" ")}: calls home, not run`);
    return 0;
  }
  switch (args[0]) {
    case "register": {
      const name = opt(args, "--name");
      if (!name) die("register --name <name>");
      return register(store, cfg, name, opt(args, "--email"));
    }
    case "subscribe":
      return subscribe(store, cfg, opt(args, "--name"), opt(args, "--email"), args.includes("--apply"));
    case "name-available": {
      const name = args[1];
      if (!name || name.startsWith("--")) die("name-available <name>");
      return nameAvailableCmd(store, name, args.includes("--json"));
    }
    case "sync":
      return sync(store, cfg, { nightly: args.includes("--nightly"), registerRepos: !args.includes("--no-repositories"), move: true, switchNow: !args.includes("--no-switch") });
    case "show":
      return show(store, cfg, args.includes("--json"), args.includes("--last-call"));
    case "check": {
      const module = args[1];
      if (!module || module.startsWith("--")) die("check <module>");
      const w = opt(args, "--for") ?? "install";
      if (!["install", "update"].includes(w)) die("--for install|update");
      return check(store, cfg, module, w, !args.includes("--no-sync"));
    }
    case "rotate-key":
      return rotateKey(store);
    case "leave":
      if (!args.includes("--confirm")) die("leave forgets the site key for good: add --confirm");
      return leave(store);
    case "credential":
      return credential(store, args[1] ?? "");
  }
  die(`unknown verb '${args[0]}' — see 'licence-manager --help'`);
}

function guardedRun(argv: string[]): number {
  try {
    return run(argv);
  } catch (e) {
    if (e instanceof DieError) return 1;
    if (e instanceof Error) {
      console.error(`[Error] ${e.message}`);
      return 1;
    }
    throw e;
  }
}

if (require.main === module) {
  process.exitCode = guardedRun(process.argv.slice(2));
}
