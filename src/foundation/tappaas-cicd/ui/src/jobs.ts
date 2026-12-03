// jobs.ts — every change the console makes is a job (ADR-034 D4): the exact
// argv of a manager verb, validated against its manifest (manifest.ts, T2),
// previewed with the verb's own dry run before it may be applied (T3), run by
// one runner that serializes them and never overlaps the sweep, and recorded in
// Activity (jobs.jsonl in the state directory: who, from where, the argv, the
// preview, the exit code, how long; each job's output in jobs/<id>.log beside
// it, read on demand — the summaries are what the console holds in memory).
//
//   preview  the dry-run form (--check, --dry-run, reconcile without --apply,
//            the modify pre-gate); a verb with no dry run gets a preview that
//            runs nothing and says what the verb touches
//   apply    only from a finished preview of the same argv, within the hour;
//            or straight from the form (createApply): the job runs the dry run
//            first and goes on to apply only on a clean one, both in its record;
//            a destructive call needs the object's name typed
//   read     a verb that changes nothing (module test, node network show):
//            runs at once, beside the queue
//
// With TAPPAAS_SIMULATE=1 in the console's environment (test systems, O2 of
// docs/plans/console-gui-pipeline.md), an apply runs its preview argv instead
// and says what it would have run: the real plan, nothing changed. Its record
// has simulated: true; a verb with no dry run runs nothing, and one that takes a
// secret is refused. Previews and reads run as ever; the children inherit the
// variable, so lib/ts exec.ts and the bash lib hold any write a preview tries.
//
// Who may: access.ts mayWrite — the gate's installer, or the setup token while
// setup is open; never loopback without the gate. Two kinds of job come from
// the console's own routes, not from an argv a caller posts: a verb with a
// secret on stdin (createWithSecret, POST /secrets/<name>), and a read of the
// console's own choosing (createRead, Setup's Check, for whoever may ask it).
//
// From the assistant (ADR-034 D7): a proposed-job card posts its job (a read,
// a preview, or an apply straight from the card) with {conversation, proposal}; the proposal must be in the caller's
// own conversation with the same argv. The job then carries origin
// "assistant" and the turn that proposed it, and so does its apply. The
// assistant itself never reaches this file: only the operator's click does.

import { appendFileSync, chmodSync, existsSync, mkdirSync, readFileSync, readdirSync, renameSync, statSync, unlinkSync, writeFileSync } from "fs";
import { randomBytes } from "crypto";
import { join } from "path";
import { Me, SetupState, mayWrite } from "./access";
import { Proposal } from "./conversations";
import { Manifests, Validated, applyArgv, baseArgv, previewArgv, sameArgv, validateArgv } from "./manifest";
import { simulating } from "../../lib/ts/src/exec";
import { ONCE_PREFIX } from "../../lib/ts/src/once";
import { ManifestVerb } from "../../lib/ts/src/help";
import { Runner, StopSignal, Streamer, jobEnv } from "./run";

export type JobKind = "preview" | "apply" | "read";
export type JobState = "queued" | "running" | "done" | "refused";

export interface Job {
  id: string;
  kind: JobKind;
  state: JobState;
  who: { user: string | null; name: string | null; role: string; via: string };
  route: string;
  origin: "ui" | "assistant";
  assistant: { conversation: string; turn: number; proposal: string } | null; // the card's turn
  bin: string;
  verb: string;
  argv: string[]; // the change as asked (its base, without preview or apply flag)
  ran: string[] | null; // what ran: the dry run, the apply; null when the preview runs nothing
  preview: ManifestVerb["preview"];
  previewOf: string | null; // an apply: the preview it follows
  destructive: boolean;
  object: string; // what the typed confirmation names
  objectLabel?: string; // the object as shown, "<switch>:<port>" (#855); absent on older records
  created: string;
  started: string | null;
  ended: string | null;
  durationMs: number | null;
  exit: number | null;
  output: string;
  truncated: boolean;
  refused: string | null;
  // An apply asked without a preview of its own (createApply): the dry run it
  // ran first, the length of the output that is the dry run's, and why it
  // stopped there when it did (the apply then never ran). Absent otherwise.
  // `kind`: an apply-flag preview (reconcile without --apply) reports pending
  // changes with exit 2, which is the reason to apply; a dry-run flag exits 0
  // when the change is fine. Absent in records from before it was kept.
  previewPhase?: { ran: string[]; kind?: "apply-flag" | "dry-run-flag"; exit: number | null; durationMs: number | null; outputLength: number; stopped: string | null };
  // The console stopped (a restart) while this job ran or waited: cut off, no
  // exit code. Set when the records are read back; absent otherwise.
  interrupted?: boolean;
  // Cancelled by an operator (POST /jobs/<id>/cancel): `was` queued, it never
  // ran; running, it was stopped — the signals its process group was sent,
  // in order. Absent otherwise.
  cancelled?: { by: string | null; at: string; was: "queued" | "running"; signals: StopSignal[] };
  // TAPPAAS_SIMULATE=1: `ran` is the preview (null: nothing ran) and `wouldRun`
  // the apply it stood in for. Absent otherwise.
  simulated?: boolean;
  wouldRun?: string[];
  // Values its verb printed to be shown once (lib/ts once.ts): how many, and
  // whether whoever ran it has taken them. The values are in memory only, never
  // here or in the output. Absent when there were none.
  once?: { held: number; taken: boolean };
}

export type JobSummary = Omit<Job, "output">;

export interface SweepState {
  active: boolean;
  state: string; // systemd ActiveState
  since: string | null;
  stage: string | null; // config/.update-stage, the stage it is in
}

