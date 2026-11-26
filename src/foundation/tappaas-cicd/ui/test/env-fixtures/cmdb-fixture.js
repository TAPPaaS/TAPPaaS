// cmdb-fixture.js — an Environment CMDB's read API from cmdb.json, for
// env-fixture-server.sh (development only): /v1/health, /v1/classes,
// /v1/query, /v1/objects/<id>[/history]. Any bearer token is taken.
//   node cmdb-fixture.js <port>
const http = require("http");
const fs = require("fs");
const path = require("path");
const d = JSON.parse(fs.readFileSync(path.join(__dirname, "cmdb.json"), "utf8"));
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
    if (p[0] === "v1" && p[1] === "objects" && p[2]) {
      const o = d.objects.find((x) => x.id === p[2]);
      if (!o) return no(res, 404, `no object ${p[2]}`);
      if (p[3] === "history") return ok(res, d.history[o.id] ?? { id: o.id, attributes: [], relations: [], changes: [] });
      const s = d.show[o.id] ?? { attributes: { name: { value: o.name, source: o.class.split(".")[0], since: o.created } }, relations: [] };
      return ok(res, { id: o.id, class: o.class, ancestors: [o.class, "object"], name: o.name, displayName: o.displayName ?? null, drift: null, ...s });
    }
    return no(res, 404, `no ${u.pathname}`);
  });
}).listen(Number(process.argv[2]), "127.0.0.1");
