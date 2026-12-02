// envcmdbgraph.ts — the Environment CMDB's objects and relations as the
// console reads them (GET cmdb/graph), and their words: an object's name, a
// relation's own words. The boards (envboardmodel.ts) and the pages of
// objects (envobjects.tsx) are drawn from these. Plain data, no React:
// ui/test/unit/envconsole.test.ts runs it.

export interface EnvGraphObject {
  id: string;
  class: string;
  name: string;
  displayName: string | null;
  placeholder: boolean;
  attributes: Record<string, unknown>;
}

export interface EnvGraphRelation {
  id: string;
  type: string;
  from: string;
  to: string;
  attributes?: Record<string, unknown>; // its own (the roles held on a team membership)
}

export interface EnvDeclared {
  type: string;
  from: string;
  to: string;
  description: string | null;
  cardinality: string | null;
  manager: string;
}

export interface EnvGraph {
  objects: EnvGraphObject[];
  relations: EnvGraphRelation[];
  declared: EnvDeclared[];
}

/** A relation's words on its line: its type, and the roles held on a team
 *  membership ("member-of, as developer") or the team a role is held in. */
export function edgeLabel(r: Pick<EnvGraphRelation, "type" | "attributes">): string {
  const roles = Array.isArray(r.attributes?.roles) ? (r.attributes!.roles as unknown[]) : null;
  if (roles && roles.length) return `${r.type}, as ${roles.map((x) => (typeof x === "string" ? x : `${String((x as { role?: unknown }).role)} for ${String((x as { for?: unknown }).for)}`)).join(", ")}`;
  if (typeof r.attributes?.in === "string") return `${r.type}, in ${r.attributes.in}`;
  return r.type;
}

export const objectLabel = (o: Pick<EnvGraphObject, "name" | "displayName">): string => o.displayName || o.name;
