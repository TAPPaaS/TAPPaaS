// reconcile.ts — the people → Authentik reconcile engine.
//
// Implements ADR-007 P1 "Sync semantics" — THREE concerns, each with its own
// rule:
//
//   (1) Entity existence: ADDITIVE. Managed roles/groups/users that are missing
//       in Authentik are created (ensure-*). Existing entities are never
//       deleted implicitly. Attribute drift (displayName / email) on an existing
//       entity is a WARNING, never an overwrite.
//
//   (2) Access reconciliation (managed ACTIVE users): membership + role
//       assignments are AUTHORITATIVE and reconciled bidirectionally — links in
//       the JSON but missing in Authentik are ADDED; managed links in Authentik
//       but no longer in the JSON are REMOVED. Scope guard: removal only touches
//       entities in the MANAGED SET (names present in config/identities). A user's
//       membership in a FOREIGN group/role is never removed.
//
//   (3) State lifecycle:
//       planned    → no Authentik presence (not created)
//       active     → present + access reconciled per (2)
//       suspended  → account retained but disabled, and stripped of ALL roles +
//                    role-conferring MANAGED group memberships (no access)
//       terminated → deleted (the single governed deletion)
//
// Foreign entities (not in config/identities) are first-class: never created,
// removed, modified, or flagged as drift.
//
// The engine depends only on PrimitiveClient (injected) — pure planning + apply.

import {
  AkNamed,
  AkUser,
  Action,
  Group,
  PeopleModel,
  Plan,
  PrimitiveClient,
  User,
} from "./types";

// Roles that reach a user: direct (User.roles) ∪ inherited (roles of each
// group in User.memberOf). Scoped to MANAGED roles/groups only.
export function desiredRolesForUser(m: PeopleModel, u: User): Set<string> {
  const roles = new Set<string>();
  for (const r of u.roles ?? []) {
    if (m.roles.has(r) && !m.roles.get(r)!.environment) roles.add(r);
  }
  for (const gname of u.memberOf ?? []) {
    const g: Group | undefined = m.groups.get(gname);
    if (!g) continue; // foreign / dangling group — skip (validateRefs guards real config)
    for (const r of g.roles ?? []) {
      if (m.roles.has(r) && !m.roles.get(r)!.environment) roles.add(r);
    }
  }
  return roles;
}

// Managed groups a user should belong to (the JSON memberOf, scoped to managed).
function desiredGroupsForUser(m: PeopleModel, u: User): Set<string> {
  const groups = new Set<string>();
  for (const gname of u.memberOf ?? []) {
    if (m.groups.has(gname)) groups.add(gname);
  }
  return groups;
}

// Snapshot of the relevant Authentik state, fetched once via the list-* verbs.
export interface AkSnapshot {
  users: AkUser[];
  groupNames: string[]; // from list-groups (excludes role-marked groups)
  roleNames: string[]; // from list-roles
  groups?: AkNamed[]; // the same, whole: their uuids (the CMDB report)
  roles?: AkNamed[];
}