// The sweep (update-tappaas.service) owns the site while it runs: no job may
// start then (D4). Anything but a settled unit counts as running.
export function sweepBlocks(activeState: string): boolean {
  return ["active", "activating", "deactivating", "reloading", "refreshing"].includes(activeState.trim());
}

export function parseUnitShow(out: string): { state: string; since: string | null } {
  const kv = new Map<string, string>();
  for (const line of out.split("\n")) {
    const i = line.indexOf("=");
    if (i > 0) kv.set(line.slice(0, i), line.slice(i + 1).trim());
  }
  const since = kv.get("ActiveEnterTimestamp") ?? "";
  return { state: kv.get("ActiveState") ?? "unknown", since: since && since !== "n/a" ? since : null };
}

export function sweepMessage(s: SweepState): string {
  return `the sweep is running (update-tappaas.service ${s.state}${s.since ? ` since ${s.since}` : ""}${s.stage ? `, stage: ${s.stage}` : ""}): no job starts until it has finished`;
}

export interface JobsConfig {
  stateDir: string;
  configDir: string;
  lockFile?: string; // held while a write job runs (default <stateDir>/console-job.lock)
  manifests: () => Manifests | null;
  stream: Streamer;
  run: Runner; // for the unit's state
  now?: () => number;
  onWriteDone?: (job: JobSummary) => void; // refresh the read caches
  onDone?: (job: JobSummary, tail: string) => void; // every finished job, with its last output
  // A card's proposal in the caller's own conversation (assistant.ts).
  proposal?: (me: Me, conversation: string, proposal: string) => Proposal | null;
  log?: (line: string) => void;
  previewTtlMs?: number;
  stopGraceMs?: number; // a stopped job's time to clean up after SIGINT, before SIGTERM (default 30 s)
  // The runner has nothing left (no write running or queued, no read running):
  // the moment a deferred restart may happen (takeRestartMarker, main.ts).
  onIdle?: () => void;
  group?: string; // the console's group, named when a write is refused (default installer; an Environment Console's administrators)
  keep?: number; // summaries held in memory and kept at a rotation (default 500)
  rotateAtBytes?: number; // jobs.jsonl is rewritten with the kept summaries past this size (default 10 MiB)
}

export interface CreateRequest {
  argv: unknown;
  preview?: unknown;
  apply?: unknown; // true: the dry run, then the apply on a clean one (createApply)
  confirm?: unknown; // with apply: the typed name of a destructive call
  assistant?: unknown; // {conversation, proposal}: the card this came from
}

// The job as the runner holds it (its summary; the output is on disk, get()).
export type CreateResult = { status: number; job?: JobSummary; error?: string; sweep?: SweepState };

const MAX_OUTPUT = 1024 * 1024; // per job, on disk; the rest is dropped and the job marked truncated
const KEEP = 500; // summaries held in memory (and kept when jobs.jsonl is rotated)
const ROTATE_AT = 10 * 1024 * 1024;
const STOP_GRACE = 30_000;

// ui/install.sh, having linked a new build while a job runs, leaves this file
// in the state directory instead of restarting the service (which would kill
// the job — refresh-control-plane.sh runs from `module update tappaas-cicd`,
// a console job). So does the unit's ExecReload, which a NixOS switch runs
// when it changes the unit (reloadIfChanged, tappaas-cicd.nix). The console
// takes it when the runner is idle and exits; the unit's Restart=always
// brings up the new build under the current definition.
export const RESTART_MARKER = "restart-pending";

// The lock the runner holds while a write job runs: the sweep's prepare step
// (tappaas-self-prepare.sh) waits for it, the way the console waits for the
// sweep (D4, both directions). JSON: the job's id, argv and start, and the
// console's pid — a lock whose console is gone is stale and ignored.
export const JOB_LOCK = "console-job.lock";

export function takeRestartMarker(stateDir: string): boolean {
  const f = join(stateDir, RESTART_MARKER);
  if (!existsSync(f)) return false;
  try {
    unlinkSync(f);
  } catch {
    return false;
  }
  return true;
}

// Whether the console should exit now for a pending restart: a marker is
// there and nothing runs or waits (taking the marker when so).
export function restartDue(stateDir: string, busy: boolean): boolean {
  return !busy && takeRestartMarker(stateDir);
}

type Listener = (ev: { type: "output"; chunk: string } | { type: "state"; job: JobSummary } | { type: "end"; job: JobSummary }) => void;

export class Jobs {
  private readonly jobs: JobSummary[] = [];
  private readonly queue: JobSummary[] = [];
  private running: JobSummary | null = null;
  private readonly reads = new Set<string>(); // read jobs running beside the queue
  private readonly signals = new Map<string, (s: StopSignal) => boolean>(); // a running job's child, to stop it
  private readonly secrets = new Map<string, { input: string; timeoutMs?: number }>(); // held for a job until it has run: never recorded
  private readonly onceValues = new Map<string, string[]>(); // values to show once, until taken: never recorded
  private readonly midLine = new Map<string, string>(); // a job's output line not yet ended: "" once it cannot be a value
  private readonly listeners = new Map<string, Set<Listener>>();
  private readonly keep: number;
  private readonly rotateAt: number;
  readonly file: string;
  readonly logDir: string; // jobs/<id>.log: each job's output
  readonly lockFile: string;

  constructor(private readonly cfg: JobsConfig) {
    this.file = join(cfg.stateDir, "jobs.jsonl");
    this.logDir = join(cfg.stateDir, "jobs");
    this.lockFile = cfg.lockFile ?? join(cfg.stateDir, JOB_LOCK);
    this.keep = cfg.keep ?? KEEP;
    this.rotateAt = cfg.rotateAtBytes ?? ROTATE_AT;
    this.load();
    this.clearStaleLock();
    this.ownerOnly();
  }

