// support.test.ts — `site-manager support list | bundle | mail | test`.
// No cluster, no mail: the bundle script and the mailer are stubs that record
// their arguments; the support directory is a temp dir.

process.env.TAPPAAS_CMDB = "off";

import { chmodSync, existsSync, mkdirSync, mkdtempSync, readFileSync, writeFileSync } from "fs";
import { join } from "path";
import { tmpdir } from "os";
import { spawnSync } from "child_process";
import { HELP, run } from "../../src/main";
import { listBundles, resolveBundle, singleAddress } from "../../src/support";
import { FakeSiteClient } from "./fake-client";

let passed = 0;
let failed = 0;
function check(cond: boolean, msg: string): void {
  if (cond) passed++;
  else {
    failed++;
    console.error(`  FAIL: ${msg}`);
  }
}

const tmp = mkdtempSync(join(tmpdir(), "support-"));
const cfg = join(tmp, "config");
const sup = join(tmp, "support");
mkdirSync(cfg);
mkdirSync(sup);
const site = { name: "test", email: "owner@example.org", supportEmail: "help@example.net", repositories: [] };
writeFileSync(join(cfg, "site.json"), JSON.stringify(site));

// A bundle as the script makes it: <name>/manifest.json inside a tar.gz.
function makeBundle(stamp: string, reason: string): string {
  const name = `tappaas-support-test-${stamp}`;
  const stage = join(tmp, "stage", name);
  mkdirSync(stage, { recursive: true });
  writeFileSync(join(stage, "manifest.json"), JSON.stringify({ reason, journals: ["update-tappaas.service"] }));
  spawnSync("tar", ["-C", join(tmp, "stage"), "-czf", join(sup, `${name}.tar.gz`), name], { encoding: "utf8" });
  return join(sup, `${name}.tar.gz`);
}

// Stubs: the bundle script makes a bundle and prints its path; the mailer
// records its argv and stdin.
const calls = join(tmp, "calls.log");
const bundleBin = join(tmp, "bundle.sh");
writeFileSync(bundleBin, `#!/usr/bin/env bash
echo "bundle $*" >> "${calls}"
echo "support-bundle: working" >&2
n="tappaas-support-test-20261114-120000"
mkdir -p "${tmp}/stage2/$n" && echo '{"reason":"from stub"}' > "${tmp}/stage2/$n/manifest.json"
tar -C "${tmp}/stage2" -czf "${sup}/$n.tar.gz" "$n"
echo "${sup}/$n.tar.gz"
`);
const notifyBin = join(tmp, "notify.sh");
writeFileSync(notifyBin, `#!/usr/bin/env bash
echo "notify $* | $(cat)" >> "${calls}"
`);
chmodSync(bundleBin, 0o755);
chmodSync(notifyBin, 0o755);
process.env.TAPPAAS_SUPPORT_DIR = sup;
process.env.SITE_SUPPORT_BUNDLE_BIN = bundleBin;
process.env.SITE_NOTIFY_BIN = notifyBin;

const client = new FakeSiteClient();
const sm = (...a: string[]): number => run([...a, "--config-dir", cfg], client);
const log = (): string => (existsSync(calls) ? readFileSync(calls, "utf8") : "");
const reset = (): void => writeFileSync(calls, "");

// Help: the verbs are declared, with the dry run as their preview.
const usages = HELP.verbs.map((v) => v.usage);
check(usages.some((u) => u.startsWith("support list")), "support list is in the help");
check(usages.some((u) => u.startsWith("support bundle --reason")), "support bundle is in the help");
check(usages.some((u) => u.startsWith("support mail <bundle>")), "support mail is in the help");
check(usages.some((u) => u.startsWith("support test")), "support test is in the help");

check(singleAddress("a.b@example.org") && !singleAddress("a@b, c@d") && !singleAddress("x"), "singleAddress takes one plain address");

