// provision.ts — `site-manager node add`: the front door for standing up a
// follow-on TAPPaaS node (docs/design/node-provisioning.md N3/N4; stage-1
// hardware-validated flow, 2026-07-07).
//
// Two entry points sharing one join pipeline:
//
//   provisionNode  `node add tappaasN` — bare machine: install it (PXE or the
//                  USB stick) first (node-provisioner's boot window), then
//                  the join pipeline.
//
//   adoptNode      `node add tappaasN --adopt <ipv4>` — a Proxmox installed by
//                  hand, at <ipv4>: verify it is that machine, then the same
//                  pipeline over ssh, which moves it to the node's mgmt IP
//                  (tappaasN → 10.0.0.<9+N>).
//
// The join pipeline (shared):
//   a. interactive: WAN + lan ports    (asked HERE, with the node's real
//                                       NICs on screen; data pools are
//                                       `node storage add`, after — ADR-037 D4)
//   b. serve repo on :8090 + node step (install.sh --join --non-interactive;
//                                       the node moves to its standard mgmt
//                                       IP mid-run, so the ssh drop is
//                                       EXPECTED — completion is polled)
//   c. /etc/hosts fix + pvecm add      (ssh trust seeded via tappaas1)
//   d. module adopt                    (the node's pvehost record, with its
//                                       storagePools — written first, then
//                                       read back for the storage entries)
//
// All remote work is plain ssh with the cicd keys (installed by the answer
// file on PXE installs; installed by bootstrap-tappaas.sh --ssh-key or by
// the operator on manual installs). Every wait has a timeout; the PXE trap
// TTL keeps the boot phase fail-safe.

import { askTerminal, spawnGuarded } from "../../../lib/ts/src/exec";
import * as fs from "fs";

import { GN, YW, CL, die, info, warn } from "../../../lib/ts/src/cli";
import { mgmtDomain } from "../../../lib/ts/src/cluster";
import { chmodGuarded, mkdirGuarded, rmGuarded, writeFileGuarded, writeJsonAtomic } from "../../../lib/ts/src/config-io";
import { clusterNode } from "../../../lib/ts/src/nodes";
import { clusterScript, defaultConfigDir } from "./config";
import { learnMac, parseSwitchPort, preparePort, printManualPortSetup, warnSeveral } from "./port";

const SERVE_UNIT = "tappaas-repo-serve";
const SERVE_PORT = 8090; // open in the cicd firewall; free while trap is down
const REPO_DIR = "/home/tappaas/TAPPaaS";
const SERVE_ROOT = "/tmp/tappaas-serve";

export interface ProvisionOpts {
  name: string;
  bootDisk?: string; // undefined => ask on the node console at boot (PXE)
  bootFilesystem?: string; // zfs (default) | ext4 — the provisioner's --boot-filesystem
  bootMirror?: string; // a second boot disk: rpool mirrored (zfs raid1), by kernel name
  macs: string[];
  wanPort?: string; // NIC for firewall-HA uplink; undefined => ask; "" => none
  lanPorts?: string; // #40: lan port(s), comma-separated; undefined => ask (empty = auto-detect)
  lanMode?: string; // active-backup | lacp, for two or more lan ports
  lanPrimary?: string; // active-backup: the port that carries traffic when up
  ttlSeconds: number;
  yes: boolean;
  noReboot?: boolean; // skip the reboot into the kernel the baseline installed
  switchPort?: string; // <switch>:<port> it is cabled to — the MAC is learned there (ADR-037 D4)
  links?: string; // corosync links "<link0>[,<link1>]" (rented servers: vSwitch, own address); undefined => the mgmt address
}

// The corosync link arguments of `pvecm add`: the mgmt address by default; on
// rented servers joined by a vSwitch, link0 the vSwitch address and link1 the
// node's own address. Pure: a reason instead of arguments when `links` is off.
const IPV4 = /^(25[0-5]|2[0-4]\d|1?\d?\d)(\.(25[0-5]|2[0-4]\d|1?\d?\d)){3}$/;
export function corosyncLinkArgs(links: string | undefined, stdIp: string): { args: string[] } | { problem: string } {
  if (links === undefined || links.trim() === "") return { args: ["--link0", stdIp] };
  const parts = links.split(",").map((p) => p.trim());
  if (parts.length > 2 || parts.some((p) => p === "")) return { problem: `--links '${links}': one or two addresses, <link0>[,<link1>]` };
  const bad = parts.find((p) => !IPV4.test(p));
  if (bad) return { problem: `--links: '${bad}' is no IPv4 address` };
  if (parts.length === 2 && parts[0] === parts[1]) return { problem: "--links: link0 and link1 are the same address" };
  return { args: parts.flatMap((p, i) => [`--link${i}`, p]) };
}

// ── boot disks named before the install ─────────────────────────────────
//
// ADR-037 D4: the boot disk and its mirror are two fields the installer matches
// against the machine's disks in its own boot — a size (2TB), a model or serial,
// "ask" (the console), or blank: the smallest SSD/NVMe disk, both of an
// identical smallest pair (mirrored). A kernel name (nvme0n1) is accepted for an
// expert, with a warning: it holds for one boot only, and NVMe names swap
// between boots (#729 §3). Pure.
const KERNEL_DISK = /^(sd[a-z]+|vd[a-z]+|xvd[a-z]+|hd[a-z]+|nvme\d+n\d+|mmcblk\d+)$/;
const BOOT_FIELD = /^[A-Za-z0-9][A-Za-z0-9 ._:-]{0,63}$/;

export function isKernelDiskName(d: string): boolean {
  return KERNEL_DISK.test(d);
}

export function bootDiskProblems(bootDisk: string | undefined, bootMirror?: string): string[] {
  const out: string[] = [];
  const disk = (bootDisk ?? "").trim() || "auto";
  const mirror = (bootMirror ?? "").trim();
  if (!BOOT_FIELD.test(disk)) out.push(`--boot-disk '${disk}': a size (2TB), a model or serial, ask, or blank for the automatic choice`);
  if (mirror && mirror !== "none") {
    if (!BOOT_FIELD.test(mirror) || mirror === "auto" || mirror === "ask") out.push(`--boot-mirror '${mirror}': a size, a model or serial, or none`);
    else if (disk === "auto" || disk === "ask") out.push("--boot-mirror needs a named --boot-disk: blank, both of an identical smallest pair are mirrored already");
    else if (mirror === disk) out.push(`--boot-mirror ${mirror} is the boot disk itself`);
  }
  return out;
}

