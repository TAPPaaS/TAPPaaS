// httputil.ts — the small HTTP helpers both consoles' servers share
// (server.ts, envserver.ts, jobroutes.ts).

import { IncomingMessage, ServerResponse } from "http";

export const JSON_TYPE = "application/json; charset=utf-8";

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
