// records.ts — the `record` verbs (experimental): public A/AAAA records for the
// names TAPPaaS publishes, through the domain's registered DNS provider.
//
//   record converge --owner <o> [<name>…]   the owner's records are exactly these names
//   record sync                             every owner again, with today's addresses
//   record list                             what TAPPaaS owns, and its state at the provider
//   record adopt <name> --owner <o>         a hand-made record taken into TAPPaaS's care
//
// Exit codes: 0 done, 1 a provider or file error, 3 nothing to do by API (no
// provider, no driver, or no public address): the records stay by hand.

import { existsSync, readFileSync } from "fs";
import { join } from "path";
import { CL, GN, YW, die, info, warn } from "../../../lib/ts/src/cli";
import { readJsonObject, simulating, writeJsonAtomic } from "../../../lib/ts/src/config-io";
import { spawnGuarded } from "../../../lib/ts/src/exec";
import { wanAddressFile } from "../../../lib/ts/src/wan-address";
import { parseCredential } from "./ca";
import { DnsApiError, Driver, HttpReq, HttpRes, cloudflareDriver, cloudflareKey, curlConfig, driverKind, fileDriver, parseCurlOut, simplyDriver, simplyKey } from "./dnsdriver";
import {
  Action,
  OWNER,
  OwnedRec,
  ProviderRec,
  PublicDnsDoc,
  RECORD_FILE,
  TTL,
  describe,
  emptyPublicDns,
  hostProblem,
  plan,
  publicDnsProblems,
  siteAddresses,
  zoneFor,
} from "./publicdns";
import { Store } from "./store";

export const EXPERIMENTAL = "Experimental: names, options and output may change.";

function recordFile(store: Store): string {
  return join(store.configDir, RECORD_FILE);
}

function loadOwned(store: Store): PublicDnsDoc {
  const f = recordFile(store);
  if (!existsSync(f)) return emptyPublicDns();
  const v: unknown = JSON.parse(readFileSync(f, "utf8"));
  const p = publicDnsProblems(v);
  if (p.length) die(`${f}: ${p.join("; ")}`);
  return v as PublicDnsDoc;
}

function saveOwned(store: Store, doc: PublicDnsDoc): void {
  doc.records.sort((a, b) => a.name.localeCompare(b.name) || a.type.localeCompare(b.type));
  writeJsonAtomic(recordFile(store), doc);
}

// curl does the HTTP: synchronous, and the key and body go in on stdin.
function curlHttp(r: HttpReq): HttpRes {
  const args = ["-sS", "--max-time", "30", "-K", "-", "-w", "\n%{http_code}", ...(r.method === "GET" ? [] : ["-X", r.method]), r.url];
  const res = spawnGuarded(process.env.CA_MANAGER_CURL ?? "curl", args, { encoding: "utf8", input: curlConfig(r) });
  if (res.error) throw new DnsApiError(`curl: ${res.error.message}`);
  if (res.status !== 0) throw new DnsApiError(`curl exit ${res.status}: ${String(res.stderr ?? "").trim().split("\n").slice(-1)[0]}`);
  return parseCurlOut(String(res.stdout ?? ""));
}

interface Ctx {
  store: Store;
  site: string;
  drivers: Map<string, Driver | null>;
  held: Map<string, ProviderRec[]>;
}

function ctxFor(store: Store): Ctx {
  const site = readJsonObject(join(store.configDir, "site.json"));
  return { store, site: typeof site?.name === "string" ? site.name : "", drivers: new Map(), held: new Map() };
}

// The driver for a registered provider, or null: no driver for its type yet.
function driverOf(ctx: Ctx, provider: string): Driver | null {
  if (ctx.drivers.has(provider)) return ctx.drivers.get(provider)!;
  const p = ctx.store.load().providers?.[provider];
  let d: Driver | null = null;
  // The test stand-in replaces a real driver only: a type without one stays without.
  if (p && driverKind(p.type) && process.env.TAPPAAS_DNS_FAKE) d = fileDriver(process.env.TAPPAAS_DNS_FAKE);
  else if (p && driverKind(p.type)) {
    const f = ctx.store.providerSecret(provider);
    if (!existsSync(f)) die(`provider ${provider}: its credential ${f} is missing (ca-manager provider add)`);
    const cred = parseCredential(readFileSync(f, "utf8"));
    if ("error" in cred) die(`provider ${provider}: ${cred.error}`);
    if (driverKind(p.type) === "simply") {
      const key = simplyKey(cred.fields);
      if (!key) die(`provider ${provider}: no dns_simply_api_key in its credential`);
      d = simplyDriver(key, curlHttp);
    } else {
      const key = cloudflareKey(cred.fields);
      if (!key) die(`provider ${provider}: no dns_cf_token in its credential (a global API key cannot be used for records)`);
      d = cloudflareDriver(key.token, curlHttp, key.accountId);
    }
  }
  ctx.drivers.set(provider, d);
  return d;
}

