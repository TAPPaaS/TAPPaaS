// httputil.ts — the small HTTP helpers both consoles' servers share
// (server.ts, envserver.ts, jobroutes.ts).

import { IncomingMessage, ServerResponse } from "http";
import { existsSync, readFileSync, statSync } from "fs";
import { join } from "path";

export const JSON_TYPE = "application/json; charset=utf-8";

export const TYPES: Record<string, string> = {
  html: "text/html; charset=utf-8",
  js: "text/javascript; charset=utf-8",
  css: "text/css; charset=utf-8",
  json: JSON_TYPE,
  svg: "image/svg+xml",
  png: "image/png",
  ico: "image/x-icon",
  woff2: "font/woff2",
  map: "application/json; charset=utf-8",
  txt: "text/plain; charset=utf-8",
};

// The built front end: its files, and index.html for the SPA's own routes.
export function serveStatic(web: string | null, path: string, res: ServerResponse): void {
  if (!web || !existsSync(join(web, "index.html"))) {
    res.statusCode = 503;
    res.setHeader("Content-Type", TYPES.txt);
    res.end("The console's front end is not built; the API is at /api/v1/.");
    return;
  }
  const segs = path.split("/").filter((s) => s.length > 0).map((s) => decodeURIComponent(s));
  if (segs.some((s) => s === ".." || s === "." || s.includes("/") || s.includes("\\") || s.includes("\u0000"))) {
    res.statusCode = 400;
    res.end();
    return;
  }
  let file = segs.length ? join(web, ...segs) : join(web, "index.html");
  const isFile = (f: string): boolean => {
    try {
      return statSync(f).isFile();
    } catch {
      return false;
    }
  };
  // Client-side routes (/modules/immich) are the SPA's: answer index.html.
  if (!isFile(file)) {
    if (/\.[a-z0-9]+$/i.test(segs[segs.length - 1] ?? "")) {
      res.statusCode = 404;
      res.end();
      return;
    }
    file = join(web, "index.html");
  }
  const ext = (/\.([a-z0-9]+)$/i.exec(file)?.[1] ?? "").toLowerCase();
  res.statusCode = 200;
  res.setHeader("Content-Type", TYPES[ext] ?? "application/octet-stream");
  // Vite's assets carry a content hash in their names; the page itself does not,
  // and the Assets page's earlier route (/assets, /assets/<asset>) is the page.
  const hashed = segs[0] === "assets" && file !== join(web, "index.html");
  res.setHeader("Cache-Control", hashed ? "public, max-age=31536000, immutable" : "no-cache");
  res.end(readFileSync(file));
}


export function securityHeaders(res: ServerResponse): void {
  res.setHeader("X-Content-Type-Options", "nosniff");
  res.setHeader("Referrer-Policy", "no-referrer");
  res.setHeader("X-Frame-Options", "DENY");
  // React Flow positions its nodes with inline styles; scripts come from 'self' only.
  res.setHeader(
    "Content-Security-Policy",
    "default-src 'self'; img-src 'self' data:; style-src 'self' 'unsafe-inline'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'",
  );
}

export function sendJson(res: ServerResponse, status: number, body: unknown): void {
  const s = JSON.stringify(body);
  res.statusCode = status;
  res.setHeader("Content-Type", JSON_TYPE);
  res.setHeader("Cache-Control", "no-store");
  res.end(s);
}

export function readJsonBody(req: IncomingMessage, limit = 64 * 1024): Promise<Record<string, unknown>> {
  return new Promise((resolve, reject) => {
    const parts: NodeBuffer[] = [];
    let size = 0;
    req.on("data", (c) => {
      size += c.length;
      if (size <= limit) parts.push(c);
    });
    req.on("error", (e) => reject(e));
    req.on("end", () => {
      if (size > limit) return reject(new Error("the body is larger than 64 KiB"));
      const text = Buffer.concat(parts).toString("utf8").trim();
      if (!text) return resolve({});
      try {
        const v = JSON.parse(text) as unknown;
        if (v === null || typeof v !== "object" || Array.isArray(v)) return reject(new Error("the body is not a JSON object"));
        resolve(v as Record<string, unknown>);
      } catch {
        reject(new Error("the body is not JSON"));
      }
    });
  });
}
