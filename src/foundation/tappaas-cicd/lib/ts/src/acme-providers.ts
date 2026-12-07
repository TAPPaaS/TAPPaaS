// acme-providers.ts — the DNS providers the wildcard certificate can be got
// through: the friendly names acme-manager (opnsense-controller acme_cli.py
// PROVIDER_ALIASES) turns into os-acme-client's dns_service, or that dns_…
// service name itself for any of the others. A type outside both is refused
// where it is entered (the console's form, ca-manager provider add), not
// minutes later at issuance. The console's web keeps a copy
// (ui/web/src/acmeproviders.ts); ui/test/unit/acmeproviders.test.ts holds the
// three together.

export interface AcmeProvider {
  type: string; // what --type takes: the friendly name
  label: string; // what the form shows
  service: string; // os-acme-client's dns_service
  key: string | null; // the credential field to fill, when one field is enough
  token?: string; // where its token is made, and with what rights
  alias?: boolean; // another name for one above: accepted, not offered
}

export const ACME_PROVIDERS: AcmeProvider[] = [
  { type: "cloudflare", label: "Cloudflare", service: "dns_cf", key: "dns_cf_token", token: "a custom API token at dash.cloudflare.com/profile/api-tokens with Zone → Zone → Read and Zone → DNS → Edit, for this one zone" },
  { type: "hetzner", label: "Hetzner DNS", service: "dns_hetzner", key: "dns_hetzner_token", token: "an API token from the Hetzner DNS console" },
  { type: "desec", label: "deSEC", service: "dns_desec", key: "dns_desec_token", token: "a token from your deSEC account" },
  { type: "gandi", label: "Gandi LiveDNS", service: "dns_gandi_livedns", key: "dns_gandi_livedns_token", token: "a personal access token from your Gandi account, allowed to change the domain's DNS" },
  { type: "ovh", label: "OVH", service: "dns_ovh", key: null },
  { type: "route53", label: "AWS Route 53", service: "dns_aws", key: null },
  { type: "aws", label: "AWS Route 53", service: "dns_aws", key: null, alias: true },
  { type: "namecheap", label: "Namecheap", service: "dns_namecheap", key: null },
  { type: "namecom", label: "Name.com", service: "dns_namecom", key: null },
  { type: "godaddy", label: "GoDaddy", service: "dns_godaddy", key: null },
  { type: "powerdns", label: "PowerDNS", service: "dns_pdns", key: null },
  { type: "njalla", label: "Njalla", service: "dns_njalla", key: null },
  { type: "inwx", label: "INWX", service: "dns_inwx", key: null },
  { type: "he", label: "Hurricane Electric", service: "dns_he", key: null },
  { type: "simply", label: "Simply.com", service: "dns_simply", key: null },
];

export function acmeProvider(type: string): AcmeProvider | null {
  const t = type.toLowerCase();
  return ACME_PROVIDERS.find((p) => p.type === t || p.service === t) ?? null;
}

function distance(a: string, b: string): number {
  const d = Array.from({ length: b.length + 1 }, (_, j) => j);
  for (let i = 1; i <= a.length; i++) {
    let prev = d[0];
    d[0] = i;
    for (let j = 1; j <= b.length; j++) {
      const cur = d[j];
      d[j] = Math.min(d[j] + 1, d[j - 1] + 1, prev + (a[i - 1] === b[j - 1] ? 0 : 1));
      prev = cur;
    }
  }
  return d[b.length];
}

// Why a provider type cannot be used, or null: a friendly name above, or an
// os-acme-client dns_… service name.
export function providerTypeProblem(type: string): string | null {
  const t = type.trim().toLowerCase();
  if (!t) return "the DNS provider is required";
  if (acmeProvider(t)) return null;
  if (/^dns_[a-z0-9_]+$/.test(t)) return null;
  const near = ACME_PROVIDERS.map((p) => ({ p, n: distance(t, p.type) })).sort((x, y) => x.n - y.n)[0];
  const hint = near && near.n <= Math.max(1, Math.floor(near.p.type.length / 3)) ? `did you mean ${near.p.type}? ` : "";
  return `${type.trim()} is not a DNS provider the firewall knows: ${hint}use one of ${ACME_PROVIDERS.filter((p) => !p.alias).map((p) => p.type).join(", ")}, or the provider's dns_… name in os-acme-client`;
}
