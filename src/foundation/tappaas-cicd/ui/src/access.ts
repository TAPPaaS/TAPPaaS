// access.ts — who may talk to the console, and as whom (ADR-034 D2, D3, D10).
//
//   - The backend accepts connections only from the firewall (Caddy and the
//     Authentik gate run there) and from loopback. The firewall's address is not
//     proof on its own (a host on mgmt can take it): from it a request must
//     carry the gate's X-Authentik-Jwt, verified against the route's provider
//     (gate.ts), and the user and groups are the token's. One without the gate's
//     headers came through a route without the gate and is refused.
//   - The console is for members of the Authentik group `installer` only, and
//     an installer may do everything (destructive verbs behind the typed name).
//     A gate caller outside the group is refused (403), people and service
//     accounts alike. The `status.<domain>` route is refused for everyone until
//     the differentiated roles come.
//   - Before the gate works (D10), while the setup token file exists, the console
//     also accepts the mgmt and admin-VPN networks — and every request from them
//     must present the token. Installing identity does not end this: the gate
//     needs its route, a user and a way in first. The first installer who comes
//     through the gate proves all three, and that sign-in deletes the file.
//     Afterwards those networks only get a page saying where the console is.
//
//   - A loopback peer without the gate's headers reads as `read` (the health
//     checks, `tappaas ask`). A write (a job, P2) is never loopback's: it needs
//     the gate's installer or, while setup is open, the token (mayWrite below).

import { existsSync, readFileSync } from "fs";
import { createHash, timingSafeEqual } from "crypto";
import { GateKeys, verifyGateToken } from "./gate";

// `installer` is the gate's installer or the setup token; `read` is loopback only.
export type Role = "installer" | "read";

export interface AccessConfig {
  firewall: string[]; // addresses whose X-Authentik-* headers are believed
  allow: string[]; // further peers (loopback by default; a dev port-forward arrives as loopback)
  setupAllow: string[]; // networks accepted, with the token, until the gate is proven
  tokenFile: string;
  identityFile: string; // config/identity.json: identity is installed once it exists
  consoleUrl?: () => string | null; // where the console is published, for the refusal page
  trustLocalHeaders: boolean; // dev only: believe X-Authentik-* from `allow` peers too
  gate?: GateKeys; // the routes' provider keys (gate.ts); without it the firewall is refused
  now?: () => number; // seconds; tests set it
  fixtureActor?: string; // fixture mode (fixtures.ts) only: no gate, X-Console-Actor says who, and this by default
  group?: string; // the Authentik group that may use this console (default CONSOLE_GROUP); an Environment Console's is its administrators' (ADR-054 D6)
}

export interface Me {
  user: string | null;
  name: string | null;
  email: string | null;
  groups: string[];
  role: Role;
  via: "gate" | "local" | "setup-token" | "peer"; // peer: an Environment's foundation-manager, by its certificate (peer.ts)
  route: "console";
}

// `forget`: the cached gate key for that host refused the token — fetch it again soon.
export type Decision = { ok: true; me: Me } | { ok: false; status: number; reason: string; forget?: string };

// ── addresses ─────────────────────────────────────────────────────────

export function normalizeAddr(a: string | undefined): string {
  if (!a) return "";
  return a.startsWith("::ffff:") ? a.slice(7) : a;
}

function ipv4ToInt(a: string): number | null {
  const m = /^(\d+)\.(\d+)\.(\d+)\.(\d+)$/.exec(a);
  if (!m) return null;
  const p = m.slice(1).map(Number);
  if (p.some((x) => x > 255)) return null;
  return ((p[0] << 24) >>> 0) + (p[1] << 16) + (p[2] << 8) + p[3];
}

// An address matches an entry that is the address itself or an IPv4 network a.b.c.d/n.
export function addrMatches(addr: string, entry: string): boolean {
  const a = normalizeAddr(addr);
  if (!entry.includes("/")) return a === normalizeAddr(entry);
  const [net, bitsS] = entry.split("/");
  const bits = Number(bitsS);
  const ai = ipv4ToInt(a);
  const ni = ipv4ToInt(net);
  if (ai === null || ni === null || !Number.isInteger(bits) || bits < 0 || bits > 32) return false;
  const mask = bits === 0 ? 0 : (0xffffffff << (32 - bits)) >>> 0;
  return ((ai & mask) >>> 0) === ((ni & mask) >>> 0);
}

const anyMatch = (addr: string, list: string[]): boolean => list.some((e) => addrMatches(addr, e));

// ── the setup token (D10) ─────────────────────────────────────────────

export interface SetupState {
  active: boolean; // the token is accepted now
  identityInstalled: boolean;
  tokenPresent: boolean;
}