// The warnings for fields that are valid but fragile. Pure.
export function bootDiskWarnings(bootDisk: string | undefined, bootMirror?: string): string[] {
  return [bootDisk, bootMirror].filter((d): d is string => !!d && isKernelDiskName(d))
    .map((d) => `${d} is a kernel name: it names the disk the installer's own boot calls ${d}, which need not be the one you read it on`);
}

function run(cmd: string, args: string[]): { rc: number; out: string } {
  const r = spawnGuarded(cmd, args, { encoding: "utf8", maxBuffer: 64 * 1024 * 1024 });
  if (r.error) return { rc: -1, out: r.error.message };
  return { rc: r.status ?? -1, out: `${r.stdout ?? ""}${r.stderr ?? ""}` };
}

// Streamed variant (operator watches node-provisioner/install chatter live).
function runStream(cmd: string, args: string[]): number {
  const r = spawnGuarded(cmd, args, { stdio: "inherit" });
  return r.status ?? -1;
}

function sshTo(host: string, remote: string, timeoutSec = 10): { rc: number; out: string } {
  return run("ssh", [
    "-o", `ConnectTimeout=${timeoutSec}`,
    "-o", "BatchMode=yes",
    "-o", "StrictHostKeyChecking=accept-new",
    `root@${host}`,
    remote,
  ]);
}

// bootFromDiskFirst — the entry the node just booted from (its new disk) goes
// first in the UEFI boot order. A machine set up for the install with network
// boot first would otherwise PXE on every reboot (#729 §3: the first reboot after
// the install came up in PXE). Not UEFI, or no efibootmgr: say so and go on.
export const BOOT_FIRST_CMD =
  "cur=$(efibootmgr | sed -n 's/^BootCurrent: //p'); ord=$(efibootmgr | sed -n 's/^BootOrder: //p'); " +
  "[ -n \"$cur\" ] && [ -n \"$ord\" ] || exit 3; " +
  "new=$(printf '%s\\n' \"$cur\" $(echo \"$ord\" | tr , ' ') | awk '!seen[$0]++' | paste -sd, -); " +
  "[ \"$new\" = \"$ord\" ] && { echo \"unchanged $ord\"; exit 0; }; " +
  "efibootmgr -o \"$new\" >/dev/null && echo \"set $new\"";

// Proxmox installs and runs without hardware virtualisation, but then every VM
// refuses to start ("KVM virtualisation configured, but not available") — and
// HA would still move guests there. Refused before the join; reported for a
// node that is already a member.
const KVM_CMD = "test -c /dev/kvm && echo KVM || echo NOKVM";
function kvmProblem(name: string, host: string): string {
  const r = sshTo(host, KVM_CMD, 10);
  if (r.rc !== 0 || !r.out.includes("NOKVM")) return "";
  return `${name} has no hardware virtualisation (/dev/kvm is missing): no VM can run on it. ` +
    "Enable Intel VT-x / AMD-V (SVM) in its firmware setup, boot it, and run node add again";
}

function bootFromDiskFirst(host: string): void {
  const r = sshTo(host, BOOT_FIRST_CMD, 10);
  if (r.rc === 0) info(`  ${GN}✓${CL} boot order: the installed disk first (${r.out.trim()})`);
  else warn(`  could not put the installed disk first in the boot order (not UEFI?) — check the firmware boot order so a reboot does not network-boot`);
}

// The root password node-provisioner generated for <name> (the operator's, 0600;
// older ones root-owned — read through sudo then).
export const NODE_SECRETS_DIR = "/home/tappaas/.node-secrets";
const CICD_PUBKEY = "/home/tappaas/.ssh/id_ed25519.pub";

// restoreRootKey — log in as root with the node's generated password (ssh's
// askpass reads it via sudo: it never reaches a command line, the environment
// or a file of ours) and append the cicd key to root's authorized_keys.
function restoreRootKey(name: string, host: string): boolean {
  const pw = `${NODE_SECRETS_DIR}/${name}.pw`;
  if (run("test", ["-s", pw]).rc !== 0 && run("sudo", ["-n", "test", "-s", pw]).rc !== 0) {
    warn(`  ${host} refuses our key and there is no stored password (${pw}) to put it back with`);
    return false;
  }
  let key: string;
  try { key = fs.readFileSync(CICD_PUBKEY, "utf8").trim(); } catch { return false; }
  warn(`  ${host} is up but refuses our key — putting it back with the stored root password`);
  const dir = fs.mkdtempSync("/tmp/tappaas-askpass.");
  const askpass = `${dir}/askpass`;
  writeFileGuarded(askpass, `#!/bin/sh\ncat ${pw} 2>/dev/null || exec sudo -n cat ${pw}\n`);
  chmodGuarded(askpass, 0o700);
  try {
    const r = spawnGuarded("ssh", [
      "-o", "ConnectTimeout=10", "-o", "StrictHostKeyChecking=accept-new",
      "-o", "PreferredAuthentications=password,keyboard-interactive",
      "-o", "PubkeyAuthentication=no", "-o", "NumberOfPasswordPrompts=1",
      `root@${host}`,
      'IFS= read -r k; mkdir -p -m 700 /root/.ssh; touch /root/.ssh/authorized_keys; ' +
      'grep -qxF "$k" /root/.ssh/authorized_keys || printf "%s\\n" "$k" >> /root/.ssh/authorized_keys',
    ], {
      input: `${key}\n`, encoding: "utf8", stdio: ["pipe", "pipe", "pipe"],
      env: { ...process.env, SSH_ASKPASS: askpass, SSH_ASKPASS_REQUIRE: "force", DISPLAY: process.env.DISPLAY ?? ":0" },
    });
    if (r.status === 0) {
      info(`  ${GN}✓${CL} key restored on ${host}`);
      return true;
    }
    warn(`  password login to ${host} failed too: ${(r.stderr ?? "").trim().split("\n").pop()}`);
    return false;
  } finally {
    rmGuarded(dir, { recursive: true, force: true });
  }
}

// A Ctrl-C (or a console stopping the job: the signal goes to the job's
// process group) ends the sleeping child; the waits stop there, so the boot
// window and the registration are taken back on the way out (provisionNode's
// finally). Node itself ignores SIGINT while a boot window is open — its
// handler could not run during these synchronous waits anyway.
function sleep(seconds: number): void {
  const r = spawnGuarded("sleep", [String(seconds)], {});
  if (r.signal === "SIGINT" || r.signal === "SIGTERM") die(`interrupted (${r.signal})`);
}

