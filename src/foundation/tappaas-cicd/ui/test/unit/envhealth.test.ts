// envhealth.test.ts — the Environment Console's Health page (design: the
// Environment Console by relations, §10): how each module stands, what is open
// on it, the order it is listed in, the sentence at the top, and the words
// beside its name; as the site tells it and as the Environment last recorded it.

import { EnvHealthIssue, EnvHealthModule, backupWords, healthLists, healthSentence, healthWords, openItems, runWords, standingOf } from "../../web/src/envhealthmodel";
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
  const { open, quiet } = healthLists(list);
  check(open.map((m) => m.name).join() === "hass,bookstack,zigbee,immich,nextcloud", "lists: what has something open, worst first, more open first among equals");
  check(quiet.map((m) => m.name).join() === "jellyfin,odoo,vaultwarden", "…then those with nothing open, by name, a health not known among them");

  // ── the sentence at the top ────────────────────────────────────────
  check(healthSentence(list) === "4 of 8 modules need a look: 2 failing, 1 stopped, 1 with a warning; what is open on 1 other module is acknowledged; the health of 1 module is not known.", "sentence: in words, how many need a look and why, then what is acknowledged and not known");
  check(healthSentence([hass, mod("b"), mod("c")]) === "1 of 3 modules needs a look: 1 failing.", "…one needs a look");
  check(healthSentence([mod("a"), mod("b")]) === "None of the 2 modules needs a look." && healthSentence([mod("a")]) === "The environment's one module needs no look.", "…none needs a look");
  check(healthSentence([]) === "This environment has no modules yet.", "…no modules");

  // ── words beside its name ──────────────────────────────────────────
  check(runWords("running") === "running" && runWords("none") === "not a machine" && runWords("-") === "state not known", "run state in words");
  check(backupWords("covered") === "backed up" && backupWords("not-in-job") === "in no backup job" && backupWords("missing") === "no backup" && backupWords("unknown") === "backup not known", "backup in words, as the site and the record say it");
  check(healthWords(hass) === "failing" && healthWords(mod("a", { condition: cond([issue({ status: "warning", acknowledged: true })]) })) === "healthy, what is open is acknowledged" && healthWords(mod("u", { health: "unknown" })) === "health not known", "health in words");

  // ── as the Environment last recorded it ────────────────────────────
  const rec = recordedModules([
    { name: "hass", attributes: { running: "running", health: "fail", backup: "missing" }, lastSeen: "2026-11-26T01:30:12Z" },
    { name: "immich", attributes: { running: "running", health: "warn", backup: "ok" }, lastSeen: "2026-11-26T01:30:12Z" },
    { name: "jellyfin", attributes: { running: "running", health: "pass" }, lastSeen: null },
  ]);
  check(healthLists(rec).open.map((m) => m.name).join() === "hass,immich" && rec[2].backup === "unknown" && rec[0].recordedAt === "2026-11-26T01:30:12Z", "recorded: listed by the health recorded, with when");
  check(healthSentence(rec) === "2 of 3 modules need a look: 1 failing, 1 with a warning.", "…and said the same way");

  check(envRoute("/health").page === "health" && envRoute("/health/").page === "health", "route: /health is the Health page");
  done("envhealth");
}

main();