export function setupState(cfg: AccessConfig): SetupState {
  const identityInstalled = existsSync(cfg.identityFile);
  const tokenPresent = existsSync(cfg.tokenFile) && readToken(cfg.tokenFile) !== "";
  return { active: tokenPresent, identityInstalled, tokenPresent };
}

function readToken(file: string): string {
  try {
    return readFileSync(file, "utf8").trim();
  } catch {
    return "";
  }
}

// Constant-time: compare digests, so neither the length nor a prefix leaks.
export function tokenMatches(presented: string | null, cfg: AccessConfig): boolean {
  if (!presented) return false;
  const want = readToken(cfg.tokenFile);
  if (!want) return false;
  const h = (s: string): NodeBuffer => Buffer.from(createHash("sha256").update(s).digest("hex"), "utf8");
  return timingSafeEqual(h(presented.trim()), h(want));
}

// The token as a request presents it: a bearer header, the setup cookie, or
// ?token= on the first page load (the server turns that into the cookie).
export const SETUP_COOKIE = "tappaas_setup";
export function presentedToken(headers: Record<string, string | string[] | undefined>, query: string | null): string | null {
  const auth = header(headers, "authorization");
  if (auth && /^Bearer\s+/i.test(auth)) return auth.replace(/^Bearer\s+/i, "").trim();
  // What was just typed beats the cookie: after a reopen the browser still holds
  // the old token, and it must not hide the new one.
  if (query) return query;
  const cookie = header(headers, "cookie") ?? "";
  for (const part of cookie.split(";")) {
    const [k, ...v] = part.trim().split("=");
    if (k === SETUP_COOKIE) {
      // A malformed escape is a wrong token, not an error: it gets a 401.
      try {
        return decodeURIComponent(v.join("="));
      } catch {
        return v.join("=");
      }
    }
  }
  return null;
}

// ── the console's group (D3) ──────────────────────────────────────────

// The group whose members get the console, by its TAPPaaS name (identity's
// bootstrap and update create it, identity/USERS.md), compared without case.
// Nobody else gets it: `admin` is an app admin's role, not a site operator's,
// and `users` is everyone with an account. Service accounts (client-credentials
// tokens) follow the same rule: the token's groups, not its scopes, decide.
export const CONSOLE_GROUP = "installer";

export function roleOf(groups: string[], group: string = CONSOLE_GROUP): Role | null {
  const want = group.toLowerCase();
  return groups.some((g) => g.toLowerCase() === want) ? "installer" : null;
}

export function routeOf(host: string | undefined): "console" | "status" {
  return /^status\./i.test(host ?? "") ? "status" : "console";
}

// The host the client asked for. Caddy rewrites Host to the upstream's own name
// (tappaas-cicd.mgmt.internal:9097) unless the route sets proxyPreserveHost,
// and carries the client's Host in X-Forwarded-Host — which any other peer
// could send too, so it is read only from a peer whose headers are believed
// (the firewall; loopback under --trust-local-headers). Host is the fallback.
export function routeHost(headers: Record<string, string | string[] | undefined>, believeForwarded: boolean): string | undefined {
  const fwd = believeForwarded ? header(headers, "x-forwarded-host") : undefined;
  return fwd && fwd.trim() ? fwd.split(",")[0].trim() : header(headers, "host");
}

function header(h: Record<string, string | string[] | undefined>, name: string): string | undefined {
  const v = h[name];
  return Array.isArray(v) ? v[0] : v;
}

// Authentik sends the groups pipe-separated.
export function splitGroups(v: string | undefined): string[] {
  return (v ?? "").split("|").map((s) => s.trim()).filter((s) => s.length > 0);
}

// ── the decisions ─────────────────────────────────────────────────────

// Whether a connection from `peer` is accepted at all (checked on connect). The
// setup networks stay accepted once setup is closed: a browser that still has
// the old address gets movedReason's page instead of a dropped connection, and
// decide refuses everything else from them.
export function peerAllowed(peer: string, cfg: AccessConfig): boolean {
  return anyMatch(peer, cfg.firewall) || anyMatch(peer, cfg.allow) || anyMatch(peer, cfg.setupAllow);
}

// The refusal once setup is closed: where to go, or how to reopen it when the
// console was never published.
function movedReason(cfg: AccessConfig): string {
  const url = cfg.consoleUrl?.() ?? null;
  if (url) return `Setup is closed: the console is at ${url}, with sign-in, from mgmt or the admin VPN.`;
  return "Setup is closed and the console is not published yet. On the mothership, run: install-access.sh reopen";
}