  // Activity and each job's output are the console's alone (0600, the log
  // directory 0700): a job's output can say more than its page shows. Files
  // an older console made wider are narrowed as it starts.
  private ownerOnly(): void {
    const narrow = (p: string, mode: number): void => {
      try {
        chmodSync(p, mode);
      } catch {
        /* not there yet */
      }
    };
    narrow(this.file, 0o600);
    narrow(this.logDir, 0o700);
    try {
      for (const f of readdirSync(this.logDir)) if (f.endsWith(".log")) narrow(join(this.logDir, f), 0o600);
    } catch {
      /* no log directory yet */
    }
  }

  // ── the job lock the sweep waits for ────────────────────────────────

  private hold(job: JobSummary): void {
    try {
      mkdirSync(this.cfg.stateDir, { recursive: true });
      writeFileSync(this.lockFile, JSON.stringify({ id: job.id, kind: job.kind, argv: job.ran, started: job.started ?? new Date().toISOString(), pid: process.pid }) + "\n");
    } catch (e) {
      this.cfg.log?.(`could not write the job lock ${this.lockFile}: ${(e as Error).message}`);
    }
  }

  private release(): void {
    try {
      unlinkSync(this.lockFile);
    } catch {
      /* not held */
    }
  }

  // A lock left by a console that is gone (it stopped mid-job: that job is
  // recorded as cut off by load) is removed; one whose console still runs
  // (another console over this state directory) is left and said so.
  private clearStaleLock(): void {
    if (!existsSync(this.lockFile)) return;
    let pid = 0;
    try {
      pid = Number((JSON.parse(readFileSync(this.lockFile, "utf8")) as { pid?: unknown }).pid ?? 0);
    } catch {
      pid = 0;
    }
    if (pid > 0 && pid !== process.pid && alive(pid)) {
      this.cfg.log?.(`${this.lockFile} is held by pid ${pid}, which runs: left alone`);
      return;
    }
    this.release();
    this.cfg.log?.(`removed the stale job lock ${this.lockFile} (pid ${pid || "?"} is gone)`);
  }

  private now(): number {
    return (this.cfg.now ?? Date.now)();
  }

  // jobs.jsonl is append-only: a job is recorded when it starts and again
  // when it ends (older consoles wrote one line, with the output inline). The
  // last line of an id is its record. One still running or queued was cut off
  // by the console stopping: it is marked interrupted, said so in its log, and
  // recorded once more so the mark survives the next start too.
  private load(): void {
    if (!existsSync(this.file)) return;
    try {
      const byId = new Map<string, JobSummary>();
      for (const l of readFileSync(this.file, "utf8").split("\n")) {
        if (!l.trim()) continue;
        try {
          const { output: _o, ...rest } = JSON.parse(l) as Job;
          byId.delete(rest.id);
          byId.set(rest.id, rest);
        } catch {
          /* a torn line: skip it */
        }
      }
      this.jobs.push(...[...byId.values()].slice(-this.keep));
      for (const j of this.jobs) {
        if (j.state !== "running" && j.state !== "queued") continue;
        const was = j.state;
        Object.assign(j, { state: "done", interrupted: true });
        this.appendOutput(j.id, `\n[console] the console stopped while this job ${was === "running" ? "ran" : "waited"}: cut off, no exit code\n`);
        this.record(j);
        this.cfg.log?.(`job ${j.id} was ${was} when the console stopped: recorded as cut off`);
      }
    } catch (e) {
      this.cfg.log?.(`jobs.jsonl unreadable: ${(e as Error).message}`);
    }
  }

  private record(job: JobSummary): void {
    try {
      mkdirSync(this.cfg.stateDir, { recursive: true });
      appendFileSync(this.file, JSON.stringify(summary(job)) + "\n", { mode: 0o600 });
      this.rotate();
    } catch (e) {
      this.cfg.log?.(`could not record job ${job.id}: ${(e as Error).message}`);
    }
  }

  // Past rotateAt, jobs.jsonl is rewritten with the kept summaries (atomically:
  // a temp file renamed over it), and the logs of the jobs no longer kept go.
  private rotate(): void {
    let size = 0;
    try {
      size = statSync(this.file).size;
    } catch {
      return;
    }
    if (size <= this.rotateAt) return;
    const kept = this.jobs.slice(-this.keep);
    const tmp = `${this.file}.tmp`;
    writeFileSync(tmp, kept.map((j) => JSON.stringify(j) + "\n").join(""), { mode: 0o600 });
    renameSync(tmp, this.file);
    const ids = new Set(kept.map((j) => j.id));
    try {
      for (const f of readdirSync(this.logDir)) {
        if (f.endsWith(".log") && !ids.has(f.slice(0, -4))) unlinkSync(join(this.logDir, f));
      }
    } catch {
      /* no log directory yet */
    }
    this.cfg.log?.(`jobs.jsonl rotated at ${size} bytes: the last ${kept.length} jobs kept`);
  }

  // ── a job's output: jobs/<id>.log, appended as it comes, read on demand ──

  private logFile(id: string): string {
    return join(this.logDir, `${id}.log`);
  }

  private appendOutput(id: string, chunk: string): void {
    try {
      mkdirSync(this.logDir, { recursive: true, mode: 0o700 });
      appendFileSync(this.logFile(id), chunk, { mode: 0o600 });
    } catch (e) {
      this.cfg.log?.(`could not write the output of job ${id}: ${(e as Error).message}`);
    }
  }

  output(id: string): string {
    try {
      return readFileSync(this.logFile(id), "utf8");
    } catch {
      return "";
    }
  }

