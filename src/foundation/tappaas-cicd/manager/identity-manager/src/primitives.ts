// primitives.ts — CliPrimitiveClient: the real PrimitiveClient implementation.
//
// Each method spawnSyncs `authentik-controller <verb> ...` (the authentik-controller
// CLI on PATH, S2b-2) and parses its JSON stdout. NO Authentik HTTP is
// reimplemented here — this is a thin FFI boundary, exactly as switch-manager
// shells out to its bash plugins.
//
// list-* verbs emit JSON to stdout (NO --json flag); mutating verbs emit a
// status line we ignore. A non-zero exit (or unreachable Authentik) throws.

import { captureResult, spawnGuarded } from "../../../lib/ts/src/exec";
import { AkDiscovery, AkNamed, AkUser, PrimitiveClient, RecoveryLink } from "./types";

export class AuthentikUnreachable extends Error {}

const BIN = process.env.AUTHENTIK_MANAGER_BIN ?? "authentik-controller";

// Thin wrapper over the shared exec helper: a spawn FAILURE (binary missing /
// not executable) must throw AuthentikUnreachable (cmdSync catches it and
// die()s with "Authentik unreachable: …"), while a non-zero EXIT stays a
// generic Error — captureResult's ran/rc split preserves that distinction.
function run(args: string[]): string {
  const r = captureResult(BIN, args);
  if (!r.ran) {
    throw new AuthentikUnreachable(`${BIN} ${args[0]}: ${r.stderr}`);
  }
  if (r.rc !== 0) {
    throw new Error(`${BIN} ${args.join(" ")} failed (exit ${r.rc}): ${r.stderr.trim()}`);
  }
  return r.stdout;
}

function runJson(args: string[]): unknown {
  const out = run(args);
  return JSON.parse(out);
}

export class CliPrimitiveClient implements PrimitiveClient {
  listUsers(): AkUser[] {
    const v = runJson(["list-users"]);
    if (!Array.isArray(v)) return [];
    return v.map((x) => normalizeUser(x as Record<string, unknown>));
  }

  listGroups(): AkNamed[] {
    return normalizeNamed(runJson(["list-groups"]));
  }

  listRoles(): AkNamed[] {
    return normalizeNamed(runJson(["list-roles"]));
  }

  discover(): AkDiscovery {
    return runJson(["discover"]) as AkDiscovery;
  }

  ensureUser(name: string, email: string, display: string, inactive: boolean): void {
    const args = ["ensure-user", "--name", name, "--email", email, "--display", display];
    if (inactive) args.push("--inactive");
    run(args);
  }

  disableUser(name: string): void {
    run(["disable-user", "--name", name]);
  }

  deleteUser(name: string): void {
    run(["delete-user", "--name", name]);
  }

  recoveryLink(name: string, validFor?: string): RecoveryLink | null {
    const args = ["user-recovery-link", name, "--json"];
    if (validFor !== undefined) args.push("--valid-for", validFor);
    const r = captureResult(BIN, args);
    if (!r.ran) throw new AuthentikUnreachable(`${BIN} user-recovery-link: ${r.stderr}`);
    if (r.rc === 2) return null; // no recovery flow on the brand
    if (r.rc !== 0) throw new Error(`${BIN} user-recovery-link ${name} failed (exit ${r.rc}): ${r.stderr.trim()}`);
    const v = JSON.parse(r.stdout) as { link?: unknown; expires?: unknown };
    if (typeof v.link !== "string" || !v.link) return null;
    return { link: v.link, expires: String(v.expires ?? "") };
  }

  // The password on the controller's stdin: never in an argv.
  setPassword(name: string, password: string): void {
    const r = spawnGuarded(BIN, ["user-set-password", name, "--password-stdin"], { input: `${password}\n`, encoding: "utf8" });
    if (r.error) throw new AuthentikUnreachable(`${BIN} user-set-password: ${r.error.message}`);
    if (r.status !== 0) throw new Error(`${BIN} user-set-password ${name} failed (exit ${r.status}): ${(r.stderr ?? "").trim()}`);
  }

  ensureGroup(name: string, display: string): void {
    run(["ensure-group", "--name", name, "--display", display]);
  }

  ensureRole(name: string, display: string): void {
    run(["ensure-role", "--name", name, "--display", display]);
  }

  deleteGroup(name: string): void {
    run(["delete-group", "--name", name]);
  }

  deleteRole(name: string): void {
    run(["delete-role", "--name", name]);
  }

  addMember(user: string, group: string): void {
    run(["add-member", "--user", user, "--group", group]);
  }

  removeMember(user: string, group: string): void {
    run(["remove-member", "--user", user, "--group", group]);
  }

  assignRole(user: string, role: string): void {
    run(["assign-role", "--user", user, "--role", role]);
  }

  unassignRole(user: string, role: string): void {
    run(["unassign-role", "--user", user, "--role", role]);
  }
}

function normalizeUser(o: Record<string, unknown>): AkUser {
  const toNames = (v: unknown): string[] =>
    Array.isArray(v) ? v.filter((x): x is string => typeof x === "string") : [];
  return {
    name: typeof o.name === "string" ? o.name : "",
    uuid: typeof o.uuid === "string" ? o.uuid : undefined,
    active: o.active === true,
    email: typeof o.email === "string" ? o.email : "",
    displayName: typeof o.displayName === "string" ? o.displayName : "",
    groups: toNames(o.groups),
    roles: toNames(o.roles),
  };
}

function normalizeNamed(v: unknown): AkNamed[] {
  if (!Array.isArray(v)) return [];
  return v.map((x) => {
    const o = x as Record<string, unknown>;
    return {
      name: typeof o.name === "string" ? o.name : "",
      uuid: typeof o.uuid === "string" ? o.uuid : undefined,
      displayName: typeof o.displayName === "string" ? o.displayName : "",
    };
  });
}
