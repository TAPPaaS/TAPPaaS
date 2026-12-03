// jobroutes.ts — the jobs API, shared by the site console (server.ts) and an
// Environment Console (envserver.ts, ADR-054 D7): the same jobs, the same
// preview/apply contract, the same stream.
//
//   GET  /jobs                    the jobs, the queue, whether busy, the sweep
//   GET  /jobs?bin=&verb=&limit=  the jobs of one verb
//   GET  /jobs/<id>               one job; as text/event-stream, its output as it comes
//   POST /jobs                    {argv, preview?, apply?, confirm?}: a job
//   POST /jobs/<id>/apply         apply a preview
//   POST /jobs/<id>/cancel        stop it
//   POST /jobs/<id>/once          the values it made to be shown once, to whoever ran it, once

import { IncomingMessage, ServerResponse } from "http";
import { Me, SetupState } from "./access";
import { CreateResult, Jobs, summary } from "./jobs";
import { readJsonBody, sendJson } from "./httputil";

export async function jobsApi(
  jobs: Jobs | null,
  setup: SetupState,
  log: (line: string) => void,
  method: string,
  id: string | undefined,
  sub: string | undefined,
  me: Me,
  res: ServerResponse,
  req?: IncomingMessage,
  url?: URL,
): Promise<void> {
  if (!jobs) return sendJson(res, 503, { error: "this console runs no jobs" });
  if (method === "GET" && !id) {
    const q = url?.searchParams;
    const bin = q?.get("bin") ?? null;
    const verb = q?.get("verb") ?? null;
    if (bin !== null || verb !== null) {
      const limit = Math.max(1, Math.min(500, Number(q?.get("limit") ?? "") || 500));
      const list = jobs.list().filter((j) => (bin === null || j.bin === bin) && (verb === null || j.verb === verb)).slice(0, limit);
      return sendJson(res, 200, { data: { jobs: list, queue: jobs.queued() } });
    }
    // busy: a write runs or waits, or a read runs — ui/install.sh defers the
    // service's restart on it (takeRestartMarker in jobs.ts).
    return sendJson(res, 200, { data: { jobs: jobs.list(), queue: jobs.queued(), busy: jobs.busy(), sweep: await jobs.sweep() } });
  }
  if (method === "GET" && id && !sub) {
    const job = jobs.get(id);
    if (!job) return sendJson(res, 404, { error: `no job ${id}` });
    const accept = req ? String(req.headers["accept"] ?? "") : "";
    if (!accept.includes("text/event-stream") || !req) return sendJson(res, 200, { data: job });
    return streamJob(jobs, id, req, res);
  }
  if (method !== "POST") return sendJson(res, 405, { error: "jobs: GET or POST" });
  // A write must be JSON: a cross-site form cannot send that without CORS.
  const ctype = req ? String(req.headers["content-type"] ?? "") : "";
  if (!/^application\/json\b/i.test(ctype)) return sendJson(res, 415, { error: "a job is posted as application/json" });
  let body: Record<string, unknown>;
  try {
    body = req ? await readJsonBody(req) : {};
  } catch (e) {
    return sendJson(res, 400, { error: (e as Error).message });
  }
  let r;
  if (!id) r = await jobs.create(me, setup, { argv: body.argv, preview: body.preview, apply: body.apply, confirm: body.confirm, assistant: body.assistant });
  else if (sub === "apply") r = await jobs.applyPreview(me, setup, id, { confirm: body.confirm });
  else if (sub === "cancel") r = jobs.cancel(me, setup, id);
  else if (sub === "once") {
    const t = jobs.takeOnce(me, id);
    log(`job ${id} once: ${t.values ? `shown to ${me.user}` : `refused (${t.error})`}`);
    res.setHeader("Cache-Control", "no-store");
    return sendJson(res, t.status, t.values ? { data: { values: t.values } } : { error: t.error });
  }
  else return sendJson(res, 404, { error: `jobs/${id}/${sub ?? ""}` });
  return sendJob(jobs, log, res, r);
}

export function sendJob(jobs: Jobs | null, log: (line: string) => void, res: ServerResponse, r: CreateResult): void {
  if (r.job) log(`job ${r.job.id} ${r.job.kind} ${r.job.state}${r.job.refused ? ` (${r.job.refused})` : ""}: ${r.job.argv.join(" ")}`);
  if (r.status >= 400) return sendJson(res, r.status, { error: r.error, ...(r.job ? { data: summary(r.job) } : {}), ...(r.sweep ? { sweep: r.sweep } : {}) });
  return sendJson(res, r.status, { data: r.job ? (jobs?.get(r.job.id) ?? r.job) : null }); // with its output so far
}

export function streamJob(jobs: Jobs, id: string, req: IncomingMessage, res: ServerResponse): void {
  const job = jobs.get(id)!;
  res.statusCode = 200;
  res.setHeader("Content-Type", "text/event-stream; charset=utf-8");
  res.setHeader("Cache-Control", "no-store");
  res.setHeader("X-Accel-Buffering", "no");
  const send = (event: string, data: unknown): void => {
    res.write(`event: ${event}\ndata: ${JSON.stringify(data)}\n\n`);
  };
  // What has been said so far, then what follows.
  send("job", job);
  if (job.state === "done" || job.state === "refused") {
    send("end", summary(job));
    res.end();
    return;
  }
  const off = jobs.subscribe(id, (ev) => {
    if (ev.type === "output") send("output", ev.chunk);
    else if (ev.type === "state") send("state", ev.job);
    else {
      send("end", ev.job);
      off();
      res.end();
    }
  });
  req.on("close", () => off());
}
