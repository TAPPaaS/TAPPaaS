// entity.ts — config-only CRUD for the Identity domain (ADR-007 #5).
//
// Admins drive verbs; they never hand-edit JSON. `add`/`modify`/`delete` WRITE
// the validated config under config/identities/<dir>/<name>.json — they do NOT call
// Authentik. The operator runs `identity-manager reconcile` afterwards to push
// config → live. Writes are atomic (mktemp+rename) and gated by validateRefs.

import { existsSync, readFileSync } from "fs";
import { dirname, join } from "path";
import { asRolesIn, environmentNames, loadPeople, roleNameOf, toGroup, toOrg, toRole, toUser, validateRefs } from "./config";
import { PeopleModel, RoleHeld } from "./types";
import { mkdirGuarded, renameGuarded, unlinkGuarded, writeFileGuarded } from "../../../lib/ts/src/config-io";

// Raised by the CRUD ops on a user-facing error (bad ref, missing entity, …).
// main.ts maps this to a `die()` (exit 1); tests assert on it.
export class EntityError extends Error {}

// ── kind → on-disk directory ───────────────────────────────────────────
export type Kind = "role" | "org" | "group" | "user";

export function normalizeKind(kind: string): Kind {
  switch (kind) {
    case "role":
      return "role";
    case "org":
    case "organization":
      return "org";
    case "group":
      return "group";
    case "user":
      return "user";
    default:
      throw new EntityError(`Unknown entity kind: ${kind}`);
  }
}

function dirFor(kind: Kind): string {
  switch (kind) {
    case "role":
      return "roles";
    case "org":
      return "organizations";
    case "group":
      return "groups";
    case "user":
      return "users";
  }
}

function pathFor(configDir: string, kind: Kind, name: string): string {
  return join(configDir, dirFor(kind), `${name}.json`);
}

// ── flag parsing ───────────────────────────────────────────────────────
// Field flags come as `--flag value` pairs. List fields additionally support
// `--add-<field> v` / `--remove-<field> v` (repeatable) for modify.
export interface FieldArgs {
  scalars: Map<string, string>; // --field value
  adds: Map<string, string[]>; // --add-field value (repeatable)
  removes: Map<string, string[]>; // --remove-field value (repeatable)
}

export function parseFieldArgs(args: string[]): FieldArgs {
  const scalars = new Map<string, string>();
  const adds = new Map<string, string[]>();
  const removes = new Map<string, string[]>();
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (!a.startsWith("--")) {
      throw new EntityError(`unexpected argument '${a}' (expected --field value)`);
    }
    const key = a.slice(2);
    const val = args[i + 1];
    if (val === undefined || val.startsWith("--")) {
      throw new EntityError(`flag '${a}' requires a value`);
    }
    i++;
    if (key.startsWith("add-")) {
      const f = key.slice(4);
      (adds.get(f) ?? adds.set(f, []).get(f)!).push(val);
    } else if (key.startsWith("remove-")) {
      const f = key.slice(7);
      (removes.get(f) ?? removes.set(f, []).get(f)!).push(val);
    } else {
      if (scalars.has(key)) throw new EntityError(`flag '--${key}' given more than once`);
      scalars.set(key, val);
    }
  }
  return { scalars, adds, removes };
}

// Comma split for list-valued scalar flags (e.g. --roles "admin,user").
// Deliberately NOT whitespace-separated: a Group.name may contain internal
// spaces so that Authentik-created groups can be named (the built-in
// "authentik Admins", issue #476), and splitting on spaces would shred
// `--add-groups "authentik Admins"` into two dangling references.
function splitList(v: string): string[] {
  return v
    .split(",")
    .map((s) => s.trim())
    .filter((s) => s.length > 0);
}

// ── per-kind field schema ──────────────────────────────────────────────
// Declares which flags each kind accepts and which are list-valued, so the
// generic builder can validate flag names and apply add/remove correctly.
interface KindSchema {
  scalarFields: string[]; // accepted scalar flags
  listFields: string[]; // accepted list flags (support add/remove)
}

const SCHEMAS: Record<Kind, KindSchema> = {
  role: { scalarFields: ["displayName", "description"], listFields: [] },
  org: { scalarFields: ["type", "displayName", "owner", "parentOrg"], listFields: [] },
  group: { scalarFields: ["type", "displayName", "ownerOrg", "environment"], listFields: ["roles"] },
  user: {
    scalarFields: ["displayName", "primaryEmail", "email", "state"],
    listFields: ["memberOf", "groups", "roles"],
  },
};