  // ── reads ───────────────────────────────────────────────────────────

  list(): JobSummary[] {
    return [...this.jobs].reverse();
  }

  // The job with its output (read from disk now, so a stale copy is never served).
  get(id: string): Job | null {
    const j = this.jobs.find((x) => x.id === id);
    return j ? { ...j, output: this.output(id) } : null;
  }

  queued(): string[] {
    return [...(this.running ? [this.running.id] : []), ...this.queue.map((j) => j.id)];
  }

  // Whether anything runs or waits: a restart now would cut a job off.
  busy(): boolean {
    return this.running !== null || this.queue.length > 0 || this.reads.size > 0;
  }

  private settle(): void {
    if (!this.busy()) this.cfg.onIdle?.();
  }

  subscribe(id: string, l: Listener): () => void {
    let set = this.listeners.get(id);
    if (!set) {
      set = new Set();
      this.listeners.set(id, set);
    }
    set.add(l);
    return () => set?.delete(l);
  }

  private emit(job: JobSummary, ev: Parameters<Listener>[0]): void {
    for (const l of this.listeners.get(job.id) ?? []) l(ev);
    if (ev.type === "end") this.listeners.delete(job.id);
  }

  async sweep(): Promise<SweepState> {
    const r = await this.cfg.run("systemctl", ["show", "update-tappaas.service", "--property=ActiveState,ActiveEnterTimestamp"], 10_000);
    const { state, since } = r.ran ? parseUnitShow(r.stdout) : { state: "unknown", since: null };
    let stage: string | null = null;
    const f = join(this.cfg.configDir, ".update-stage");
    try {
      if (existsSync(f) && statSync(f).isFile()) stage = readFileSync(f, "utf8").trim() || null;
    } catch {
      stage = null;
    }
    return { active: sweepBlocks(state), state, since, stage };
  }

  // ── creating ────────────────────────────────────────────────────────

  // A job's id: its start to the second, and a random suffix. The verb it runs
  // gets it as TAPPAAS_JOB_ID (jobEnv), so one taken before the verb runs
  // (a secret's, recordSecret) is the id its Activity record then has.
  newJobId(): string {
    return `${new Date(this.now()).toISOString().replace(/[-:.TZ]/g, "").slice(0, 14)}-${randomBytes(3).toString("hex")}`;
  }

  private newJob(me: Me, v: Validated, kind: JobKind, ran: string[] | null, previewOf: string | null, from: Job["assistant"] = null): JobSummary {
    const t = this.now();
    return {
      id: this.newJobId(),
      kind,
      state: "queued",
      who: { user: me.user, name: me.name, role: me.role, via: me.via },
      route: me.route,
      origin: from ? "assistant" : "ui",
      assistant: from,
      bin: v.bin,
      verb: v.verb.verb,
      argv: baseArgv(v),
      ran,
      preview: v.preview,
      previewOf,
      destructive: v.destructive,
      object: v.object,
      objectLabel: v.objectLabel,
      created: new Date(t).toISOString(),
      started: null,
      ended: null,
      durationMs: null,
      exit: null,
      truncated: false,
      refused: null,
    };
  }

  private add(job: JobSummary): void {
    this.jobs.push(job);
    if (this.jobs.length > this.keep) this.jobs.splice(0, this.jobs.length - this.keep);
  }

  private async refuseForSweep(job: JobSummary): Promise<SweepState | null> {
    const s = await this.sweep();
    if (!s.active) return null;
    job.state = "refused";
    job.refused = sweepMessage(s);
    job.ended = new Date(this.now()).toISOString();
    this.record(job);
    return s;
  }

  // POST /jobs: a preview of a change, or a read. A write without a preview
  // is refused (T3): its apply goes through applyPreview.
  async create(me: Me, setup: SetupState, req: CreateRequest): Promise<CreateResult> {
    // Who first: a caller who may not write is refused whatever it sent (T1).
    const w = mayWrite(me, setup, this.cfg.group);
    if (!w.ok) return { status: w.status, error: w.reason };
    const ms = this.cfg.manifests();
    if (!ms) return { status: 503, error: "the verb manifests are still loading" };
    const v = validateArgv(ms, req.argv);
    if (!v.ok) return { status: 400, error: v.reason };
    const card = this.card(me, req.assistant, baseArgv(v));
    if (typeof card === "string") return { status: 400, error: card };
    if (v.read) return this.startRead(me, v, card);
    if (req.apply === true) return this.createApply(me, setup, v, card, req.confirm);
    if (req.preview !== true) {
      return { status: 409, error: "a change is previewed first: POST /jobs {argv, preview: true}, then POST /jobs/<id>/apply; or {argv, apply: true}, which runs the preview first" };
    }
    const job = this.newJob(me, v, "preview", previewArgv(v), null, card);
    this.add(job);
    const s = await this.refuseForSweep(job);
    if (s) return { status: 409, job, error: job.refused ?? "", sweep: s };
    if (job.ran === null) {
      // No dry run: the preview is the command and what the verb touches.
      const t = new Date(this.now()).toISOString();
      const touches = v.preview.kind === "none" ? v.preview.touches : "";
      this.appendOutput(
        job.id,
        `${v.bin} ${v.verb.verb} has no dry run.\n` +
          (touches ? `It ${touches}.\n` : "") +
          `Apply runs exactly:\n  ${shellQuote(applyArgv(v))}\n`,
      );
      Object.assign(job, { state: "done", started: t, ended: t, durationMs: 0, exit: 0 });
      this.record(job);
      return { status: 201, job };
    }
    this.enqueue(job);
    return { status: 201, job };
  }

