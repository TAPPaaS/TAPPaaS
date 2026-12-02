// git.ts — credentials per repository, never per host.
//
// For each repository URL in the licence, git is told to ask this manager,
// and to pass the path: credential.https://<host>/<org>/<repo>.helper and
// .useHttpPath. The helper answers only for exactly those paths, so another
// repository on the same forge is never answered with this site's token.

import { spawnGuarded } from "../../../lib/ts/src/exec";
import { Licence } from "./licence";

function git(args: string[]): { ok: boolean; out: string } {
  const r = spawnGuarded(process.env.TAPPAAS_LICENCE_GIT || "git", args, { encoding: "utf8" });
  return { ok: r.status === 0, out: (r.stdout ?? "").trim() };
}

// Git runs a helper that is not an absolute path as `git credential-<name>`:
// anything else is given as a shell command (`!`).
export function helperCommand(): string {
  const bin = process.env.LICENCE_MANAGER_BIN || `${process.env.TAPPAAS_BIN_DIR || "/home/tappaas/bin"}/licence-manager`;
  return bin.startsWith("/") ? `${bin} credential` : `!${bin} credential`;
}

// The forms git may ask with: the URL as the licence names it, and with .git.
export function urlForms(url: string): string[] {
  const u = url.replace(/\/+$/, "").replace(/\.git$/, "");
  return [u, `${u}.git`];
}

// An empty helper first resets the list, so a helper registered for the whole
// host (an older release's) is not asked for this repository too.
export function setHelper(url: string): void {
  for (const u of urlForms(url)) {
    git(["config", "--global", "--replace-all", `credential.${u}.helper`, ""]);
    git(["config", "--global", "--add", `credential.${u}.helper`, helperCommand()]);
    git(["config", "--global", "--replace-all", `credential.${u}.useHttpPath`, "true"]);
  }
}

export function removeHelper(url: string): void {
  for (const u of urlForms(url)) {
    git(["config", "--global", "--unset-all", `credential.${u}.helper`]);
    git(["config", "--global", "--unset-all", `credential.${u}.useHttpPath`]);
  }
}

export function helperFor(url: string): string {
  return git(["config", "--global", "--get-all", `credential.${urlForms(url)[0]}.helper`]).out.split("\n").filter(Boolean).pop() ?? "";
}

export function parseRequest(text: string): Record<string, string> {
  const out: Record<string, string> = {};
  for (const line of text.split("\n")) {
    const i = line.indexOf("=");
    if (i > 0) out[line.slice(0, i)] = line.slice(i + 1).trim();
  }
  return out;
}

// The repository of the licence a git credential request is for, or null.
export function repositoryFor(l: Licence, req: Record<string, string>): string | null {
  if (req.protocol !== "https" && !(req.protocol === "http" && process.env.TAPPAAS_LICENCE_TEST_HTTP === "1")) return null;
  const path = (req.path ?? "").replace(/^\/+/, "").replace(/\/+$/, "").replace(/\.git$/, "");
  if (!path || !req.host) return null;
  for (const r of l.repositories) {
    let u: URL;
    try {
      u = new URL(r.url);
    } catch {
      continue;
    }
    if (u.host.toLowerCase() === req.host.toLowerCase() && u.pathname.replace(/^\/+/, "").replace(/\/+$/, "").replace(/\.git$/, "") === path) return r.url;
  }
  return null;
}