// Flag aliases → canonical field name (per the prompt: --email, --groups).
function canonicalField(kind: Kind, flag: string): string {
  if (kind === "user") {
    if (flag === "email") return "primaryEmail";
    if (flag === "groups") return "memberOf";
  }
  return flag;
}

// Fields set from an Environment through the foundation peer (ADR-057), not
// from the site console's forms: a role's Environment, a user's roles in teams.
const ENVIRONMENT_FIELDS: Partial<Record<Kind, string[]>> = { role: ["environment"], user: ["rolesIn"] };

function knownFlag(kind: Kind, field: string): boolean {
  const s = SCHEMAS[kind];
  return s.scalarFields.includes(field) || s.listFields.includes(field) || (ENVIRONMENT_FIELDS[kind] ?? []).includes(field);
}

function isListField(kind: Kind, field: string): boolean {
  return SCHEMAS[kind].listFields.includes(field);
}

// ── entity (de)serialization ───────────────────────────────────────────
// Read the raw JSON for an entity (preserving unknown fields would be nice but
// the model is fully typed; we round-trip through the typed shape).
function loadRaw(configDir: string, kind: Kind, name: string): Record<string, unknown> {
  const p = pathFor(configDir, kind, name);
  if (!existsSync(p)) throw new EntityError(`${kind} '${name}' not found (${p})`);
  return JSON.parse(readFileSync(p, "utf8")) as Record<string, unknown>;
}

// Build a fresh, well-shaped entity record from defaults + flags (add).
function buildNew(kind: Kind, name: string, fa: FieldArgs): Record<string, unknown> {
  const rec: Record<string, unknown> = { name };
  switch (kind) {
    case "role":
      rec.displayName = name;
      break;
    case "org":
      rec.type = "company";
      rec.displayName = name;
      rec.owner = "";
      break;
    case "group":
      rec.type = "team";
      rec.displayName = name;
      rec.ownerOrg = "";
      rec.roles = [];
      break;
    case "user":
      rec.displayName = name;
      rec.primaryEmail = "";
      rec.state = "active";
      rec.memberOf = [];
      rec.roles = [];
      break;
  }
  applyFields(kind, rec, fa);
  return rec;
}

/** One team's roles as a flag gives them: `<team>=<role>[@<for>][,<role>…]`;
 *  nothing after the `=` is the team with no role (ADR-057 D5). */
export function parseTeamRoles(v: string): { team: string; held: RoleHeld[] } {
  const i = v.indexOf("=");
  if (i <= 0) throw new EntityError(`'${v}': <team>=<role>[@<for>][,<role>...]`);
  const team = v.slice(0, i).trim();
  const held = splitList(v.slice(i + 1)).map((x): RoleHeld => {
    const [role, part] = x.split("@").map((s) => s.trim());
    if (!/^[A-Za-z0-9_-]+$/.test(role)) throw new EntityError(`'${x}': not a role name`);
    if (part !== undefined && !/^[A-Za-z0-9][A-Za-z0-9._-]*$/.test(part)) throw new EntityError(`'${x}': @<for> is a name`);
    return part ? { role, for: part } : role;
  });
  return { team, held };
}

// rolesIn: `--rolesIn <json>` replaces it all (the --set form); `--add-rolesIn
// <team>=<roles>` sets one team's entry; `--remove-rolesIn <team>` drops it.
// Leaving a team drops its entry (ADR-057 D4).
function applyRolesIn(rec: Record<string, unknown>, fa: FieldArgs): void {
  let cur: Record<string, RoleHeld[]> = asRolesIn(rec.rolesIn) ?? {};
  const whole = fa.scalars.get("rolesIn");
  if (whole !== undefined) {
    let parsed: unknown;
    try {
      parsed = JSON.parse(whole);
    } catch {
      throw new EntityError(`--rolesIn: a JSON object {"<team>": ["<role>", {"role": "<role>", "for": "<name>"}]}`);
    }
    cur = asRolesIn(parsed) ?? {};
  }
  for (const v of fa.adds.get("rolesIn") ?? []) {
    const { team, held } = parseTeamRoles(v);
    cur[team] = held;
  }
  for (const v of fa.removes.get("rolesIn") ?? []) for (const t of splitList(v)) delete cur[t];
  const member = new Set(asArray(rec.memberOf));
  for (const t of Object.keys(cur)) if (!member.has(t) && !(fa.adds.get("rolesIn") ?? []).some((v) => v.startsWith(`${t}=`))) delete cur[t];
  if (Object.keys(cur).length) rec.rolesIn = cur;
  else delete rec.rolesIn;
}

