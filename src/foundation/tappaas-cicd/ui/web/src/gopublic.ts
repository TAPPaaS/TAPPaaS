// gopublic.ts — the words and argv of Day 1's "Go public" dialog (pages/GoPublic.tsx),
// pure so the unit tests read them: what the two checks say (the DNS provider,
// public DNS against the firewall's WAN address), what Apply runs, why it waits,
// and the DNS provider form's provider and key.

import { ACME_PROVIDERS, AcmeProvider, acmeProvider, providerTypeProblem } from "./acmeproviders";

// GET /setup/public (ui/src/gopublic.ts).
export interface NameAnswer {
  name: string;
  probe: boolean;
  a: string[] | null;
  aaaa: string[] | null;
  state: "ok" | "elsewhere" | "missing" | "unknown";
}
export interface GoPublicRead {
  env: string | null;
  domain: string | null;
  dnsMode: string | null;
  provider: { name: string; type: string; label: string | null; keys: string[]; problem: string | null } | null;
  providerError: string | null;
  wan: { ipv4: string | null; ipv6: string | null; why: string | null };
  names: NameAnswer[];
  dns: "ok" | "partly" | "elsewhere" | "missing" | "unknown";
}

export interface CheckLine {
  level: "pass" | "warn" | "fail";
  text: string;
  names?: string[]; // the names it is about, listed under it
}

// The two runs of one Apply: the setting (skipped when it is already set: a
// reopened dialog after the certificate failed), then the reconcile that gets
// the certificate. The reconcile's argv is its base: the job adds --apply after
// its own preview.
export function goPublicRuns(env: string, dnsMode: string | null): { modify: string[] | null; reconcile: string[] } {
  return {
    modify: dnsMode === "wildcard" ? null : ["environment-manager", "modify", env, "--dns-mode", "wildcard"],
    reconcile: ["environment-manager", "reconcile", env],
  };
}

export function providerName(p: GoPublicRead["provider"]): string {
  if (!p) return "";
  return p.label ? `${p.label}${p.name !== p.type ? ` (${p.name})` : ""}` : p.name;
}

export function providerCheck(r: GoPublicRead): CheckLine {
  if (r.providerError) return { level: "fail", text: `The saved DNS providers could not be read: ${r.providerError}.` };
  if (!r.provider) return { level: "fail", text: `No DNS provider is saved for ${r.domain}: save its token in the step first (DNS provider, below the explanation).` };
  if (r.provider.problem) return { level: "fail", text: `The saved provider ${r.provider.name} cannot be used: ${r.provider.problem}. Save it again with the right provider.` };
  return { level: "pass", text: `DNS provider saved: ${providerName(r.provider)}, with ${r.provider.keys.join(", ") || "no key"}.` };
}

const addr = (r: GoPublicRead): string => [r.wan.ipv4, r.wan.ipv6].filter(Boolean).join(" and ");

export function dnsCheck(r: GoPublicRead): CheckLine {
  const at = addr(r);
  const bad = r.names.filter((n) => n.state !== "ok");
  const shown = (ns: NameAnswer[]) => ns.map((n) => `${n.name}${n.probe ? " (any name: a * record)" : ""}: ${n.state === "missing" ? "no public record" : n.state === "unknown" ? "not answered" : [...(n.a ?? []), ...(n.aaaa ?? [])].join(", ")}`);
  if (!at) return { level: "warn", text: `Public DNS is not checked: ${r.wan.why ?? "the firewall's address is not known"}.` };
  switch (r.dns) {
    case "ok":
      return { level: "pass", text: `The names of ${r.domain} answer in public DNS with the firewall's address, ${at}.` };
    case "partly":
      return { level: "warn", text: `Some names of ${r.domain} do not answer with the firewall's address, ${at}: people outside cannot reach these until their records point there.`, names: shown(bad) };
    case "elsewhere":
      return { level: "warn", text: `The names of ${r.domain} answer with another address than the firewall's, ${at}: people outside reach another machine. Point the records at ${at} at your DNS provider.`, names: shown(bad) };
    case "missing":
      return { level: "warn", text: `${r.domain} has no public records yet. Add a * record (or one per name) pointing at ${at}, or people outside cannot reach the names. The certificate itself does not need them.` };
    default:
      return { level: "warn", text: `Public DNS did not answer for ${r.domain}; it is checked again with Check again.`, names: shown(bad) };
  }
}

// Why Apply waits, or null. A DNS warning does not stop it: the certificate is
// got through the provider's API, whatever the records say.
export function applyWaits(r: GoPublicRead | null, o: { operator: boolean; previewing: boolean; previewRefused: boolean; previewFailed: string | null }): string | null {
  if (!o.operator) return "only an operator can do this";
  if (!r) return "reading what has to be true first…";
  if (!r.env || !r.domain) return "the default environment has no domain";
  if (providerCheck(r).level === "fail") return "save the DNS provider first";
  if (o.previewing) return "the preview is running";
  if (o.previewFailed) return `the preview did not finish: ${o.previewFailed}`;
  if (o.previewRefused) return "the preview refuses the change";
  return null;
}

// ── the DNS provider form ─────────────────────────────────────────────

export const OTHER = "other";
export const OFFERED: AcmeProvider[] = ACME_PROVIDERS.filter((p) => !p.alias);

export interface ProviderForm {
  choice: string; // a provider's type, or OTHER
  other: string; // OTHER: its os-acme-client name (dns_…)
  key: string; // the key's name, where the provider does not fix it
  value: string;
}

// What is posted to secrets/acme-dns, or why not.
export function providerPost(f: ProviderForm): { provider: string; key: string; problem: string | null } {
  const provider = f.choice === OTHER ? f.other.trim().toLowerCase() : f.choice;
  const known = f.choice === OTHER ? acmeProvider(provider) : acmeProvider(f.choice);
  const key = (known?.key ?? f.key).trim();
  if (!f.choice) return { provider, key, problem: "choose the DNS provider" };
  const p = providerTypeProblem(provider);
  if (p) return { provider, key, problem: p };
  if (!/^dns_[a-z0-9_]+$/i.test(key)) return { provider, key, problem: "the key's name is os-acme-client's, dns_… (for example dns_cf_token)" };
  if (!f.value.trim()) return { provider, key, problem: "the token is required" };
  return { provider, key, problem: null };
}
