// fakehome.js — a stand-in for home in the offline test: answers the licence
// calls from a control file, signs with a key of its own, and serves a forge's
// repository read for the token test. Signatures are not checked here (home's
// own suite does that).
//   node fakehome.js <dist sigs.js> <dir>     writes <dir>/port and <dir>/home.pub
"use strict";
const http = require("http");
const fs = require("fs");
const path = require("path");
const S = require(process.argv[2]);
const dir = process.argv[3];
const key = S.newPrivateKey();
fs.writeFileSync(path.join(dir, "home.pub"), S.publicKeyB64(key));
const ctl = () => JSON.parse(fs.readFileSync(path.join(dir, "control.json"), "utf8"));
const log = (x) => fs.appendFileSync(path.join(dir, "calls.log"), JSON.stringify(x) + "\n");
const doc = (p) => {
  const payload = Buffer.from(JSON.stringify(p), "utf8").toString("base64url");
  return { payload, signature: S.signText(key, payload), key: S.fingerprint(key) };
};
let n = 0;
const server = http.createServer((req, res) => {
  let body = "";
  req.on("data", (c) => (body += c));
  req.on("end", () => {
    const send = (status, j) => {
      res.writeHead(status, { "Content-Type": "application/json" });
      res.end(JSON.stringify(j));
    };
    const c = ctl();
    const port = server.address().port;
    if (req.method === "GET" && req.url.startsWith("/api/v1/repos/")) {
      return send(/^token good-/.test(req.headers.authorization || "") ? 200 : 401, {});
    }
    const call = (req.url.match(/\/api\/licence\/v1\/([a-z-]+)$/) || [])[1];
    const fp = req.headers["x-tappaas-key"];
    const j = body ? JSON.parse(body) : {};
    log({ call, fp, body: j, signed: !!req.headers["x-tappaas-signature"] });
    if (c.down) {
      req.socket.destroy();
      return;
    }
    if (c.revoked) return send(403, { error: "revoked", message: "this site key is revoked: stolen", notice: doc({ v: 1, type: "revoked", key: fp, site: "acme", reason: "stolen", at: new Date().toISOString() }) });
    if (c.unknownKey && call !== "register") return send(401, { error: "unknown-key", message: "home does not know this key: register first" });
    if (call === "name-available") {
      if (c.noNameCheck) return send(404, { error: "not found" });
      return send(200, { name: j.name, available: j.name !== "taken" });
    }
    if (call === "register") {
      if (j.name === "taken") return send(409, { error: "name-taken", message: "the name taken is taken" });
      return send(200, { name: j.name, state: c.attachOnRegister ? "attached" : "pending" });
    }
    if (call === "ack") return c.ackFail ? send(500, { error: "internal", message: "try again" }) : send(200, { state: "acknowledged" });
    if (call === "rotate-key" || call === "leave") return send(200, { state: "ok" });
    if (call !== "sync") return send(404, { error: "no-such-call", message: call });
    if (c.state === "pending") return send(200, { state: "pending" });
    const now = Date.now();
    const lic = {
      v: 1, type: "licence", site: "acme", key: c.forgeKey ? "SHA256:" + "A".repeat(43) : fp,
      issued: new Date(now - (c.ageDays || 0) * 86400000).toISOString(),
      validUntil: new Date(now + ((c.validDays ?? 21) - (c.ageDays || 0)) * 86400000).toISOString(),
      line: "stable",
      products: (c.products || []).map((m) => ({ product: m, module: m, path: `solutions/${m}`, state: "active", paidUntil: "2027-12-31", scope: { site: "acme" } })),
      repositories: c.platformOnly ? [] : [{ url: `http://127.0.0.1:${port}/TAPPaaSBiz/TAPPaaSBiz`, branch: c.line || "stable" }, { url: `http://127.0.0.1:${port}/TAPPaaSBiz/TAPPaaS`, branch: c.line || "stable" }],
      accounts: { forge: "site-acme" },
    };
    // The platform's own repository on the forge, for a site on main (the move off Codeberg).
    if (c.extraRepo) lic.repositories.push({ url: `http://127.0.0.1:${port}/${c.extraRepo}`, branch: "stable" });
    if (c.platform) lic.repositories.push({ url: `http://127.0.0.1:${port}/tappaas/TAPPaaS`, branch: c.platformBranch || "main" });
    const tokens = [];
    if (c.issue) {
      n += 1;
      tokens.push({ system: "forge", host: `127.0.0.1:${port}`, account: "site-acme", name: `tok-${n}`, value: c.issue === "bad" ? `bad-${n}` : `good-${n}` });
    }
    send(200, { state: "licensed", licence: doc(lic), tokens });
  });
});
server.listen(0, "127.0.0.1", () => fs.writeFileSync(path.join(dir, "port"), String(server.address().port)));