export function computePlan(m: PeopleModel, snap: AkSnapshot): Plan {
  const actions: Action[] = [];
  const warnings: string[] = [];
  const current = snap.users;

  const byName = new Map<string, AkUser>();
  for (const u of current) byName.set(u.name, u);

  // The managed set: every name present in config/identities.
  const managedGroups = new Set(m.groups.keys());
  const managedRoles = new Set([...m.roles.values()].filter((r) => !r.environment).map((r) => r.name));

  // ── (1) Entity existence: roles + groups (additive) ────────────────
  // Roles and groups have no "state"; ensure they exist. ensure-* is
  // create-if-missing, so we only emit an action when truly absent (idempotent).
  const akRoleNames = new Set(snap.roleNames);
  for (const r of m.roles.values()) {
    // An Environment's role is held on a team membership (ADR-057): it is no
    // Authentik role.
    if (r.environment) continue;
    if (!akRoleNames.has(r.name)) {
      actions.push({
        kind: "ensure-role",
        target: `role ${r.name}`,
        apply: (c) => c.ensureRole(r.name, r.displayName),
      });
    }
  }
  const akGroupNames = new Set(snap.groupNames);
  for (const g of m.groups.values()) {
    if (!akGroupNames.has(g.name)) {
      actions.push({
        kind: "ensure-group",
        target: `group ${g.name}`,
        apply: (c) => c.ensureGroup(g.name, g.displayName),
      });
    }
  }

  // ── Users: existence + state + access ───────────────────────────────
  for (const u of m.users.values()) {
    const ak = byName.get(u.name) ?? null;
    const state = u.state ?? "active";

    if (state === "planned") {
      // No Authentik presence. (We do NOT create; if one already exists from a
      // prior state it is foreign-to-this-state — leave untouched, no delete.)
      continue;
    }

    if (state === "terminated") {
      if (ak) {
        actions.push({
          kind: "delete-user",
          losesAccess: u.name,
          target: `user ${u.name} (terminated)`,
          apply: (c) => c.deleteUser(u.name),
        });
      }
      continue;
    }

    // active | suspended both want the account to EXIST.
    if (!ak) {
      const inactive = state === "suspended";
      actions.push({
        kind: "ensure-user",
        target: `user ${u.name}${inactive ? " (suspended/inactive)" : ""}`,
        apply: (c) => c.ensureUser(u.name, u.primaryEmail, u.displayName, inactive),
      });
    } else {
      // Exists — check attribute drift (warn, never overwrite).
      if (ak.email && u.primaryEmail && ak.email !== u.primaryEmail) {
        warnings.push(
          `user '${u.name}': email drift (config '${u.primaryEmail}' vs Authentik '${ak.email}') — not overwritten`,
        );
      }
      if (ak.displayName && u.displayName && ak.displayName !== u.displayName) {
        warnings.push(
          `user '${u.name}': displayName drift (config '${u.displayName}' vs Authentik '${ak.displayName}') — not overwritten`,
        );
      }
    }

    if (state === "suspended") {
      // Disable + strip ALL roles and role-conferring MANAGED group memberships.
      // "stripped of all roles" — remove every managed role currently assigned,
      // and every managed group membership (groups carry roles). Foreign links
      // are left alone (scope guard).
      if (!ak || ak.active) {
        actions.push({
          kind: "disable-user",
          losesAccess: u.name,
          target: `user ${u.name} (suspend)`,
          apply: (c) => c.disableUser(u.name),
        });
      }
      const curGroups = ak ? ak.groups : [];
      const curRoles = ak ? ak.roles : [];
      for (const g of curGroups) {
        if (managedGroups.has(g)) {
          actions.push({
            kind: "remove-member",
          losesAccess: u.name,
            target: `${u.name} ∉ ${g} (suspend-strip)`,
            apply: (c) => c.removeMember(u.name, g),
          });
        }
      }
      for (const r of curRoles) {
        if (managedRoles.has(r)) {
          actions.push({
            kind: "unassign-role",
            target: `${u.name} ⊘ ${r} (suspend-strip)`,
            apply: (c) => c.unassignRole(u.name, r),
          });
        }
      }
      continue;
    }

    // ── (2) active: reconcile access bidirectionally (managed scope) ──
    const desiredGroups = desiredGroupsForUser(m, u);
    const desiredRoles = desiredRolesForUser(m, u);
    const curGroups = ak ? ak.groups : [];
    const curRoles = ak ? ak.roles : [];

    // Add missing memberships.
    for (const g of desiredGroups) {
      if (!curGroups.includes(g)) {
        actions.push({
          kind: "add-member",
          target: `${u.name} ∈ ${g}`,
          apply: (c) => c.addMember(u.name, g),
        });
      }
    }
    // Remove managed memberships no longer desired. Scope guard: only managed.
    for (const g of curGroups) {
      if (managedGroups.has(g) && !desiredGroups.has(g)) {
        actions.push({
          kind: "remove-member",
          losesAccess: u.name,
          target: `${u.name} ∉ ${g}`,
          apply: (c) => c.removeMember(u.name, g),
        });
      }
      // foreign group membership → never removed (no action)
    }

    // Add missing role assignments.
    for (const r of desiredRoles) {
      if (!curRoles.includes(r)) {
        actions.push({
          kind: "assign-role",
          target: `${u.name} → ${r}`,
          apply: (c) => c.assignRole(u.name, r),
        });
      }
    }
    // Remove managed role assignments no longer desired. Scope guard.
    for (const r of curRoles) {
      if (managedRoles.has(r) && !desiredRoles.has(r)) {
        actions.push({
          kind: "unassign-role",
          target: `${u.name} ⊘ ${r}`,
          apply: (c) => c.unassignRole(u.name, r),
        });
      }
      // foreign role → never removed
    }
  }

  return { actions, warnings };
}

