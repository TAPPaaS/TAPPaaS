// types.ts — the Environment entity model (mirrors
// src/foundation/schemas/environment-fields.json) plus the NetworkClient /
// ModuleClient interfaces (the reconcile-cascade boundary) and the reconcile
// plan shapes.
//
// An Environment is a per-tenant deployment context (ADR-007c): it owns the
// public domain(s), DNS mode, data-residency, backup retention and legal
// processor for a set of services. ownerOrg references a People Organization by
// name. The environment names no zone (#865): its zone is the Service (for mgmt,
// Management) zone in zones.json whose `environment` names it.

// ── Environment config entity ────────────────────────────────────────
export type DnsMode = "per-service" | "wildcard" | "local";
export type AliasMode = "redirect" | "mirror";
export type DataResidency = "eu-only" | "global";

export interface Domains {
  primary: string;
  aliases?: string[];
  aliasMode?: AliasMode;
  dnsMode?: DnsMode;
}

export interface BackupPolicy {
  retention?: string;
  residency?: DataResidency;
  schedule?: string | null;
}

export interface LegalMeta {
  processor?: string | null;
}

export type EnvironmentSize = "small" | "medium" | "large";

export interface Environment {
  name: string;
  displayName: string;
  ownerOrg: string;
  domains?: Domains;
  dataResidency?: DataResidency;
  // ADR-044: how big the environment is; absent: the site's size.
  size?: EnvironmentSize;
  backup?: BackupPolicy | null;
  legal?: LegalMeta | null;
  // ADR-046 D3: the performance level and resolution its modules inherit; a
  // key absent: the site's.
  performance?: PerformancePolicy;
}

export interface PerformancePolicy {
  level?: "off" | "basic" | "service";
  resolution?: "normal" | "fine";
}

// The loaded + indexed environment domain (keyed by environment name).
export interface EnvironmentModel {
  environments: Map<string, Environment>;
}

// ── External references the validator checks against ──────────────────
// A read view of zones.json (zone key → its type and environment) and of the
// People organizations on disk — both injected so the validator/reconcile
// engines stay pure and testable.
export interface ZoneLink {
  type?: string;
  // The single environment it names (a Service/Management zone's own) ...
  environment?: string;
  // ... and every environment it names (a client or IoT zone may serve several).
  environments: string[];
  // A Service zone naming a list: a shared service zone, the own zone of none (#876).
  shared?: boolean;
}

export interface RefSources {
  // The set of zone keys present in zones.json (empty set ⇒ zones.json absent).
  zoneNames: Set<string>;
  // Each zone's type and the environment it names (#865).
  zones: Map<string, ZoneLink>;
  // Whether zones.json was available at all (distinguishes "no zones" from
  // "couldn't read zones.json" → warning vs error, mirroring the bash script).
  zonesAvailable: boolean;
  // The set of known People organization names (config/identities/organizations/*).
  orgNames: Set<string>;
}

// ── Client boundary errors ────────────────────────────────────────────
// Raised when a manager binary cannot be SPAWNED at all (missing on PATH) — an
// environment fault, not a fault of the target being reconciled. It lives here
// rather than in clients.ts so the pure reconcile engine can tell it apart from
// a target that ran and failed, without depending on the CLI implementation.
// clients.ts re-exports it for existing importers.
export class NetworkUnreachable extends Error {}

// ── NetworkClient — the network-manager boundary (shallow reconcile) ──
// `environment reconcile` triggers a network convergence by shelling out to
// network-manager. The engine depends only on this interface; tests inject a
// fake, production uses CliNetworkClient (spawnSync).
export interface NetworkClient {
  // Whether a zone with this key exists in zones.json (network-manager exists).
  zoneExists(zone: string): boolean;
  // The `type` of an existing zone (Service / Client / IoT / ...), or undefined
  // when the zone does not exist. ADR-014 D1 needs it to tell "the zone is
  // missing, materialize it" from "the environment points at a client/IoT zone,
  // which is a configuration mistake".
  zoneType(zone: string): string | undefined;
  // The Service/Management zones naming this environment (#865): its own zone,
  // one on a well-formed site.
  environmentZones(env: string): string[];
  // Author a Service zone that is environment `env`'s zone (ADR-014 D1).
  // environment-manager NEVER writes zones.json itself — this shells out to
  // `network-manager add <Z> --archetype service --environment <env>`, keeping
  // network-manager the sole writer (the ownership boundary ADR-014 restates).
  createServiceZone(zone: string, env: string): void;
  // Link an existing zone to an environment, or clear its link
  // (`network-manager bind`).
  bindZone(zone: string, env: string): void;
  // Clear the zone's link, or with `env` only that environment.
  unbindZone(zone: string, env?: string): void;
  // Converge the network planes. apply=false ⇒ dry-run/preview (the default).
  //
  // SYSTEM-WIDE (#461): network-manager reconcile takes no zone or environment
  // filter — it converges every zone on every plane, and none of the four plane
  // bins (zone-manager, proxmox-controller, switch-manager, ap-manager)
  // accepts a zone selector either. Callers must NOT present this as scoped to
  // one environment, and must not repeat it per environment: N environments
  // means N identical whole-system passes. See --skip-network.
  reconcileNetwork(apply: boolean): void;
}