// list: newest first, with the manifest's reason.
makeBundle("20261110-080000", "older one");
makeBundle("20261112-090000", "newer one");
spawnSync("touch", ["-t", "202611100800", join(sup, "tappaas-support-test-20261110-080000.tar.gz")], { encoding: "utf8" });
writeFileSync(join(sup, "not-a-bundle.txt"), "x");
const listed = listBundles(sup);
check(listed.length === 2, `two bundles listed, not other files (got ${listed.length})`);
check(listed[0]?.reason === "newer one", "newest first, reason from manifest.json");
check(listed[0]?.units[0] === "update-tappaas.service", "journals from manifest.json");
check(resolveBundle("latest", sup).name === "tappaas-support-test-20261112-090000.tar.gz", "latest is the newest");
check(sm("support", "list") === 0, "support list runs");

// Refusals.
check(sm("support", "bundle") === 1, "bundle without --reason is refused");
check(sm("support", "bundle", "--reason", "x", "--unit", "a;rm") === 1, "a unit name with ; is refused");
check(sm("support", "bundle", "--reason", "x", "--until", "now") === 1, "--until without --since is refused");
check(sm("support", "bundle", "--reason", "x", "--to", "a@b.org") === 1, "--to without --mail is refused");
check(sm("support", "mail", "../../etc/passwd") === 1, "a bundle outside the support directory is refused");
check(sm("support", "mail", "latest", "--to", "a@b, c@d") === 1, "--to with two addresses is refused");

// Dry runs make and send nothing.
reset();
check(sm("support", "bundle", "--reason", "x", "--unit", "tappaas-console.service", "--mail", "--dry-run") === 0, "bundle --mail --dry-run is clean");
check(sm("support", "mail", "latest", "--dry-run") === 0, "mail --dry-run is clean");
check(sm("support", "test", "--dry-run") === 0, "test --dry-run is clean");
check(log() === "", "no dry run called the script or the mailer");

// bundle: the script gets the options, the support dir, and nothing else.
reset();
check(sm("support", "bundle", "--reason", "console errors", "--unit", "tappaas-console.service", "--unit", "caddy.service", "--since", "-3h", "--no-cluster") === 0, "bundle runs");
const b1 = log();
check(b1.includes("--reason console errors") && b1.includes("--unit tappaas-console.service --unit caddy.service"), "reason and both units reach the script");
check(b1.includes(`--out ${sup}`) && b1.includes("--since -3h") && b1.includes("--no-cluster"), "out dir, window and --no-cluster reach the script");
check(!b1.includes("notify"), "bundle without --mail sends nothing");

// bundle --mail: made, then mailed to the site's email.
reset();
check(sm("support", "bundle", "--reason", "r", "--mail") === 0, "bundle --mail runs");
check(/notify .*--attach \S+tappaas-support-test-20261114-120000\.tar\.gz --to owner@example\.org/.test(log()), "the new bundle is mailed to the site's email");

// mail: an existing bundle to --to, with the note as body.
reset();
check(sm("support", "mail", "tappaas-support-test-20261110-080000.tar.gz", "--to", "me@example.com", "--note", "see this") === 0, "mail runs");
check(/--attach \S+20261110-080000\.tar\.gz --to me@example\.com \| see this/.test(log()), "mail attaches the named bundle, to --to, with the note");

// test: the script's --test, to the site's email.
reset();
check(sm("support", "test") === 0, "test runs");
check(log().includes(`bundle --test --to owner@example.org --out ${sup}`), "test runs the script's --test to the site's email");

// No email anywhere: refused, and the dry run says so as a refusal.
writeFileSync(join(cfg, "site.json"), JSON.stringify({ name: "test", repositories: [] }));
check(sm("support", "test") === 1, "test without any email is refused");
check(sm("support", "mail", "latest", "--dry-run") === 1, "mail --dry-run without any email is a refusal");

console.log(`support: ${passed} passed, ${failed} failed`);
process.exit(failed ? 1 : 0);
