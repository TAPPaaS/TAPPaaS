// support.ts — `site-manager support`: support bundles, made, listed and mailed.
//
// A support bundle is one file holding what a supporter needs to look at a
// problem: the journals of the units concerned, the module test logs of the
// window, the site's state and its configuration with personal data and
// secrets removed. tappaas-support-bundle.sh packs it (and anonymizes, with
// support-anonymize.py); site-notify.sh mails it through a Proxmox node. These
// verbs are the operator's way to both; the scripts are their implementation.
//
// Bundles and their maps (original → replacement) live in the support
// directory, /var/lib/tappaas/support, mode 0600; the script keeps the newest 20.

import { existsSync, readdirSync, statSync } from "fs";
import { basename, join } from "path";
import { spawnGuarded } from "../../../lib/ts/src/exec";
import { die, info, refused } from "../../../lib/ts/src/cli";

export function supportDir(): string {
  return process.env.TAPPAAS_SUPPORT_DIR ?? "/var/lib/tappaas/support";
}
const BUNDLE_BIN = (): string => process.env.SITE_SUPPORT_BUNDLE_BIN ?? "tappaas-support-bundle.sh";
const NOTIFY_BIN = (): string => process.env.SITE_NOTIFY_BIN ?? "site-notify.sh";

// site-notify.sh mails a bundle up to this size; a larger one stays here and
// the mail says where.
export const MAX_ATTACH = 5 * 1024 * 1024;

const BUNDLE_NAME = /^tappaas-support-[A-Za-z0-9_.-]+-\d{8}-\d{6}\.tar\.gz$/;
// One plain address: what site-notify.sh accepts as a header.
export const singleAddress = (a: string): boolean => /^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$/.test(a);
// journalctl's unit names; the window is journalctl's own syntax, passed as one argument.
const UNIT_NAME = /^[A-Za-z0-9@_.:-]{1,128}$/;

export interface Bundle {
  name: string;
  path: string;
  size: number;
  made: string; // ISO 8601, from the file's time
  reason: string | null;
  units: string[];
  mailable: boolean; // small enough to attach
}

// The bundles in the support directory, newest first. The reason and units come
// from manifest.json inside each (one tar read per bundle; at most 20 are kept).
export function listBundles(dir = supportDir(), withManifest = true): Bundle[] {
  if (!existsSync(dir)) return [];
  let names: string[];
  try {
    names = readdirSync(dir).filter((n) => BUNDLE_NAME.test(n));
  } catch (e) {
    die(`support: cannot read ${dir}: ${(e as Error).message}`);
  }
  const out = names.map((name) => {
    const path = join(dir, name);
    const st = statSync(path);
    let reason: string | null = null;
    let units: string[] = [];
    if (withManifest) {
      const r = spawnGuarded("tar", ["-xzOf", path, `${name.replace(/\.tar\.gz$/, "")}/manifest.json`], { encoding: "utf8", maxBuffer: 1024 * 1024 });
      try {
        const m = JSON.parse(String(r.stdout ?? "")) as { reason?: unknown; journals?: unknown };
        if (typeof m.reason === "string") reason = m.reason;
        if (Array.isArray(m.journals)) units = m.journals.filter((u): u is string => typeof u === "string");
      } catch {
        // an unreadable manifest leaves the bundle listed without its reason
      }
    }
    return { name, path, size: st.size, made: new Date(st.mtimeMs).toISOString(), reason, units, mailable: st.size <= MAX_ATTACH };
  });
  return out.sort((a, b) => b.made.localeCompare(a.made) || b.name.localeCompare(a.name));
}

// A bundle the operator names: its file name, its path in the support
// directory, or "latest". Nothing outside the support directory.
export function resolveBundle(spec: string, dir = supportDir()): Bundle {
  const all = listBundles(dir, false);
  if (spec === "latest") {
    if (!all.length) die(`support: there is no bundle yet — make one with: site-manager support bundle --reason "<what went wrong>"`);
    return all[0];
  }
  const name = basename(spec);
  if (spec.includes("/") && spec !== join(dir, name)) die(`support: ${spec} is not in ${dir}`);
  const b = all.find((x) => x.name === name);
  if (!b) die(`support: no bundle ${name} in ${dir} (site-manager support list shows them)`);
  return b;
}

const kb = (n: number): string => (n >= 1024 * 1024 ? `${(n / 1024 / 1024).toFixed(1)} MB` : `${Math.max(1, Math.round(n / 1024))} KB`);

// Where a mail goes: --to, else the site's email; null when there is none.
function recipient(to: string | undefined, siteEmail: string | undefined): string | null {
  if (to !== undefined) {
    if (!singleAddress(to)) die(`support: --to must be one e-mail address (name@domain.tld), not '${to}'`);
    return to;
  }
  return siteEmail && singleAddress(siteEmail) ? siteEmail : null;
}

const NO_EMAIL = "the site has no email to send to: give --to <addr>, or set one with site-manager site modify --email <addr>";

export interface SupportOpts {
  sub: string | undefined;
  args: string[]; // positionals after the sub-verb
  flags: Map<string, string>;
  lists: Map<string, string[]>;
  bools: Set<string>;
  json: boolean;
  site: { email?: string; supportEmail?: string };
}