  private startRead(me: Me, v: Validated, card: Job["assistant"]): CreateResult {
    const job = this.newJob(me, v, "read", [v.bin, ...v.args], null, card);
    this.add(job);
    this.reads.add(job.id);
    void this.execute(job).finally(() => {
      this.reads.delete(job.id);
      this.settle();
    });
    return { status: 201, job };
  }

  // A read the console itself asks for (Setup's Check: the foundation modules'
  // tests): `argv` is the route's, never a caller's, so this has that route's
  // rights, not a job's. Anything but a read is refused.
  createRead(me: Me, argv: string[]): CreateResult {
    const ms = this.cfg.manifests();
    if (!ms) return { status: 503, error: "the verb manifests are still loading" };
    const v = validateArgv(ms, argv);
    if (!v.ok) return { status: 400, error: v.reason };
    if (!v.read) return { status: 409, error: `${argv.join(" ")} is not a read` };
    return this.startRead(me, v, null);
  }

  // The card a job came from, checked: the proposal is in the caller's own
  // conversation and proposed exactly this argv. A string is the refusal.
  private card(me: Me, ref: unknown, argv: string[]): Job["assistant"] | string {
    if (ref === undefined || ref === null) return null;
    const r = ref as { conversation?: unknown; proposal?: unknown };
    if (typeof r !== "object" || typeof r.conversation !== "string" || typeof r.proposal !== "string") return "assistant: {conversation, proposal}";
    const p = this.cfg.proposal?.(me, r.conversation, r.proposal) ?? null;
    if (!p) return `no proposal ${r.proposal} in your conversation ${r.conversation}`;
    if (!sameArgv(p.argv, argv)) return `the job's argv is not the one proposal ${p.id} proposed`;
    return { conversation: r.conversation, turn: p.turn, proposal: p.id };
  }

  // POST /jobs/<id>/apply: the preview's own argv with the applying flag (T3).
  // A destructive call needs `confirm` to be the object's name (or the object
  // as shown, within its container).
  async applyPreview(me: Me, setup: SetupState, previewId: string, body: { confirm?: unknown }): Promise<CreateResult> {
    const ms = this.cfg.manifests();
    if (!ms) return { status: 503, error: "the verb manifests are still loading" };
    const p = this.get(previewId);
    if (!p || p.kind !== "preview") return { status: 404, error: `no preview ${previewId}` };
    if (p.state !== "done") return { status: 409, error: p.state === "refused" ? `the preview was refused: ${p.refused}` : "the preview has not finished" };
    if (this.now() - Date.parse(p.ended ?? p.created) > (this.cfg.previewTtlMs ?? 3600_000)) {
      return { status: 409, error: "the preview is more than an hour old: preview again" };
    }
    const v = validateArgv(ms, p.argv);
    if (!v.ok) return { status: 400, error: v.reason };
    if (!sameArgv(baseArgv(v), p.argv)) return { status: 409, error: "the preview's argv no longer validates as the same change" };
    const w = mayWrite(me, setup, this.cfg.group);
    if (!w.ok) return { status: w.status, error: w.reason };
    if (v.destructive && body.confirm !== v.object && body.confirm !== v.objectLabel) {
      return { status: 400, error: `a destructive verb: type '${v.object}' to confirm${v.objectLabel !== v.object ? ` (${v.objectLabel})` : ""}` };
    }
    const job = this.newJob(me, v, "apply", applyArgv(v), p.id, p.assistant ?? null);
    this.markSimulated(job, v);
    this.add(job);
    const s = await this.refuseForSweep(job);
    if (s) return { status: 409, job, error: job.refused ?? "", sweep: s };
    this.enqueue(job);
    return { status: 201, job };
  }

  // An apply under TAPPAAS_SIMULATE=1: its preview stands in for it.
  private markSimulated(job: JobSummary, v: Validated): void {
    if (!simulating()) return;
    Object.assign(job, { simulated: true, wouldRun: job.ran, ran: previewArgv(v) });
  }

  // POST /jobs {argv, apply: true}: Apply without a separate preview click. The
  // job runs the verb's dry run first and, when it exits clean and reports no
  // refusal, the apply in the same job (one hold of the runner: nothing runs
  // between them). A verb with no dry run applies at once, as after its
  // preview. The caller and the typed name are checked before anything runs.
  private async createApply(me: Me, setup: SetupState, v: Validated, card: Job["assistant"], confirm: unknown, secret?: { input: string; timeoutMs?: number }): Promise<CreateResult> {
    const w = mayWrite(me, setup, this.cfg.group);
    if (!w.ok) return { status: w.status, error: w.reason };
    if (v.destructive && confirm !== v.object && confirm !== v.objectLabel) {
      return { status: 400, error: `a destructive verb: type '${v.object}' to confirm${v.objectLabel !== v.object ? ` (${v.objectLabel})` : ""}` };
    }
    const job = this.newJob(me, v, "apply", applyArgv(v), null, card);
    this.markSimulated(job, v);
    const pre = previewArgv(v);
    if (pre && !job.simulated) job.previewPhase = { ran: pre, kind: v.preview.kind === "apply-flag" ? "apply-flag" : "dry-run-flag", exit: null, durationMs: null, outputLength: 0, stopped: null };
    this.add(job);
    const s = await this.refuseForSweep(job);
    if (s) return { status: 409, job, error: job.refused ?? "", sweep: s };
    if (secret) this.secrets.set(job.id, secret);
    this.enqueue(job);
    return { status: 201, job };
  }

