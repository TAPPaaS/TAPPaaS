// watched.test.ts — a suspended module is stopped on purpose: the CVE scan
// does not plan a probe of its guest (it would report cve-scan-failed), while
// isManaged still counts it, so the module check can report the suspension.

import { mkdtempSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { isManaged, isWatched, loadConfigModules } from "../../src/config";
import { planTargets, SecurityIO } from "../../src/security";
import { ClusterClient } from "../../src/types";

let passed = 0;
let failed = 0;
function check(cond: boolean, name: string): void {
  if (cond) { passed++; console.log(`  ✓ ${name}`); }
  else { failed++; console.log(`  ✗ ${name}`); }
}

const dir = mkdtempSync(join(tmpdir(), "hm-watched-"));
writeFileSync(join(dir, "web.json"), JSON.stringify({ vmid: 301, vmname: "web", node: "tappaas1" }));
writeFileSync(join(dir, "zillow.json"), JSON.stringify({ vmid: 302, vmname: "zillow", node: "tappaas1", suspended: true }));
writeFileSync(join(dir, "old.json"), JSON.stringify({ vmid: 303, vmname: "old", node: "tappaas1", status: "archived" }));

const mods = loadConfigModules(dir, "tappaas1");
const byName = (n: string) => mods.find((m) => m.module === n)!;
check(isManaged(byName("zillow")), "a suspended module is still managed (the module check reports it)");
check(!isWatched(byName("zillow")), "…but not watched");
check(isWatched(byName("web")), "a running module is watched");
check(!isWatched(byName("old")), "an archived one is neither");

const client = { actualNode: (n: string) => n } as unknown as ClusterClient;
const io = { hostname: () => "tappaas-cicd" } as unknown as SecurityIO;
const ids = planTargets(dir, "tappaas1", client, io).map((p) => p.id);
check(ids.includes("web"), "the CVE scan plans the running module");
check(!ids.includes("zillow"), "…and not the suspended one");

console.log(`watched: ${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
