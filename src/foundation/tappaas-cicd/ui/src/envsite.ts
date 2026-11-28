// envsite.ts — what the site knows of one of the Environment's modules, for
// the Environment Console's module page (design: env-console-relations §8).
//
// The Environment Console holds no site data and no credential of the site.
// Its only way there is the foundation-manager, a Stack manager whose read
// verbs ask the foundation peer on the mothership, which answers each
// Environment only for its own modules. Each read runs the verb through the
// console's runner (as the manager's own user) and is cached a little while,
// so a page of charts does not start a process per chart per poll.
//
// It serves the paths the site console's web code reads, so one module page
// draws in both consoles:
//
//   GET modules/<name>                    foundation-manager module show <name> --json
//   GET modules/<name>/sections           foundation-manager module sections <name> --json
//   GET performance/levels[?module=<n>]   foundation-manager module performance <n> --json, a row per module
//   GET performance/ci/<id>?range=&module=<n>
//                                         foundation-manager module performance <n> --id <id> --range <r> --json
//
// A ci read names its module (the peer checks the id against it); without
// one, the module whose levels row measures that id, from the rows read so far.

import { Runner } from "./run";
import { PerfCi, PerfLevelRow, PerfLevels, PerfRange, RANGES } from "../web/src/perftypes";

export const FOUNDATION = "foundation-manager";
const MODULE_NAME = /^[a-z0-9][a-z0-9-]{0,62}$/;
const OBJECT_ID = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i;

// How long a read stands before the next page asks again; after a failure,
// how long before it is asked again (the page says why meanwhile).
export const SITE_TTL = { module: 60_000, sections: 60_000, measured: 300_000, ci: 60_000, retry: 30_000 };

export const NO_FOUNDATION = "This environment has no foundation Stack installed, so what the site knows of its modules cannot be shown here.";

type Rec = Record<string, unknown>;

export interface EnvSiteConfig {
  run: Runner;
  installed: () => boolean; // the foundation-manager is in the stack directory
  modules: () => Promise<string[]>; // the Environment's modules, for a levels read of them all
  now?: () => number;
}

/** A verb's failure in the administrator's words: the manager's own last
 *  line (it says the site's refusal plainly), without its tag and colours. */