// Apply flag changes onto a record in place (shared by add + modify).
function applyFields(kind: Kind, rec: Record<string, unknown>, faIn: FieldArgs): void {
  // rolesIn is an object, not a scalar or a list: its own rules, after memberOf.
  const fa: FieldArgs = { scalars: new Map(faIn.scalars), adds: new Map(faIn.adds), removes: new Map(faIn.removes) };
  const rolesIn = kind === "user" && (fa.scalars.has("rolesIn") || fa.adds.has("rolesIn") || fa.removes.has("rolesIn") || "rolesIn" in rec);
  if (kind === "user") {
    fa.scalars.delete("rolesIn");
    fa.adds.delete("rolesIn");
    fa.removes.delete("rolesIn");
  }
  applyPlainFields(kind, rec, fa);
  if (rolesIn) applyRolesIn(rec, faIn);
}

function applyPlainFields(kind: Kind, rec: Record<string, unknown>, fa: FieldArgs): void {
  // scalar sets
  for (const [flag, val] of fa.scalars) {
    const field = canonicalField(kind, flag);
    if (!knownFlag(kind, field)) {
      throw new EntityError(`${kind}: unknown flag '--${flag}'`);
    }
    if (isListField(kind, field)) {
      rec[field] = splitList(val); // --roles "a,b" replaces the whole list
    } else {
      rec[field] = val;
    }
  }
  // list add
  for (const [flag, vals] of fa.adds) {
    const field = canonicalField(kind, flag);
    if (!isListField(kind, field)) {
      throw new EntityError(`${kind}: '--add-${flag}' is not a list field`);
    }
    const cur = new Set(asArray(rec[field]));
    for (const v of vals) for (const item of splitList(v)) cur.add(item);
    rec[field] = Array.from(cur);
  }
  // list remove
  for (const [flag, vals] of fa.removes) {
    const field = canonicalField(kind, flag);
    if (!isListField(kind, field)) {
      throw new EntityError(`${kind}: '--remove-${flag}' is not a list field`);
    }
    const toRemove = new Set<string>();
    for (const v of vals) for (const item of splitList(v)) toRemove.add(item);
    rec[field] = asArray(rec[field]).filter((x) => !toRemove.has(x));
  }
}

function asArray(v: unknown): string[] {
  if (!Array.isArray(v)) return [];
  return v.filter((x): x is string => typeof x === "string");
}

// ── validation: re-load the model WITH the candidate entity merged in ───
// We build the in-memory model from disk, replace/add the candidate, run
// validateRefs, AND verify no other entity is left dangling. Returns errors.
function validateWithCandidate(
  configDir: string,
  kind: Kind,
  name: string,
  rec: Record<string, unknown> | null, // null = candidate is being deleted
): string[] {
  const model = loadPeople(configDir);
  applyCandidateToModel(model, kind, name, rec);
  return validateRefs(model, environmentNames(configDir));
}

function applyCandidateToModel(
  model: PeopleModel,
  kind: Kind,
  name: string,
  rec: Record<string, unknown> | null,
): void {
  switch (kind) {
    case "role": {
      if (rec === null) model.roles.delete(name);
      else model.roles.set(name, toRole(rec));
      break;
    }
    case "org": {
      if (rec === null) model.organizations.delete(name);
      else model.organizations.set(name, toOrg(rec));
      break;
    }
    case "group": {
      if (rec === null) model.groups.delete(name);
      else model.groups.set(name, toGroup(rec));
      break;
    }
    case "user": {
      if (rec === null) model.users.delete(name);
      else model.users.set(name, toUser(rec));
      break;
    }
  }
}

