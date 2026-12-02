// types.ts — the People entity model (mirrors src/foundation/schemas/*-fields.json)
// plus the PrimitiveClient interface (the authentik-controller boundary) and the
// reconcile plan shapes.

// ── People config entities ───────────────────────────────────────────
export interface Role {
  name: string;
  displayName: string;
  description?: string;
  /** A role of one Environment (ADR-057 D3): held only on a membership of
   *  one of its teams (User.rolesIn), never through Group.roles or User.roles,
   *  and never an Authentik role. */
  environment?: string;
}

/** A role held on a team membership: its name, or the name and the part of
 *  the team's work it is held for (ADR-057 D1). */
export type RoleHeld = string | { role: string; for: string };

export interface Organization {
  name: string;
  type?: string;
  displayName: string;
  owner: string;
  parentOrg?: string | null;
}

export interface Group {
  name: string;
  type?: string;
  displayName: string;
  ownerOrg: string;
  environment?: string; // one of this Environment's own groups (ADR-054 D14)
  roles?: string[];
}

export type UserState = "planned" | "active" | "suspended" | "terminated";

export interface User {
  name: string;
  displayName: string;
  primaryEmail: string;
  state?: UserState;
  memberOf?: string[];
  roles?: string[];
  /** For a team the user is in, the Environment roles they hold there (ADR-057 D4). */
  rolesIn?: Record<string, RoleHeld[]>;
}

// The loaded + indexed people domain.
export interface PeopleModel {
  roles: Map<string, Role>;
  organizations: Map<string, Organization>;
  groups: Map<string, Group>;
  users: Map<string, User>;
}

// ── authentik-controller primitive views ──────────────────────────────
// Shape returned by `authentik-controller list-users`.
export interface AkUser {
  name: string;
  uuid?: string; // Authentik's: the user's key in the CMDB (ADR-040 D5)
  active: boolean;
  email: string;
  displayName: string;
  groups: string[]; // non-role group memberships
  roles: string[]; // role-marked group memberships
}

// Shape returned by list-groups / list-roles.
export interface AkNamed {
  name: string;
  uuid?: string; // the group's pk
  displayName: string;
}

// What `authentik-controller discover` returns (ADR-040 D15).
export interface AkDiscovery {
  flows: Record<string, unknown>[];
  providers: Record<string, unknown>[];
  applications: Record<string, unknown>[];
  outposts: Record<string, unknown>[];
}

// ── PrimitiveClient — one method per authentik-controller verb ─────────
// The reconcile engine depends ONLY on this interface; tests inject an
// in-memory fake, production uses CliPrimitiveClient (spawnSync).
export interface PrimitiveClient {
  listUsers(): AkUser[];
  listGroups(): AkNamed[];
  listRoles(): AkNamed[];
  discover(): AkDiscovery;
  ensureUser(name: string, email: string, display: string, inactive: boolean): void;
  disableUser(name: string): void;
  deleteUser(name: string): void;
  ensureGroup(name: string, display: string): void;
  ensureRole(name: string, display: string): void;
  deleteGroup(name: string): void;
  deleteRole(name: string): void;
  addMember(user: string, group: string): void;
  removeMember(user: string, group: string): void;
  assignRole(user: string, role: string): void;
  unassignRole(user: string, role: string): void;
  // A one-time link where the user sets a password of their own, valid for
  // validFor (3d, 12h, …; the controller's default when omitted); null when
  // Authentik has no recovery flow (then setPassword is the way).
  recoveryLink(user: string, validFor?: string): RecoveryLink | null;
  setPassword(user: string, password: string): void;
}

// The link and when it stops working (ISO 8601, UTC).
export interface RecoveryLink {
  link: string;
  expires: string;
}

// ── Reconcile plan ────────────────────────────────────────────────────
export type ActionKind =
  | "ensure-role"
  | "ensure-group"
  | "ensure-user"
  | "disable-user"
  | "delete-user"
  | "add-member"
  | "remove-member"
  | "assign-role"
  | "unassign-role";

export interface Action {
  kind: ActionKind;
  // Human-readable target description for the plan summary.
  target: string;
  // The user this action takes access FROM (delete-user, disable-user,
  // remove-member): their sessions in apps that keep their own are ended after
  // the plan is applied (ADR-032 P4, sessions.ts).
  losesAccess?: string;
  // Primitive invocation, applied via the client.
  apply(client: PrimitiveClient): void;
}

export interface Plan {
  actions: Action[];
  warnings: string[]; // attribute drift etc. — never auto-fixed
}