  // POST /secrets/<name>, for a verb that takes minutes (a key stick): a job
  // like any apply, its verb the manifest's, with the secret on its stdin. The
  // secret is held in memory until the job has run, in no record; the argv
  // (which never holds it) is what Activity shows, and a verb that printed it
  // would not have it kept.
  async createWithSecret(me: Me, setup: SetupState, argv: string[], secret: { input: string; timeoutMs?: number }): Promise<CreateResult> {
    const w = mayWrite(me, setup, this.cfg.group);
    if (!w.ok) return { status: w.status, error: w.reason };
    const ms = this.cfg.manifests();
    if (!ms) return { status: 503, error: "the verb manifests are still loading" };
    const v = validateArgv(ms, argv);
    if (!v.ok) return { status: 400, error: v.reason };
    if (v.read || v.preview.kind !== "none") return { status: 409, error: `${argv.join(" ")}: a job with a secret has no dry run` };
    if (simulating()) return { status: 409, error: `simulate mode (TAPPAAS_SIMULATE=1): ${argv.join(" ")} takes a secret and has no dry run, so it is refused: nothing ran` };
    return this.createApply(me, setup, v, null, undefined, secret);
  }

  // A secret the Setup wizard wrote (secrets.ts): in Activity like any change,
  // with the keys it set and never their values. `via`: the owner's verb that
  // stored it (wlan: ap-manager ssid set-passphrase <ssid>), when not the console;
  // `id`: the one that verb ran with (newJobId, jobEnv).
  recordSecret(me: Me, name: string, file: string, keys: string[], via?: string, id?: string): Job {
    const t = new Date(this.now()).toISOString();
    const job: JobSummary = {
      id: id ?? this.newJobId(),
      kind: "apply",
      state: "done",
      who: { user: me.user, name: me.name, role: me.role, via: me.via },
      route: me.route,
      origin: "ui",
      assistant: null,
      bin: "console",
      verb: `secret ${name}`,
      argv: ["console", "secret", name],
      ran: null,
      preview: { kind: "none", touches: via ? `${via} stores it in ${file} (mode 0600)` : `writes ${file} (mode 0600)` },
      previewOf: null,
      destructive: false,
      object: name,
      created: t,
      started: t,
      ended: t,
      durationMs: 0,
      exit: 0,
      truncated: false,
      refused: null,
    };
    this.add(job);
    this.appendOutput(job.id, `${via ? `${via}: stored in ${file}` : `wrote ${file}`}: ${keys.join(", ")} (values are never recorded or shown)\n`);
    this.record(job);
    return this.get(job.id)!;
  }

  // ── cancelling ──────────────────────────────────────────────────────

  // POST /jobs/<id>/cancel, for whoever may write. A queued job leaves the
  // queue and never runs. A running one is stopped: SIGINT to its process
  // group, as ^C on a terminal (site-manager node add then closes its boot
  // window and drops its registration), and SIGTERM after the grace period if
  // it is still running. Either is recorded as cancelled, by whom.
  cancel(me: Me, setup: SetupState, id: string): CreateResult {
    const w = mayWrite(me, setup, this.cfg.group);
    if (!w.ok) return { status: w.status, error: w.reason };
    const job = this.jobs.find((j) => j.id === id);
    if (!job) return { status: 404, error: `no job ${id}` };
    if (job.state !== "queued" && job.state !== "running") return { status: 409, job, error: `job ${id} has ended: nothing to cancel` };
    if (job.cancelled) return { status: 202, job }; // asked already: under way
    job.cancelled = { by: me.user, at: new Date(this.now()).toISOString(), was: job.state, signals: [] };
    const who = me.user ?? me.via;
    const i = this.queue.indexOf(job);
    if (i >= 0) {
      this.queue.splice(i, 1);
      this.endCancelled(job, `\n[console] cancelled by ${who} while queued: it never ran\n`);
      this.settle();
      return { status: 200, job };
    }
    // Taken from the queue, its sweep check still under way: pump ends it.
    if (job.state === "queued") return { status: 202, job };
    this.cfg.log?.(`job ${job.id} stopped by ${who}: ${(job.ran ?? job.argv).join(" ")}`);
    this.appendOutput(job.id, `\n[console] stopped by ${who}: SIGINT to its process group\n`);
    this.signal(job, "SIGINT");
    const t = setTimeout(() => {
      if (job.state !== "running") return;
      this.appendOutput(job.id, `\n[console] still running ${Math.round((this.cfg.stopGraceMs ?? STOP_GRACE) / 1000)} s after SIGINT: SIGTERM\n`);
      this.signal(job, "SIGTERM");
    }, this.cfg.stopGraceMs ?? STOP_GRACE);
    (t as { unref?: () => void }).unref?.(); // never holds the console up on its own
    return { status: 202, job };
  }

  // ── values shown once ───────────────────────────────────────────────

  // POST /jobs/<id>/once: the values the job's verb printed to be shown once,
  // to the person who ran it and only once; then they are gone.
  takeOnce(me: Me, id: string): { status: number; values?: string[]; error?: string } {
    const job = this.jobs.find((j) => j.id === id);
    if (!job) return { status: 404, error: `no job ${id}` };
    if (!job.once) return { status: 404, error: `job ${id} has no value to show once` };
    if (!me.user || me.user !== job.who.user) return { status: 403, error: `only ${job.who.user ?? "whoever ran it"} sees what job ${id} made` };
    const values = this.takeOnceFor(id);
    if (!values) return { status: 410, error: job.state === "done" ? "it was shown once already, or the console restarted since: make a new one" : `job ${id} is still running` };
    return { status: 200, values };
  }

  /** The values held for a job, taken: the peer hands them on in its answer. */
  takeOnceFor(id: string): string[] | null {
    const job = this.jobs.find((j) => j.id === id);
    const values = this.onceValues.get(id);
    if (!job || job.state !== "done" || !values) return null;
    this.onceValues.delete(id);
    job.once = { held: values.length, taken: true };
    this.record(job);
    return values;
  }