function heldIn(ctx: Ctx, provider: string, zone: string): ProviderRec[] {
  const k = `${provider} ${zone}`;
  if (!ctx.held.has(k)) {
    const d = driverOf(ctx, provider);
    if (!d) throw new DnsApiError(`provider ${provider} has no record driver: its records cannot be read`);
    ctx.held.set(k, d.list(zone));
  }
  return ctx.held.get(k)!;
}

// Converge one owner. Prints what it does; returns 0, 1 or 3 (see the header).
export function converge(store: Store, owner: string, rawNames: string[], check: boolean, ctx: Ctx = ctxFor(store)): number {
  if (!OWNER.test(owner)) die(`--owner ${owner}: letters, digits and . _ # @ -, at most 63`);
  const names = [...new Set(rawNames.map((n) => n.toLowerCase().replace(/\.$/, "")))];
  for (const n of names) {
    const p = hostProblem(n);
    if (p) die(p);
  }
  const providers = store.load().providers ?? {};
  const doc = loadOwned(store);
  const mine = doc.records.filter((r) => r.owner === owner);
  const addr = siteAddresses(readJsonObject(join(store.configDir, "site.json")), readJsonObject(wanAddressFile()));

  // Names with no provider, or one without a driver: by hand, said once.
  const noDriver = new Set<string>();
  const zoneOf = (n: string) => {
    const z = zoneFor(providers, n);
    if (z && !driverOf(ctx, z.provider)) {
      noDriver.add(`${z.provider} (${providers[z.provider].type})`);
      return null;
    }
    return z;
  };
  const byApi = names.filter((n) => zoneOf(n));
  for (const p of noDriver) info(`provider ${p} has no record driver yet: public records for its names are made by hand`);
  if (!byApi.length && !mine.length) {
    for (const n of names) info(`public DNS for ${n} is made by hand at its DNS host (no DNS provider with a record driver: ca-manager provider add …)`);
    return names.length ? 3 : 0;
  }
  if (!addr.A && !addr.AAAA && names.length) {
    for (const w of addr.why) info(`no public address for ${names.join(", ")}: ${w}`);
    return 3;
  }

  let actions: Action[];
  try {
    actions = plan({
      owner,
      names,
      addr,
      owned: doc.records,
      held: (zone) => {
        const p = [...mine, ...doc.records].find((r) => r.zone === zone)?.provider ?? zoneFor(providers, zone)?.provider;
        if (!p) return [];
        return heldIn(ctx, p, zone);
      },
      zoneOf,
      site: ctx.site,
    });
  } catch (e) {
    warn(`public DNS for ${owner}: ${(e as Error).message}`);
    return 1;
  }
  for (const w of addr.why) if (names.length) info(`  ${w}`);

  if (check || simulating()) {
    if (!actions.length) info(`public DNS for ${owner}: nothing to do`);
    for (const a of actions) info(`  would ${describe(a)}`);
    return 0;
  }

  let rc = 0;
  const stamp = new Date().toISOString();
  const drop = (o: OwnedRec) => {
    doc.records = doc.records.filter((r) => !(r.name === o.name && r.type === o.type && r.owner === o.owner));
  };
  for (const a of actions) {
    try {
      switch (a.kind) {
        case "create": {
          const id = driverOf(ctx, a.provider)!.create(a.zone, { name: a.name, type: a.type, data: a.data, ttl: TTL, comment: a.comment });
          doc.records = doc.records.filter((r) => !(r.name === a.name && r.type === a.type));
          doc.records.push({ name: a.name, type: a.type, zone: a.zone, provider: a.provider, id, data: a.data, comment: a.comment, owner, since: stamp });
          info(`  ${GN}✓${CL} public ${a.name} ${a.type} ${a.data}`);
          break;
        }
        case "update": {
          const o = a.owned;
          driverOf(ctx, o.provider)!.update(o.zone, o.id, { name: o.name, type: o.type, data: a.data, ttl: TTL, comment: a.comment });
          o.data = a.data;
          o.comment = a.comment;
          info(`  ${GN}✓${CL} public ${o.name} ${o.type} ${a.data} (was another address)`);
          break;
        }
        case "remove": {
          const o = a.owned;
          driverOf(ctx, o.provider)!.remove(o.zone, o.id);
          drop(o);
          info(`  ${GN}✓${CL} removed public ${o.name} ${o.type}`);
          break;
        }
        case "forget":
          drop(a.owned);
          warn(`  public ${a.owned.name} ${a.owned.type}: ${a.why} — left at the provider, no longer TAPPaaS's`);
          break;
        case "leave":
          // Hand-made and right, or no provider: quiet on every update; --check lists it.
          if (a.warn) warn(`  public ${a.name} ${a.type}: ${a.why} — left as it is`);
          else if (a.why === "no DNS provider for it") info(`  public DNS for ${a.name} is made by hand at its DNS host`);
          break;
        case "ok":
          break;
      }
      if (a.kind === "create" || a.kind === "update" || a.kind === "remove") ctx.held.clear();
    } catch (e) {
      warn(`  ${describe(a)}: ${(e as Error).message}`);
      rc = 1;
    }
    saveOwned(store, doc);
  }
  return rc;
}