// Interactive prompt on the operator's terminal (sync, /dev/tty — the
// site-manager main loop is synchronous like all TS managers).
function prompt(question: string): string {
  const a = askTerminal(question);
  if (a === null) die("cannot read from the terminal (non-interactive session? pass the value as a flag)");
  return a!;
}

// Sequential step banners across whichever phases a flow runs.
function stepper(): (text: string) => void {
  let n = 0;
  return (text: string) => {
    n += 1;
    info(`\n${GN}[node add ${n}]${CL} ${text}`);
  };
}

function stdIpOf(name: string): string {
  const m = /^tappaas([1-9])$/.exec(name);
  if (!m) die(`node add: name must be tappaas1..tappaas9 (got '${name}') — the firewall reserves mgmt IPs/DNS for exactly those`);
  return `10.0.0.${9 + Number(m[1])}`;
}

function readSiteName(): string {
  try {
    const site = JSON.parse(fs.readFileSync(`${defaultConfigDir()}/site.json`, "utf8"));
    if (site.name) return String(site.name);
  } catch { /* fall through */ }
  die("cannot read site name from site.json — is this a bootstrapped cicd?");
}

// A joined node becomes a module instance: config/<name>.json, module pvehost
// (ADR-026 D4 stage 1) — the node's record, the only list of nodes there is
// (ADR-036 D6). `module adopt` does it — the same path the cluster module's
// update uses for nodes that joined before this existed — recording the pools
// named with --storage-pools, else the zpools on the node. A failure is a
// warning, never a failed join: the node is in the cluster already, and the
// next cluster update registers it anyway.
function registerNode(name: string, pools: string[], joined = false): void {
  const addr = `${name}.${mgmtDomain()}`;
  // A --pxe pool is name=layout:disk; its record keeps the name.
  const names = [...new Set(pools.map((p) => p.split("=")[0]).filter((p) => /^tank/.test(p)))];
  const args = [addr, "--wait", "0", ...(names.length ? ["--set", `storagePools=${JSON.stringify(names)}`] : [])];
  if (runStream("adopt-module.sh", args) !== 0) {
    warn(`  ${name} is not registered as a module yet — run ${YW}module-manager module adopt ${addr}${CL}, ` +
         `or let the next cluster update do it`);
    return;
  }
  // #40: the lan uplink the node step built becomes its declaration, so a
  // later drift — or a rebuild under this name — has something to go by.
  const lu = clusterScript("lan-uplink.sh");
  // Just joined: the WAN port is what this join gave it, whatever an archived
  // record under this name said.
  if (!lu || runStream(lu, ["capture", name, ...(joined ? ["--wan"] : [])]) !== 0) {
    warn(`  ${name}'s lan uplink is not recorded yet — the next cluster update records it`);
  }
}

// ADR-037 D4: the disks the node boots from, by serial, in its record — the
// members of rpool (or the disk under / on an ext4 boot). Informational; a
// failure is a warning.
function recordBootDisks(name: string, host: string): void {
  const r = sshTo(host,
    `{ zpool list -vHP rpool 2>/dev/null | awk '$1 ~ /^\\/dev\\// {print $1}'; ` +
    `[ "$(findmnt -no FSTYPE /)" = zfs ] || findmnt -no SOURCE /; } | ` +
    `while read -r d; do p=$(lsblk -no PKNAME "$d" 2>/dev/null | head -1); lsblk -dno SERIAL "/dev/\${p:-\${d#/dev/}}" 2>/dev/null; done | grep -v '^$' | sort -u`);
  const serials = r.out.split("\n").map((l) => l.trim()).filter((l) => /^[A-Za-z0-9._:-]+$/.test(l));
  const file = `${defaultConfigDir().replace(/\/$/, "")}/${name}.json`;
  if (serials.length === 0 || !fs.existsSync(file)) {
    warn(`  ${name}'s boot disks are not recorded (no serial read) — informational only`);
    return;
  }
  try {
    const rec = JSON.parse(fs.readFileSync(file, "utf8"));
    rec.bootDisks = serials;
    writeJsonAtomic(file, rec);
    info(`  ${GN}✓${CL} boot disk${serials.length > 1 ? "s (mirrored)" : ""}: ${serials.join(", ")}`);
  } catch (e) {
    warn(`  ${name}'s boot disks are not recorded: ${(e as Error).message}`);
  }
}

// ── adopt: a Proxmox already runs at the designated IP ─────────────────

export function adoptNode(o: ProvisionOpts, ip: string): void {
  const stdIp = stdIpOf(o.name);
  const step = stepper();

  step(`probing for the Proxmox installed by hand at ${ip}${ip === stdIp ? ` (designated IP of '${o.name}')` : ""}`);
  run("ssh-keygen", ["-R", ip]);
  const probe = sshTo(ip, "hostname -s; pveversion 2>/dev/null | head -1", 8);
  if (probe.rc !== 0) {
    die(`no ssh at root@${ip} — authorize the cicd key on it (root's authorized_keys); ` +
        `for a bare machine leave --adopt out: node add ${o.name} installs it`);
  }
  const [host, pve] = probe.out.trim().split("\n");
  if (host?.trim() !== o.name) die(`the machine at ${ip} calls itself '${host?.trim()}' — expected '${o.name}'; not touching it`);
  if (!pve || !pve.includes("pve-manager")) die(`${o.name} at ${ip} does not look like a Proxmox node (pveversion failed)`);
  info(`  ${GN}✓${CL} found ${o.name}: ${pve.trim()}`);

  const clustered = sshTo(ip, "pvecm status >/dev/null 2>&1 && echo IN-CLUSTER || echo STANDALONE");
  if (clustered.out.includes("IN-CLUSTER")) {
    if (ip !== stdIp) die(`${o.name} at ${ip} is already in a cluster, away from its address ${stdIp} — not moving a clustered node`);
    info(`  ${o.name} is already in a cluster — skipping straight to capture`);
    const noKvm = kvmProblem(o.name, stdIp);
    if (noKvm) warn(`  ${noKvm}`);
    step("registering the node as a pvehost module instance");
    registerNode(o.name, []);
    return;
  }

  joinAndCapture(o, ip, stdIp, step);
}