  // A chunk of a job's output with each line that is a value to show once held
  // back and said in words. A line not yet ended that may become one waits for
  // its end; one that cannot is written as it comes.
  private holdOnce(job: JobSummary, chunk: string, end = false): string {
    const pending = this.midLine.get(job.id);
    this.midLine.delete(job.id);
    let text = chunk;
    let out = "";
    if (pending === "") { // inside a line already written: not a value
      const nl = text.indexOf("\n");
      if (nl < 0) {
        if (!end) this.midLine.set(job.id, "");
        return text;
      }
      out = text.slice(0, nl + 1);
      text = text.slice(nl + 1);
    } else if (pending) text = pending + text;
    let start = 0;
    for (let nl = text.indexOf("\n"); nl >= 0; nl = text.indexOf("\n", start)) {
      out += this.onceOf(job, text.slice(start, nl + 1));
      start = nl + 1;
    }
    const rest = text.slice(start);
    if (!rest) return out;
    if (end) return out + this.onceOf(job, rest);
    if (ONCE_PREFIX.startsWith(rest) || rest.startsWith(ONCE_PREFIX)) this.midLine.set(job.id, rest);
    else {
      this.midLine.set(job.id, "");
      out += rest;
    }
    return out;
  }

  private onceOf(job: JobSummary, line: string): string {
    if (!line.startsWith(ONCE_PREFIX)) return line;
    const value = line.slice(ONCE_PREFIX.length).replace(/\r?\n$/, "");
    const held = this.onceValues.get(job.id) ?? [];
    held.push(value);
    this.onceValues.set(job.id, held);
    job.once = { held: held.length, taken: false };
    return `[console] a value to show once, kept for ${job.who.user ?? "whoever ran this"} alone and not written here\n`;
  }

  // A signal for the job's child, now if it runs; one that has not spawned yet
  // (between its dry run and its apply) is signalled as it spawns.
  private signal(job: JobSummary, s: StopSignal): void {
    job.cancelled?.signals.push(s);
    this.record(job);
    this.emit(job, { type: "state", job: summary(job) }); // its watchers see it stopping
    this.signals.get(job.id)?.(s);
  }

  private endCancelled(job: JobSummary, note: string): void {
    const t = this.now();
    this.secrets.delete(job.id);
    Object.assign(job, { state: "done", ended: new Date(t).toISOString(), durationMs: job.started ? t - Date.parse(job.started) : null });
    this.appendOutput(job.id, note);
    this.record(job);
    this.emit(job, { type: "end", job: summary(job) });
  }

  // ── running ─────────────────────────────────────────────────────────

  private enqueue(job: JobSummary): void {
    this.queue.push(job);
    void this.pump();
  }

  // One write at a time, in order; the sweep is checked again as each starts.
  private async pump(): Promise<void> {
    if (this.running) return;
    const job = this.queue.shift();
    if (!job) return;
    this.running = job;
    try {
      const s = await this.sweep();
      if (job.cancelled) {
        this.endCancelled(job, `\n[console] cancelled by ${job.cancelled.by ?? "?"} while queued: it never ran\n`);
      } else if (s.active) {
        job.state = "refused";
        job.refused = sweepMessage(s);
        job.ended = new Date(this.now()).toISOString();
        this.record(job);
        this.emit(job, { type: "end", job: summary(job) });
      } else {
        this.hold(job);
        try {
          await this.execute(job);
        } finally {
          this.release();
        }
      }
    } finally {
      this.secrets.delete(job.id);
      this.running = null;
      void this.pump(); // takes the next job synchronously, if there is one
      this.settle();
    }
  }

  private async execute(job: JobSummary): Promise<void> {
    const t0 = this.now();
    job.state = "running";
    job.started = new Date(t0).toISOString();
    this.record(job); // the running record: a job the console stops on is visible as cut off
    this.emit(job, { type: "state", job: summary(job) });
    const out = { written: 0, tail: "" }; // the output so far (capped) and its end, for onDone
    if (job.simulated) return this.executeSimulated(job, t0, out);
    const pp = job.previewPhase;
    if (pp) {
      this.cfg.log?.(`job ${job.id} preview by ${job.who.user ?? "?"} (${job.who.via}): ${pp.ran.join(" ")}`);
      const r = await this.stream(job, pp.ran, out);
      const t = this.now();
      pp.exit = r.rc;
      pp.durationMs = t - t0;
      pp.outputLength = out.written;
      pp.stopped = job.cancelled ? `stopped by ${job.cancelled.by ?? "?"} during the dry run: nothing applied` : previewStop(r.ran, r.rc, out.tail, pp.kind === "apply-flag");
      if (pp.stopped) {
        Object.assign(job, { state: "done", exit: r.rc, ended: new Date(t).toISOString(), durationMs: t - t0 });
        this.record(job);
        this.emit(job, { type: "end", job: summary(job) });
        this.cfg.onDone?.(job, r.ran ? out.tail.replace(/\s+$/, "") : "");
        return;
      }
      this.record(job);
      this.emit(job, { type: "state", job: summary(job) });
      out.tail = "";
    }
    const argv = job.ran ?? [];
    this.cfg.log?.(`job ${job.id} ${job.kind} by ${job.who.user ?? "?"} (${job.who.via}): ${argv.join(" ")}`);
    const r = await this.stream(job, argv, out);
    const t1 = this.now();
    job.state = "done";
    job.exit = r.rc;
    job.ended = new Date(t1).toISOString();
    job.durationMs = t1 - t0;
    this.record(job);
    this.emit(job, { type: "end", job: summary(job) });
    if (job.kind === "apply") this.cfg.onWriteDone?.(job);
    this.cfg.onDone?.(job, r.ran ? out.tail.replace(/\s+$/, "") : "");
  }

