// gopublic.test.ts — Day 1's "Make it public": the DNS provider types the
// firewall knows (lib/ts acme-providers.ts, the web's copy and acme_cli.py the
// same; a typo such as "cloudflair" refused where it is entered), the go-public
// read (ui/src/gopublic.ts: the provider for the domain, public DNS against the
// WAN address) and the dialog's words and argv (web/src/gopublic.ts).

import { readFileSync } from "fs";
import { join } from "path";
import { ACME_PROVIDERS, acmeProvider, providerTypeProblem } from "../../../lib/ts/src/acme-providers";
import * as web from "../../web/src/acmeproviders";
import { GoPublicRead, PROBE_LABEL, dnsVerdict, judgeName, loadGoPublic, providerForDomain, wanOf } from "../../src/gopublic";
import { OFFERED, OTHER, applyWaits, dnsCheck, goPublicRuns, providerCheck, providerPost } from "../../web/src/gopublic";
import { secretCommand } from "../../src/secrets";
import { ExecResult } from "../../../lib/ts/src/exec";
import { check, done } from "./check";
import { FIX } from "./fake-site";

async function main(): Promise<void> {
  // ── the provider list ────────────────────────────────────────────────
  check(JSON.stringify(web.ACME_PROVIDERS) === JSON.stringify(ACME_PROVIDERS), "the web's provider list is lib/ts's");
  // FIX is ui/test/fixtures: tappaas-cicd is three up.
  const cli = readFileSync(join(FIX, "..", "..", "..", "controller", "opnsense-controller", "src", "opnsense_controller", "acme_cli.py"), "utf8");
  const block = cli.slice(cli.indexOf("PROVIDER_ALIASES = {"), cli.indexOf("}", cli.indexOf("PROVIDER_ALIASES = {")));
  const aliases = [...block.matchAll(/"([a-z0-9]+)":\s*"(dns_[a-z0-9_]+)"/g)].map((m) => `${m[1]}=${m[2]}`).sort();
  check(aliases.length > 10 && JSON.stringify(aliases) === JSON.stringify(ACME_PROVIDERS.map((p) => `${p.type}=${p.service}`).sort()), "…and acme-manager's PROVIDER_ALIASES, name for name");
  check(providerTypeProblem("cloudflare") === null && providerTypeProblem("dns_cf") === null && providerTypeProblem("dns_simply") === null, "cloudflare, its dns_cf and any dns_… name are taken");
  const typo = providerTypeProblem("cloudflair") ?? "";
  check(typo.includes("did you mean cloudflare?") && typo.includes("hetzner") && !typo.includes(" aws,"), "cloudflair is refused, with the near name, and the list (no alias)");
  check(providerTypeProblem("acme") !== null && !(providerTypeProblem("acme") ?? "").includes("did you mean"), "a name far from any: refused, no guess");
  check(acmeProvider("cloudflare")?.key === "dns_cf_token" && acmeProvider("dns_cf")?.type === "cloudflare", "cloudflare's key is dns_cf_token, found by either name");

  // The console's save: the typo never reaches ca-manager.
  const bad = secretCommand("acme-dns", { provider: "cloudflair", keys: { dns_cf_token: "x" } });
  check(typeof bad === "string" && bad.includes("did you mean cloudflare"), "secrets/acme-dns refuses cloudflair before ca-manager runs");
  const good = secretCommand("acme-dns", { provider: "hetzner", keys: { dns_hetzner_token: "x" } });
  check(typeof good === "object" && good !== null && good.args.join(" ") === "provider add hetzner --type hetzner", "…and saves hetzner as ca-manager provider add hetzner");

  // ── the read ─────────────────────────────────────────────────────────
  const rows = {
    any: { type: "hetzner", domains: [], keys: ["dns_hetzner_token"] },
    cf: { type: "cloudflare", domains: ["tapaas.org"], keys: ["dns_cf_token"] },
  };
  check(providerForDomain(rows, "tapaas.org")?.name === "cf" && providerForDomain(rows, "sub.tapaas.org")?.name === "cf", "the provider that names the domain (or its parent) first");
  check(providerForDomain(rows, "other.dk")?.name === "any", "…else the one for any domain");
  check(providerForDomain({}, "tapaas.org") === null, "…none saved: null");
  const typoRow = providerForDomain({ cloudflair: { type: "cloudflair", domains: [], keys: ["dns_cf_token"] } }, "tapaas.org");
  check(!!typoRow?.problem && typoRow.label === null, "a typo saved before the check is shown as unusable");

  const wan = { ipv4: "203.0.113.190", prefix: 24, ipv6: ["2001:db8:2::efd"], private: false, observed: null };
  check(wanOf({ network: { publicIp: "auto" } }, wan).ipv4 === "203.0.113.190", "the WAN address: what the network update recorded, for publicIp auto");
  check(wanOf({ network: { publicIp: "198.51.100.7" } }, wan).ipv4 === "198.51.100.7", "…site.json's publicIp when it names one");
  check(wanOf({ network: { publicIp: "auto" } }, { ...wan, ipv4: "10.0.0.144", private: true }).ipv4 === null, "…none behind another router, with why");
  check(wanOf({ ipv6: true, network: {} }, wan).ipv6 === "2001:db8:2::efd" && wanOf({ network: {} }, wan).ipv6 === null, "IPv6 only on a site that runs it");

  const w = wanOf({ network: {} }, wan);
  check(judgeName("a.x", false, ["203.0.113.190"], [], w).state === "ok", "a name at the WAN address: ok");
  check(judgeName("a.x", false, ["198.51.100.9"], [], w).state === "elsewhere", "…at another address: elsewhere");
  check(judgeName("a.x", false, [], [], w).state === "missing", "…no record: missing");
  check(judgeName("a.x", false, null, null, w).state === "unknown", "…not answered: unknown");
  const n = (state: "ok" | "elsewhere" | "missing" | "unknown") => ({ name: "x", probe: false, a: [], aaaa: [], state });
  check(dnsVerdict([n("ok"), n("ok")]) === "ok" && dnsVerdict([n("ok"), n("missing")]) === "partly" && dnsVerdict([n("missing"), n("elsewhere")]) === "elsewhere" && dnsVerdict([n("missing")]) === "missing" && dnsVerdict([]) === "unknown", "one word for all names");

  const ran: string[] = [];
  const run = async (bin: string, args: string[]): Promise<ExecResult> => {
    ran.push(`${bin} ${args.join(" ")}`);
    return { rc: 0, stdout: JSON.stringify(rows), stderr: "", ran: true };
  };
  const asked: string[] = [];
  const resolve = async (name: string, type: "A" | "AAAA") => {
    asked.push(`${name} ${type}`);
    return type === "A" && name.endsWith(".tapaas.org") ? ["203.0.113.190"] : [];
  };
  const input = { env: "tappaas", domain: "tapaas.org", dnsMode: "local", names: ["vault.tapaas.org", "elsewhere.dk"], site: { network: {} }, wan };
  const g = await loadGoPublic(input, run, resolve);
  check(ran.join() === "ca-manager provider list --json" && g.provider?.name === "cf", "loadGoPublic: the provider from ca-manager provider list");
  check(g.names.map((x) => x.name).join() === `${PROBE_LABEL}.tapaas.org,vault.tapaas.org` && g.names[0].probe && g.dns === "ok", "…asks the * probe and the environment's names under the domain only");
  const quiet = await loadGoPublic(input, run, null);
  check(quiet.names.length === 0 && quiet.dns === "unknown" && quiet.provider?.name === "cf", "…without the resolver (the step's form): the provider only");
  const failing = await loadGoPublic(input, async () => ({ rc: 1, stdout: "", stderr: "[Error] no CA record", ran: true }), resolve);
  check(failing.providerError === "[Error] no CA record" && failing.provider === null, "…a failed provider list is said, not taken for none");

  // ── the dialog ───────────────────────────────────────────────────────
  check(JSON.stringify(goPublicRuns("tappaas", "local")) === JSON.stringify({ modify: ["environment-manager", "modify", "tappaas", "--dns-mode", "wildcard"], reconcile: ["environment-manager", "reconcile", "tappaas"] }), "Apply runs the setting, then the reconcile (its job adds --apply after its preview)");
  check(goPublicRuns("tappaas", "wildcard").modify === null, "…the setting skipped when it is already set (reopened after a failed certificate)");
  const doc: GoPublicRead = { ...g, dnsMode: "local" };
  check(providerCheck(doc).level === "pass" && providerCheck(doc).text.includes("Cloudflare (cf)"), "the provider check names the provider");
  check(providerCheck({ ...doc, provider: null }).level === "fail" && providerCheck({ ...doc, provider: null }).text.includes("tapaas.org"), "…none saved: fail, naming the domain");
  check(providerCheck({ ...doc, provider: typoRow }).level === "fail", "…a saved typo: fail");
  check(dnsCheck(doc).level === "pass" && dnsCheck(doc).text.includes("203.0.113.190"), "the DNS check names the firewall's address");
  const missing = dnsCheck({ ...doc, dns: "missing", names: doc.names.map((x) => ({ ...x, a: [], state: "missing" as const })) });
  check(missing.level === "warn" && missing.text.includes("* record") && missing.text.includes("does not need them"), "…no records: a warning that says what to add, and that the certificate goes anyway");
  const away = dnsCheck({ ...doc, dns: "elsewhere", names: [{ ...doc.names[0], a: ["198.51.100.9"], state: "elsewhere" }] });
  check(away.level === "warn" && (away.names ?? [])[0].includes("198.51.100.9"), "…another address: listed");
  const o = { operator: true, previewing: false, previewRefused: false, previewFailed: null };
  check(applyWaits(doc, o) === null, "Apply goes with the provider saved and a clean preview");
  check(applyWaits({ ...doc, provider: null }, o) === "save the DNS provider first", "…waits, saying why, without a provider");
  check(applyWaits({ ...doc, dns: "missing" }, o) === null, "…a DNS warning does not stop it");
  check(applyWaits(doc, { ...o, previewing: true }) === "the preview is running" && applyWaits(doc, { ...o, previewRefused: true }) === "the preview refuses the change" && applyWaits(doc, { ...o, operator: false }) === "only an operator can do this", "…while previewing, on a refusal, for a viewer");
  const words = [providerCheck(doc), providerCheck({ ...doc, provider: null }), dnsCheck(doc), missing, away].map((l) => l.text).join(" ");
  check(!/ADR|#\d{3,}|issue/i.test(words), "no ADR or issue in the words");

  // ── the provider form ────────────────────────────────────────────────
  check(!OFFERED.some((p) => p.alias) && OFFERED[0].type === "cloudflare", "the form offers each provider once, Cloudflare first");
  const cf = providerPost({ choice: "cloudflare", other: "", key: "", value: "tok" });
  check(cf.provider === "cloudflare" && cf.key === "dns_cf_token" && cf.problem === null, "Cloudflare: the key's name is filled in (dns_cf_token)");
  check(providerPost({ choice: "cloudflare", other: "", key: "", value: "" }).problem === "the token is required", "…the token is required");
  check(providerPost({ choice: "", other: "", key: "", value: "tok" }).problem === "choose the DNS provider", "nothing chosen: says so");
  check((providerPost({ choice: OTHER, other: "cloudflair", key: "dns_cf_token", value: "tok" }).problem ?? "").includes("did you mean cloudflare"), "Another provider: cloudflair refused in the form");
  const other = providerPost({ choice: OTHER, other: "dns_simply", key: "dns_simply_api_key", value: "tok" });
  check(other.provider === "dns_simply" && other.problem === null, "…a dns_… name with its field: taken");
  check((providerPost({ choice: "ovh", other: "", key: "token", value: "tok" }).problem ?? "").includes("dns_"), "a provider without a fixed field: the field must be dns_…");

  done("gopublic");
}

void main();
