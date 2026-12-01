// public-link.test.ts — the recovery link moved from Authentik's internal API
// address to the identity module's public sign-in address (module_public_domain).

import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { domainIsPublic, publicRecoveryLink } from "../../src/public-link";
import { resetPassword } from "../../src/password";
import { FakeClient } from "./fake-client";

let passed = 0;
let failed = 0;
function check(cond: boolean, msg: string): void {
  if (cond) passed++;
  else {
    failed++;
    console.error(`  FAIL: ${msg}`);
  }
}

const INTERNAL = "http://identity.mgmt.internal:9000/if/flow/tappaas-recovery/?flow_token=abc%2Fdef123";
const roots: string[] = [];
function site(files: Record<string, unknown>): string {
  const d = mkdtempSync(join(tmpdir(), "public-link-"));
  roots.push(d);
  for (const [f, v] of Object.entries(files)) {
    mkdirSync(join(d, f, ".."), { recursive: true });
    writeFileSync(join(d, f), JSON.stringify(v));
  }
  return d;
}
const mgmt = { "environments/mgmt.json": { name: "mgmt", domains: { primary: "hrossen.dk" } } };

// internal → public: <vmname>.<the environment's domain>, https, path and token kept
let r = publicRecoveryLink(INTERNAL, site({ ...mgmt, "identity.json": { vmname: "identity", environment: "mgmt" } }));
check(r.public && r.link === "https://identity.hrossen.dk/if/flow/tappaas-recovery/?flow_token=abc%2Fdef123", `internal → public (${r.link})`);

// no identity.json: the module name is the vmname, the default Environment its environment
r = publicRecoveryLink(INTERNAL, site({ "site.json": { defaultEnvironment: "home" }, "environments/home.json": { domains: { primary: "example.org" } } }));
check(r.public && r.link.startsWith("https://identity.example.org/if/flow/"), `no record: identity.<default environment's domain> (${r.link})`);

// an explicit proxyDomain wins, nested or at the top level
r = publicRecoveryLink(INTERNAL, site({ ...mgmt, "identity.json": { vmname: "identity", environment: "mgmt", config: { "network:proxy": { proxyDomain: "sso.hrossen.dk" } } } }));
check(r.public && r.link === "https://sso.hrossen.dk/if/flow/tappaas-recovery/?flow_token=abc%2Fdef123", `nested proxyDomain (${r.link})`);
r = publicRecoveryLink(INTERNAL, site({ ...mgmt, "identity.json": { vmname: "identity", environment: "mgmt", proxyDomain: "login.hrossen.dk", proxyName: "ignored" } }));
check(r.public && r.link.startsWith("https://login.hrossen.dk/"), `top-level proxyDomain over proxyName (${r.link})`);

// proxyName: <proxyName>.<domain>
r = publicRecoveryLink(INTERNAL, site({ ...mgmt, "identity.json": { vmname: "identity", environment: "mgmt", proxyName: "auth" } }));
check(r.public && r.link.startsWith("https://auth.hrossen.dk/"), `proxyName (${r.link})`);

// legacy configuration.json domain, when the environment has none
r = publicRecoveryLink(INTERNAL, site({ "identity.json": { vmname: "identity", environment: "mgmt" }, "configuration.json": { tappaas: { domain: "legacy.example" } } }));
check(r.public && r.link.startsWith("https://identity.legacy.example/"), `legacy configuration.json domain (${r.link})`);

// no public name: no domain at all, even with a proxyDomain written down; or a private-use domain
r = publicRecoveryLink(INTERNAL, site({ "identity.json": { vmname: "identity", environment: "mgmt", proxyDomain: "sso.hrossen.dk" } }));
check(!r.public && r.link === INTERNAL, "no domain: the internal link, unchanged");
r = publicRecoveryLink(INTERNAL, site({ "environments/mgmt.json": { domains: { primary: "site.home.arpa" } }, "identity.json": { environment: "mgmt" } }));
check(!r.public && r.link === INTERNAL, "a private-use domain is not public");
check(domainIsPublic("hrossen.dk") && !domainIsPublic("x.internal") && !domainIsPublic("home.arpa") && !domainIsPublic(""), "domainIsPublic");

// resetPassword prints the public link first (the console takes the first URL), and says so when it cannot
const c = new FakeClient();
c.seedUser({ name: "andreas", email: "a@x", displayName: "Andreas", groups: [], roles: [], inactive: false } as never);
const pub = site({ ...mgmt, "identity.json": { vmname: "identity", environment: "mgmt" } });
let rr = resetPassword(c, "andreas", "link", () => "", (l) => publicRecoveryLink(l, pub));
check(rr.link === "https://identity.hrossen.dk/recovery/?flow_token=tok-andreas" && rr.lines[0] === rr.link && rr.lines.length === 2, `reset: the public link, no warning (${rr.link})`);
rr = resetPassword(c, "andreas", "link", () => "", (l) => publicRecoveryLink(l, site({})));
check(rr.link === "https://sso.example/recovery/?flow_token=tok-andreas" && rr.lines.some((l) => l.includes("only works inside the site")), "reset: no public name → the internal link, said to work inside the site only");

for (const d of roots) rmSync(d, { recursive: true, force: true });
console.log(`public-link: ${passed} passed, ${failed} failed`);
if (failed) process.exit(1);