  // An apply under TAPPAAS_SIMULATE=1: the line that says so, then the preview
  // in place of the apply. Clean is exit 0, a pending plan (apply-flag's exit 2)
  // included; a preview that refuses keeps its exit, as it would stop the apply.
  private async executeSimulated(job: JobSummary, t0: number, out: { written: number; tail: string }): Promise<void> {
    this.note(job, out, `simulated: would run ${shellQuote(job.wouldRun ?? job.argv)}\n`);
    let rc = 0;
    let ran = true;
    if (job.ran) {
      this.cfg.log?.(`job ${job.id} simulated by ${job.who.user ?? "?"} (${job.who.via}): ${job.ran.join(" ")}`);
      const r = await this.stream(job, job.ran, out);
      ran = r.ran;
      const stopped = previewStop(r.ran, r.rc, out.tail, job.preview.kind === "apply-flag");
      if (job.cancelled) rc = r.rc;
      else if (stopped) {
        rc = r.rc || 1;
        this.note(job, out, `simulated: ${stopped}\n`);
      }
    } else this.note(job, out, "simulated: this verb has no dry run: nothing ran\n");
    const t1 = this.now();
    Object.assign(job, { state: "done", exit: rc, ended: new Date(t1).toISOString(), durationMs: t1 - t0 });
    this.record(job);
    this.emit(job, { type: "end", job: summary(job) });
    this.cfg.onWriteDone?.(job);
    this.cfg.onDone?.(job, ran ? out.tail.replace(/\s+$/, "") : "");
  }

  // A line of the console's own in a job's output.
  private note(job: JobSummary, out: { written: number; tail: string }, line: string): void {
    out.written += line.length;
    out.tail = (out.tail + line).slice(-4096);
    this.appendOutput(job.id, line);
    this.emit(job, { type: "output", chunk: line });
  }

  // One command of a job, its output appended to the job's log (capped at
  // MAX_OUTPUT over the whole job), run with the job's id and its user in
  // TAPPAAS_JOB_ID and TAPPAAS_ACTOR (jobEnv): the CMDB change names its job.
  // A Stop asked before the child spawned reaches it as it does.
  private async stream(job: JobSummary, argv: string[], out: { written: number; tail: string }): Promise<{ rc: number; ran: boolean }> {
    const onSpawn = (signal: (s: StopSignal) => boolean): void => {
      this.signals.set(job.id, signal);
      const last = job.cancelled?.signals.at(-1);
      if (last) signal(last);
    };
    const secret = this.secrets.get(job.id);
    const word = secret?.input.replace(/\n$/, "");
    const take = (chunk: string): void => {
      if (!chunk) return;
      out.tail = (out.tail + chunk).slice(-4096);
      if (out.written < MAX_OUTPUT) {
        const part = chunk.slice(0, MAX_OUTPUT - out.written);
        out.written += part.length;
        this.appendOutput(job.id, part);
        this.emit(job, { type: "output", chunk: part });
      } else job.truncated = true;
    };
    const r = await this.cfg.stream(argv[0], argv.slice(1), (raw) => {
      take(this.holdOnce(job, word ? raw.split(word).join("…") : raw));
    }, secret?.timeoutMs, { onSpawn, env: jobEnv(job.id, job.who), input: secret?.input }).finally(() => this.signals.delete(job.id));
    take(this.holdOnce(job, "", true));
    if (!r.ran) {
      const note = `\n[console] could not run ${argv[0]}: ${r.error ?? "not found"}\n`;
      out.written += note.length;
      this.appendOutput(job.id, note);
    }
    return { rc: r.rc, ran: r.ran };
  }
}

// Why a dry run stops the apply that follows it: it did not run, it failed,
// or it refused the change (a "[refused] …" line, even with exit 0). null: go on.
// `pendingIs2`: an apply-flag preview (ap-manager, switch-manager, network-manager
// reconcile without --apply) exits 2 to say changes are pending — "Re-run with
// --apply" — which is what the apply is for; exit 1 (a device could not be read,
// the delta would be stale) still stops it.
export function previewStop(ran: boolean, rc: number, output: string, pendingIs2 = false): string | null {
  if (!ran) return "the dry run could not run";
  if (rc !== 0 && !(pendingIs2 && rc === 2)) return `the dry run refuses this change (exit ${rc}): nothing applied`;
  const m = /^\[refused\]\s*(.*)$/m.exec(output);
  return m ? `the dry run refuses this change${m[1] ? `: ${m[1]}` : ""}: nothing applied` : null;
}

function alive(pid: number): boolean {
  try {
    process.kill(pid, 0);
    return true;
  } catch (e) {
    return (e as { code?: string }).code === "EPERM"; // exists, not ours
  }
}

export function summary(j: Job | JobSummary): JobSummary {
  const { output: _o, ...rest } = j as Job;
  return rest;
}

// The argv as one would type it on tappaas-cicd (shown and copied, never run by a shell).
export function shellQuote(argv: string[]): string {
  return argv.map((a) => (/^[A-Za-z0-9_@%+=:,./-]+$/.test(a) ? a : `'${a.replace(/'/g, `'\\''`)}'`)).join(" ");
}

// Jobs that concern a module (its name as an argument), for its Activity tab.
export function jobsNaming(list: JobSummary[], name: string): JobSummary[] {
  return list.filter((j) => j.argv.slice(1).includes(name));
}
