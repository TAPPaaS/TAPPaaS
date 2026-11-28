// envhealth.test.ts — the Environment Console's Health page (design: the
// Environment Console by relations, §10): how each module stands, what is open
// on it, its sections (what is open, known vulnerabilities, nothing open), the
// filter by kind and its address, the sentence at the top, and the words beside
// its name; as the site tells it and as the Environment last recorded it.

import { EnvHealthIssue, EnvHealthModule, backupWords, generalItems, healthSections, healthSentence, healthWords, kindLabel, kindOf, kindPath, kindsOpen, openItems, runWords, standingOf } from "../../web/src/envhealthmodel";
import { CONDITION_TYPES } from "../../web/src/healthwords";
import { envRoute } from "../../web/src/envmodel";
import { recordedModules } from "../../src/envsite";
import { check, done } from "./check";

const issue = (o: Partial<EnvHealthIssue> = {}): EnvHealthIssue => ({ label: "x", type: "reachability", status: "critical", message: "no answer", reason: null, since: "2026-11-28T06:40:00Z", acknowledged: false, maintenance: false, ...o });
const mod = (name: string, o: Partial<EnvHealthModule> = {}): EnvHealthModule => ({ name, kind: "vm", running: "running", health: "pass", backup: "covered", condition: null, findings: [], recordedAt: null, ...o });
const cond = (issues: ReturnType<typeof issue>[], o: Partial<NonNullable<EnvHealthModule["condition"]>> = {}) => ({ status: "ok", acknowledged: false, maintenance: false, flapping: false, objects: 2, issues, ...o });

