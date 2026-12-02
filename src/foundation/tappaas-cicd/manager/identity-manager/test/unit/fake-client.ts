// fake-client.ts — in-memory PrimitiveClient for offline reconcile unit tests.
//
// Mirrors the authentik-controller's model: groups and roles are disjoint sets
// (roles are role-marked groups inside Authentik; from here they are separate).
// Records mutations so tests can assert exactly what the engine did, and so a
// second sync against the resulting state proves idempotency.

import { AkNamed, AkUser, PrimitiveClient, AkDiscovery, RecoveryLink } from "../../src/types";

export class FakeClient implements PrimitiveClient {
  groups = new Set<string>();
  roles = new Set<string>();
  users = new Map<string, AkUser>();
  log: string[] = [];
  recoveryFlow = true; // false: Authentik has no recovery flow, links are null
  // Method names that throw when called — for failure-path tests (applyPlan
  // must continue past a failing action and report it).
  failOn = new Set<string>();

  // Seed a foreign or pre-existing entity (NOT via the recorded mutators).
  seedGroup(name: string): void {
    this.groups.add(name);
  }
  seedRole(name: string): void {
    this.roles.add(name);
  }
  seedUser(u: AkUser): void {
    this.users.set(u.name, { ...u, groups: [...u.groups], roles: [...u.roles] });
  }

  recoveryLink(user: string, validFor?: string): RecoveryLink | null {
    this.log.push(`recoveryLink ${user}${validFor === undefined ? "" : ` ${validFor}`}`);
    if (!this.users.has(user)) throw new Error(`user ${user} not found`);
    return this.recoveryFlow ? { link: `https://sso.example/recovery/?flow_token=tok-${user}`, expires: "2026-12-05T09:00:00Z" } : null;
  }
  setPassword(user: string, password: string): void {
    this.log.push(`setPassword ${user} ${"*".repeat(password.length)}`);
    if (!this.users.has(user)) throw new Error(`user ${user} not found`);
  }

  listUsers(): AkUser[] {
    return Array.from(this.users.values()).map((u) => ({
      uuid: `uuid-user-${u.name}`,
      ...u,
      groups: [...u.groups],
      roles: [...u.roles],
    }));
  }
  listGroups(): AkNamed[] {
    return Array.from(this.groups).map((n) => ({ name: n, uuid: `uuid-group-${n}`, displayName: n }));
  }
  listRoles(): AkNamed[] {
    return Array.from(this.roles).map((n) => ({ name: n, uuid: `uuid-role-${n}`, displayName: n }));
  }
  discovery: AkDiscovery = { flows: [], providers: [], applications: [], outposts: [] };
  discover(): AkDiscovery {
    return this.discovery;
  }
  ensureUser(name: string, email: string, display: string, inactive: boolean): void {
    this.log.push(`ensure-user ${name} ${inactive ? "inactive" : "active"}`);
    const existing = this.users.get(name);
    if (existing) {
      existing.active = !inactive ? existing.active : false;
      return;
    }
    this.users.set(name, {
      name,
      active: !inactive,
      email,
      displayName: display,
      groups: [],
      roles: [],
    });
  }
  disableUser(name: string): void {
    this.log.push(`disable-user ${name}`);
    const u = this.users.get(name);
    if (u) u.active = false;
  }
  deleteUser(name: string): void {
    this.log.push(`delete-user ${name}`);
    this.users.delete(name);
  }
  ensureGroup(name: string, _display: string): void {
    if (this.failOn.has("ensureGroup")) throw new Error("simulated ensureGroup failure");
    this.log.push(`ensure-group ${name}`);
    this.groups.add(name);
  }
  ensureRole(name: string, _display: string): void {
    this.log.push(`ensure-role ${name}`);
    this.roles.add(name);
  }
  deleteGroup(name: string): void {
    this.log.push(`delete-group ${name}`);
    this.groups.delete(name);
    for (const u of this.users.values()) u.groups = u.groups.filter((g) => g !== name);
  }
  deleteRole(name: string): void {
    this.log.push(`delete-role ${name}`);
    this.roles.delete(name);
    for (const u of this.users.values()) u.roles = u.roles.filter((r) => r !== name);
  }
  addMember(user: string, group: string): void {
    this.log.push(`add-member ${user} ${group}`);
    const u = this.users.get(user);
    if (u && !u.groups.includes(group)) u.groups.push(group);
  }
  removeMember(user: string, group: string): void {
    this.log.push(`remove-member ${user} ${group}`);
    const u = this.users.get(user);
    if (u) u.groups = u.groups.filter((g) => g !== group);
  }
  assignRole(user: string, role: string): void {
    this.log.push(`assign-role ${user} ${role}`);
    const u = this.users.get(user);
    if (u && !u.roles.includes(role)) u.roles.push(role);
  }
  unassignRole(user: string, role: string): void {
    this.log.push(`unassign-role ${user} ${role}`);
    const u = this.users.get(user);
    if (u) u.roles = u.roles.filter((r) => r !== role);
  }
}