export function failureOf(r: { ran: boolean; rc: number; stdout: string; stderr: string }): string {
  if (!r.ran) return "The foundation Stack could not be run just now.";
  const last = (r.stderr || r.stdout).replace(/\x1b\[[0-9;]*m/g, "").trim().split("\n").filter(Boolean).pop() ?? "";
  const said = last.replace(/^\[(Error|refused)\]\s*/, "");
  // The manager says how it failed to reach the site in its own terms; the page says it plainly.
  if (/^the site could not be reached/.test(said)) return "The site could not be reached just now.";
  if (/^this environment has no certificate for the site/.test(said)) return "This environment cannot reach the site yet: its foundation Stack has no certificate for it.";
  if (!said) return `The foundation Stack stopped without saying why (exit ${r.rc}).`;
  return said.charAt(0).toUpperCase() + said.slice(1) + (/[.!?]$/.test(said) ? "" : ".");
}

export const isRange = (s: string | null): s is PerfRange => s !== null && (RANGES as string[]).includes(s);

/** One read of the site, cached: the first ask waits for it; later asks are
 *  answered from the last result while a new one runs behind once it is due.
 *  A failure is kept as the answer until it may be asked again, so a page that
 *  polls never starts a process per poll while the site cannot be reached. */
export class SiteRead<T> {
  value: T | null = null;
  private at: number | null = null;
  private error: string | null = null;
  private tried: number | null = null;
  private inflight: Promise<void> | null = null;

  constructor(
    private readonly ttlMs: number,
    private readonly load: () => Promise<T>,
    private readonly now: () => number = Date.now,
    private readonly retryMs: number = SITE_TTL.retry,
  ) {}

  async get(): Promise<Rec> {
    const t = this.now();
    const due = this.tried === null || t - this.tried >= (this.error ? this.retryMs : this.ttlMs);
    if (due && !this.inflight) {
      this.tried = t;
      this.inflight = this.load().then(
        (v) => {
          this.value = v;
          this.at = this.now();
          this.error = null;
        },
        (e: unknown) => {
          this.error = e instanceof Error ? e.message : String(e);
        },
      ).then(() => {
        this.inflight = null;
      });
    }
    if (this.value === null && this.error === null && this.inflight) await this.inflight;
    const now = this.now();
    return { data: this.value, at: this.at === null ? null : new Date(this.at).toISOString(), ageSeconds: this.at === null ? null : Math.round((now - this.at) / 1000), refreshing: this.inflight !== null, error: this.error };
  }
}

class SiteReadMap<T> {
  private readonly map = new Map<string, SiteRead<T>>();
  constructor(private readonly ttlMs: number, private readonly load: (key: string) => Promise<T>, private readonly now: () => number) {}
  of(key: string): SiteRead<T> {
    let r = this.map.get(key);
    if (!r) {
      r = new SiteRead<T>(this.ttlMs, () => this.load(key), this.now);
      this.map.set(key, r);
    }
    return r;
  }
  entries(): [string, SiteRead<T>][] {
    return [...this.map];
  }
}

export class EnvSiteReads {
  private readonly show: SiteReadMap<Rec>;
  private readonly sections: SiteReadMap<Rec[]>;
  private readonly measured: SiteReadMap<PerfLevelRow | null>;
  private readonly series: SiteReadMap<PerfCi>;
  private readonly now: () => number;

  constructor(private readonly cfg: EnvSiteConfig) {
    this.now = cfg.now ?? Date.now;
    this.show = new SiteReadMap(SITE_TTL.module, (n) => this.verb<Rec>(["module", "show", n, "--json"]).then(withSiteOnlyEmpty), this.now);
    this.sections = new SiteReadMap(SITE_TTL.sections, (n) => this.verb<Rec[]>(["module", "sections", n, "--json"]), this.now);
    this.measured = new SiteReadMap(SITE_TTL.measured, (n) => this.verb<PerfLevelRow | null>(["module", "performance", n, "--json"]), this.now);
    // key: "<module>|<id>|<range>"
    this.series = new SiteReadMap(SITE_TTL.ci, (k) => {
      const [n, id, range] = k.split("|");
      return this.verb<PerfCi>(["module", "performance", n, "--id", id, "--range", range, "--json"]);
    }, this.now);
  }

  private async verb<T>(args: string[]): Promise<T> {
    if (!this.cfg.installed()) throw new Error(NO_FOUNDATION);
    const r = await this.cfg.run(FOUNDATION, args, 90_000);
    if (!r.ran || r.rc !== 0) throw new Error(failureOf(r));
    try {
      return JSON.parse(r.stdout) as T;
    } catch {
      throw new Error("The foundation Stack's answer could not be read.");
    }
  }

  /** One read for a route, or null when the path is none of these. */
  async route(head: string | undefined, a: string | undefined, b: string | undefined, depth: number, url: URL): Promise<{ status: number; body: Rec } | null> {
    if (head === "modules" && a && (depth === 2 || (depth === 3 && b === "sections"))) {
      if (!MODULE_NAME.test(a)) return { status: 400, body: { error: "not a module name" } };
      return { status: 200, body: await (depth === 2 ? this.show : this.sections).of(a).get() };
    }
    if (head === "performance" && a === "levels" && depth === 2) {
      const one = url.searchParams.get("module");
      if (one !== null && !MODULE_NAME.test(one)) return { status: 400, body: { error: "not a module name" } };
      return { status: 200, body: await this.levels(one) };
    }
    if (head === "performance" && a === "ci" && b && depth === 3) {
      if (!OBJECT_ID.test(b)) return { status: 400, body: { error: "not an object id" } };
      const range = url.searchParams.get("range") ?? "24h";
      if (!isRange(range)) return { status: 400, body: { error: "range is 24h, 7d, 30d or 90d" } };
      const named = url.searchParams.get("module");
      if (named !== null && !MODULE_NAME.test(named)) return { status: 400, body: { error: "not a module name" } };
      let mod = named ?? this.moduleMeasuring(b);
      if (!mod) {
        // Not among the rows read so far (the console restarted under an open page): read them.
        await this.levels(null);
        mod = this.moduleMeasuring(b);
      }
      if (!mod) return { status: 200, body: { data: null, at: null, ageSeconds: null, refreshing: false, error: "None of this environment's modules is measured by this object." } };
      return { status: 200, body: await this.series.of(`${mod}|${b}|${range}`).get() };
    }
    return null;
  }

  // The rows read so far: the module whose own object or web name this is.
  private moduleMeasuring(id: string): string | null {
    for (const [name, c] of this.measured.entries()) {
      const row = c.value;
      if (row && (row.ciId === id || row.routes.some((r) => r.id === id))) return name;
    }
    return null;
  }

  private async levels(one: string | null): Promise<Rec> {
    let names: string[];
    try {
      names = one !== null ? [one] : await this.cfg.modules();
    } catch (e) {
      return { data: null, at: null, ageSeconds: null, refreshing: false, error: (e as Error).message };
    }
    const entries = await Promise.all(names.map(async (n) => [n, await this.measured.of(n).get()] as const));
    const rows = entries.flatMap(([, e]) => (e.data ? [e.data as PerfLevelRow] : []));
    const failed = entries.find(([, e]) => e.data === null && e.error);
    const ats = entries.map(([, e]) => (typeof e.at === "string" ? Date.parse(e.at) : this.now()));
    const at = Math.min(...ats, this.now());
    if (rows.length === 0 && failed) return { data: null, at: null, ageSeconds: null, refreshing: false, error: failed[1].error };
    const doc: PerfLevels = {
      site: "",
      size: "small",
      retentionDays: 0,
      retentionSet: false,
      rows,
      total: { series: 0, diskMBPerDay: 0, diskGB: 0, memoryMB: 0 },
      measuredSeries: null,
      logging: { memoryMB: null, diskGB: null, installed: false },
      verbs: { environmentLevel: false },
    };
    // A module the site could not be asked about is left out of the rows; only none at all is a failure.
    return { data: doc, at: new Date(at).toISOString(), ageSeconds: Math.round((this.now() - at) / 1000), refreshing: false, error: null };
  }
}

// The site console's page document has the site's activity and jobs, and the
// resolved config: an Environment is never told them, so they are empty here.
function withSiteOnlyEmpty(doc: Rec): Rec {
  return { ...doc, resolve: { data: null, at: null, ageSeconds: null, refreshing: false, error: null }, activity: null, jobs: [] };
}