function main(): void {
  // ── what is open on a module ───────────────────────────────────────
  const hass = mod("hass", { health: "fail", condition: cond([issue({ type: "disk", status: "warning", message: "91% full" }), issue({ type: "certificate", status: "warning", acknowledged: true }), issue({ label: "hass" })], { status: "critical" }) });
  check(openItems(hass).map((o) => (o.kind === "condition" ? o.issue.type : "")).join() === "reachability,disk,certificate", "open: its conditions, worst first, acknowledged last");
  const pg = mod("postgres", { health: "warn", findings: [{ gate: "guest-memory", status: "pass", text: "ok" }, { gate: "cve-status", status: "fail", text: "CVE" }, { gate: "backup-age", status: "warn", text: "3 days" }, { gate: "reachable", status: "fail", text: "down" }] });
  check(openItems(pg).map((o) => (o.kind === "finding" ? o.finding.gate : "")).join() === "reachable,backup-age", "…where the site has no conditions: its checks' findings that do not pass, worst first, not the CVE scan's");
  check(openItems(mod("j", { condition: cond([issue({ status: "ok" })]) })).length === 0, "…a condition that is ok is not open");

  // ── how it stands ──────────────────────────────────────────────────
  check(standingOf(hass) === "failing" && standingOf(pg) === "failing" && standingOf(mod("w", { health: "warn" })) === "warning", "standing: failing, warning, from its health and what is open (a failing finding fails it)");
  check(standingOf(mod("a", { condition: cond([issue({ status: "warning", acknowledged: true })]) })) === "acknowledged", "…only acknowledged conditions open: acknowledged, not a warning");
  check(standingOf(mod("m", { condition: cond([issue({ status: "critical", maintenance: true })]) })) === "acknowledged", "…in maintenance: the same");
  check(standingOf(mod("s", { running: "stopped" })) === "stopped" && standingOf(mod("u", { health: "unknown" })) === "unknown" && standingOf(mod("f")) === "fine", "…stopped; not known; fine");
  check(standingOf(mod("c", { health: "pass", condition: cond([issue({ status: "critical" })]) })) === "failing", "…an open critical condition fails it whatever its badge says");

  // ── the order ──────────────────────────────────────────────────────
  const list = [
    mod("vaultwarden"),
    mod("nextcloud", { condition: cond([issue({ status: "warning", acknowledged: true })]) }),
    mod("immich", { health: "warn", condition: cond([issue({ status: "warning" })]) }),
    mod("zigbee", { running: "stopped" }),
    hass,
    mod("bookstack", { health: "fail", findings: [{ gate: "reachable", status: "fail", text: "down" }] }),
    mod("jellyfin", { condition: cond([]) }),
    mod("odoo", { health: "unknown" }),
  ];
  const { open, quiet } = healthSections(list);
  check(open.map((r) => r.m.name).join() === "hass,bookstack,zigbee,immich,nextcloud", "lists: what has something open, worst first, more open first among equals");
  check(quiet.map((m) => m.name).join() === "jellyfin,odoo,vaultwarden", "…then those with nothing open, by name, a health not known among them");

  // ── the sentence at the top ────────────────────────────────────────
  check(healthSentence(list) === "4 of 8 modules need a look: 2 failing, 1 stopped, 1 with a warning; what is open on 1 other module is acknowledged; the health of 1 module is not known.", "sentence: in words, how many need a look and why, then what is acknowledged and not known");
  check(healthSentence([hass, mod("b"), mod("c")]) === "1 of 3 modules needs a look: 1 failing.", "…one needs a look");
  check(healthSentence([mod("a"), mod("b")]) === "None of the 2 modules needs a look." && healthSentence([mod("a")]) === "The environment's one module needs no look.", "…none needs a look");
  check(healthSentence([]) === "This environment has no modules yet.", "…no modules");

  // ── words beside its name ──────────────────────────────────────────
  check(runWords("running") === "running" && runWords("none") === "not a machine" && runWords("-") === "state not known", "run state in words");
  check(backupWords("covered") === "backed up" && backupWords("not-in-job") === "in no backup job" && backupWords("missing") === "no backup" && backupWords("unknown") === "backup not known", "backup in words, as the site and the record say it");
  const ackd = mod("a", { condition: cond([issue({ status: "warning", acknowledged: true })]) });
  check(healthWords(openItems(hass), hass) === "failing" && healthWords(openItems(ackd), ackd) === "healthy, what is open is acknowledged" && healthWords([], mod("u", { health: "unknown" })) === "health not known", "health in words");

  // ── as the Environment last recorded it ────────────────────────────
  const rec = recordedModules([
    { name: "hass", attributes: { running: "running", health: "fail", backup: "missing" }, lastSeen: "2026-11-26T01:30:12Z" },
    { name: "immich", attributes: { running: "running", health: "warn", backup: "ok" }, lastSeen: "2026-11-26T01:30:12Z" },
    { name: "jellyfin", attributes: { running: "running", health: "pass" }, lastSeen: null },
  ]);
  check(healthSections(rec).open.map((r) => r.m.name).join() === "hass,immich" && rec[2].backup === "unknown" && rec[0].recordedAt === "2026-11-26T01:30:12Z", "recorded: listed by the health recorded, with when");
  check(healthSentence(rec) === "2 of 3 modules need a look: 1 failing, 1 with a warning.", "…and said the same way");

  // ── vulnerability scores apart ─────────────────────────────────────
  const vuln = (o: Partial<EnvHealthIssue> = {}) => issue({ type: "vulnerability", status: "critical", message: "score 9.8", ...o });
  const site = [
    mod("hass", { health: "fail", condition: cond([issue({ type: "upkeep", status: "warning", message: "two releases behind" }), vuln()]) }),
    mod("immich", { health: "warn", condition: cond([issue({ type: "upkeep", status: "warning" })]) }),
    mod("jellyfin", { health: "fail", condition: cond([vuln()]) }),
    mod("karakeep", { health: "warn", condition: cond([vuln({ status: "warning", message: "score 6.5" })]) }),
    mod("nextcloud", { health: "pass", condition: cond([vuln({ status: "warning", acknowledged: true })]) }),
    mod("postgres", { health: "pass", condition: cond([]) }),
  ];
  const sec = healthSections(site);
  check(sec.open.map((r) => `${r.m.name}:${r.standing}:${r.vulnerabilities}`).join() === "hass:warning:1,immich:warning:0", "What is open: only what is not a vulnerability score, its health by those (not the site's badge, which counts the scores); one also vulnerable says how many");
  check(generalItems(site[0]).length === 1 && sec.open[0].items.every((o) => o.kind === "condition" && o.issue.type !== "vulnerability"), "…each showing only those conditions");
  check(sec.vulnerable.map((r) => `${r.m.name}:${r.standing}`).join() === "hass:failing,jellyfin:failing,karakeep:warning,nextcloud:acknowledged", "Known vulnerabilities: each module with an open score, critical first, acknowledged last; one with both is in each");
  check(sec.quiet.map((m) => m.name).join() === "postgres", "Nothing open: the rest; a module whose only open condition is a score is not among them, nor under What is open");
  check(healthWords(sec.open[0].items, sec.open[0].m) === "warning", "…its health word follows what its section shows");
  check(healthSentence(site) === "2 of 6 modules need a look: 2 with a warning. 3 have known vulnerabilities, 2 of them critical.", "sentence: what needs a look without the scores, then the vulnerabilities apart, in words; acknowledged in neither");
  check(healthSentence([site[2]]) === "The environment's one module needs no look. 1 has known vulnerabilities, critical." && healthSentence([site[2], mod("x", { condition: cond([vuln()]) })]) === "None of the 2 modules needs a look. 2 have known vulnerabilities, all critical.", "…one, or all of them, critical");
  check(healthSentence([site[3], site[5]]) === "None of the 2 modules needs a look. 1 has known vulnerabilities.", "…none critical");

  // ── the filter by kind, and its address ────────────────────────────
  const kinds = kindsOpen(site, CONDITION_TYPES);
  check(kinds.map((k) => `${k.kind}:${k.modules}`).join() === "upkeep:2,vulnerability:4", "kinds: each kind open on some module, in the site's order, with how many modules (acknowledged counted: picking it shows them)");
  check(kindsOpen([mod("q", { condition: cond([issue({ type: "zeta" }), issue({ type: "backup" })]) })], CONDITION_TYPES).map((k) => k.kind).join() === "backup,zeta", "…a kind the site's list does not have, after");
  check(kindLabel(kinds[0]) === "upkeep, on 2 modules" && kindLabel({ kind: "backup", modules: 1 }) === "backup, on 1 module", "…in words");
  const up = healthSections(site, "upkeep");
  check(up.open.map((r) => r.m.name).join() === "hass,immich" && up.vulnerable.length === 0 && up.quiet.length === 0 && up.open[0].items.length === 1 && up.open[0].vulnerabilities === 0, "one kind: only the modules with it open, only those conditions");
  const vu = healthSections(site, "vulnerability");
  check(vu.open.length === 0 && vu.vulnerable.map((r) => r.m.name).join() === "hass,jellyfin,karakeep,nextcloud", "…vulnerability: under Known vulnerabilities only");
  check(healthSections(site, "backup").open.length === 0, "…a kind open nowhere: nothing");
  check(kindOf("?kind=upkeep") === "upkeep" && kindOf("") === "" && kindOf("?x=1&kind=vulnerability") === "vulnerability" && kindOf("?kind=a%20b") === "a b", "address: the kind it carries");
  check(kindPath("upkeep") === "/health?kind=upkeep" && kindPath("") === "/health" && kindOf(kindPath("a b").slice(7)) === "a b", "…and the address of a kind, every kind none");

  check(envRoute("/health").page === "health" && envRoute("/health/").page === "health", "route: /health is the Health page");
  done("envhealth");
}

main();