// ── PXE: bare machine, install first ────────────────────────────────────

export function provisionNode(o: ProvisionOpts): void {
  const stdIp = stdIpOf(o.name);
  const provisionDir = `${defaultConfigDir()}/provision`;
  // One install per name: a node of the cluster is not installed over, and a
  // pending registration is another node add's (running, or cut off).
  if (clusterNode(defaultConfigDir(), o.name)) {
    die(`${o.name} is already a node of this cluster — node add does not install over it ` +
        `(site-manager node delete ${o.name} first, or --adopt <ipv4> to join a Proxmox installed by hand)`);
  }
  if (fs.existsSync(`${provisionDir}/${o.name}.json`)) {
    die(`a registration for ${o.name} is pending — another node add for it runs, or one was cut off ` +
        `(node-provisioner status says which; clear a stale one with: node-provisioner unregister ${o.name})`);
  }
  const step = stepper();
  const diskProblems = bootDiskProblems(o.bootDisk, o.bootMirror);
  if (diskProblems.length > 0) die(diskProblems.join("\n"));
  for (const w of bootDiskWarnings(o.bootDisk, o.bootMirror)) warn(w);

  // Where it is cabled (ADR-037 D4): a port on a switch TAPPaaS programs is made
  // a node trunk and the MAC is learned there; elsewhere the MAC is the operator's.
  const sp = o.switchPort ? parseSwitchPort(o.switchPort) : null;
  if (o.switchPort && !sp) die(`--switch-port '${o.switchPort}': <switch>:<port>, e.g. "USW Pro XG 10 PoE:1"`);
  // No port and no MAC: no MAC pinned, the first machine that asks gets the answer.
  if (!sp && o.macs.length === 0) {
    warn(`no --switch-port and no --mac: the first machine that asks for an install answer in the next ${o.ttlSeconds}s gets ${o.name}'s ` +
         "(a cluster node never does); keep other machines from booting the installer meanwhile");
  }
  let portBefore: string[] = [];
  if (sp) {
    step(`the switch port: ${sp.switch} port ${sp.port}`);
    portBefore = preparePort(sp, o.name);
  } else {
    info("  the machine's port is configured by hand:");
    printManualPortSetup();
  }

  // register --------------------------------------------------------------
  step(`register '${o.name}' (standard mgmt IP ${stdIp})`);
  // A consumed marker from a PREVIOUS provisioning of this name would make
  // the answer-wait fire instantly — clear it before arming.
  rmGuarded(`${provisionDir}/${o.name}.json.consumed`, { force: true });
  const regArgs = ["register", o.name];
  if (o.bootDisk) regArgs.push("--boot-disk", o.bootDisk);
  if (o.bootFilesystem) regArgs.push("--boot-filesystem", o.bootFilesystem);
  if (o.bootMirror) regArgs.push("--boot-mirror", o.bootMirror);
  for (const mac of o.macs) regArgs.push("--mac", mac);
  if (runStream("node-provisioner", regArgs) !== 0) die("node-provisioner register failed");

  let installIp = stdIp;
  let answered = false;
  const ignoreInt = (): void => { /* the sleeping child takes it: see sleep() */ };
  process.on("SIGINT", ignoreInt);
  try {
    // arm the trap ------------------------------------------------------------
    step(`open the boot window (TTL ${o.ttlSeconds}s)`);
    if (runStream("sudo", ["node-provisioner", "enable", "--ttl", String(o.ttlSeconds)]) !== 0) {
      die("node-provisioner enable failed");
    }

    // wait for the answer to be served ---------------------------------------
    step("boot the machine now: from the network (UEFI network boot, e.g. F11) or the USB stick");
    if (o.bootDisk === "ask") {
      info(`  ${YW}the node's console will ask ONE question: the boot disk${CL}`);
    } else {
      info(`  the installer picks the boot disk${o.bootDisk ? ` matching '${o.bootDisk}'` : " automatically (the smallest SSD/NVMe; an identical smallest pair is mirrored)"}` +
           ` — and asks on the node's console when nothing matches`);
    }
    info(`  waiting for the installer to fetch its answer (Ctrl-C aborts; trap auto-off in ${o.ttlSeconds}s)...`);
    const consumed = `${provisionDir}/${o.name}.json.consumed`;
    const answerDeadline = Date.now() + o.ttlSeconds * 1000;
    // With --switch-port the MAC is learned while the machine netboots, and the
    // registration pinned to it before the installer asks for its answer.
    let learning = sp !== null && o.macs.length === 0;
    if (learning) info(`  watching ${sp!.switch} port ${sp!.port} for the machine's MAC...`);
    let ticks = 0;
    while (!fs.existsSync(consumed)) {
      if (Date.now() > answerDeadline) die("timed out waiting for the node to fetch its answer — trap TTL reached");
      if (learning && ticks++ % 3 === 0) {
        const got = learnMac(sp!, portBefore);
        if (got.mac) {
          learning = false;
          if (runStream("node-provisioner", [...regArgs, "--mac", got.mac]) === 0) {
            info(`  ${GN}✓${CL} the machine on ${sp!.switch} port ${sp!.port} is ${got.mac} — the registration is pinned to it`);
          } else {
            warn(`  could not pin the registration to ${got.mac} — the only pending registration still answers`);
          }
        } else if (got.several) {
          learning = false;
          warnSeveral(sp!, got.several);
        }
      }
      sleep(5);
    }
    try {
      const rec = JSON.parse(fs.readFileSync(consumed, "utf8"));
      if (rec.install_ip) installIp = String(rec.install_ip);
    } catch { /* fall back to the standard IP (MAC-pinned reservation) */ }
    answered = true;
    info(`  ${GN}✓${CL} answer served — installing; node will boot at ${installIp}`);

    // disarm ------------------------------------------------------------------
    step("install underway — closing the boot window");
    runStream("sudo", ["node-provisioner", "disable"]);

    // wait for the installed node ---------------------------------------------
    step(`waiting for ssh at ${installIp} (install + reboot, typically 5-10 min)`);
    run("ssh-keygen", ["-R", installIp]);
    const sshDeadline = Date.now() + 30 * 60 * 1000;
    let refused = 0;
    let keyTries = 0;
    for (;;) {
      const r = sshTo(installIp, "hostname", 5);
      if (r.rc === 0 && r.out.includes(o.name)) break;
      // Up, but our key is not accepted: the answer's root-ssh-keys did not
      // survive (#729 §3: a reset during first boot left authorized_keys at 0
      // bytes). A few in a row — not one during sshd's start — and the root
      // password the provisioner generated puts the key back.
      if (r.rc !== 0 && /Permission denied/.test(r.out) && ++refused >= 3 && keyTries < 2) {
        keyTries++;
        refused = 0;
        if (restoreRootKey(o.name, installIp)) continue;
      }
      if (r.rc === 0) die(`a machine at ${installIp} answers but claims '${r.out.trim()}' — expected '${o.name}'; not touching it`);
      if (Date.now() > sshDeadline) die(`timed out waiting for ssh at ${installIp} — check the node's console`);
      sleep(15);
    }
    info(`  ${GN}✓${CL} ${o.name} is up at ${installIp}`);
    bootFromDiskFirst(installIp);

    joinAndCapture(o, installIp, stdIp, step);
  } finally {
    process.off("SIGINT", ignoreInt);
    // Never leave a network-boot trap armed on ANY exit path, nor a
    // registration nothing waits for any more.
    run("sudo", ["node-provisioner", "disable"]);
    if (!answered) run("node-provisioner", ["unregister", o.name]);
  }
}