export function sync(store: Store, check: boolean): number {
  const doc = loadOwned(store);
  const owners = [...new Set(doc.records.map((r) => r.owner))].sort();
  if (!owners.length) {
    info("no public records owned by TAPPaaS");
    return 0;
  }
  const ctx = ctxFor(store);
  let rc = 0;
  for (const o of owners) {
    const names = [...new Set(doc.records.filter((r) => r.owner === o).map((r) => r.name))];
    const r = converge(store, o, names, check, ctx);
    if (r === 1) rc = 1;
  }
  return rc;
}

export function list(store: Store, json: boolean): number {
  const doc = loadOwned(store);
  const ctx = ctxFor(store);
  const rows = doc.records.map((o) => {
    let state = "ok";
    try {
      const r = heldIn(ctx, o.provider, o.zone).find((x) => x.id === o.id);
      if (!r) state = "missing";
      else if (r.name !== o.name || r.type !== o.type || r.data !== o.data || (r.comment ?? null) !== (o.comment ?? null)) state = "changed by hand";
    } catch (e) {
      state = `unknown (${(e as Error).message})`;
    }
    return { ...o, state };
  });
  if (json) {
    process.stdout.write(JSON.stringify(rows, null, 1) + "\n");
    return 0;
  }
  if (!rows.length) info("no public records owned by TAPPaaS");
  for (const r of rows) info(`  ${r.name.padEnd(36)} ${r.type.padEnd(5)} ${r.data.padEnd(24)} ${r.owner.padEnd(18)} ${r.state === "ok" ? r.state : `${YW}${r.state}${CL}`}`);
  return 0;
}

export function adopt(store: Store, name: string, owner: string, check: boolean): number {
  if (!OWNER.test(owner)) die(`--owner ${owner}: letters, digits and . _ # @ -, at most 63`);
  const n = name.toLowerCase().replace(/\.$/, "");
  const hp = hostProblem(n);
  if (hp) die(hp);
  const z = zoneFor(store.load().providers ?? {}, n);
  if (!z) die(`${n}: no DNS provider is registered for its domain`);
  const ctx = ctxFor(store);
  if (!driverOf(ctx, z.provider)) die(`provider ${z.provider} has no record driver yet`);
  const doc = loadOwned(store);
  const there = heldIn(ctx, z.provider, z.zone).filter((r) => r.name === n && (r.type === "A" || r.type === "AAAA"));
  if (!there.length) die(`${n}: no A or AAAA record at ${z.provider} to adopt`);
  let changed = false;
  for (const r of there) {
    const o = doc.records.find((x) => x.name === n && x.type === r.type);
    if (o) {
      info(`  ${n} ${r.type}: already TAPPaaS's (${o.owner})`);
      continue;
    }
    if (there.filter((x) => x.type === r.type).length > 1) {
      warn(`  ${n} ${r.type}: several records — not adopted; left as they are`);
      continue;
    }
    if (check || simulating()) {
      info(`  would adopt ${n} ${r.type} ${r.data} for ${owner}`);
      continue;
    }
    doc.records.push({ name: n, type: r.type as "A" | "AAAA", zone: z.zone, provider: z.provider, id: r.id, data: r.data, comment: r.comment, owner, since: new Date().toISOString() });
    info(`  ${GN}✓${CL} adopted ${n} ${r.type} ${r.data} for ${owner}`);
    changed = true;
  }
  if (changed) saveOwned(store, doc);
  return 0;
}
