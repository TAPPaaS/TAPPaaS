// reconnect.ts — what to do when a request gets no answer at all (the browser
// says "NetworkError" / "Failed to fetch"). That happens after an update of
// tappaas-cicd: the console restarts, and the gate in front of it may answer
// a request with a redirect to its sign-in on another host, which a fetch
// cannot follow. A page reload goes through both; the page does it itself.
// Pure: the loop that probes and reloads is in api.ts.

// What the probe of /api/v1/status (redirect "manual") came back with.
export type Probe =
  | { kind: "none" } // no answer: the console or the proxy is still restarting
  | { kind: "redirect" } // the gate sends the browser to sign in again
  | { kind: "status"; status: number };

export type Step = "wait" | "reload" | "compare" | "give-up";

// The probe's answer, after `waitedMs` of trying. "compare": the console
// answers; whether the page is the build it serves decides the rest.
export function nextStep(p: Probe, waitedMs: number, limitMs: number): Step {
  if (p.kind === "redirect") return "reload";
  if (p.kind === "status") {
    if (p.status === 401) return "reload"; // through the gate without its token
    if (p.status >= 200 && p.status < 300) return "compare";
    if (p.status !== 502 && p.status !== 503 && p.status !== 504) return "give-up";
  }
  return waitedMs >= limitMs ? "give-up" : "wait";
}

// The build's hashed files that index.html names (/assets/index-<hash>.js).
export function buildAssets(html: string): string[] {
  return [...new Set([...html.matchAll(/\/assets\/[A-Za-z0-9._-]+\.(?:js|css)/g)].map((m) => m[0]))].sort();
}

// The page is stale when the served index.html names other files than the
// page loaded. An index without hashed files (fixture or dev server) is never stale.
export function isStale(loaded: string[], served: string[]): boolean {
  if (served.length === 0 || loaded.length === 0) return false;
  return served.join("\n") !== [...loaded].sort().join("\n");
}

// A reload at most once per `guardMs`: a reload that did not help is not repeated.
export function mayReload(lastReloadAt: number | null, now: number, guardMs: number): boolean {
  return lastReloadAt === null || now - lastReloadAt >= guardMs;
}

// A failed fetch() rejects with a TypeError; an HTTP answer resolves.
export function isNoAnswer(e: unknown): boolean {
  return e instanceof TypeError;
}
