// http.ts — calls made with curl, synchronously, as the other managers do.
// A token never goes on a command line: its header is given on stdin.

import { spawnGuarded } from "../../../lib/ts/src/exec";

export class Unreachable extends Error {}

export interface Answer {
  status: number;
  json: Record<string, unknown>;
}

function curl(args: string[], input: string, timeoutS: number): { status: number; body: string } {
  const r = spawnGuarded(process.env.TAPPAAS_LICENCE_CURL || "curl", ["-sS", "--max-time", String(timeoutS), "-w", "\n%{http_code}", ...args], { encoding: "utf8", input, maxBuffer: 4 * 1024 * 1024 });
  if (r.error) throw new Unreachable(`curl could not run: ${r.error.message}`);
  const out = r.stdout ?? "";
  const i = out.lastIndexOf("\n");
  const code = Number(out.slice(i + 1).trim());
  if (r.status !== 0 || !code) throw new Unreachable((r.stderr ?? "").trim().split("\n").pop() || `curl exited ${r.status}`);
  return { status: code, body: out.slice(0, i) };
}

export function postJson(url: string, headers: Record<string, string>, body: string, timeoutS = 30): Answer {
  const h = Object.entries({ "Content-Type": "application/json", ...headers }).flatMap(([k, v]) => ["-H", `${k}: ${v}`]);
  const r = curl(["-X", "POST", ...h, "--data-binary", "@-", url], body, timeoutS);
  let json: Record<string, unknown> = {};
  try {
    const v: unknown = JSON.parse(r.body);
    if (v && typeof v === "object" && !Array.isArray(v)) json = v as Record<string, unknown>;
  } catch {
    if (r.status < 500) json = { error: "bad-answer", message: r.body.slice(0, 200) };
  }
  return { status: r.status, json };
}

// A GET with one secret header (from stdin); the status code, or 0 when nothing answered.
export function probe(url: string, header: string): number {
  try {
    return curl(["-o", "/dev/null", "-H", "@-", url], `${header}\n`, 20).status;
  } catch {
    return 0;
  }
}