// ── deletion push (issue #482) ────────────────────────────────────────
// computePlan is driven by what config CONTAINS, so an entity whose JSON file
// was just removed is simply absent from the managed set — reconcile treats it
// as foreign and leaves it in Authentik forever. Deleting therefore needs its
// own explicit push, which is what this is.
//
// Groups Authentik ships itself are NEVER deleted from Authentik: `authentik
// Admins` is the superuser group TAPPaaS adopts (issue #476) and holds akadmin,
// so removing it would strip the last route into the admin UI. Dropping such a
// group from config/identities is allowed — it just stops being TAPPaaS-managed.
export const AUTHENTIK_OWNED_GROUPS = new Set(["authentik Admins", "authentik Read-only"]);

export interface DeletionPush {
  pushed: boolean;
  reason: string; // why it was skipped (empty when pushed)
}

export function pushEntityDeletion(
  client: PrimitiveClient,
  kind: string,
  name: string,
): DeletionPush {
  switch (kind) {
    case "user":
      client.deleteUser(name);
      return { pushed: true, reason: "" };
    case "group":
      if (AUTHENTIK_OWNED_GROUPS.has(name)) {
        return { pushed: false, reason: `'${name}' is one of Authentik's own groups — removed from config/identities only` };
      }
      client.deleteGroup(name);
      return { pushed: true, reason: "" };
    case "role":
      client.deleteRole(name);
      return { pushed: true, reason: "" };
    default:
      // An Organization is a TAPPaaS-only grouping — it has no Authentik object
      // (computePlan never creates one), so there is nothing there to delete.
      return { pushed: false, reason: `an organization has no Authentik object` };
  }
}

// Fetch the Authentik snapshot the planner needs, via the list-* primitives.
export function snapshot(client: PrimitiveClient): AkSnapshot {
  const groups = client.listGroups();
  const roles = client.listRoles();
  return {
    users: client.listUsers(),
    groupNames: groups.map((g) => g.name),
    roleNames: roles.map((r) => r.name),
    groups,
    roles,
  };
}

export interface ApplyOutcome {
  applied: number;
  total: number;
  failures: { target: string; message: string }[];
}

// Apply a plan via the client, continuing past a failing action so one bad
// mutation cannot silently strand the rest of the plan — the caller reports
// "applied N of M" and fails on any failure.
export function applyPlan(client: PrimitiveClient, plan: Plan): ApplyOutcome {
  const failures: { target: string; message: string }[] = [];
  let applied = 0;
  for (const a of plan.actions) {
    try {
      a.apply(client);
      applied++;
    } catch (e) {
      failures.push({
        target: `${a.kind}: ${a.target}`,
        message: e instanceof Error ? e.message : String(e),
      });
    }
  }
  return { applied, total: plan.actions.length, failures };
}
