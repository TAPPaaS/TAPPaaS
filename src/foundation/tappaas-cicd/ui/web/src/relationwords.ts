// relationwords.ts — a relation's own attributes in words, for the object panel
// (the roles held on a team membership, TAPPaaS ADR-057).

/** A relation's own attributes in words: "roles: developer, release-manager for billing". */
export function relationWords(attrs: Record<string, unknown>): string {
  const word = (v: unknown): string => {
    if (Array.isArray(v)) return v.length ? v.map(word).join(", ") : "none";
    if (v && typeof v === "object") {
      const o = v as Record<string, unknown>;
      return typeof o.role === "string" ? `${o.role}${typeof o.for === "string" ? ` for ${o.for}` : ""}` : JSON.stringify(v);
    }
    return v === null || v === undefined || v === "" ? "none" : String(v);
  };
  return Object.entries(attrs).map(([k, v]) => `${k}: ${word(v)}`).join("; ");
}
