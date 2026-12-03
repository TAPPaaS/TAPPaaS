// requests.test.ts — the request queue's checks (lib/ts/src/requests.ts).

import { existsSync, mkdirSync, mkdtempSync, utimesSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { installing, mayRequestOf, readRequests, refusal, requestId, SiteRequest, withRequestLock } from "../../../../lib/ts/src/requests";

let passed = 0;
let failed = 0;
function check(cond: boolean, msg: string): void {
  if (cond) passed++;
  else failed++;
  console.log(`  ${cond ? "ok" : "FAIL"}: ${msg}`);
}

check(mayRequestOf({}) === null, "a module without environmentMayRequest offers nothing");
check(JSON.stringify(mayRequestOf({ environmentMayRequest: true })) === '{"fields":[],"most":null}', "true: no fields, no limit");
check(JSON.stringify(mayRequestOf({ environmentMayRequest: { fields: ["a", "bad field"], most: 2 } })) === '{"fields":["a"],"most":2}', "fields and most read; a malformed field dropped");
check(requestId(new Date("2026-12-03T09:08:07Z"), "dev-x") === "20261203-090807-dev-x", "an id is when and what");

const cfg = mkdtempSync(join(tmpdir(), "itsm-unit-"));
const repo = join(cfg, "repo");
mkdirSync(join(repo, "src", "m"), { recursive: true });
writeFileSync(join(cfg, "site.json"), JSON.stringify({ repositories: [{ name: "r", path: repo }] }));
writeFileSync(join(repo, "src", "module-catalog.json"), JSON.stringify({ modules: [{ moduleName: "tgt", moduleJson: "src/m/tgt.json" }, { moduleName: "nope", moduleJson: "src/m/nope.json" }] }));
writeFileSync(join(repo, "src", "m", "tgt.json"), JSON.stringify({ environmentMayRequest: { fields: ["line"], most: 1 } }));
writeFileSync(join(repo, "src", "m", "nope.json"), JSON.stringify({}));
const ask = { environment: "dev", module: "tgt", instance: "dev-app-staging", set: { line: "staging" }, why: "to try the app" };

check(refusal(cfg, ask) === null, "a module that may be asked for, with its field, is queued");
check(/not a module an Environment may ask for/.test(refusal(cfg, { ...ask, module: "nope" }) ?? ""), "a module without the field is refused");
check(/no such module/.test(refusal(cfg, { ...ask, module: "made-up" }) ?? ""), "a made-up module is refused");
check(/named dev-<name>/.test(refusal(cfg, { ...ask, instance: "prod-app" }) ?? ""), "an instance outside the Environment's prefix is refused");
check(/not a field an Environment may set/.test(refusal(cfg, { ...ask, set: { vmid: "100" } }) ?? ""), "a field the module does not list is refused");
check(/one sentence/.test(refusal(cfg, { ...ask, why: " " }) ?? ""), "a request says why");

const held: SiteRequest = { id: "20261203-090807-dev-other", kind: "module", environment: "dev", module: "tgt", instance: "dev-other", set: {}, why: "x", by: null, at: "", state: "installed", decidedBy: null, decidedAt: null, reason: null };
check(refusal(cfg, ask, [held]) === null, "an installed request whose instance was removed since does not count");
writeFileSync(join(cfg, "dev-other.json"), "{}");
check(/the most the site allows/.test(refusal(cfg, ask, [held]) ?? ""), "more than `most` per Environment is refused");
check(/the most the site allows/.test(refusal(cfg, ask, [{ ...held, instance: "dev-gone", state: "approved" }]) ?? ""), "an approved request counts before its instance is there");
check(/a value does not start with '-'/.test(refusal(cfg, { ...ask, set: { line: "--vmid=1" } }, []) ?? ""), "a value that would read as an option is refused");
mkdirSync(join(cfg, "environments"));
writeFileSync(join(cfg, "environments", "dev.json"), "{}");
writeFileSync(join(cfg, "environments", "dev-a.json"), "{}");
check(/a name of the Environment dev-a, not of dev/.test(refusal(cfg, { ...ask, instance: "dev-a-web" }, []) ?? ""), "dev may not take a name of the Environment dev-a");
check(refusal(cfg, { ...ask, environment: "dev-a", instance: "dev-a-web" }, []) === null, "dev-a may take its own");
check(refusal(cfg, { ...ask, instance: "dev-ab-web" }, []) === null, "dev-ab-web is dev's: dev-a is not a prefix of its name's Environment part");
check(refusal(cfg, ask, [{ ...held, state: "refused" }]) === null, "a refused request does not count");
check(/asked for already/.test(refusal(cfg, ask, [{ ...held, instance: ask.instance, module: "other", state: "waiting" }]) ?? ""), "the same instance asked twice is refused");
writeFileSync(join(cfg, "dev-app-staging.json"), "{}");
check(/already has a module of that name/.test(refusal(cfg, ask, []) ?? ""), "a name the site already has is refused");

mkdirSync(join(cfg, "requests"));
writeFileSync(join(cfg, "requests", `${held.id}.json`), JSON.stringify({ ...held, instance: "dev-app-staging", state: "approved" }));
writeFileSync(join(cfg, "requests", "junk.json"), "{}");
const rs = readRequests(cfg);
check(rs.length === 1 && rs[0].state === "installed", "an approved request whose instance has a config reads as installed; a stray file is skipped");

const stuck = { ...held, state: "approved" as const };
check(installing({ ...stuck, installer: process.pid }), "an approved request whose install process runs is being installed");
check(!installing({ ...stuck, installer: 2 ** 22 + 12345 }), "one whose process is gone stopped half-way");
check(!installing({ ...stuck, state: "waiting", installer: process.pid }) && !installing(stuck), "only an approved request with a process is being installed");

check(withRequestLock(cfg, () => existsSync(join(cfg, "requests", ".lock"))) && !existsSync(join(cfg, "requests", ".lock")), "the queue lock is held for the change and gone after");
writeFileSync(join(cfg, "requests", ".lock"), "");
let busy = "";
try {
  withRequestLock(cfg, () => 1, 300);
} catch (e) {
  busy = (e as Error).message;
}
check(/busy/.test(busy), "a change waits for a held lock, then says the queue is busy");
const old = new Date(Date.now() - 3_600_000);
utimesSync(join(cfg, "requests", ".lock"), old, old);
check(withRequestLock(cfg, () => 7, 300) === 7, "a lock left by a process that died long ago is taken over");

console.log(`requests: ${passed} passed, ${failed} failed`);
if (failed) process.exitCode = 1;