export function cmdSupport(o: SupportOpts): number {
  const dry = o.bools.has("--dry-run");
  const to = o.flags.get("--to");
  switch (o.sub) {
    case "list":
      return supportList(o.json);
    case "bundle": {
      const reason = o.flags.get("--reason");
      if (!reason) die("support bundle: --reason <text> is required: why it is made, written into the bundle");
      const units = o.lists.get("--unit") ?? [];
      for (const u of units) if (!UNIT_NAME.test(u)) die(`support bundle: '${u}' is not a systemd unit name`);
      const since = o.flags.get("--since");
      const until = o.flags.get("--until");
      if (until && !since) die("support bundle: --until needs --since");
      const mail = o.bools.has("--mail");
      if (to !== undefined && !mail) die("support bundle: --to is for --mail");
      const dest = mail ? recipient(to, o.site.email) : null;
      if (mail && !dest) (dry ? refused : die)(`support bundle --mail: ${NO_EMAIL}`);
      if (dry) {
        info("Would make a support bundle:");
        info(`  reason   ${reason}`);
        info(`  journals ${units.length ? units.join(", ") : "none named"}`);
        info(`  window   ${since ? `${since} → ${until ?? "now"}` : units.length ? `the last run of ${units[0]}` : "the last two hours"}`);
        info(`  cluster  ${o.bools.has("--no-cluster") ? "not read" : "read from a node"}`);
        info(`  into     ${supportDir()} (the newest 20 are kept)`);
        if (dest) info(`and mail it to ${dest}${o.site.supportEmail ? `, saying to forward it to ${o.site.supportEmail}` : ""}.`);
        return 0;
      }
      const args = ["--reason", reason, "--out", supportDir()];
      for (const u of units) args.push("--unit", u);
      if (since) args.push("--since", since);
      if (until) args.push("--until", until);
      if (o.bools.has("--no-cluster")) args.push("--no-cluster");
      const r = spawnGuarded(BUNDLE_BIN(), args, { encoding: "utf8", stdio: ["ignore", "pipe", "inherit"], maxBuffer: 1024 * 1024 });
      if (r.error) die(`support bundle: ${BUNDLE_BIN()} could not run: ${r.error.message}`);
      const path = String(r.stdout ?? "").trim().split("\n").pop() ?? "";
      if (r.status !== 0 || !path) die(`support bundle: no bundle was written (exit ${r.status ?? -1})`);
      info(`Support bundle: ${path}`);
      if (!mail) return 0;
      return mailBundle(resolveBundle(path), dest as string, o.flags.get("--note") ?? `Support bundle: ${reason}`, o.site.supportEmail);
    }
    case "mail": {
      const spec = o.args[0];
      if (!spec) die("support mail: name the bundle (its file name, or latest)");
      const b = resolveBundle(spec);
      const dest = recipient(to, o.site.email);
      if (!dest) (dry ? refused : die)(`support mail: ${NO_EMAIL}`);
      if (dry) {
        info(`Would mail ${b.name} (${kb(b.size)}) to ${dest}${o.site.supportEmail ? `, saying to forward it to ${o.site.supportEmail}` : ""}.`);
        if (!b.mailable) info(`It is over ${kb(MAX_ATTACH)}: the mail would say where it is instead of carrying it.`);
        return 0;
      }
      return mailBundle(b, dest as string, o.flags.get("--note") ?? "A support bundle from this site is attached.", o.site.supportEmail);
    }
    case "test": {
      const dest = recipient(to, o.site.email);
      if (!dest) (dry ? refused : die)(`support test: ${NO_EMAIL}`);
      if (dry) {
        info(`Would make a support bundle of the last update run and mail it to ${dest} with a test ALERT, then a RESOLVED that answers it.`);
        return 0;
      }
      const r = spawnGuarded(BUNDLE_BIN(), ["--test", "--to", dest as string, "--out", supportDir()], { encoding: "utf8", stdio: ["ignore", "pipe", "inherit"] });
      if (r.error) die(`support test: ${BUNDLE_BIN()} could not run: ${r.error.message}`);
      if (r.status !== 0) die(`support test: the test mail did not go out (exit ${r.status ?? -1})`);
      info(`Sent to ${dest}: a test ALERT with a support bundle, then its RESOLVED. Both should be in one thread in your mail client.`);
      return 0;
    }
    default:
      die("support: expected list, bundle, mail or test");
  }
}

function supportList(json: boolean): number {
  const all = listBundles();
  if (json) {
    console.log(JSON.stringify({ dir: supportDir(), bundles: all }, null, 2));
    return 0;
  }
  if (!all.length) {
    info(`No support bundles in ${supportDir()}.`);
    return 0;
  }
  for (const b of all) {
    info(`${b.name}  ${kb(b.size)}${b.mailable ? "" : " (too large to mail)"}  ${b.reason ?? ""}`);
  }
  return 0;
}

function mailBundle(b: Bundle, to: string, body: string, supportEmail: string | undefined): number {
  const r = spawnGuarded(NOTIFY_BIN(), ["--subject", `support bundle ${b.name}`, "--what", "support bundle", "--attach", b.path, "--to", to], {
    input: `${body}\n`,
    encoding: "utf8",
    stdio: ["pipe", "inherit", "inherit"],
  });
  if (r.error) die(`support mail: ${NOTIFY_BIN()} could not run: ${r.error.message}`);
  if (r.status !== 0) die(`support mail: no node accepted the mail (exit ${r.status ?? -1})`);
  info(`Mailed ${b.name} to ${to}${b.mailable ? "" : ` — over ${kb(MAX_ATTACH)}, so the mail says where it is instead of carrying it`}.`);
  if (!supportEmail) info("The site has no support address: set one with site-manager site modify --supportEmail <addr>, and the mail names it.");
  return 0;
}
