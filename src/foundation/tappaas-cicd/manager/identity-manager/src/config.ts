// config.ts — load + validate the Identity domain from config/identities/.
//
// "config/" means the TARGET system (~tappaas/config/identities), per the ADR-007
// "Convention: config/ means the target system" note. Default path resolves
// from TAPPAAS_CONFIG (or /home/tappaas/config); tests pass an explicit dir
// (the fixture tree under test/fixtures/identities/).

import { existsSync, readFileSync, readdirSync } from "fs";
import { dirname, join } from "path";
import {
  asString,
  asStringArray,
  defaultConfigDir as configRoot,
  identityDir,
} from "../../../lib/ts/src/config-io";
import { Group, Organization, PeopleModel, Role, RoleHeld, User } from "./types";

// The Identity domain lives in the "identities" SUBDIR of the shared config
// root (config-io.defaultConfigDir resolves TAPPAAS_CONFIG / CONFIG_DIR /
// target). It was "people" until #628; migration 0005 renames it. Until then —
// or on a config restored from a backup taken before 0005 ran — read the old
// directory rather than an empty domain, and say so.
export function defaultConfigDir(): string {
  const dir = identityDir(configRoot());
  if (dir.endsWith("/people")) {
    process.stderr.write(`identity-manager: reading ${dir} — migration 0005 renames it to identities/\n`);
  }
  return dir;
}

function readJsonFiles(dir: string): unknown[] {
  if (!existsSync(dir)) return [];
  const out: unknown[] = [];
  for (const f of readdirSync(dir)) {
    if (!f.endsWith(".json")) continue;
    const txt = readFileSync(join(dir, f), "utf8");
    try {
      out.push(JSON.parse(txt));
    } catch (e) {
      // Name the offending file — one malformed entity must fail loudly and
      // precisely, not crash every command with a raw stack trace.
      throw new Error(
        `malformed JSON in ${join(dir, f)}: ${e instanceof Error ? e.message : String(e)}`,
      );
    }
  }
  return out;
}

// ── per-kind decoders: raw JSON object → typed entity ──────────────────
// The ONE place the entity-shape defaults live ("company", "team", state
// fallback "active"). Used by loadPeople below AND by entity.ts's
// validate-with-candidate path, so both decode identically.

export function toRole(o: Record<string, unknown>): Role {
  return {
    name: asString(o.name),
    displayName: asString(o.displayName),
    description: typeof o.description === "string" ? o.description : "",
    ...(typeof o.environment === "string" && o.environment ? { environment: o.environment } : {}),
  };
}

/** A user's rolesIn as read: each entry a list of role names or {role, for}. */
export function asRolesIn(v: unknown): Record<string, RoleHeld[]> | undefined {
  if (!v || typeof v !== "object" || Array.isArray(v)) return undefined;
  const out: Record<string, RoleHeld[]> = {};
  for (const [g, xs] of Object.entries(v as Record<string, unknown>)) {
    out[g] = (Array.isArray(xs) ? xs : []).flatMap((x): RoleHeld[] => {
      if (typeof x === "string") return [x];
      if (x && typeof x === "object" && typeof (x as { role?: unknown }).role === "string") {
        const r = x as { role: string; for?: unknown };
        return [typeof r.for === "string" && r.for ? { role: r.role, for: r.for } : r.role];
      }
      return [];
    });
  }
  return out;
}

/** The role's name of a role held. */
export const roleNameOf = (h: RoleHeld): string => (typeof h === "string" ? h : h.role);

/** The record of a role held in a team of `env`: `<env>-<name>` for the
 *  Environment's name (developer), or the name itself (an older entry that
 *  carries the prefix, or a site role, which validation then refuses). */
export function envRoleOf(m: PeopleModel, env: string, name: string): Role | undefined {
  return (!name.startsWith(`${env}-`) ? m.roles.get(`${env}-${name}`) : undefined) ?? m.roles.get(name);
}

export function toOrg(o: Record<string, unknown>): Organization {
  return {
    name: asString(o.name),
    type: typeof o.type === "string" ? o.type : "company",
    displayName: asString(o.displayName),
    owner: asString(o.owner),
    parentOrg: typeof o.parentOrg === "string" ? o.parentOrg : null,
  };
}

export function toGroup(o: Record<string, unknown>): Group {
  return {
    name: asString(o.name),
    type: typeof o.type === "string" ? o.type : "team",
    displayName: asString(o.displayName),
    ownerOrg: asString(o.ownerOrg),
    ...(typeof o.environment === "string" && o.environment ? { environment: o.environment } : {}),
    roles: asStringArray(o.roles),
  };
}

export function toUser(o: Record<string, unknown>): User {
  const state = asString(o.state);
  return {
    name: asString(o.name),
    displayName: asString(o.displayName),
    primaryEmail: asString(o.primaryEmail),
    state: (state === "planned" || state === "suspended" || state === "terminated"
      ? state
      : "active") as User["state"],
    memberOf: asStringArray(o.memberOf),
    roles: asStringArray(o.roles),
    ...(asRolesIn(o.rolesIn) ? { rolesIn: asRolesIn(o.rolesIn) } : {}),
  };
}