// ── DnsTlsClient — the wildcard certificate + cert-refid runtime-state boundary ─
// ADR-007c v1.4: for a `dnsMode: wildcard` environment the cert refid is
// reconciler-populated runtime state, NOT authored config (#537):
// `config/cert-refids.json[<env>]` — the OPNsense Trust refid of the issued
// `*.<primary>` cert, read back by the proxy install to bind Caddy's
// CustomCertificate.
//
// DNS is not the environment's: inside DNS is one Unbound record per published
// name, written by network:proxy, and everything else resolves publicly. The
// only DNS this boundary touches is a `*` record left from before, which it
// replaces with per-name records. Tests inject a fake.
export interface WildcardDnsState {
  // How many `*` rows Unbound holds for this domain. Any is a leftover: it
  // answers every name below the domain with Caddy and hides the domain's MX,
  // TXT and SOA records from inside clients.
  rowCount: number;
}

// An Environment's own groups (ADR-054 D14): <env>-admins and <env>-users, each
// naming the Environment in its record. identity-manager writes them; this is
// the seam environment-manager reaches it through. Each call returns the lines
// to show, and never throws for a group it could not make or remove: the
// Environment itself stands either way.
export interface IdentityClient {
  ensureEnvironmentGroups(env: string, displayName: string, ownerOrg: string): string[];
  removeEnvironmentGroups(env: string, dry: boolean): string[];
}

export interface DnsTlsClient {
  // ── DNS: a leftover `*` record ──
  wildcardDnsState(domain: string): WildcardDnsState;
  // Replace the `*` record(s) of <domain> with one record per name the reverse
  // proxy serves below it, in one Unbound reload (unbound-manager
  // retire-wildcard). Idempotent.
  retireWildcard(domain: string): void;

  // ── TLS (cert refid runtime state) ──
  // The OPNsense Trust refid of a VALID already-issued `*.<domain>` cert, or
  // undefined when no cert is issued yet OR the issued cert is expired / within
  // the renewal window (#548) — so reconcile plans a renewal for an expired
  // cert, not only an absent one. Queried non-interactively via `acme-manager
  // status` (no DNS-API credentials needed); expiry is read from the cert's
  // notAfter, never inferred from statusCode.
  issuedCertRefid(domain: string): string | undefined;
  // The refid currently recorded in cert-refids.json for this environment, or
  // undefined when the file/key is absent.
  recordedCertRefid(envName: string): string | undefined;
  // Persist a refid into cert-refids.json[<envName>] (merge; create if absent).
  writeCertRefid(envName: string, refid: string): void;
  // Whether ACME DNS-API credentials are on disk (~/.acme-dns-credentials.txt),
  // which is what lets acme-setup.sh run non-interactively.
  acmeCredsAvailable(domain: string): boolean;
  // Issue the wildcard cert for this environment via acme-setup.sh (needs creds),
  // returning the resulting Trust refid. Throws on failure.
  issueWildcardCert(envName: string, domain: string): string;
  // dnsMode local (ADR-043 D4): the domain's site CA issues the wildcard, and
  // ca-manager imports it into the firewall and records its refid. Idempotent:
  // a current wildcard is left as it is. Returns the refid.
  issueLocalWildcard(envName: string, domain: string): string;