// ── reference guard for delete ─────────────────────────────────────────
// Returns the list of OTHER entities that still reference (configDir, kind,
// name) — non-empty means delete must be refused (unless --force).
export function referencesTo(model: PeopleModel, kind: Kind, name: string): string[] {
  const refs: string[] = [];
  switch (kind) {
    case "role":
      for (const g of model.groups.values()) {
        if ((g.roles ?? []).includes(name)) refs.push(`group '${g.name}' (roles)`);
      }
      for (const u of model.users.values()) {
        if ((u.roles ?? []).includes(name)) refs.push(`user '${u.name}' (roles)`);
        const r = model.roles.get(name);
        const short = r?.environment && name.startsWith(`${r.environment}-`) ? name.slice(r.environment.length + 1) : null;
        for (const [t, held] of Object.entries(u.rolesIn ?? {})) if (held.some((h) => roleNameOf(h) === name || (short !== null && roleNameOf(h) === short && model.groups.get(t)?.environment === r!.environment))) refs.push(`user '${u.name}' (rolesIn ${t})`);
      }
      break;
    case "org":
      for (const o of model.organizations.values()) {
        if (o.parentOrg === name) refs.push(`organization '${o.name}' (parentOrg)`);
      }
      for (const g of model.groups.values()) {
        if (g.ownerOrg === name) refs.push(`group '${g.name}' (ownerOrg)`);
      }
      break;
    case "group":
      for (const u of model.users.values()) {
        if ((u.memberOf ?? []).includes(name)) refs.push(`user '${u.name}' (memberOf)`);
      }
      break;
    case "user":
      for (const o of model.organizations.values()) {
        if (o.owner === name) refs.push(`organization '${o.name}' (owner)`);
      }
      break;
  }
  return refs;
}

// ── atomic write ───────────────────────────────────────────────────────
// Exported for reuse by the bootstrap (src/bootstrap.ts) — the one JSON-writing
// path for the Identity domain.
export function atomicWrite(path: string, data: string): void {
  const dir = dirname(path);
  mkdirGuarded(dir, { recursive: true });
  const tmp = join(dir, `.${process.pid}.${Date.now()}.tmp`);
  writeFileGuarded(tmp, data, "utf8");
  renameGuarded(tmp, path);
}

export function serialize(rec: Record<string, unknown>): string {
  return JSON.stringify(rec, null, 2) + "\n";
}

// ── public ops ─────────────────────────────────────────────────────────
export interface OpResult {
  path: string;
  action: "added" | "modified" | "deleted";
}

export function addEntity(
  configDir: string,
  kindRaw: string,
  name: string,
  fa: FieldArgs,
  force: boolean,
): OpResult {
  const kind = normalizeKind(kindRaw);
  if (!name) throw new EntityError(`${kind} add: expected <name>`);
  const path = pathFor(configDir, kind, name);
  if (existsSync(path) && !force) {
    throw new EntityError(`${kind} '${name}' already exists (${path}) — use --force to overwrite`);
  }
  const rec = buildNew(kind, name, fa);
  const errs = validateWithCandidate(configDir, kind, name, rec);
  if (errs.length > 0) throw new EntityError(`validation failed:\n  ${errs.join("\n  ")}`);
  atomicWrite(path, serialize(rec));
  return { path, action: "added" };
}

export function modifyEntity(
  configDir: string,
  kindRaw: string,
  name: string,
  fa: FieldArgs,
): OpResult {
  const kind = normalizeKind(kindRaw);
  if (!name) throw new EntityError(`${kind} modify: expected <name>`);
  const path = pathFor(configDir, kind, name);
  const rec = loadRaw(configDir, kind, name); // throws if absent
  applyFields(kind, rec, fa);
  const errs = validateWithCandidate(configDir, kind, name, rec);
  if (errs.length > 0) throw new EntityError(`validation failed:\n  ${errs.join("\n  ")}`);
  atomicWrite(path, serialize(rec));
  return { path, action: "modified" };
}

export function deleteEntity(
  configDir: string,
  kindRaw: string,
  name: string,
  force: boolean,
): OpResult {
  const kind = normalizeKind(kindRaw);
  if (!name) throw new EntityError(`${kind} delete: expected <name>`);
  const path = pathFor(configDir, kind, name);
  if (!existsSync(path)) throw new EntityError(`${kind} '${name}' not found (${path})`);
  if (!force) {
    const model = loadPeople(configDir);
    const refs = referencesTo(model, kind, name);
    if (refs.length > 0) {
      throw new EntityError(
        `${kind} '${name}' is still referenced by:\n  ${refs.join("\n  ")}\n` +
          `Remove those references first, or pass --force.`,
      );
    }
  }
  unlinkGuarded(path);
  return { path, action: "deleted" };
}
