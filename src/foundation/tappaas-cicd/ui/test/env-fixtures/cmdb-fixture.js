// cmdb-fixture.js — an Environment CMDB's read API from cmdb.json, for
// env-fixture-server.sh (development only): /v1/health, /v1/classes,
// /v1/query, /v1/relations, /v1/objects/<id>[/history]; an object's drift from
// cmdb.json's drift. Any bearer token is taken.
// CMDB_FIXTURE_EXTRA: more cmdb.json files (colon-separated) added to it, as
// env-fixture-server.sh --with gives them: lists are joined, maps merged.
//   node cmdb-fixture.js <port>
const http = require("http");
const fs = require("fs");
const path = require("path");
const join = (a, b) =>
  Array.isArray(a) && Array.isArray(b) ? [...a, ...b]
  : a && b && typeof a === "object" && typeof b === "object" && !Array.isArray(a) && !Array.isArray(b) ? Object.fromEntries([...new Set([...Object.keys(a), ...Object.keys(b)])].map((k) => [k, k in b ? (k in a ? join(a[k], b[k]) : b[k]) : a[k]]))
  : b;
const d = (process.env.CMDB_FIXTURE_EXTRA || "").split(":").filter(Boolean)
  .reduce((acc, f) => join(acc, JSON.parse(fs.readFileSync(f, "utf8"))), JSON.parse(fs.readFileSync(path.join(__dirname, "cmdb.json"), "utf8")));
const ok = (res, data) => { res.setHeader("Content-Type", "application/json"); res.end(JSON.stringify({ ok: true, data })); };
const no = (res, code, error) => { res.statusCode = code; res.setHeader("Content-Type", "application/json"); res.end(JSON.stringify({ ok: false, error })); };
http.createServer((req, res) => {
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    const u = new URL(req.url, "http://x");
    const p = u.pathname.split("/").filter(Boolean);
    if (u.pathname === "/v1/health") return ok(res, d.health);
    if (u.pathname === "/v1/classes") return ok(res, d.classes);
    if (u.pathname === "/v1/query") {
      const q = body ? JSON.parse(body) : {};
      return ok(res, d.objects.filter((o) => !q.class || o.class === q.class));
    }
    const rels = d.relations ?? [];
    if (u.pathname === "/v1/relations") {
      const q = body ? JSON.parse(body) : {};
      return ok(res, rels.filter((r) => (!q.type || r.type === q.type) && (!q.from || r.from.id === q.from) && (!q.to || r.to.id === q.to)));
    }
    if (p[0] === "v1" && p[1] === "objects" && p[2]) {
      const o = d.objects.find((x) => x.id === p[2]);
      if (!o) return no(res, 404, `no object ${p[2]}`);
      if (p[3] === "history") return ok(res, d.history[o.id] ?? { id: o.id, attributes: [], relations: [], changes: [] });
      // Its attributes as the CMDB shows them: each with its source and since.
      const source = d.health.owners?.[o.class] ?? o.class.split(".")[0];
      const attributes = Object.fromEntries(Object.entries({ name: o.name, ...o.attributes }).map(([k, v]) => [k, { value: v, source, since: o.created }]));
      const s = d.show[o.id] ?? { attributes };
      // Its relations both ways, from the relations list.
      const relations = rels
        .filter((r) => r.from.id === o.id || r.to.id === o.id)
        .map((r) => ({ id: r.id, type: r.type, direction: r.from.id === o.id ? "out" : "in", other: r.from.id === o.id ? r.to : r.from, source: r.source, since: r.since }));
      return ok(res, { id: o.id, class: o.class, ancestors: [o.class, "object"], name: o.name, displayName: o.displayName ?? null, drift: d.drift?.[o.id] ?? null, ...s, relations });
    }
    return no(res, 404, `no ${u.pathname}`);
  });
}).listen(Number(process.argv[2]), "127.0.0.1");