  // ── Teardown (#790): what add/reconcile/acme-setup created for an env ──
  // Delete every `*` override for <domain>; returns how many there were. With
  // dryRun, only counts.
  removeWildcard(domain: string, dryRun: boolean): number;
  // Drop <envName> from cert-refids.json; true when it was there.
  forgetCertRefid(envName: string, dryRun: boolean): boolean;
  // Delete the `*.<domain>` ACME certificate and its Trust certificate
  // (`acme-manager delete`); returns acme-manager's report lines.
  deleteWildcardCert(domain: string, dryRun: boolean): string[];
}

// ── ModuleClient — the module-manager boundary (--deep cascade) ───────
// `environment reconcile --deep` additionally re-applies every module that was
// deployed into this environment (module reconcile, the leaf re-apply).
export interface ModuleClient {
  // Enumerate the deployed modules whose `environment` field == env.
  modulesForEnvironment(env: string): string[];
  // Whether a module of this name is deployed at all (its <config>/<name>.json
  // exists), regardless of which environment it declares. Used to reconcile the
  // mgmt-zone identity module on a default-environment domain change (#474).
  moduleDeployed(module: string): boolean;
  // Re-apply a deployed module's current config to its VM/service.
  reconcileModule(module: string, apply: boolean): void;
  // The deployed modules of env that are the environment's own hosts: foundation
  // modules declared per Environment (ADR-054 D3, env-control). They go with the
  // environment and do not hold its delete back.
  environmentHosts(env: string): string[];
  // Remove a deployed module (module-manager delete <module> --force).
  deleteModule(module: string): void;
}

// ── Reconcile plan ────────────────────────────────────────────────────
export type ActionKind =
  | "reconcile-network"
  | "reconcile-module"
  // Repair a bootstrap environment left with an empty ownerOrg. The
  // environment bootstrap necessarily runs before any organization can
  // exist, so it writes ownerOrg:"" and the schema rejects the result;
  // reconcile is the verb that can close the gap once an org exists.
  | "backfill-owner-org"
  // ADR-014 D1: materialize the Service zone an environment names but that does
  // not yet exist in zones.json. Previously reconcile only WARNED about this,
  // leaving an environment permanently unable to converge.
  | "create-service-zone"
  // Replace a `*.<domain>` Unbound record left from before per-name DNS with
  // one record per published name.
  | "retire-wildcard-dns"
  // #537: record an already-issued `*.<domain>` cert's OPNsense Trust refid into
  // cert-refids.json[<env>] (runtime state — ADR-007c v1.4).
  | "record-cert-refid"
  // #537: issue the `*.<domain>` wildcard cert via acme-setup.sh when none exists
  // yet and ACME DNS-API credentials are on disk, then record its refid.
  | "issue-wildcard-cert"
  | "issue-local-wildcard";

// How much of the system an action actually touches (#461). "environment" =
// scoped to the environment being reconciled; "system-wide" = converges the
// whole platform and merely includes this environment. The plan summary prints
// it so an operator never reads a system-wide action as a narrow one.
export type ActionScope = "system-wide" | "environment";

export interface Action {
  kind: ActionKind;
  scope: ActionScope;
  // Human-readable target description for the plan summary.
  target: string;
  // Machine-readable payload for actions that carry one (backfill-owner-org:
  // the org to adopt; record-cert-refid:
  // the refid). Kept separate from `target` so apply never has to parse prose
  // back out of a display string.
  value?: string;
  // #537 DNS/TLS actions carry the domain the action operates on (the env's
  // domains.primary), so apply never re-parses it from `target`.
  domain?: string;
  // The zone an action concerns, where it has one (display only).
  zone?: string;
}

export interface Plan {
  actions: Action[];
  warnings: string[];
  // Operator prose that is neither an action nor a fault: what a planned action
  // really covers, why one was skipped. Printed plain, not as a yellow warning.
  notes: string[];
  // HARD faults in the plan itself (ADR-014 D1): a configuration mistake that
  // reconcile must not paper over, e.g. an environment named by two Service
  // zones. A plan with errors is reported and REFUSED — unlike a
  // warning, which reconcile proceeds through. Absent on plans built before
  // D1 introduced the concept, so treat undefined as empty.
  errors?: string[];
}

// One planned target that ran and failed. Collected rather than thrown so a
// single bad module no longer strands every module planned after it (#454).
export interface ApplyFailure {
  // The module name (or action target) that failed.
  target: string;
  // The child process's error, as reported by the client.
  error: string;
}

export interface ApplyResult {
  // Targets successfully reconciled.
  applied: number;
  // Targets that ran and failed, in plan order. Empty ⇒ full convergence.
  failures: ApplyFailure[];
}