export function decide(
  peer: string,
  headers: Record<string, string | string[] | undefined>,
  queryToken: string | null,
  cfg: AccessConfig,
  setup: SetupState,
): Decision {
  // Nothing here is real: every verb is answered from the fixtures.
  if (cfg.fixtureActor !== undefined) {
    const user = header(headers, "x-console-actor") || cfg.fixtureActor;
    return { ok: true, me: { user, name: user, email: null, groups: [CONSOLE_GROUP], role: "installer", via: "gate", route: "console" } };
  }
  const fromFirewall = anyMatch(peer, cfg.firewall);
  const local = anyMatch(peer, cfg.allow);
  const route = routeOf(routeHost(headers, fromFirewall || (local && cfg.trustLocalHeaders)));
  // The owner's view waits for the differentiated roles: refused for everyone.
  if (route === "status") return { ok: false, status: 403, reason: "the status route is off: the console is for the installer group only" };

  if (fromFirewall || (local && cfg.trustLocalHeaders && header(headers, "x-authentik-username"))) {
    const hdrUser = header(headers, "x-authentik-username");
    const jwt = header(headers, "x-authentik-jwt");
    if (!hdrUser && !jwt) return { ok: false, status: 401, reason: "no X-Authentik-Username: this route is not behind the identity gate" };
    let user = hdrUser ?? "";
    let groups = splitGroups(header(headers, "x-authentik-groups"));
    let name = header(headers, "x-authentik-name") ?? null;
    let email = header(headers, "x-authentik-email") ?? null;
    if (fromFirewall) {
      // The headers say who; the token proves it. Only the token's word counts.
      const host = (routeHost(headers, true) ?? "").toLowerCase();
      const key = cfg.gate?.get(host) ?? null;
      if (!key) return { ok: false, status: 503, reason: `the identity gate's key for ${host || "this route"} is not known (Authentik unreachable, or no proxy provider for it): try again shortly` };
      const v = verifyGateToken(jwt, key, (cfg.now ?? (() => Date.now() / 1000))());
      if (!v.ok) return { ok: false, status: 401, reason: v.reason, forget: v.reason.includes("signature") ? host : undefined };
      if (hdrUser && hdrUser !== v.claims.user) return { ok: false, status: 401, reason: "X-Authentik-Username is not the token's user" };
      ({ user, groups, name, email } = v.claims);
    }
    const group = cfg.group ?? CONSOLE_GROUP;
    const role = roleOf(groups, group);
    if (!role) {
      return {
        ok: false,
        status: 403,
        reason: group === CONSOLE_GROUP ? `${user} is not in the group ${CONSOLE_GROUP}: the console is for installers only` : `${user} is not in the group ${group}: this console is for its environment's administrators only`,
      };
    }
    return { ok: true, me: { user, name, email, groups, role, via: "gate", route } };
  }

  const token = presentedToken(headers, queryToken);
  if (token !== null) {
    // A token is only ever good while setup is open: the sign-in that proves the
    // gate deletes its file, and from then on it is a 401 (T6).
    if (setup.active && tokenMatches(token, cfg)) {
      return { ok: true, me: { user: "setup", name: "Setup", email: null, groups: [], role: "installer", via: "setup-token", route } };
    }
    if (!local) return { ok: false, status: 401, reason: setup.active ? "wrong setup token" : movedReason(cfg) };
  }

  if (local) {
    return { ok: true, me: { user: null, name: null, email: null, groups: [], role: "read", via: "local", route } };
  }
  if (setup.active && anyMatch(peer, cfg.setupAllow)) {
    return { ok: false, status: 401, reason: "setup token required (~/config/console-setup-token on tappaas-cicd)" };
  }
  if (anyMatch(peer, cfg.setupAllow)) return { ok: false, status: 403, reason: movedReason(cfg) };
  return { ok: false, status: 403, reason: `connections from ${normalizeAddr(peer)} are not accepted` };
}

// ── writes (ADR-034 D3, D4) ───────────────────────────────────────────

export type WriteDecision = { ok: true } | { ok: false; status: number; reason: string };

// Whether `me` may start a write, destructive verbs included (their typed name
// is the job's to check): the gate's installer, or the setup token while setup
// is open. Loopback without the gate's headers reads only.
// group: the console's own group (AccessConfig.group), named in the refusal;
// an Environment Console's is its administrators' (ADR-054 D6).
export function mayWrite(me: Me, setup: SetupState, group: string = CONSOLE_GROUP): WriteDecision {
  if (me.via === "local") return { ok: false, status: 403, reason: `a write needs the identity gate (the ${group} group) or the setup token; loopback reads only` };
  if (me.via === "setup-token" && !setup.active) return { ok: false, status: 401, reason: "the setup token is no longer accepted: the console is behind the identity gate" };
  if (me.role !== "installer") return { ok: false, status: 403, reason: `${me.user ?? "this caller"} is not in the group ${group}` };
  return { ok: true };
}
