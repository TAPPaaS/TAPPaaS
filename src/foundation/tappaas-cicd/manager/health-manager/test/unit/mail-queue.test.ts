// mail-queue.test.ts — the mail-queue gate (#946): a node's Postfix holding
// mail it has not delivered for over an hour is a finding, with the reason and
// what to do about it.

import { checkMailQueue, mailHint, parseMailQueue, MAIL_STUCK_S } from "../../src/checks";
import { GATES } from "../../src/assess-sources";
import { FakeClusterClient } from "./fake-client";

let passed = 0;
let failed = 0;
function check(cond: boolean, name: string): void {
  if (cond) { passed++; console.log(`  ✓ ${name}`); }
  else { failed++; console.log(`  ✗ ${name}`); }
}

const NOW = 1_800_000_000;
const PORT25 = "connect to alt2.gmail-smtp-in.l.google.com[142.250.1.27]:25: Connection timed out";
const msg = (queue: string, ageS: number, reason?: string): string =>
  JSON.stringify({
    queue_name: queue,
    queue_id: `Q${ageS}`,
    arrival_time: NOW - ageS,
    message_size: 600,
    sender: "root@tappaas1",
    recipients: [{ address: "owner@example.org", ...(reason ? { delay_reason: reason } : {}) }],
  });

{
  const raw = [msg("deferred", 12 * 86400, PORT25), msg("deferred", 7200, PORT25), msg("deferred", 600, PORT25),
    msg("active", 9000), msg("deferred", 5000, "alias database unavailable"), "not json", ""].join("\n");
  const q = parseMailQueue(raw, NOW);
  check(q.count === 3, `only deferred mail older than an hour counts (got ${q.count})`);
  check(q.oldestS === 12 * 86400, "the oldest age is the oldest message's");
  check(q.reason === PORT25, "the reason is the one most of them give");
  check(parseMailQueue(msg("deferred", MAIL_STUCK_S - 1, PORT25), NOW).count === 0, "just under an hour: not yet");
  check(parseMailQueue("", NOW).count === 0, "an empty queue holds nothing");
}

check(mailHint(PORT25).includes("relay (smarthost)"), "port 25 timed out: points to a relay");
check(mailHint("connect to mx.example.org[2a00::1]:25: Network is unreachable").includes("port 25"), "…and so does an unreachable network on 25");
check(mailHint("alias database unavailable").includes("next cluster update rebuilds it"), "the alias database: the cluster update rebuilds it");
check(mailHint("host mx said: 451 try later").includes("postqueue -p"), "anything else: how to look at it");

{
  const c = new FakeClusterClient();
  c.nodes = ["tappaas1", "tappaas2", "tappaas3"];
  c.queues.set("tappaas1", [msg("deferred", 12 * 86400, PORT25), msg("deferred", 4000, PORT25)].join("\n"));
  c.queues.set("tappaas2", "");
  // tappaas3 does not answer
  const r = checkMailQueue(c, NOW);
  check(r.name === "mail-queue" && r.status === "warn", "stuck mail on a node warns");
  check(r.rows?.length === 1 && r.rows[0].subject?.kind === "node" && r.rows[0].subject?.name === "tappaas1", "one row, about the node that holds it");
  const t = r.rows?.[0].text ?? "";
  check(t.includes("2 mail(s) not delivered, the oldest for 12 days") && t.includes("Connection timed out") && t.includes("smarthost"),
    `the row gives the count, the age, the reason and the way out (got: ${t})`);
  check(r.judged?.length === 2, "the nodes that answered are judged; the silent one is not");
  check(r.detail.includes("notices may not reach anyone"), "the detail says what it means");
}
{
  const c = new FakeClusterClient();
  c.nodes = ["tappaas1"];
  c.queues.set("tappaas1", msg("deferred", 600, PORT25));
  const r = checkMailQueue(c, NOW);
  check(r.status === "pass" && r.detail.includes("1 node(s)"), "mail deferred for minutes: pass");
}
{
  const c = new FakeClusterClient();
  check(checkMailQueue(c, NOW).status === "skip", "no node answers: skip");
}
check(GATES["mail-queue"]?.type === "operational" && GATES["mail-queue"]?.reason === "mail-stuck", "the gate feeds an operational condition, mail-stuck");

console.log(`\n${passed} passed, ${failed} failed`);
if (failed > 0) process.exit(1);
