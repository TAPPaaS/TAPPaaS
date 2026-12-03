// oncejob.test.ts — a value shown once (lib/ts once.ts): a password link a verb
// prints as "one-time value: …" is kept out of the job's output, its record,
// the console's log and Activity, and given once to whoever ran the job.

import { chmodSync, mkdirSync, mkdtempSync, readFileSync, readdirSync, rmSync, statSync, writeFileSync } from "fs";
import { tmpdir } from "os";
import { join } from "path";
import { IncomingMessage, ServerResponse } from "http";
import { AccessConfig } from "../../src/access";
import { renderManifest } from "../../../lib/ts/src/help";
import { ONCE_PREFIX } from "../../../lib/ts/src/once";
import { HELP as IDENTITY } from "../../../manager/identity-manager/src/main";
import { resetModeOf } from "../../../manager/identity-manager/src/password";
import { Jobs } from "../../src/jobs";
import { Reads } from "../../src/reads";
import { Runner, Streamer } from "../../src/run";
import { ConsoleServer } from "../../src/server";
import { gateHeaders, testGate } from "./gate-fixture";
import { check, done } from "./check";
import { fakeSite } from "./fake-site";

const LINK = "https://id.acme.example/if/flow/recovery/?flow_token=s3cr3t-0123456789";

async function settle(): Promise<void> {
  for (let i = 0; i < 30; i++) await new Promise<void>((r) => setTimeout(r, 2));
}