export function loadPeople(peopleDir: string): PeopleModel {
  const model: PeopleModel = {
    roles: new Map(),
    organizations: new Map(),
    groups: new Map(),
    users: new Map(),
  };

  for (const raw of readJsonFiles(join(peopleDir, "roles"))) {
    const r = toRole(raw as Record<string, unknown>);
    model.roles.set(r.name, r);
  }

  for (const raw of readJsonFiles(join(peopleDir, "organizations"))) {
    const org = toOrg(raw as Record<string, unknown>);
    model.organizations.set(org.name, org);
  }

  for (const raw of readJsonFiles(join(peopleDir, "groups"))) {
    const g = toGroup(raw as Record<string, unknown>);
    model.groups.set(g.name, g);
  }

  for (const raw of readJsonFiles(join(peopleDir, "users"))) {
    const u = toUser(raw as Record<string, unknown>);
    model.users.set(u.name, u);
  }

  return model;
}

// Reference-integrity validation (mirrors validate-people.sh, but in-process so
// `sync` can refuse to run against a broken tree). Returns a list of errors;
// empty = valid.
// The site's Environments (config/environments/<name>.json, beside the identity
// tree), or null where there is no such folder (a fixture tree): then a group's
// environment is not checked.
export function environmentNames(peopleDir: string): Set<string> | null {
  const dir = join(dirname(peopleDir), "environments");
  if (!existsSync(dir)) return null;
  return new Set(readdirSync(dir).filter((f) => f.endsWith(".json")).map((f) => f.slice(0, -5)));
}

export function validateRefs(m: PeopleModel, environments: Set<string> | null = null): string[] {
  const errs: string[] = [];

  for (const org of m.organizations.values()) {
    if (org.owner && !m.users.has(org.owner)) {
      errs.push(`organization '${org.name}': owner references unknown user '${org.owner}'`);
    }
    if (org.parentOrg && !m.organizations.has(org.parentOrg)) {
      errs.push(
        `organization '${org.name}': parentOrg references unknown organization '${org.parentOrg}'`,
      );
    }
  }

  for (const g of m.groups.values()) {
    if (g.ownerOrg && !m.organizations.has(g.ownerOrg)) {
      errs.push(`group '${g.name}': ownerOrg references unknown organization '${g.ownerOrg}'`);
    }
    if (g.environment && environments && !environments.has(g.environment)) {
      errs.push(`group '${g.name}': environment references unknown environment '${g.environment}'`);
    }
    for (const role of g.roles ?? []) {
      if (!m.roles.has(role)) {
        errs.push(`group '${g.name}': roles[] references unknown role '${role}'`);
      } else if (m.roles.get(role)!.environment) {
        errs.push(`group '${g.name}': roles[] names '${role}', a role of the environment ${m.roles.get(role)!.environment}: it is held on a team membership (rolesIn), never by a group`);
      }
    }
  }

  for (const r of m.roles.values()) {
    if (r.environment && environments && !environments.has(r.environment)) {
      errs.push(`role '${r.name}': environment references unknown environment '${r.environment}'`);
    }
    if (r.environment && !r.name.startsWith(`${r.environment}-`)) {
      errs.push(`role '${r.name}': a role of the environment ${r.environment} is named ${r.environment}-<role>`);
    }
  }

  for (const u of m.users.values()) {
    for (const grp of u.memberOf ?? []) {
      if (!m.groups.has(grp)) {
        errs.push(`user '${u.name}': memberOf references unknown group '${grp}'`);
      }
    }
    for (const role of u.roles ?? []) {
      if (!m.roles.has(role)) {
        errs.push(`user '${u.name}': roles[] references unknown role '${role}'`);
      } else if (m.roles.get(role)!.environment) {
        errs.push(`user '${u.name}': roles[] names '${role}', a role of the environment ${m.roles.get(role)!.environment}: give it on a team membership (rolesIn)`);
      }
    }
    // ADR-057 D4: a role is held on a membership of a team of an Environment,
    // and is a role of that same Environment.
    for (const [grp, held] of Object.entries(u.rolesIn ?? {})) {
      const g = m.groups.get(grp);
      if (!(u.memberOf ?? []).includes(grp)) {
        errs.push(`user '${u.name}': rolesIn names '${grp}', a group they are not in`);
        continue;
      }
      if (!g) continue; // memberOf's own check names it
      if ((g.type ?? "team") !== "team" || !g.environment) {
        errs.push(`user '${u.name}': rolesIn names '${grp}', which is not a team of an environment`);
        continue;
      }
      const seen = new Set<string>();
      for (const h of held) {
        const rn = roleNameOf(h);
        const key = `${rn}|${typeof h === "string" ? "" : h.for}`;
        if (seen.has(key)) errs.push(`user '${u.name}': rolesIn '${grp}' names '${rn}' twice`);
        seen.add(key);
        // A role held in a team is named as its Environment names it (developer);
        // its record is <environment>-<role>. A name with the prefix is taken too.
        const r = envRoleOf(m, g.environment, rn);
        if (!r) errs.push(`user '${u.name}': rolesIn '${grp}' references unknown role '${rn}'`);
        else if (r.environment !== g.environment) {
          errs.push(`user '${u.name}': rolesIn '${grp}' names '${rn}', which is ${r.environment ? `a role of the environment ${r.environment}` : "a role of the site"}, not of ${g.environment}`);
        }
      }
    }
  }

  return errs;
}