// What the node step has got to, for node add's own output (the console's
// stage 3 shows that, and the step takes minutes): from a tail of its log, each
// finished step (`… ✓ <text>`) and each one under way (`- <text>`), once.
// `shown` carries what was said over the polls. The log holds spinners, colours
// and lines of progress dots; those are not said.
export function nodeLogLines(raw: string, shown: Set<string>): string[] {
  const out: string[] = [];
  for (const row of raw.split("\n")) {
    // eslint-disable-next-line no-control-regex
    const line = (row.split("\r").pop() ?? "").replace(/\x1b\[[0-9;]*[A-Za-z]/g, "").trim();
    const done = line.lastIndexOf("✓");
    const text = (done >= 0 ? line.slice(done) : line.startsWith("- ") ? line.slice(2) : "").replace(/[.\s]+$/, "");
    if (!text || shown.has(text)) continue;
    shown.add(text);
    out.push(text.slice(0, 140));
  }
  return out;
}

// How many progress dots the log ends in: the step's own `...` is not one, so
// they follow its closing bracket or stand on their own lines.
export function nodeLogDots(raw: string): number {
  // eslint-disable-next-line no-control-regex
  const m = /(?:^|[\n)])([.\s]*)$/.exec(raw.replace(/\x1b\[[0-9;]*[A-Za-z]/g, ""));
  return m ? m[1].replace(/\s/g, "").length : 0;
}

// ── the shared join pipeline ────────────────────────────────────────────

function joinAndCapture(
  o: ProvisionOpts,
  nodeIp: string,
  stdIp: string,
  step: (text: string) => void,
): void {
  // Held in HA maintenance by the join; a site with no HA guests holds nothing.
  let held = true;
  const domain = mgmtDomain();
  const siteName = readSiteName();

  const noKvm = kvmProblem(o.name, nodeIp);
  if (noKvm) die(noKvm);

  // gather the join-time answers (with the node's real hardware) ----------
  step("join-time configuration");
  let wanPort = o.wanPort;
  if (wanPort === undefined) {
    const nics = sshTo(nodeIp, "ip -br link | grep -v '^lo'").out.trimEnd();
    info(`  NICs on ${o.name}:\n${nics.replace(/^/gm, "    ")}`);
    const nicNames = new Set(
      nics.split("\n").map((l) => l.trim().split(/\s+/)[0]).filter(Boolean));
    for (;;) {
      wanPort = prompt("  WAN NIC for firewall-HA uplink (empty = none): ");
      if (!wanPort || nicNames.has(wanPort)) break;
      // Validate against the node's REAL NICs: a typo here aborts
      // config-network deep inside the node step (stage-2 finding:
      // 'emp98s0' for enp98s0 cost a full re-run).
      warn(`  '${wanPort}' is not a NIC on ${o.name} — pick one from the list above (or empty for none)`);
    }
  }
  // #40: the lan port(s). One port is what config-network.sh auto-detects; two
  // or more bond under lan, so a port or switch failure does not take the
  // node's management, corosync and guests down with it.
  // Asked only where the WAN port is asked too: a scripted add (--wan-port,
  // --yes) keeps today's auto-detected single port.
  let lanPorts = o.lanPorts;
  if (lanPorts === undefined && o.wanPort === undefined && !o.yes) {
    const nics = sshTo(nodeIp,
      "for d in /sys/class/net/*; do [ -e $d/device ] || continue; n=${d##*/}; " +
      "printf '%-16s %s  %s  %s\\n' $n $(cat $d/address) $(cat $d/operstate) \"$(cat $d/speed 2>/dev/null || echo -)Mb/s\"; done").out.trimEnd();
    info(`  physical ports on ${o.name}:\n${nics.replace(/^/gm, "    ")}`);
    const nicNames = new Set(nics.split("\n").map((l) => l.trim().split(/\s+/)[0]).filter(Boolean));
    for (;;) {
      lanPorts = prompt("  LAN port(s), comma-separated — two to two switches for a redundant uplink (empty = auto-detect one): ");
      const bad = (lanPorts ?? "").split(",").map((p) => p.trim()).filter((p) => p && !nicNames.has(p));
      if (bad.length === 0) break;
      warn(`  ${bad.join(", ")} not a physical port on ${o.name} — pick from the list above`);
    }
    if (lanPorts && lanPorts.includes(",") && o.lanMode === undefined) {
      const m = prompt("  bond mode — active-backup (any switches, any speeds) or lacp (equal speeds, switch-side LAG) [active-backup]: ");
      o.lanMode = m || "active-backup";
    }
  }
  if (lanPorts && wanPort && lanPorts.split(",").map((p) => p.trim()).includes(wanPort)) {
    die(`${wanPort} cannot be both the WAN port and a LAN port`);
  }
  // ADR-037 D4: no data pools at the join — the boot pool carries the guests
  // until `node storage add` gives the node its pools.

  // serve the repo + run the node step -------------------------------------
  step(`node step on ${o.name} (repo served from cicd:${SERVE_PORT}, branch state = last commit)`);
  const branch = run("git", ["-C", REPO_DIR, "rev-parse", "--abbrev-ref", "HEAD"]).out.trim() || "main";
  run("rm", ["-rf", SERVE_ROOT]);
  mkdirGuarded(`${SERVE_ROOT}/${branch}`, { recursive: true });
  if (run("bash", ["-c", `git -C ${REPO_DIR} archive ${branch} | tar -x -C ${SERVE_ROOT}/${branch}`]).rc !== 0) {
    die(`git archive ${branch} failed — is ${REPO_DIR} a clean checkout?`);
  }
  run("sudo", ["systemctl", "stop", SERVE_UNIT]);
  run("sudo", ["systemctl", "reset-failed", SERVE_UNIT]);
  const py = run("bash", ["-c", "command -v python3"]).out.trim();
  if (run("sudo", ["systemd-run", "--collect", `--unit=${SERVE_UNIT}`, `--working-directory=${SERVE_ROOT}`, py, "-m", "http.server", String(SERVE_PORT)]).rc !== 0) {
    die("could not start the transient repo server");
  }
  try {
    const cicdIp = run("bash", ["-c", `ip -4 route get 10.0.0.1 | grep -oE 'src [0-9.]+' | cut -d' ' -f2`]).out.trim() || "10.0.0.183";
    const repoUrl = `http://${cicdIp}:${SERVE_PORT}/`;
    const joinArgs = [`--join`, `--non-interactive`, `--name`, siteName];
    if (wanPort) joinArgs.push("--wan-port", wanPort);
    else joinArgs.push("--no-wan"); // none: the wan bridge gets no port, not the first free one
    if (lanPorts) joinArgs.push("--lan-port", lanPorts.replace(/\s+/g, ""));
    if (o.lanMode) joinArgs.push("--lan-mode", o.lanMode);
    if (o.lanPrimary) joinArgs.push("--lan-primary", o.lanPrimary);
    const nodeCmd =
      `cd /root && curl -fsSO ${repoUrl}${branch}/src/foundation/install.sh && chmod +x install.sh && ` +
      `(./install.sh ${repoUrl} ${branch} ${joinArgs.join(" ")} > /root/tappaas-install.log 2>&1 &) && echo LAUNCHED`;
    const launch = sshTo(nodeIp, nodeCmd, 15);
    if (!launch.out.includes("LAUNCHED")) die(`could not launch the node step on ${nodeIp}: ${launch.out.trim()}`);
    info(`  node step launched (log: /root/tappaas-install.log on the node)`);
    if (nodeIp !== stdIp) info(`  the node moves to ${stdIp} mid-run — waiting for completion there...`);

    run("ssh-keygen", ["-R", stdIp]);
    run("ssh-keygen", ["-R", `${o.name}.${domain}`]);
    const joinDeadline = Date.now() + 30 * 60 * 1000;
    let completedAt = stdIp;
    const shownLog = new Set<string>();
    let dotsShown = 0;
    let dotted = false;
    for (;;) {
      // A wide tail: the success marker sits ABOVE a multi-line epilogue
      // (a 3-line window watched the epilogue forever — e2e-test finding).
      let host = stdIp;
      let r = sshTo(stdIp, "tail -50 /root/tappaas-install.log 2>/dev/null", 5);
      if (r.rc !== 0 && nodeIp !== stdIp) {
        // The IP has not moved yet — a failure BEFORE the network reshape
        // strands the log at the install IP; watch it there too so we die
        // fast instead of timing out (e2e-test finding).
        host = nodeIp;
        r = sshTo(nodeIp, "tail -50 /root/tappaas-install.log 2>/dev/null", 5);
      }
      if (r.rc === 0) {
        const lines = nodeLogLines(r.out, shownLog);
        if (lines.length && dotted) { process.stdout.write("\n"); dotted = false; }
        for (const l of lines) info(`    ${l}`);
        // The long apt step only says dots: the new ones, on one line.
        const dots = nodeLogDots(r.out);
        if (dots > dotsShown) {
          process.stdout.write(`${dotted ? "" : "    "}${".".repeat(dots - dotsShown)}`);
          dotted = true;
        }
        dotsShown = dots;
      }
      if (r.rc === 0 && /Node step complete/.test(r.out)) { completedAt = host; break; }
      if (r.rc === 0 && /✗/.test(r.out)) die(`node step FAILED on ${o.name}:\n${r.out.split("\n").slice(-8).join("\n")} — full log: ssh root@${stdIp} (or ${nodeIp}) cat /root/tappaas-install.log`);
      if (Date.now() > joinDeadline) die(`timed out waiting for the node step — check ssh root@${stdIp} tail /root/tappaas-install.log (or at ${nodeIp} if the IP never moved)`);
      sleep(15);
    }
    if (completedAt !== stdIp) {
      // Completion seen at the INSTALL ip = the step finished but the node
      // never moved to its standard IP — the network reshape failed inside
      // the node step (stage-2 finding: a WAN-port typo aborted
      // config-network and the step still reported complete).
      die(`node step completed but ${o.name} never appeared at ${stdIp} — ` +
          `the network reshape failed (check: ssh root@${completedAt} ` +
          `grep network /root/tappaas-install.log). Fix on the node with ` +
          `'~/tappaas/config-network.sh --non-interactive', then re-run ` +
          `'site-manager node add ${o.name}'.`);
    }
    info(`  ${GN}✓${CL} node step complete — ${o.name} is at its standard IP ${stdIp}`);

    // cluster join ------------------------------------------------------------
    step(`joining the Proxmox cluster via tappaas1.${domain}`);
    // The installer bakes the INSTALL ip into /etc/hosts; pvecm resolves
    // the local node from there and refuses a mismatch (stage-1 finding).
    // Normalize UNCONDITIONALLY on the hostname's line: in adopt mode
    // nodeIp === stdIp yet /etc/hosts can still carry a stale install IP
    // (bit the MS-S1 Max join — stage-2 finding).
    sshTo(stdIp, `sed -i 's/^[0-9.]\\+\\(\\s\\+${o.name}\\.\\)/${stdIp}\\1/' /etc/hosts`);
    // Seed node→tappaas1 root ssh trust (pvecm add is password-interactive
    // without it): reuse the node's keypair, authorize it on tappaas1.
    sshTo(stdIp, "[ -f /root/.ssh/id_rsa.pub ] || ssh-keygen -t rsa -b 2048 -N '' -f /root/.ssh/id_rsa >/dev/null");
    const pub = sshTo(stdIp, "cat /root/.ssh/id_rsa.pub").out.trim();
    if (!pub.startsWith("ssh-")) die(`could not read ${o.name}'s root public key`);
    const auth = sshTo(`tappaas1.${domain}`, `grep -qF '${pub.split(" ")[1].slice(0, 40)}' /root/.ssh/authorized_keys || echo '${pub}' >> /root/.ssh/authorized_keys; echo AUTHORIZED`);
    if (!auth.out.includes("AUTHORIZED")) die(`could not authorize ${o.name} on tappaas1: ${auth.out.trim()}`);
    const linkArgs = corosyncLinkArgs(o.links, stdIp);
    if ("problem" in linkArgs) die(`node add: ${linkArgs.problem}`);
    const joinCmd =
      `ssh -o BatchMode=yes -o StrictHostKeyChecking=accept-new root@tappaas1.${domain} true && ` +
      `pvecm add tappaas1.${domain} ${linkArgs.args.join(" ")} --use_ssh`;
    const joined = sshTo(stdIp, joinCmd, 15);
    if (!/successfully added node/.test(joined.out) && !/already a member/.test(joined.out)) {
      die(`pvecm add failed on ${o.name}:\n${joined.out.trim()}`);
    }
    info(`  ${GN}✓${CL} ${o.name} joined the cluster`);
    // HA must not place guests here until its pools are storage the cluster
    // knows: #729 §3 — failback migrated a guest onto the rejoined node a
    // minute after the join, before its pool existed (four aborts, then a race
    // won). Maintenance until the storage step below; on any failure it stays.
    const maint = sshTo(`tappaas1.${domain}`, `ha-manager crm-command node-maintenance enable ${o.name} 2>&1 && echo MAINT`);
    held = maint.out.includes("MAINT") || !/not tracked by HA/.test(maint.out);
    if (maint.out.includes("MAINT")) info(`  ${o.name} held in HA maintenance until its storage is registered`);
    // A site with no HA guests yet: HA tracks no node, so none can be moved here.
    else if (/not tracked by HA/.test(maint.out)) info(`  no HA guests yet — nothing can move onto ${o.name} before its pools are registered`);
    else warn(`  could not put ${o.name} in HA maintenance — HA may move guests onto it before its pools are registered`);
    // Cluster ssh/cert plumbing for the NEW member (also refreshes the
    // shared known_hosts — a REUSED node name otherwise leaves stale host
    // keys that silently break inter-node root ssh; stage-2 finding).
    sshTo(stdIp, "pvecm updatecerts >/dev/null 2>&1 || true");
  } finally {
    run("sudo", ["systemctl", "stop", SERVE_UNIT]);
  }

  // capture ------------------------------------------------------------------
  // The pvehost record first: it is the node, and it carries the pools the
  // storage registration below reads.
  step("registering the node as a pvehost module instance");
  registerNode(o.name, [], true);
  recordBootDisks(o.name, stdIp);

  // storage registration ------------------------------------------------------
  // The node's pools were CREATED pre-join (config-storage in the node
  // step), but joining replaced /etc/pve — dropping this node from every
  // pool's cluster storage nodes-list, which pvesm shows as 'disabled'
  // (stage-2 finding: tappaas2 AND the earlier tappaas4 were silently
  // missing). Re-add the node per its CAPTURED pools (its pvehost record,
  // written above from the live zpools).
  step("registering the node in its pools' cluster storage entries");
  const capturedPools = clusterNode(defaultConfigDir(), o.name)?.storagePools ?? [];
  if (capturedPools.length === 0) {
    info("  no pools captured for this node — nothing to register");
  }
  let storageOk = capturedPools.length > 0;
  for (const pool of capturedPools) {
    const r = sshTo(`tappaas1.${domain}`,
      `cur=$(sed -n "/zfspool: ${pool}\$/,/^\$/s/^\\s*nodes //p" /etc/pve/storage.cfg | head -1); ` +
      `case ",\${cur}," in *,${o.name},*) echo "already" ;; ` +
      `*) pvesm set ${pool} --nodes "\${cur:+\${cur},}${o.name}" && echo "added" ;; esac`);
    if (/added/.test(r.out)) info(`  ${GN}✓${CL} ${o.name} added to storage '${pool}' nodes`);
    else if (/already/.test(r.out)) info(`  storage '${pool}' already lists ${o.name}`);
    else {
      storageOk = false;
      warn(`  could not register ${o.name} on storage '${pool}': ${r.out.trim()} — fix with: pvesm set ${pool} --nodes <list>`);
    }
  }
  // The boot pool (ADR-037 D1): the installer registered rpool/data as
  // local-zfs in the node's own storage.cfg, and the join replaced it with the
  // cluster's — which on a site of ext4-booted nodes has no local-zfs at all.
  // Register it again, scoped to the nodes that have it, so a node with no
  // data pool (or one whose modules fall back to it) can hold guests.
  const bootPool = sshTo(stdIp,
    `[ "$(findmnt -no FSTYPE /)" = zfs ] && zfs list -H -o name rpool/data >/dev/null 2>&1 && echo HAS-BOOT-POOL`);
  if (bootPool.out.includes("HAS-BOOT-POOL")) {
    const r = sshTo(`tappaas1.${domain}`,
      `if grep -q '^zfspool: local-zfs$' /etc/pve/storage.cfg; then ` +
      `cur=$(sed -n "/zfspool: local-zfs\$/,/^\$/s/^\s*nodes //p" /etc/pve/storage.cfg | head -1); ` +
      `case ",\${cur}," in *,${o.name},*) echo "already" ;; ",,") echo "unrestricted" ;; ` +
      `*) pvesm set local-zfs --nodes "\${cur},${o.name}" && echo "added" ;; esac; ` +
      `else pvesm add zfspool local-zfs --pool rpool/data --content images,rootdir --sparse 1 --nodes ${o.name} && echo "created"; fi`);
    if (/created|added/.test(r.out)) info(`  ${GN}✓${CL} ${o.name}'s boot pool registered as storage 'local-zfs' (rpool/data)`);
    else if (/already|unrestricted/.test(r.out)) info(`  storage 'local-zfs' already covers ${o.name}`);
    else warn(`  could not register ${o.name}'s boot pool as 'local-zfs': ${r.out.trim()} — fix with: pvesm add zfspool local-zfs --pool rpool/data --content images,rootdir --nodes ${o.name}`);
    if (/created|added|already|unrestricted/.test(r.out) && capturedPools.length === 0) storageOk = true;
  }
  // The installer's thin pool (local-lvm, pve/data) is on ext4/LVM nodes only:
  // listed for a ZFS-installed node, it is an inactive storage there that
  // every storage walk trips on. The reconcile scopes it (and the data pools)
  // to the nodes that have them.
  const scope = clusterScript("reconcile-storage-nodes.sh");
  if (!scope || runStream("bash", [scope]) !== 0) {
    warn(`  the storage nodes lists were not reconciled — the next cluster update does it (local-lvm may be listed for ${o.name})`);
  }

  // The node baseline (cluster update, limited to this node): the provisioners,
  // the mothership's key cloud-init guests are given, the vendor-data snippet
  // and guest hook. Without them a guest HA places here comes up unreachable
  // ("Permission denied (publickey)"), so the node takes guests only after it.
  step("bringing the new node to the cluster baseline (cluster update)");
  const upd = clusterScript("update.sh");
  const baselineOk = upd !== null &&
    spawnGuarded("bash", [upd], { stdio: "inherit", env: { ...process.env, CLUSTER_UPDATE_NODES: o.name } }).status === 0;
  if (!baselineOk) warn(`  ${o.name} is not at the cluster baseline yet — run ${YW}update-module.sh cluster${CL}`);

  // The baseline's dist-upgrade almost always brings a newer kernel than the
  // installer's; until the node boots it, its drivers are the old ones. Now is
  // the one time a reboot costs nothing: no guests, still in HA maintenance.
  // Refused (rc 2) with guests on it or when the cluster would lose quorum —
  // then the node works on, and the reboot is the operator's (reboot-node.sh).
  let rebootOk = true;
  if (o.noReboot) {
    info(`  --no-reboot: ${o.name} keeps its running kernel — reboot it later with ${YW}reboot-node.sh --execute ${o.name}${CL}`);
  } else if (baselineOk) {
    step("rebooting the new node into its newest kernel");
    const rb = clusterScript("reboot-node.sh");
    const rc = rb === null ? -1 : (spawnGuarded("bash", [rb, "--new-node", o.name], { stdio: "inherit" }).status ?? -1);
    if (rc === 2) warn(`  ${o.name} not rebooted — reboot it when it suits: ${YW}reboot-node.sh --execute ${o.name}${CL}`);
    else if (rc !== 0) {
      rebootOk = false;
      warn(`  ${o.name}'s reboot did not complete — check it is back in the cluster (${YW}ha-manager status${CL})`);
    }
  }

  const lift = `ha-manager crm-command node-maintenance disable ${o.name}`;
  if (!held) {
    // Never held (no HA guests on the site): nothing to lift.
  } else if (storageOk && baselineOk && rebootOk && sshTo(`tappaas1.${domain}`, `${lift} && echo LIFTED`).out.includes("LIFTED")) {
    info(`  ${GN}✓${CL} HA maintenance lifted — ${o.name} takes guests`);
  } else {
    warn(`  ${o.name} stays in HA maintenance (no guests placed on it) until its pools are registered, it is at the baseline and back from its reboot — then: ` +
         `ssh root@tappaas1.${domain} ${lift}`);
  }

  // backup client on the new node ------------------------------------------
  // ADR-012 §2.4 (#382): the per-node proxmox-backup-client is an idempotent
  // reconcile keyed on CURRENT cluster membership, and the backup module's
  // update runs it. A node that joins after backup was installed therefore has
  // no client until something triggers that reconcile — which is why this is an
  // automatic step here and NOT a line in a runbook: a missed manual step means
  // every VM on the new node silently has no backup.
  //
  // A failure is a warning, never a failed join: the node IS in the cluster by
  // now, and the remedy is one idempotent command the operator can re-run.
  step("reconciling the backup client onto the new node");
  if (runStream("module-manager", ["update", "backup", "--silent"]) !== 0) {
    warn(`  could not reconcile the backup client onto ${o.name} — ` +
         `run ${YW}module-manager update backup${CL} once it is reachable, ` +
         `or its VMs will not be backed up`);
  }

  // key-only SSH now, not at the next sweep (#19; #729 §3 — the rejoined node
  // took root passwords over ssh for hours). Same drop-in and guard as the
  // cluster update's Step 5: fed over the key login, so it cannot lock us out.
  step("key-only SSH on the new node");
  const keyOnly = `${REPO_DIR}/src/foundation/tappaas-cicd/scripts/ssh-key-only.sh`;
  const hard = fs.existsSync(keyOnly)
    ? spawnGuarded("ssh", ["-o", "BatchMode=yes", "-o", "PasswordAuthentication=no", "-o", "ConnectTimeout=10",
        `root@${o.name}.${domain}`, "bash -s -- apply"], { input: fs.readFileSync(keyOnly, "utf8"), encoding: "utf8" })
    : null;
  if (hard?.status === 0) info(`  ${GN}✓${CL} ${o.name} refuses password logins over ssh (console and GUI keep the root password)`);
  else warn(`  key-only SSH not enforced on ${o.name} yet — the next ${YW}site-manager update${CL} does it (cluster Step 5)`);

  info(`\n${GN}✓ node '${o.name}' is in the cluster and captured${CL}`);
  info(`  next: run ${YW}site-manager update${CL} to fold HA + replication over the new topology.`);
  twoNodeWarning(nodeIp);
}

// Two nodes are two votes and a quorum of two: when one is down the survivor is
// not quorate, and HA fences it — the whole site, the firewall with it (#835).
// A third vote (a QDevice) is what keeps a two-node cluster running.
export function quorumAdvice(expectedVotes: number, qdevice: boolean): string {
  if (expectedVotes !== 2 || qdevice) return "";
  return "the cluster has two votes: when one node is down the other loses quorum and HA fences it, " +
    "firewall included. Add a third vote — site-manager node qdevice add <host> on a small always-on " +
    "Debian machine — or a third node";
}

function twoNodeWarning(nodeIp: string): void {
  const r = sshTo(nodeIp, "pvecm status", 10);
  if (r.rc !== 0) return;
  const votes = Number(/Expected votes:\s*(\d+)/.exec(r.out)?.[1] ?? "0");
  const advice = quorumAdvice(votes, /Qdevice/i.test(r.out));
  if (advice) warn(`  ${advice}`);
}