async function main(): Promise<void> {
  check(resetModeOf(["--link", "--once"]) === "link" && typeof resetModeOf(["--password-stdin", "--once"]) !== "string", "identity-manager takes --once with a link, not with a typed password");
  const dir = mkdtempSync(join(tmpdir(), "console-oncejob-"));
  const state = join(dir, "state");
  mkdirSync(state);
  writeFileSync(join(dir, "identity.json"), "{}");
  const access: AccessConfig = { firewall: ["10.0.0.1"], allow: ["127.0.0.1"], setupAllow: [], tokenFile: join(dir, "tok"), identityFile: join(dir, "identity.json"), trustLocalHeaders: false, gate: testGate() };
  const site = fakeSite();
  const noSweep: Runner = async (bin, args) => (bin === "systemctl" ? { rc: 0, stdout: "ActiveState=inactive\n", stderr: "", ran: true } : site.run(bin, args));
  // The link in pieces, as a pipe may hand it over; a line that merely
  // contains the words, and one at the very end with no newline.
  let chunks: string[] = [];
  const stream: Streamer = async (_bin, _args, onOutput) => {
    for (const c of chunks) onOutput(c);
    return { rc: 0, ran: true, error: null };
  };
  const tails: string[] = [];
  const reads = new Reads({ configDir: dir, stateDir: state, run: site.run, journalDays: 7 });
  const jobs = new Jobs({ stateDir: state, configDir: dir, manifests: () => ({ byBin: new Map([["identity-manager", renderManifest(IDENTITY)]]), errors: [], loadedAt: "" }), stream, run: noSweep, onDone: (_j, tail) => tails.push(tail) });
  const logs: string[] = [];
  const srv = new ConsoleServer({ access, webDir: null, mgmtDomain: "mgmt.internal", version: "t", log: (l) => logs.push(l), home: dir }, reads, jobs);
  const call = async (url: string, who: string, body?: unknown, method = "POST") => {
    let out = "";
    const res = { statusCode: 200, headersSent: false, setHeader: () => undefined, write: () => true, end: (d?: string) => ((out = d ?? ""), true), on: () => res };
    const req = {
      method,
      url,
      headers: { ...gateHeaders(who, "installer"), "content-type": "application/json" },
      socket: { remoteAddress: "10.0.0.1", destroy: () => undefined },
      on: (ev: string, cb: (c?: unknown) => void) => {
        if (ev === "data" && body !== undefined) cb(Buffer.from(JSON.stringify(body)));
        if (ev === "end") cb();
        return req;
      },
    };
    await srv.handle(req as unknown as IncomingMessage, res as unknown as ServerResponse);
    return { status: res.statusCode, body: out };
  };

  chunks = ["valid until 2026-12-06 10:00 CET; ", "one-time: eve opens it\n", "one-ti", `me value: ${LINK.slice(0, 30)}`, `${LINK.slice(30)}\nsays one-time value: not at a line's start\n`, `${ONCE_PREFIX}second`];
  let r = await call("/api/v1/jobs", "lars", { argv: ["identity-manager", "user", "reset-password", "eve", "--link", "--once"], apply: true });
  check(r.status === 201 || r.status === 202, `the link, made as a job (${r.status} ${r.body.slice(0, 160)})`);
  const id = (JSON.parse(r.body) as { data: { id: string } }).data.id;
  await settle();
  const job = jobs.get(id)!;
  check(job.state === "done" && job.once?.held === 2 && job.once.taken === false, "…two values held for whoever ran it, the last with no newline");
  check(!job.output.includes(LINK) && !job.output.includes("second") && job.output.includes("[console] a value to show once, kept for lars alone") && job.output.includes("says one-time value: not at a line's start") && job.output.includes("valid until"), "…its output says so in their place and keeps the rest, a line that only mentions the words too");
  const records = () => readFileSync(join(state, "jobs.jsonl"), "utf8") + readdirSync(join(state, "jobs")).map((f) => readFileSync(join(state, "jobs", f), "utf8")).join("");
  const nowhere = (what: string) => !records().includes(what) && !logs.join("\n").includes(what) && !tails.join("\n").includes(what);
  check(nowhere("s3cr3t") && nowhere("second"), "…in no job record, output file, log line or finished-job tail");
  const mode = (f: string) => statSync(f).mode & 0o777;
  check(mode(join(state, "jobs.jsonl")) === 0o600 && mode(join(state, "jobs")) === 0o700 && readdirSync(join(state, "jobs")).every((f) => mode(join(state, "jobs", f)) === 0o600), "Activity and the job logs are the console's alone: 0600, their directory 0700");
  r = await call(`/api/v1/jobs/${id}`, "lars", undefined, "GET");
  const list = await call("/api/v1/jobs", "lars", undefined, "GET");
  check(r.status === 200 && !r.body.includes("s3cr3t") && !list.body.includes("s3cr3t"), "…nor in what Activity reads: the job, and the list of jobs");

  r = await call(`/api/v1/jobs/${id}/once`, "anna", {});
  check(r.status === 403 && !r.body.includes("s3cr3t"), "someone else may not take it");
  r = await call(`/api/v1/jobs/${id}/once`, "lars", {});
  check(r.status === 200 && JSON.stringify((JSON.parse(r.body) as { data: { values: string[] } }).data.values) === JSON.stringify([LINK, "second"]), "whoever ran it takes the values, whole");
  r = await call(`/api/v1/jobs/${id}/once`, "lars", {});
  check(r.status === 410 && jobs.get(id)!.once?.taken === true, "…once: a second time they are gone");
  check(nowhere("s3cr3t") && !logs.join("\n").includes(LINK), "…and taking it wrote it nowhere");

  chmodSync(join(state, "jobs.jsonl"), 0o644);
  chmodSync(join(state, "jobs", `${id}.log`), 0o644);
  new Jobs({ stateDir: state, configDir: dir, manifests: () => ({ byBin: new Map(), errors: [], loadedAt: "" }), stream, run: noSweep });
  check(mode(join(state, "jobs.jsonl")) === 0o600 && mode(join(state, "jobs", `${id}.log`)) === 0o600, "…files an older console left wider are narrowed as it starts");

  // The peer's way: the value taken for the answer, never shown again.
  chunks = [`${ONCE_PREFIX}${LINK}\n`];
  r = await call("/api/v1/jobs", "lars", { argv: ["identity-manager", "user", "reset-password", "eve", "--link", "--once"], apply: true });
  const id2 = (JSON.parse(r.body) as { data: { id: string } }).data.id;
  await settle();
  check(JSON.stringify(jobs.takeOnceFor(id2)) === JSON.stringify([LINK]) && jobs.takeOnceFor(id2) === null, "takeOnceFor (the peer's answer): the value once, then nothing");

  rmSync(dir, { recursive: true, force: true });
  done("once");
}

void main();
