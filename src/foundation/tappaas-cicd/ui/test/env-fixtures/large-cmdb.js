// large-cmdb.js — more of what cmdb.json holds, for env-fixture-server.sh
// --large (development only): a CMDB of hundreds of objects, to look at how
// the Model page's Functional CMDB folds one. Prints a cmdb.json to add to the
// fixtures' (CMDB_FIXTURE_EXTRA): people in the demo-users group, and for each
// a Jellyfin account, a Nextcloud storage, repositories and a key. The same
// every time: no clock, no chance.
//   node large-cmdb.js [people, default 50]
const base = require("./cmdb.json");
const people = Number(process.argv[2] ?? 50);
const FIRST = ["Asta", "Bo", "Carla", "David", "Ella", "Finn", "Greta", "Hugo", "Ida", "Jonas"];
const LAST = ["Berg", "Dahl", "Eriksen", "Friis", "Gade", "Juhl", "Krogh", "Lund", "Madsen", "Nygaard", "Olsen", "Poulsen"];
const at = "2026-12-01T08:00:00Z";
const named = (cls, name) => {
  const o = base.objects.find((x) => x.class === cls && x.name === name);
  if (!o) throw new Error(`cmdb.json has no ${cls} ${name}`);
  return { id: o.id, class: o.class, name: o.name };
};
const group = named("foundation.group", "demo-users");
const jellyfin = named("foundation.module", "jellyfin");
const nextcloud = named("foundation.module", "nextcloud");
const objects = [];
const relations = [];
let n = 0;
const add = (cls, name, displayName, attributes) => {
  const o = { id: `6d2f0a1e-0000-4000-8000-0001${String(++n).padStart(8, "0")}`, class: cls, name, displayName, created: at, attributes };
  objects.push(o);
  return { id: o.id, class: cls, name };
};
const join = (type, from, to, source) => relations.push({ id: 100000 + relations.length, type, from, to, attributes: {}, source, since: at, until: null });
for (let i = 0; i < people; i++) {
  const first = FIRST[i % FIRST.length];
  const last = LAST[Math.floor(i / FIRST.length) % LAST.length];
  const login = `${first}.${last}`.toLowerCase();
  const user = add("foundation.user", login, `${first} ${last}`, { displayName: `${first} ${last}`, email: `${login}@large.example`, state: "active" });
  join("member-of", user, group, "foundation-manager");
  const account = add("home.account", `jellyfin/${login}`, null, { application: "jellyfin", person: login, remote: i % 3 === 0, sessions: i % 4, downloads: i % 2 === 0 });
  join("part-of", account, jellyfin, "household-manager");
  join("held-by", account, user, "household-manager");
  const storage = add("collaboration.storage", `nextcloud/${login}`, null, { quota: 53687091200, size: (i + 1) * 104857600 });
  join("part-of", storage, nextcloud, "productivity-manager");
  join("owned-by", storage, user, "productivity-manager");
  const key = add("forge.key", `${login}/laptop`, `${first}'s laptop`, { scope: "read and write", expires: "2027-06-01" });
  join("held-by", key, user, "forge-manager");
  // Every other person keeps a second repository.
  for (const what of i % 2 ? ["notes"] : ["notes", "scripts"]) {
    const repo = add("forge.repository", `${login}-${what}`, null, { visibility: "private", size: (i + 1) * 65536 });
    join("owned-by", repo, user, "forge-manager");
    join("opens", key, repo, "forge-manager");
  }
}
process.stdout.write(`${JSON.stringify({ health: { objects: base.objects.length + objects.length }, objects, relations })}\n`);
