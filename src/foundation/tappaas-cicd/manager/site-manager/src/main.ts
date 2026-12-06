// site-manager — TAPPaaS Site manager (ADR-007 P2, all-managers-to-TS #3).
//
// The Site is the umbrella over a whole TAPPaaS installation (site-wide
// identity, locations, backup, update schedule, module repositories). It is a
// SINGLETON: exactly one config/site.json. Its nodes are their pvehost
// instances (ADR-036 D6), which the `node` verbs register and list.
//
// Entity model (the entity is the first arg):
//   site       (SINGLETON) → show | modify
//   location               → list | show | add | modify | delete (ADR-036 D1)
//   node                   → list | add | delete
//   repository             → list | add | modify | delete | reconcile
//   support                → list | bundle | mail | test (support.ts)
//   subscription           → set | show | clear | repo | repo-token | set-artifact-keeper | clear-artifact-keeper (subscription.sh)
// Plus top-level lifecycle verbs:
//   add        create the site singleton (= create-site.sh: cluster discovery)
//   validate   validate site.json well-formed (= validate-site.sh)
//   reconcile  converge config → live (site.json + repositories;
//              with --deep: cascade to people + network + environments)
//
// TS owns config CRUD (site modify, node …) + validate + reconcile; the heavy
// git/cluster I/O stays in the still-live bash tools, invoked as thin
// delegations: `add` → create-site.sh; `repository add`/`delete` →
// repository.sh; `validate` → validate-site.sh. The transitional migration
// the legacy config->site migration is retired; not ported and not wired here.
//
// Exit codes: ok=0, error=1; `update`: 3 when the sweep completed but app modules failed.

import { DEFAULT_HOLD, describeHold, makeHold, parseUntil, readHolds, releaseHold, validRepoName, writeHold } from "./hold";
import { UNIT, buildRequest, dropRequest, readResult, repoStatusLine, summaryLine, writeRequest, writeStop } from "./unitrun";
import { clusterScript, defaultConfigDir, defaultSchemaDir, loadRaw, loadSite, refusedField, siteSchema, writeSite } from "./config";
import { CliSiteClient } from "./client";
import { cmdLocation } from "./location";
import { HelpSpec, checkArgs, renderHelp } from "../../../lib/ts/src/help";
import { MODIFY_SHORTCUTS, SetError, expandSet } from "../../../lib/ts/src/setfields";
import { evacuateNode, evacuateExitCode } from "./evacuate";
import { DieError, GN, RD, YW, CL, debug, die, guarded, info, infoTagged, preflightGuard, refused, warn } from "../../../lib/ts/src/cli";
import { applyPlan, computePlan } from "./reconcile";
import { adoptNode, corosyncLinkArgs, provisionNode } from "./provision";
import { assetCabling, assetFate, assetProblem } from "./asset";
import { allocateNodeAsset, readPositions, releaseNodeAsset } from "./nodeasset";
import { NodeCis, nodeCis, retireLine, retireObjects } from "./nodecis";
import { addNodeStorage, listNodeStorage } from "./storage";
import { parseSwitchPort, prepareUplinkPort } from "./port";
import { listNodeUsb, writeNodeUsb } from "./usb";
import { listMedia, prepareMedia } from "./media";
import { Site, SiteClient } from "./types";
import { runningVersion } from "./version";
import { cmdSupport } from "./support";
import { askTerminal, spawnGuarded, stream as runStreaming } from "../../../lib/ts/src/exec";
import { readJsonObject } from "../../../lib/ts/src/config-io";
import { existsSync, mkdirSync, readFileSync } from "fs";
import { homedir } from "os";
import { dirname, join } from "path";
import { duration, failingLines, runDirName } from "./testrun";
import { locationErrors, placeText, readLocations } from "../../../lib/ts/src/locations";
import { clusterNode, clusterNodes, nodeErrors } from "../../../lib/ts/src/nodes";
import { mgmtDomain } from "../../../lib/ts/src/cluster";
import { CmdbReport } from "../../../lib/ts/src/cmdb";
import { reportChange, reportObservation, sendObservation, withStubs } from "../../../lib/ts/src/cmdb-source";
import { SOURCE, membershipObservation, nodeObject, recordingClient, siteObjects, siteObservation, uplinkReports } from "./cmdb-report";

const VERSION = "0.1.0";

// ADR-044: how big the site is; foundation modules and environments without a
// size of their own are sized from it.
const SIZES = ["small", "medium", "large"];

export const HELP: HelpSpec = {
  name: "site-manager",
  version: VERSION,
  tagline: "TAPPaaS Site manager: the site, its nodes, its repositories, its updates and its support bundles",
  verbs: [
    { usage: "site show [--json]" },
    {
      usage: "site modify <field options> [--check [--json]]", effect: { dryRun: "--check" },
      name: "site modify (fields; at least one)",
      // Accepted so the refusal can say why (the schema's change class); the
      // --location* spellings are the retired location's, for one release:
      // locale and keyboard go to the site, the others to the primary location.
      hidden: ["--name <s>", "--version <s>", "--defaultEnvironment <s>",
        "--locationCountry <cc>", "--locationTimezone <tz>", "--locationLocale <l>", "--locationKeyboard <kb>",
        "--locationLatitude <deg>", "--locationLongitude <deg>", "--locationCity <c>", "--locationBuilding <f>"],
      options: [
        ["--set <field>=<value>", "set any field site-fields.json classes in-place, by its name (dotted inside an object: backup.target, updateSchedule.hour); repeat it. The options below are shortcuts, one field each."],
        ["--unset <field[,field]>", "remove optional fields (supportEmail, branding.logo, …); a required field and the update schedule cannot be removed."],
        ["--channel <c>", "release channel: unstable | staging | production. Checks EVERY registered repository against the branch it declares for that channel in its channels.json, warns where they disagree or where none is declared, and proposes the fix; moving towards production needs --force."],
        ["--force", "authorize a channel move towards production — older code, and migrations do not run backwards."],
        ["--displayName <s>", "display name"],
        ["--owner <org>", "owning organization"],
        ["--email <addr>", "admin email"],
        ["--supportEmail <addr>", "where an alert's support bundle is to be forwarded: one e-mail address; empty by default, \"\" clears it"],
        ["--automaticReboot true|false", "allow update reboots"],
        ["--updateConcurrency <n>", "how many app modules an update works on at once, 1–8 (default 4; 1 is one after another); each starts when what it depends on is done"],
        ["--size small|medium|large", "how big the site is: the cores, memory and disk foundation modules and every environment without a size of its own get — small the module's small value, medium its plain value, large its large value. Installed modules follow at their next update"],
        ["--ipv6 true|false", "the site supports IPv6: OPNsense's 'Allow IPv6', applied by the next network update (default false)"],
        ["--requireSigned true|false", "refuse to update a staging/production repository that signs no releases (default false). A repository that lists signing keys is verified either way; one that declares no channels (no channels.json) is unstable, and moves unverified with a warning."],
        ["--snapshotRetention <n>", "VM snapshots kept per module"],
        ["--backupTarget <s>", "backup.target"],
        ["--backupOffsite <s>", "backup.offsite"],
        ["--backupDefaultSchedule <s>", "backup.defaultSchedule: daily | weekly | monthly | HH:MM"],
        ["--backupDefaultRetention <s>", "backup.defaultRetention, e.g. 90d"],
        ["--primaryLocation <name>", "the location the site is at: one of the site's locations (location list), with a timezone — the site's"],
        ["--locale <l>", "the site's POSIX locale, e.g. en_US"],
        ["--keyboard <kb>", "the console keyboard layout every OS family is set from, e.g. dk"],
        ["--brandingLogo <path>", "branding.logo — the sign-in page's logo (svg, png, jpg, webp), relative to the config dir; applied by the identity update"],
        ["--brandingLogoDark <path>", "branding.logoDark — its dark-theme variant, same file type"],
        ["--dnssec true|false", "the firewall's resolver validates DNSSEC (default true); applied by the next network update"],
        ["--dnsBlocklistsLists <a,b>", "dnsBlocklists.lists — OPNsense blocklist codes (hgz013, oisd1, ag, …); '' blocks nothing. Applied by the next network update"],
        ["--dnsBlocklistsZones <a,b>", "dnsBlocklists.zones — the zones whose clients are filtered; '' filters every client"],
        ["--dnsBlocklistsAllow <a,b>", "dnsBlocklists.allow — domains never blocked"],
        ["--ipBlocklists <url,url>", "ipBlocklists — address lists (plain text, by URL) blocked from the WAN and to them from every zone; '' blocks nothing. Applied by the next network update"],
        ["--diskAutoGrowEnabled true|false", "diskAutoGrow.enabled — grow a VM's disk when its / fills up, at every module update"],
        ["--diskAutoGrowThreshold <pct>", "diskAutoGrow.threshold — grow at or over this % full (default 80)"],
        ["--diskAutoGrowGrowPercent <pct>", "diskAutoGrow.growPercent — grow by this % of the disk (default 50)"],
        ["--diskAutoGrowMinGrowGB <gb>", "diskAutoGrow.minGrowGB — and by at least this many GB (default 5)"],
        ["--diskAutoGrowPoolCeiling <pct>", "diskAutoGrow.poolCeiling — only while the pool stays at or under this % used (default 80)"],
        ["--networkIsp <s>", "network.isp"],
        ["--networkPublicIp <ip>", "network.publicIp (or auto)"],
        ["--wanIpv6Mode dynamic|static|none", "network.wan.ipv6.mode — how the firewall's WAN gets IPv6: from the ISP by DHCPv6 (dynamic), a fixed address and routed prefix (static), or not at all. Applied by the next network update"],
        ["--wanIpv6Address <cidr>", "network.wan.ipv6.address — static: the WAN address with its length, e.g. 2001:db8:0:1::2/64"],
        ["--wanIpv6Gateway <ip>", "network.wan.ipv6.gateway — static: the ISP's gateway, e.g. 2001:db8:0:1::1"],
        ["--wanIpv6Prefix <cidr>", "network.wan.ipv6.prefix — static: the prefix the ISP routes to the WAN address, /56 or larger"],
        ["--wanIpv6PrefixLength <n>", "network.wan.ipv6.prefixLength — dynamic: the prefix size to ask for, 48-56"],
        ["--updateFrequency <f>", "daily | weekly | monthly | none"],
        ["--updateWeekday <Day>", "Monday … Sunday (weekly/monthly only)"],
        ["--updateHour <0-23>", "hour of the update window"],
        ["--healthAssessInterval <min>", "health.assessInterval — minutes between health-manager assess runs, 1-1440 (default 5)"],
        ["--alertsIncludeLines true|false", "alerts.includeLines — alert mails carry the log lines a rule asks for (default true)"],
        ["--performanceLevel off|basic|service", "performance.level — what the site collects of how well it runs, unless an environment or module sets its own (default: off on a small site, else service)"],
        ["--performanceResolution normal|fine", "performance.resolution — once a minute, or every 15 seconds"],
        ["--performanceRetentionDays <days>", "performance.retentionDays — how long the metrics store keeps the numbers, 1-365 (default 7, 15 or 30 by size)"],
        ["--check", "say what would change, in one line; write nothing."],
        ["--json", "with --check: the whole resulting site.json, for machines."],
      ],
    },
    { usage: "location list [--json]", note: "(the site's places; * marks the primary one)" },
    { usage: "location show <name> [--json]", note: "(its place, and what names it)" },
    { usage: "location add <name> --country <CC> [--displayName <s>] [--kind site|remote] [--city <c>] [--address <a>] [--timezone <tz>] [--latitude <deg>] [--longitude <deg>] [--primary] [--check]",
      effect: { dryRun: "--check" },
      options: [
        ["<name>", "how devices, rooms and backup peers name it: lower-case letters, digits and '-'. It cannot change afterwards."],
        ["--country <CC>", "ISO 3166-1 alpha-2 country code (required)."],
        ["--displayName <s>", "the name shown (default: the name)."],
        ["--kind site|remote", "site (default): a place of this site's own equipment — its building, a provider's data centre. remote: another site's, a backup buddy's."],
        ["--city <c>", "the city — lets an off-site copy in the same country show it is elsewhere."],
        ["--address <a>", "the street address, or the provider and data centre — for an off-site copy in the same city."],
        ["--timezone <tz>", "IANA timezone; required for the primary location, whose timezone is the site's."],
        ["--latitude <deg>", "decimal degrees, north positive (read by modules that need a position)."],
        ["--longitude <deg>", "decimal degrees, east positive."],
        ["--primary", "make it the primary location: the site is here, and every node and guest takes its timezone. The site's first own location is primary without it."],
        ["--check", "say what would change, in one line; write nothing."],
        ["--json", "with --check: the whole resulting site.json, for machines."],
      ] },
    { usage: "location modify <name> [--set <field>=<value>]... [--displayName <s>] [--kind site|remote] [--country <CC>] [--city <c>] [--address <a>] [--timezone <tz>] [--latitude <deg>] [--longitude <deg>] [--unset <f,g>] [--check]",
      effect: { dryRun: "--check" },
      options: [
        ["--set <field>=<value>", "set a field by its name (displayName, kind, country, city, address, timezone, latitude, longitude); repeat it. The options below are shortcuts, one field each."],
        ["--displayName <s>", "the name shown; '' (or --unset) clears this and the other optional fields."],
        ["--kind site|remote", "site: this site's own equipment is there; remote: another site's place."],
        ["--country <CC>", "ISO 3166-1 alpha-2 country code."],
        ["--city <c>", "the city."],
        ["--address <a>", "the street address, or the provider and data centre."],
        ["--timezone <tz>", "IANA timezone; on the primary location it is the site's — every node and guest is set to it at the next update."],
        ["--latitude <deg>", "decimal degrees, north positive."],
        ["--longitude <deg>", "decimal degrees, east positive."],
        ["--unset <f,g>", "clear these optional fields: displayName, kind, city, address, timezone, latitude, longitude. The country stays, and so does the primary location's timezone."],
        ["--check", "say what would change, in one line; write nothing."],
        ["--json", "with --check: the whole resulting site.json, for machines."],
      ] },
    { usage: "location delete <name> [--check]", effect: { dryRun: "--check" },
      note: "(refused for the primary location and for one a peer, room or device names)",
      options: [["--check", "say whether it can go, in one line; write nothing."], ["--json", "with --check: the whole resulting site.json, for machines."]] },
    { usage: "node list [--json]", note: "(the cluster's nodes: their pvehost instances, with their storage pools)" },
    { usage: "node add <N> [--adopt <ipv4>] [--asset <a>] [--switch-port <sw>:<p>] [--mac <m>] [--boot-disk <d>] [--boot-mirror <d>] [--boot-filesystem zfs|ext4] [--wan-port <if>|--no-wan] [--lan-ports <a,b>] [--lan-mode <m>] [--lan-primary <if>] [--links <l0>[,<l1>]] [--ttl <s>] [--no-reboot] [--config-only [--storage-pools <a,b>]] [--yes]", effect: { noPreview: "joins a node: installs it on a ZFS boot pool (network boot or the USB stick), adds it to the cluster and registers it as a pvehost instance; its data pools are node storage add" },
      hidden: ["--name <N>", "--install", "--pxe", "--provision", "--pool <p>"],
      options: [
        ["(default)", "Install Proxmox on the machine: TAPPaaS serves the installer's answer and opens the boot window, and the machine boots the installer from the network (PXE) or from the USB stick image."],
        ["--adopt <ipv4>", "Do not install: join a Proxmox installed by hand, reached as root over ssh at <ipv4> with the cicd key authorized; it moves to the node's management address in the join. The install options (--switch-port, --mac, --boot-*, --ttl) do not apply."],
        ["--asset <a>", "The asset the machine is (asset-manager asset list: a server in stock or placed, in no role): checked before anything is installed, and its recorded cable and MAC stand in for --switch-port and --mac. Blank: once the node has joined, its serial and MACs are matched against the free server assets, and an asset is created (srv-NN) when none matches."],
        ["--switch-port <sw>:<p>", "The switch and port the machine is cabled to. On a switch TAPPaaS manages, the port is set up as a trunk port, and the machine's MAC is learned there when it boots the installer (blank MAC). On a switch TAPPaaS does not program, configure the port by hand as a trunk port that also carries all the VLAN tagged traffic, and give --mac (blank: the first machine that asks gets the answer)."],
        ["--mac <m>", "The MAC of the cabled card (aa:bb:cc:dd:ee:ff), from the machine's label, its BIOS or its BMC. Blank: learned on --switch-port; with no switch port either, the first machine that asks for an install answer while the boot window is open gets it (a cluster node never does) — keep --ttl short then."],
        ["--boot-disk <d>", "The disk to install Proxmox on (wiped), can be the model name or size if it is unique. Blank: the smallest SSD or NVMe disk, and both when the smallest two are alike (mirrored). ask: chosen on the node's console."],
        ["--boot-mirror <d>", "A second disk to mirror the boot pool onto, named like --boot-disk. Blank: a mirror only when --boot-disk finds two disks alike. none: one disk."],
        ["--boot-filesystem zfs|ext4", "The boot disk's filesystem; zfs (default) lets the boot pool carry the guests on a node with no data disk, ext4 only with data disks."],
        ["--wan-port <if>", "the node's WAN interface."],
        ["--no-wan", "the node has no WAN port."],
        ["--lan-ports <a,b>", "the node's lan port(s); two or more bond under lan as lanbond. Default: auto-detected, one port."],
        ["--lan-mode <m>", "active-backup (default for 2+ ports: any switches, any speeds) or lacp (equal speeds; the switch side one LAG)."],
        ["--lan-primary <if>", "active-backup: the port that carries traffic when up (default: the fastest)."],
        ["--links <l0>[,<l1>]", "The node's corosync links. Default: its management address. Rented servers joined by a vSwitch: the vSwitch address, then the server's own address (bootstrap choice 6 with --join gives both)."],
        ["--ttl <s>", "Seconds the boot window stays open (default 7200)."],
        ["--no-reboot", "Do not reboot the node after its first update. By default it reboots into the kernel that update installed, before it takes guests, when the cluster keeps quorum without it."],
        ["--yes", "Do not ask for the node's lan ports after the install: one port, auto-detected (also when --wan-port or --no-wan is given)."],
        ["--config-only", "Only write the node's pvehost record, config/<N>.json (no machine contact)."],
        ["--storage-pools <a,b>", "with --config-only: the pools to record. A node that joins records the zpools found on it; new pools are node storage add."],
      ] },
    { usage: "node storage <node> [--json]", effect: "read", note: "(the node's pools, and its disks in no pool — by serial, size, type and model)" },
    { usage: "node storage add <node> <pool> --disks <d,d> --layout single|mirror|raidz1|raidz2 [--wipe]", effect: { noPreview: "builds a ZFS data pool on the node's disks and registers it as the node's storage" },
      options: [
        ["<pool>", "The pool's name, also its storage name: tank<class><N> by convention — tanka: important data and workloads (VM disks, HA replication); tankb: less important workloads and data; tankc: backups. A name the node already has is refused; one other nodes have extends that storage to this node."],
        ["--disks <d,d>", "The disks, by serial or /dev/disk/by-id name, as node storage <node> lists them. A kernel name (nvme0n1) is refused: it can change between boots. The boot disk and a disk in a live pool are always refused."],
        ["--layout <l>", "single (1 disk, no redundancy), mirror (2 or more), raidz1 (3 or more, one disk may fail), raidz2 (4 or more, two may fail)."],
        ["--wipe", "Erase disks that carry data or an old pool's label. Without it such a disk is a refusal and nothing is erased."],
      ] },
    { usage: "node media [--json]", effect: "read", note: "(the boot medium on the mothership: whether the netboot assets are staged and current with this version, the installer stick image, and what node media prepare would run)" },
    { usage: "node media prepare [--force]", effect: { noPreview: "stages the netboot assets and builds the installer stick image on the mothership" },
      options: [
        ["(default)", "Stages what is missing or stale: from the prepared ISO already on the mothership when there is one (a few minutes), else the whole of prepare-netboot.sh — the Proxmox ISO fetched and prepared on a cluster node, copied here and staged (ten minutes or more). The cicd install did this once; nothing to do when all is there."],
        ["--force", "Stage it all again, for a new Proxmox version."],
      ] },
    { usage: "node usb <node> [--json]", effect: "read", note: "(the USB sticks plugged into the node — device, size, vendor, model, serial; whether one is in use or is the backup key stick)" },
    { usage: "node usb write <node> <device> --yes", effect: { noPreview: "writes the TAPPaaS installer stick image to a USB stick in the node, erasing it" },
      options: [
        ["<device>", "The stick, by the device name node usb <node> lists (/dev/sdb). A disk that is no USB stick, or a stick that is mounted, swap or a pool/LVM/RAID member, is refused and nothing is written."],
        ["--yes", "Required: the stick is erased. The image is /var/lib/tappaas-pxe/tappaas-usb.iso (node media prepare builds it); a new machine boots the installer from the stick once, where network boot is not an option."],
      ] },
    { usage: "node delete <name> [--apply] [--shutdown | --erase | --lost] [--asset keep|remove] [--archive] [--yes] [--config-only]",
      hidden: ["--remove"],
      options: [
        ["(default)", "Preview: what still holds the node (guests, replication, HA rules, the PBS), the plan, and what becomes of its record, its CIs and its asset. Changes nothing."],
        ["--apply", "Remove it from the cluster (pvecm delnode, /etc/pve/nodes/<n>, storage entries, known_hosts, its DNS entry, its switch ports parked); then its node record is deleted, its CI retired in the CMDB with its pools and the software on it (never reused, history kept), and its asset released. Refused while anything holds it; asks for the node name."],
        ["--shutdown", "Power the node off first — Proxmox removes a node only once it is off. A node that is already down needs nothing."],
        ["--erase", "Before the power-off: destroy its ZFS pools and wipe their disks, wipe the boot disk's partitions and partition table, delete its boot entry. Asks for ERASE as well. Implies --shutdown."],
        ["--lost", "The node is down for good: the guests the cluster still places on it are lost with it (their configs saved on the mothership first), replication jobs touching it are removed, HA rules naming it stay. Refused for a node that answers. Its asset is removed (--asset remove) unless --asset keep is given."],
        ["--asset keep|remove", "The machine's asset. keep (default): released from the node, back in stock or still placed for its next role, its cables recorded. remove: released, then its recorded cables, its placement and its record are removed with the records of the disks it holds (asset-manager's verbs): the machine leaves the site with its disks (decommissioned: disposed in the CMDB). The CMDB keeps its history either way."],
        ["--archive", "Keep the node's record archived (listed as archived on the modules list) instead of deleting it, for a script that reads it afterwards."],
        ["--yes", "With --apply: no typed confirmation (the node name, and ERASE) — for the web console, which has the node's name typed before Apply, and for a script."],
        ["--config-only", "Only delete (or with --archive, archive) the node's record, retire its CIs and release its asset; the cluster is not touched."],
      ] },
    { usage: "node reboot <name> [--apply]",
      options: [
        ["(default)", "Preview the reboot's impact — which HA services drain where. Changes nothing."],
        ["--apply", "Perform the controlled reboot (drain HA services, reboot, rejoin, fail back)."],
      ] },
    { usage: "node qdevice add <host> [--user <u>] [--force] | remove [--user <u>] | status", effect: { noPreview: "adds or removes the cluster's quorum device" }, readWhen: ["status"],
      options: [
        ["add <host>", "A third vote for a two-node cluster: corosync-qnetd on <host> (a small always-on Debian machine, not a node), corosync-qdevice on every node, then pvecm qdevice setup; the first node's root login on <host>, which the setup needs, is removed afterwards. Restarts corosync on every node."],
        ["--user <u>", "How the mothership logs in to the QDevice's host (default tappaas, with sudo; root works too)."],
        ["--force", "Also on an odd number of nodes, which Proxmox does not support."],
        ["remove", "pvecm qdevice remove, and the first node's root login on the QDevice's host is removed; the packages stay."],
      ] },
    { usage: "node network show <node> [--json]",
      options: [
        ["(default)", "The node's lan uplink, declared next to live: ports, mode, state, speed, the LACP aggregator, the switch each port reaches (LLDP), corosync — and what is wrong with it."],
        ["--json", "The declaration, the probe and the findings as JSON."],
      ] },
    { usage: "node network set <node> [--lan-ports <a,b>] [--lan-mode <m>] [--lan-primary <if>] [--mtu <n>] [--switch-port <sw>:<p>] [--no-wan | --wan-port <p> [--wan-switch-port <sw>:<p>]] [--switch-wait <s>] [--config-only] [--apply] [--yes]",
      options: [
        ["(default)", "Declare the uplink in config/<node>.json (uplinks.lan, ports by MAC) and preview the change on the node. Without --lan-ports: the declaration there is."],
        ["--lan-ports <a,b>", "Ports by name or MAC. One port, or two or more bonded as lanbond."],
        ["--lan-mode <m>", "active-backup (default: any switches, any speeds — 10G + 1G) or lacp (equal speeds; the switch side one LAG: one switch or a stack/MLAG pair)."],
        ["--lan-primary <if>", "active-backup: the port that carries traffic when up (default: the fastest)."],
        ["--mtu <n>", "MTU on the bond and the lan bridge (the switch ports must match)."],
        ["--switch-port <sw>:<p>", "The switch port a lan port being added is cabled to: made the node's trunk on the switch before the node changes (on a switch TAPPaaS programs; on another, set it by hand)."],
        ["--wan-switch-port <sw>:<p>", "With --wan-port: the switch port the WAN cable reaches, made an access port in the WAN zone before the node changes."],
        ["--no-wan", "The wan bridge gives up its port, so it can join the lan bond (e.g. a 1G wan port as lan's backup leg). The node can then no longer carry the firewall's WAN; refused while a guest uses the wan bridge."],
        ["--wan-port <p>", "The wan bridge carries <p> (by name or MAC): the reverse of --no-wan, so the firewall's WAN role can move to this node. Not one of the lan ports. Moving the firewall's failover there also takes the network module's HANode and the switch port as an access port in the WAN VLAN (cluster README)."],
        ["--switch-wait <s>", "With --apply: wait up to <s> seconds (30–1800, default 30) for the change to verify, to configure the switch side meanwhile — e.g. the LAG for lacp, once the node speaks it. Needs the drained node's HA watchdog released."],
        ["--config-only", "Declare only, without contacting the node (ports by MAC)."],
        ["--apply", "Converge: drain the node (HA maintenance), carry lan on the declared ports under a 45s rollback, confirm from the mothership, bring the node back. One node at a time."],
        ["--yes", "Do not ask for the node name."],
      ] },
    { usage: "node network test <node> [--apply] [--yes]", effect: { apply: "--apply" },
      options: [
        ["(default)", "Preview the failover test."],
        ["--apply", "Drain the node, then take each lan leg down for 10s in turn: mgmt and corosync must stay up. A timer on the node restores the leg after 30s whatever happens."],
        ["--yes", "Do not ask for the node name."],
      ] },
    { usage: "node reconcile [--apply]",
      options: [["--apply", "Register nodes that joined the cluster (default is preview)."]] },
    { usage: "repository list [--json]", note: "(alias: repo)" },
    { usage: "repository add <url> [--branch <b>] [--managed full|tracked] [--catalog <p>] [--signer <fp>]... [--unsigned]", effect: { noPreview: "clones the repository into ~/<name> and registers it in site.json" },
      options: [
        ["--branch <b>", "Branch to check out (default stable, or the repository's default branch when it has no stable)."],
        ["--managed full|tracked", "full (default): the repository holds modules; its module catalog is checked and its modules can be installed. tracked: a repository without modules; the nightly update keeps it current, nothing is installed from it."],
        ["--catalog <p>", "Where the module catalog is in the repository (default src/module-catalog.json); full only."],
        ["--signer SHA256:<fp>", "The fingerprint of the key the repository's owners sign releases with; get it from them, out of band. Once per key. If a site runs in trusted mode, only stable/staging branches with matching key fingerprints are accepted."],
        ["--unsigned", "Add a staging/production branch without signer fingerprints: a repository that signs nothing, or one trusted from the revision cloned now."],
      ] },
    { usage: "repository probe <url> [--branch <b>] [--json]",
      note: "(what add would find, as JSON, without cloning: the branches, the one add checks out, its channel, whether it signs)",
      options: [["--branch <b>", "The branch to look at (default stable, or the repository's default branch when it has no stable)."], ["--json", "The answer as JSON (it is always JSON)."]] },
    { usage: "repository introduce <name> [--signer <fp>]...",
      note: "(check the checkout against its signers' fingerprints and record it)",
      options: [
        ["--signer SHA256:<fp>", "A key the owners sign with, from them (once per key). The current release must be signed by one of them; written to site.json once it holds. Without it: the fingerprints already in site.json."],
      ] },
    { usage: "repository modify <name> [--url <u>] [--branch <b>]", effect: { noPreview: "changes the repository's URL or branch in site.json (a new URL re-clones it)" },
      options: [["--url <u>", "Re-point the repo at a new forge/URL in place (e.g. github.com→codeberg.org)."],
                ["--branch <b>", "Switch the checked-out branch."]] },
    { usage: "evacuate <node> [--force] [--internet-down]", effect: { noPreview: "migrates every guest off the node" },
      name: "evacuate",
      note: "(clear a node for maintenance, via module-manager per module)",
      options: [["--force", "authorize an OFFLINE move for guests that cannot migrate live"],
                ["--internet-down", "move the firewall even to a node with no WAN cable with a link: the internet is down until it is back"]] },
    { usage: "repository delete <name> [--force]", effect: { noPreview: "unregisters the repository and removes its clone" },
      options: [["--force", "Forward to repository.sh remove --force."]] },
    { usage: "repository stash [list [<name>] | show <name> <sha> | restore <name> <sha> | discard <name> <sha>]", effect: { noPreview: "restores or discards a stash the update kept" }, readWhen: ["list", "show"],
      note: "(the local changes a sync set aside — listed with their age, inspectable, restorable, discardable)",
      options: [["--force", "Confirm a discard. Dropping a stash entry cannot be undone, so `discard` refuses without it."]] },
    { usage: "repository reconcile [--apply]",
      note: "(presence and branch; how far behind origin is reported, and `sync` closes it)",
      options: [["--apply", "Commit (default is preview)."]] },
    { usage: "repository sync <name> [--dry-run]",
      note: "(one repository to its branch tip, without the sweep; deploys no module)",
      options: [["--dry-run", "Report the commits, any pending migration and the installed modules it would move; change nothing."]] },
    { usage: "repository hold <name> --reason <text> [--until <30m|12h|7d|ISO date>]", effect: { noPreview: "holds the repository at its current commit in site.json: the update leaves it" },
      note: "(the scheduled sweep skips this repository's pull until the hold expires)",
      options: [["--reason <text>", "Why the pull is held (shown in every sweep log)."],
                ["--until <when>", `When the hold expires (default ${DEFAULT_HOLD}); the next sweep then pulls again.`]] },
    { usage: "repository release <name>", effect: { noPreview: "ends the hold in site.json" }, note: "(end a hold now)" },
    { usage: "add --name <site-code> [--organization <org>] [create-site options]", effect: { noPreview: "creates config/site.json from the running cluster" },
      name: "add (create config/site.json from the running cluster — create-site.sh)",
      hidden: ["--org <org>"],
      options: [
        ["--name <N>", "REQUIRED. Site code = the Proxmox cluster name."],
        ["--organization <org>", "Default organization/environment/zone (default: --name)."],
        ["--domain <d>", "Public domain (per environment; not written to site.json)."],
        ["--branch <b>", "Git branch to track (default: stable)."],
        ["--upstream-git <url>", "Module-catalog git repo (default: codeberg.org/TAPPaaS/TAPPaaS)."],
        ["--email <addr>", "Admin email (default: Proxmox root@pam / existing)."],
        ["--primary-node <fqdn>", "Node to discover the cluster from (default: tappaas1)."],
        ["--schedule <f>", "Update frequency: monthly|weekly|daily|none (default: daily)."],
        ["--weekday <Day>", "Weekday for weekly/monthly updates (default: Tuesday)."],
        ["--hour <H>", "Hour of day 0-23 (default: 2)."],
        ["--force", "Overwrite an existing site.json."],
      ] },
    { usage: "validate [FILE] [--schema-dir PATH]",
      options: [["--schema-dir PATH", "Directory holding site-fields.json (default: derived)."]] },
    { usage: "reconcile [--apply] [--deep]",
      options: [
        ["--apply", "Commit (default is preview)."],
        ["--deep", "Cascade people → network → (every) environment."],
      ] },
    { usage: "update [--dry-run] [--force] [--allow-disruption] [--rebuild-os] [--no-git-pull] | update --stop",
      note: "(run the whole-site update sweep NOW — packages update-tappaas)",
      options: [
        ["--dry-run", "Preview the update plan; change nothing."],
        ["--force", "Update every module even when its pre-update test failed fatally, or its status is archived/external. Never reboots anything."],
        ["--allow-disruption", "Open the downtime window for this run: a module with rebootOk may be rebooted or migrated offline, the others keep their disruptive changes deferred. Never overrides rebootOk:false — that is `module-manager module update <m> --allow-disruption`."],
        ["--rebuild-os", "Build and switch every NixOS guest's system and re-apply every module's dependency services, also where nothing that goes into them changed."],
        ["--no-git-pull", "Update whatever is checked out; skip pulling each repository (test local, not-yet-pushed changes)."],
        ["--stop", "Stop the running update gracefully: the module in progress finishes, the rest are skipped (the next update takes them), and the run is recorded as interrupted. Ctrl-C only stops following a run; `sudo systemctl stop update-tappaas.service` stops it at once, without rolling back the module in progress."],
      ] },
    { usage: "report [--json] [--discover]",
      note: "(send the site, its locations, the cluster, its nodes and guests to the CMDB, and each lan uplink leg's cable with its bond as redundancyGroup)",
      options: [
        ["--json", "Print the report instead of sending it; with uplink legs the switch inventory places, an array: the site's report, then one per leg."],
        ["--discover", "Full depth, one more read per node: every NIC and disk, ZFS layouts, storages, PCI devices, guests' NICs, corosync links."],
      ] },
    { usage: "test [--deep] [--verbose]",
      note: "(run every deployed module's tests, from every repository; one line per module, each module's output in ~/logs/site-test-<time>/)",
      options: [
        ["--deep", "Forward --deep to each module test (heavy / regression suite; creates real VMs)."],
        ["--verbose", "Print every module test's whole output as it runs, instead of one line per module."],
      ] },
    { usage: "subscription set --user <account> [--host <h>] [--repo <org/name>] [--branch <b>] [--switch] [--no-check]", effect: { noPreview: "stores this site's subscriber token in ~/secrets and registers git's credential helper for the repositories it reads, not the whole forge" },
      note: "(the token is read from the terminal, never from the command line)",
      options: [
        ["--user <account>", "The forge account the token was issued to (needed the first time)."],
        ["--host <h>", "The TAPPaaS forge (default forgejo.tappaas.org)."],
        ["--repo <org/name>", "What the token reads (default TAPPaaSBiz/TAPPaaS; a staging site: TAPPaaS/TAPPaaS)."],
        ["--branch <b>", "The branch to follow with --switch (default stable; a staging site: staging)."],
        ["--switch", "Also point the TAPPaaS repository at the subscriber line."],
        ["--no-check", "Do not ask the forge whether it accepts the token."],
      ] },
    { usage: "subscription show [--offline]", effect: "read",
      options: [["--offline", "Do not ask the forge whether it accepts the token."]] },
    { usage: "subscription clear [--switch]", effect: { noPreview: "removes the token and the credential helper" },
      options: [["--switch", "Also point the TAPPaaS repository back at the public line."]] },
    { usage: "subscription repo add|remove <org/name>", effect: { noPreview: "lets the subscription token read one more repository on its forge (or stops it), registering git's credential helper for that repository's URLs only" } },
    { usage: "subscription repo-token set <org/name> --user <account> [--host <h>] [--no-check]", effect: { noPreview: "stores a repository's own read token in ~/secrets and registers git's credential helper for that repository's URLs only" },
      note: "(for a repository read with an account of its own; the token is read from the terminal, never from the command line)",
      options: [
        ["--user <account>", "The forge account the token was issued to (needed the first time)."],
        ["--host <h>", "The forge (default: the subscription's, else forgejo.tappaas.org)."],
        ["--no-check", "Do not ask the forge whether the account can read the repository."],
      ] },
    { usage: "subscription repo-token clear <org/name> [--host <h>]", effect: { noPreview: "removes a repository's own token; nothing answers for it unless the subscription token reads it" },
      options: [["--host <h>", "The forge (default: the subscription's, else forgejo.tappaas.org)."]] },
    { usage: "subscription set-artifact-keeper --user <account> [--host <h>] [--no-check]", effect: { noPreview: "stores this site's Artifact Keeper token (a closed solution's binaries) in ~/secrets" },
      note: "(the token is read from the terminal, never from the command line; account and token come on the hand-over sheet with the forge token)",
      options: [
        ["--user <account>", "The Artifact Keeper account the token was issued to (needed the first time)."],
        ["--host <h>", "The TAPPaaS Artifact Keeper (default artifacts.tappaas.org)."],
        ["--no-check", "Do not ask Artifact Keeper whether it accepts the token."],
      ] },
    { usage: "subscription clear-artifact-keeper", effect: { noPreview: "removes the Artifact Keeper token" } },
    { usage: "support list [--json]", effect: "read",
      note: "(the support bundles kept on the mothership, newest first, with why each was made)" },
    { usage: "support bundle --reason <text> [--unit <unit>]... [--since <time> [--until <time>]] [--no-cluster] [--mail [--to <addr>] [--note <text>]] [--dry-run]",
      note: "(pack the logs of a problem, the site's state and its configuration with personal data and secrets removed, into one file to send a supporter)",
      options: [
        ["--reason <text>", "REQUIRED. Why it is made; written into the bundle."],
        ["--unit <unit>", "A systemd unit whose journal goes in (update-tappaas.service, tappaas-console.service, …); repeatable."],
        ["--since <time>", "Start of the window, in journalctl's syntax (-3h, \"2026-11-14 08:00\"): the journal lines and the module test logs written in it. Default: the first unit's last run, else the last two hours."],
        ["--until <time>", "End of the window (default: now)."],
        ["--no-cluster", "Do not ask a node for the cluster's state (when the nodes are the problem)."],
        ["--mail", "Mail it when made, to the site's email."],
        ["--to <addr>", "With --mail: one address instead of the site's email."],
        ["--note <text>", "With --mail: the mail's text."],
        ["--dry-run", "Say what would go in and where it would be mailed; make and send nothing."],
      ] },
    { usage: "support mail <bundle> [--to <addr>] [--note <text>] [--dry-run]",
      note: "(mail a bundle already made — its file name from support list, or latest)",
      options: [
        ["--to <addr>", "One address instead of the site's email."],
        ["--note <text>", "The mail's text."],
        ["--dry-run", "Say what would be mailed to whom; send nothing."],
      ] },
    { usage: "support test [--to <addr>] [--dry-run]", effect: { dryRun: "--dry-run" },
      note: "(prove alert mail works: a test ALERT with a bundle of the last update run, then its RESOLVED as a reply)",
      options: [
        ["--to <addr>", "One address instead of the site's email."],
        ["--dry-run", "Say what would be sent to whom; make and send nothing."],
      ] },
  ],
  common: [
    ["--config-dir DIR", "Config root (default: $TAPPAAS_CONFIG or /home/tappaas/config)."],
    ["--json", "Machine-readable output for list/show."],
  ],
  notes: [
    "Owns config/site.json (the Site singleton). add (create-site.sh), repository\n" +
      "add/modify/delete (repository.sh) are thin delegations to the still-live bash\n" +
      "tools; validate wraps validate-site.sh. TS owns config CRUD + validate + reconcile.",
  ],
};

function usage(): void {
  info(renderHelp(HELP));
}

// ── option parsing ─────────────────────────────────────────────────────
interface Opts {
  configDir: string;
  siteFile?: string;
  schemaDir: string;
  apply: boolean;
  deep: boolean;
  force: boolean;
  json: boolean;
  // generic --key value capture for `site modify` / `node add` / `repository add`.
  flags: Map<string, string>;
  // every value of a repeated --key (flags keeps the last): --signer.
  flagLists: Map<string, string[]>;
  boolFlags: Set<string>;
  rest: string[];
}

// Flags that take NO value (everything else with a value is captured generically).
const NOARG = new Set(["--apply", "--deep", "--force", "--json",
  "--install", "--pxe", "--provision", "--config-only", "--yes", "--no-wan", "--no-reboot", "--wipe",
  "--dry-run", "--no-git-pull", "--allow-disruption", "--rebuild-os", "--shutdown", "--erase", "--unsigned", "--primary", "--check",
  "--verbose", "--stop", "--discover", "--lost", "--archive", "--remove", "--mail", "--no-cluster", "--internet-down"]);

function parseOpts(args: string[]): Opts {
  const o: Opts = {
    configDir: defaultConfigDir(),
    schemaDir: defaultSchemaDir(),
    apply: false,
    deep: false,
    force: false,
    json: false,
    flags: new Map(),
    flagLists: new Map(),
    boolFlags: new Set(),
    rest: [],
  };
  for (let i = 0; i < args.length; i++) {
    const a = args[i];
    if (a === "--config-dir") {
      const v = args[i + 1];
      if (!v) die("--config-dir requires a path argument");
      o.configDir = v;
      i++;
    } else if (a === "--schema-dir") {
      const v = args[i + 1];
      if (!v) die("--schema-dir requires a path argument");
      o.schemaDir = v;
      i++;
    } else if (a === "--apply") {
      o.apply = true;
    } else if (a === "--deep") {
      o.deep = true;
    } else if (a === "--force") {
      o.force = true;
    } else if (a === "--json") {
      o.json = true;
    } else if (a.startsWith("--")) {
      // generic flag. If the next token is a value (not another flag), capture it.
      const next = args[i + 1];
      if (NOARG.has(a) || next === undefined || next.startsWith("--")) {
        o.boolFlags.add(a);
      } else {
        // allow repeated --pool: store last; node add reads rest for pools.
        o.flags.set(a, next);
        o.flagLists.set(a, [...(o.flagLists.get(a) ?? []), next]);
        i++;
      }
    } else {
      o.rest.push(a);
    }
  }
  return o;
}

// The node's CIs as the CMDB has them (nodecis.ts), unless reports are off.
function nodeCisUnlessOff(name: string): NodeCis | null {
  return process.env.TAPPAAS_CMDB === "off" ? null : nodeCis(name);
}

// The node's CI ends (ADR-040 D7), and with it what is known by it — its
// pools and its software (retireObjects); cmdb-controller ends them with the
// node too, also any this read missed.
function retireNodeCis(name: string, cis: NodeCis | null, nodesDir: string): void {
  reportChange({ source: SOURCE, verb: `node delete ${name}`, objects: retireObjects(name, cis), configDir: nodesDir });
  if (cis) info(`${GN}✓${CL} ${retireLine(name, cis, true)}`);
}

// A deleted node's pvehost module instance (ADR-026 D4) goes with it, never
// --decommission — the machine is not touched. Left behind, it is a module for
// a node the site no longer has (#729 §3). By default the record is deleted
// (module-manager delete --remove): a removed node is gone from the modules
// list; the CMDB keeps the machine's history (its object is ended, not
// erased). archive: keep it, listed as archived, for a script that reads it.
// A node is a foundation (site-scoped) module, which delete refuses without
// --force; a node still some module's Host is refused even so.
function unregisterNodeModule(name: string, configDir: string, archive = false): void {
  const cfg = `${configDir.replace(/\/$/, "")}/${name}.json`;
  if (!existsSync(cfg)) return;
  try {
    if (!String(JSON.parse(readFileSync(cfg, "utf8")).moduleSource ?? "").endsWith("/pvehost")) return;
  } catch { return; }
  const r = spawnGuarded("module-manager", ["delete", name, archive ? "--archive" : "--remove", "--force"], { stdio: "inherit" });
  if (r.status === 0) info(`${GN}✓${CL} its node record is ${archive ? "archived" : "deleted"} and unregistered`);
  else warn(`the node record '${name}' is still registered — module-manager delete ${name}${archive ? " --archive" : " --remove"} --force`);
}

// `node add --config-only`: the node's pvehost record, config/<name>.json,
// written the way `module add` writes a config (copy-update-json.sh, from the
// pvehost module's source) without its install — nothing contacts the node.
function writeNodeRecord(configDir: string, name: string, pools: string[]): void {
  const site = loadRaw(`${configDir}/site.json`) as { repositories?: { name?: string; path?: string }[] };
  const repo = (site.repositories ?? []).find((r) => r.name === "TAPPaaS")?.path ?? "/home/tappaas/TAPPaaS";
  const moduleDir = process.env.SITE_PVEHOST_DIR ?? `${repo}/src/foundation/pvehost`;
  if (!existsSync(`${moduleDir}/pvehost.json`)) die(`node add: the pvehost module is not at ${moduleDir}`);
  const args = ["pvehost", "--instance", name, "--address", `${name}.${mgmtDomain()}`, "--zone0", "mgmt", "--environment", "mgmt"];
  if (pools.length > 0) args.push("--storagePools", JSON.stringify(pools));
  const r = spawnGuarded(process.env.SITE_COPY_JSON_BIN ?? "copy-update-json.sh", args, {
    cwd: moduleDir,
    stdio: "inherit",
    env: { ...process.env, CONFIG_DIR: configDir },
  });
  if (r.status !== 0) die(`node add: writing config/${name}.json failed (copy-update-json.sh exited ${r.status ?? -1})`);
}

function siteFileOf(o: Opts): string {
  return o.siteFile ?? `${o.configDir.replace(/\/$/, "")}/site.json`;
}

// ── `site` (singleton) ─────────────────────────────────────────────────
function cmdSite(o: Opts): void {
  const sub = o.rest[0];
  if (!sub) die("site: expected 'show' or 'modify'");
  const siteFile = siteFileOf(o);

  if (sub === "show") {
    const raw = loadRaw(siteFile);
    if (Object.keys(raw).length === 0) die(`site.json not found: ${siteFile}`);
    // --json → the exact on-disk document; default → a concise human summary
    // (consistent with `node list` / `repository list`).
    if (o.json) {
      info(JSON.stringify(raw, null, 2));
      return;
    }
    const site: Site = loadSite(siteFile);
    const loc = site.primaryLocation ? site.locations[site.primaryLocation] ?? null : null;
    const net = site.network ?? {};
    // Either shape; daily/none carry no weekday (#447, ADR-017 D7).
    const sched = readSchedule(site.updateSchedule);
    const schedStr = sched.frequency
      ? [
          sched.frequency,
          sched.weekday,
          sched.hour != null && sched.frequency !== "none" ? `@ ${String(sched.hour).padStart(2, "0")}:00` : null,
        ]
          .filter((x) => x != null && x !== "")
          .join(" ")
      : "(unset)";
    const nodes = site.nodes;
    const repos = site.repositories ?? [];
    const lbl = (k: string): string => `${GN}${(k + ":").padEnd(15)}${CL}`;
    info(`${lbl("Site")}${site.name}${site.displayName && site.displayName !== site.name ? ` (${site.displayName})` : ""}`);
    info(`${lbl("Owner")}${site.owner || "(unset)"}`);
    info(`${lbl("Email")}${site.email || "(unset)"}`);
    info(`${lbl("Support email")}${site.supportEmail || "(unset)"}`);
    // The code's version, read live from the checkout (ADR-028 D13). site.json's
    // `version` is the release the site was installed from, written once.
    const tp = repos.find((r) => r.name === "TAPPaaS")?.path ?? "/home/tappaas/TAPPaaS";
    const running = runningVersion(tp);
    info(`${lbl("TAPPaaS")}${running ?? "(no release tag in the checkout)"}${site.channel ? `  (${site.channel} channel)` : ""}`);
    info(`${lbl("Installed from")}${site.version || "(unset)"}`);
    // The primary location (ADR-036 D1): the site's time is set from it, and an
    // off-site copy is compared with it (#609). The others by name.
    info(`${lbl("Location")}${loc ? `${loc.name}${loc.displayName && loc.displayName !== loc.name ? ` (${loc.displayName})` : ""} — ${placeText(loc)}${loc.timezone ? ` · ${loc.timezone}` : ""}` : "(unset)"}`);
    if (loc && (loc.latitude !== undefined || loc.longitude !== undefined)) {
      info(`${lbl("Position")}${[loc.latitude, loc.longitude].map((v) => (v === undefined ? "?" : String(v))).join(", ")}`);
    }
    info(`${lbl("Locale")}${[site.locale, site.keyboard ? `keyboard ${site.keyboard}` : undefined].filter(Boolean).join(" · ") || "(unset)"}`);
    const others = Object.values(site.locations).filter((l) => l.name !== site.primaryLocation);
    if (others.length) info(`${lbl("Locations")}${others.map((l) => `${l.name}${l.kind === "remote" ? " (remote)" : ""}`).join("  ")}`);
    info(`${lbl("Network")}publicIp=${net.publicIp ?? "(unset)"}  isp=${net.isp ?? "(none)"}  ipv6=${site.ipv6 ? "yes" : "no"}`);
    info(`${lbl("Size")}${site.size ?? "medium"}`);
    info(`${lbl("Update")}${schedStr}  (auto-reboot: ${site.automaticReboot ? "yes" : "no"}, keep ${site.snapshotRetention ?? "?"})`);
    info(`${lbl("Nodes")}${nodes.length ? nodes.map((n) => `${n.name} [${n.storagePools.join(", ")}]`).join("  ") : "(none)"}`);
    // ADR-033 D10: what each repository runs, from the last signature check.
    const sigFile = `${o.configDir.replace(/\/$/, "")}/sbom/signatures.json`;
    let sigs: Record<string, string> = {};
    try {
      const doc = JSON.parse(readFileSync(sigFile, "utf8")) as { repositories?: { name: string; status: string; tag?: string }[] };
      for (const r of doc.repositories ?? []) sigs[r.name] = r.status === "verified" ? `verified ${r.tag ?? ""}`.trim() : r.status;
    } catch {
      sigs = {};
    }
    info(`${lbl("Repositories")}${repos.length ? repos.map((r) => `${r.name}${r.branch ? "@" + r.branch : ""}${sigs[r.name] ? ` [${sigs[r.name]}]` : ""}`).join("  ") : "(none)"}` +
      (site.requireSigned ? "  — signed releases required" : ""));
    info(`${lbl("Backup")}${site.backup ? JSON.stringify(site.backup) : "(none)"}`);
    return;
  }

  if (sub === "modify") {
    const raw = loadRaw(siteFile);
    if (Object.keys(raw).length === 0) die(`site.json not found: ${siteFile}`);
    // --check: the change in one line, or "[refused] <why>" (cli.ts refused).
    const check = o.boolFlags.has("--check");
    const no = check ? refused : die;
    // A field whose change class is not in-place is refused before anything
    // is written, with the schema's reason.
    for (const field of ["name", "version", "defaultEnvironment"]) {
      if (!o.flags.has(`--${field}`) && !o.boolFlags.has(`--${field}`)) continue;
      no(`site modify: --${field} is refused — ${refusedField(siteSchema(o.schemaDir), field) ?? "not changed by site modify"}`);
    }
    let changed = 0;
    const changes: string[] = []; // "<path>=<value>", in the order given
    const put = (path: string[], v: unknown): void => {
      setDeep(raw, path, v);
      changes.push(`${path.join(".")}=${typeof v === "string" ? v : JSON.stringify(v)}`);
      changed++;
    };
    // The approved editable surface: scalar site-wide fields, mapped to schema
    // paths. The repositories list is NOT modifiable here — it has its own
    // CRUD (repository …); the nodes are their pvehost instances (node …).
    // (Environments and organizations are not site fields at all — they are the
    // config/environments/ and config/identities/organizations/ files.)
    const setStr = (flag: string, path: string[]): void => {
      const v = o.flags.get(flag);
      if (v === undefined) return;
      put(path, v);
    };
    const setBool = (flag: string, path: string[]): void => {
      const v = o.flags.get(flag);
      if (v === undefined) return;
      if (v !== "true" && v !== "false") no(`${flag} must be true|false`);
      put(path, v === "true");
    };
    const setInt = (flag: string, path: string[]): void => {
      const v = o.flags.get(flag);
      if (v === undefined) return;
      const n = parseInt(v, 10);
      if (!Number.isInteger(n)) no(`${flag} must be an integer`);
      put(path, n);
    };
    // A coordinate is not an integer: 55.6761 is the point of it (#408).
    const setNum = (flag: string, path: string[], min: number, max: number): void => {
      const v = o.flags.get(flag);
      if (v === undefined) return;
      const n = Number(v);
      if (!Number.isFinite(n)) no(`${flag} must be a number, in decimal degrees`);
      if (n < min || n > max) no(`${flag} must be between ${min} and ${max}`);
      put(path, n);
    };

    // A comma list; '' is the empty list.
    const setList = (flag: string, path: string[]): void => {
      const v = o.flags.get(flag) ?? (o.boolFlags.has(flag) ? "" : undefined);
      if (v === undefined) return;
      put(path, v.split(",").map((x) => x.trim()).filter(Boolean));
    };
    const setRange = (flag: string, path: string[], min: number, max: number): void => {
      const v = o.flags.get(flag);
      if (v === undefined) return;
      if (!/^\d+$/.test(v) || Number(v) < min || Number(v) > max) no(`${flag} must be an integer ${max === Infinity ? `of ${min} or more` : `${min}-${max}`}`);
      put(path, Number(v));
    };

    // ── channel (ADR-028 D9) ───────────────────────────────────────────
    // A promise about risk, not a location: the branch each repository tracks
    // is where the code sits. They are expected to agree, and this warns when
    // they do not rather than refusing — a site may legitimately sit between
    // the two for a moment while the operator moves both.
    const CHANNELS = ["unstable", "staging", "production"] as const;

    // Which branch realizes which channel is the REPOSITORY's statement, read
    // from channels.json at its root (ADR-028 D11) — not a map hardcoded here,
    // which was only ever true of the TAPPaaS source. Returns null when the
    // repository declares nothing, so a caller can tell "unstable" from
    // "nobody said"; the difference is the whole point of the warning.
    const declaredChannels = (repoPath?: string): Record<string, string[]> | null => {
      if (!repoPath) return null;
      const f = `${repoPath}/channels.json`;
      if (!existsSync(f)) return null;
      try {
        const j = JSON.parse(readFileSync(f, "utf8")) as Record<string, unknown>;
        const out: Record<string, string[]> = {};
        for (const [k, v] of Object.entries(j)) {
          if (k.startsWith("_")) continue;        // _README and friends
          if (Array.isArray(v)) out[k] = v.filter((x): x is string => typeof x === "string");
        }
        return out;
      } catch { return null; }                     // unreadable reads as undeclared
    };
    // A branch listed in no channel is UNSTABLE — the safe direction, so an
    // unrecognised branch is never mistaken for production.
    const branchChannel = (decl: Record<string, string[]>, branch: string): string => {
      for (const c of CHANNELS) if ((decl[c] ?? []).includes(branch)) return c;
      return "unstable";
    };
    const setChannel = (): void => {
      const v = o.flags.get("--channel");
      if (v === undefined) return;
      if (!CHANNELS.includes(v as typeof CHANNELS[number])) {
        no(`--channel must be one of: ${CHANNELS.join(" | ")}`);
      }
      const from = typeof raw.channel === "string" ? raw.channel : undefined;
      // "Towards production" means towards OLDER code. ADR-025 migrations are
      // forward-only, so a site that has applied one cannot run code that
      // predates it — the move is allowed, but not by accident.
      const rank = (c?: string): number => (c ? CHANNELS.indexOf(c as typeof CHANNELS[number]) : -1);
      if (from && rank(v) > rank(from)) {
        const forced = o.flags.has("--force");
        const msg = `${from} → ${v} moves this site BACKWARDS, to older code. `
          + `Config migrations do not run backwards, so a migration this site has `
          + `already applied cannot be undone by switching channel.`;
        if (!forced) {
          no(`${msg}\n       Re-run with --force if that is what you mean.`);
        }
        warn(msg);
        warn(`--force given: setting the channel anyway.`);
      }
      put(["channel"], v);
      // The branch is not changed here — repository modify owns it — but a
      // disagreement is worth saying at the moment it is created.
      // EVERY registered repository, not just TAPPaaS (ADR-028 D11): the channel
      // is a claim about everything this site tracks. A site on `production`
      // whose Community checkout sits on somebody's `main` is not a production
      // site. Nothing is switched here — repository modify owns the branch, and
      // a branch change is a code change to a live site — but the disagreement
      // is named at the moment it is created, with the command that settles it.
      const repos = Array.isArray(raw.repositories) ? raw.repositories : [];
      let undeclared = 0, disagree = 0;
      for (const r of repos as Array<Record<string, unknown>>) {
        const name = typeof r.name === "string" ? r.name : "?";
        const br = typeof r.branch === "string" ? r.branch : undefined;
        const path = typeof r.path === "string" ? r.path : undefined;
        const decl = declaredChannels(path);
        if (decl === null) {
          undeclared++;
          warn(`${name} declares no channels.json — every branch in it reads as unstable.`);
          warn(`  Add one at its root, or accept that this site cannot claim '${v}' for it.`);
          continue;
        }
        const want = decl[v] ?? [];
        if (br === undefined) continue;
        if (want.includes(br)) continue;            // already right
        disagree++;
        if (want.length === 0) {
          warn(`${name} declares no branch for channel '${v}' — it tracks '${br}' (${branchChannel(decl, br)}).`);
        } else {
          warn(`channel ${v} expects ${name} on '${want[0]}', but it tracks '${br}' (${branchChannel(decl, br)}).`);
          warn(`  Bring them together: site-manager repository modify ${name} --branch ${want[0]}`);
        }
      }
      if (undeclared > 0 || disagree > 0) {
        warn(`The channel is set to '${v}', but ${undeclared + disagree} repository/repositories do not yet match it.`);
      }
    };
    setChannel();

    setStr("--displayName", ["displayName"]);
    setStr("--owner", ["owner"]);
    setStr("--email", ["email"]);
    // #883: one address — site-notify.sh puts it into a mail body as the
    // place to forward a support bundle. "" clears it.
    const sup = o.flags.get("--supportEmail");
    if (sup !== undefined && sup !== "" && !EMAIL.test(sup)) {
      no("--supportEmail must be one e-mail address (name@domain.tld)");
    }
    if (sup === "") {
      delete (raw as Record<string, unknown>).supportEmail;
      changes.push("supportEmail=(cleared)");
      changed++;
    } else setStr("--supportEmail", ["supportEmail"]);
    setBool("--automaticReboot", ["automaticReboot"]);
    const conc = o.flags.get("--updateConcurrency");
    if (conc !== undefined && !/^[1-8]$/.test(conc)) no("--updateConcurrency must be a whole number from 1 to 8");
    setInt("--updateConcurrency", ["updateConcurrency"]);
    const size = o.flags.get("--size");
    if (size !== undefined && !SIZES.includes(size)) no("--size must be small|medium|large");
    setStr("--size", ["size"]);
    setBool("--ipv6", ["ipv6"]);
    setBool("--requireSigned", ["requireSigned"]);
    setInt("--snapshotRetention", ["snapshotRetention"]);
    setStr("--backupTarget", ["backup", "target"]);
    setStr("--backupOffsite", ["backup", "offsite"]);
    // ADR-012 §3.2: the base of the Site → Environment → Module schedule
    // cascade. daily | weekly | monthly | HH:MM; nothing sub-daily.
    setStr("--backupDefaultSchedule", ["backup", "defaultSchedule"]);
    setStr("--backupDefaultRetention", ["backup", "defaultRetention"]);
    // The place fields are a location's (site-manager location modify); the
    // retired --location* spellings still reach the primary one — or, on a
    // site.json migration 0019 has not reached, the retired location itself.
    const { primary, legacy } = readLocations(raw);
    const placeAt = (field: string): string[] => (legacy || !primary ? ["location", field] : ["locations", primary, field]);
    const primaryFlag = o.flags.get("--primaryLocation");
    if (primaryFlag !== undefined) {
      const { locations } = readLocations(raw);
      if (legacy) no("site modify: --primaryLocation needs the locations migration 0019 makes first (it runs with the next update)");
      if (!locations[primaryFlag]) no(`site modify: --primaryLocation '${primaryFlag}' is not one of the site's locations (site-manager location list)`);
      if (!locations[primaryFlag].timezone) no(`site modify: '${primaryFlag}' records no timezone, and the primary location's is the site's: site-manager location modify ${primaryFlag} --timezone <tz>`);
    }
    setStr("--primaryLocation", ["primaryLocation"]);
    setStr("--locale", legacy ? ["location", "locale"] : ["locale"]);
    setStr("--keyboard", legacy ? ["location", "keyboard"] : ["keyboard"]);
    setStr("--locationLocale", legacy ? ["location", "locale"] : ["locale"]);
    setStr("--locationKeyboard", legacy ? ["location", "keyboard"] : ["keyboard"]);
    setStr("--locationCountry", placeAt("country"));
    setStr("--locationTimezone", placeAt("timezone"));
    setStr("--brandingLogo", ["branding", "logo"]);
    setStr("--brandingLogoDark", ["branding", "logoDark"]);
    setBool("--dnssec", ["dnssec"]);
    setList("--dnsBlocklistsLists", ["dnsBlocklists", "lists"]);
    setList("--dnsBlocklistsZones", ["dnsBlocklists", "zones"]);
    setList("--dnsBlocklistsAllow", ["dnsBlocklists", "allow"]);
    {
      const urls = (o.flags.get("--ipBlocklists") ?? "").split(",").map((x) => x.trim()).filter(Boolean);
      const bad = urls.filter((u) => !/^https?:\/\/\S+$/.test(u));
      if (bad.length) no(`--ipBlocklists: not an http(s) URL: ${bad.join(", ")}`);
      setList("--ipBlocklists", ["ipBlocklists"]);
    }
    setBool("--diskAutoGrowEnabled", ["diskAutoGrow", "enabled"]);
    setRange("--diskAutoGrowThreshold", ["diskAutoGrow", "threshold"], 1, 100);
    setRange("--diskAutoGrowGrowPercent", ["diskAutoGrow", "growPercent"], 1, Infinity);
    setRange("--diskAutoGrowMinGrowGB", ["diskAutoGrow", "minGrowGB"], 1, Infinity);
    setRange("--diskAutoGrowPoolCeiling", ["diskAutoGrow", "poolCeiling"], 1, 100);
    setRange("--healthAssessInterval", ["health", "assessInterval"], 1, 1440);
    setBool("--alertsIncludeLines", ["alerts", "includeLines"]);
    // ADR-046 D3: trace is never standing configuration.
    {
      const lv = o.flags.get("--performanceLevel");
      if (lv === "trace") no("--performanceLevel: trace is not a standing level — raise one object for a time: health-manager perf <ci> --level trace --until <time>");
      if (lv !== undefined && !["off", "basic", "service"].includes(lv)) no("--performanceLevel must be off, basic or service");
      setStr("--performanceLevel", ["performance", "level"]);
      const rs = o.flags.get("--performanceResolution");
      if (rs !== undefined && !["normal", "fine"].includes(rs)) no("--performanceResolution must be normal or fine");
      setStr("--performanceResolution", ["performance", "resolution"]);
      setRange("--performanceRetentionDays", ["performance", "retentionDays"], 1, 365);
    }
    setNum("--locationLatitude", placeAt("latitude"), -90, 90);
    setNum("--locationLongitude", placeAt("longitude"), -180, 180);
    setStr("--locationCity", placeAt("city"));
    setStr("--locationBuilding", placeAt(legacy ? "building" : "address"));
    setStr("--networkIsp", ["network", "isp"]);
    setStr("--networkPublicIp", ["network", "publicIp"]);
    // The WAN's IPv6: checked here so a mistyped address never reaches the
    // firewall, and a static WAN is complete before it is written.
    const v6 = (s: string): boolean => /^[0-9a-fA-F:]+$/.test(s) && s.includes(":") && (s.match(/::/g) ?? []).length <= 1;
    const v6cidr = (s: string, maxLen: number): boolean => {
      const [a, l, extra] = s.split("/");
      const n = Number(l);
      return extra === undefined && v6(a ?? "") && Number.isInteger(n) && n >= 1 && n <= maxLen;
    };
    const wanMode = o.flags.get("--wanIpv6Mode");
    if (wanMode !== undefined && !["dynamic", "static", "none"].includes(wanMode)) no("--wanIpv6Mode must be dynamic, static or none");
    const wanAddr = o.flags.get("--wanIpv6Address");
    if (wanAddr !== undefined && !v6cidr(wanAddr, 128)) no("--wanIpv6Address must be an IPv6 address with its length, e.g. 2001:db8:0:1::2/64");
    const wanGw = o.flags.get("--wanIpv6Gateway");
    if (wanGw !== undefined && !v6(wanGw)) no("--wanIpv6Gateway must be an IPv6 address, e.g. 2001:db8:0:1::1");
    const wanPfx = o.flags.get("--wanIpv6Prefix");
    if (wanPfx !== undefined && !v6cidr(wanPfx, 56)) no("--wanIpv6Prefix must be an IPv6 prefix of /56 or larger, e.g. 2001:db8:6648::/48");
    setStr("--wanIpv6Mode", ["network", "wan", "ipv6", "mode"]);
    setStr("--wanIpv6Address", ["network", "wan", "ipv6", "address"]);
    setStr("--wanIpv6Gateway", ["network", "wan", "ipv6", "gateway"]);
    setStr("--wanIpv6Prefix", ["network", "wan", "ipv6", "prefix"]);
    setRange("--wanIpv6PrefixLength", ["network", "wan", "ipv6", "prefixLength"], 48, 56);
    {
      const w6 = ((raw.network as Record<string, unknown> | undefined)?.wan as Record<string, unknown> | undefined)?.ipv6 as Record<string, unknown> | undefined;
      if (w6?.mode === "static") {
        const miss = ["address", "gateway", "prefix"].filter((k) => typeof w6[k] !== "string" || w6[k] === "");
        if (miss.length) no(`site modify: a static IPv6 WAN needs ${miss.map((k) => `--wanIpv6${k[0].toUpperCase()}${k.slice(1)}`).join(", ")} as well`);
      }
    }

    // updateSchedule is a [frequency, weekday, hour] tuple, not a scalar. Edit it
    // by component so a partial change (e.g. only --updateFrequency daily) keeps
    // the rest. daily/none carry no weekday — normalised to null.
    const freq = o.flags.get("--updateFrequency");
    const wday = o.flags.get("--updateWeekday");
    const hour = o.flags.get("--updateHour");
    if (freq !== undefined || wday !== undefined || hour !== undefined) {
      const cur = readSchedule(raw.updateSchedule);
      // No frequency recorded reads as daily, as the timer renders it (#801).
      let f: string = cur.frequency ?? "daily";
      let d: string | null = cur.weekday ?? null;
      let h: number | undefined = cur.hour ?? 2;
      if (freq !== undefined) {
        const FREQS = ["daily", "weekly", "monthly", "none"];
        if (!FREQS.includes(freq)) no(`--updateFrequency must be one of: ${FREQS.join(", ")}`);
        f = freq;
      }
      if (wday !== undefined) {
        const DAYS = ["Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday"];
        if (!DAYS.includes(wday)) no(`--updateWeekday must be one of: ${DAYS.join(", ")}`);
        d = wday;
      }
      if (hour !== undefined) {
        const n = parseInt(hour, 10);
        if (!Number.isInteger(n) || n < 0 || n > 23) no("--updateHour must be an integer 0-23");
        h = n;
      }
      // daily/none run every day / never — a weekday would be meaningless.
      if (f === "daily" || f === "none") d = null;
      else if (d == null || d === "") no(`--updateWeekday is required for a '${f}' schedule`);
      // Written in the object form, always: a modify that put the triple back
      // on a migrated site would undo 0003, which the ledger says is done.
      put(["updateSchedule"], writeSchedule(f, d, h));
    }

    // --unset (ADR-020 D11): optional fields only. The schedule has a value
    // that means "never" (--updateFrequency none), not an absence.
    const unset = o.flags.get("--unset");
    if (unset !== undefined) {
      const required = ((siteSchema(o.schemaDir)?.required ?? []) as string[]);
      for (const f of unset.split(",").map((x) => x.trim()).filter(Boolean)) {
        if (!(f in MODIFY_SHORTCUTS.site)) no(`site modify: --unset ${f}: not a field site modify sets`);
        if (f.startsWith("updateSchedule.")) no(`site modify: the update schedule cannot be removed — --set updateSchedule.frequency=none stops it`);
        if (required.includes(f.split(".")[0])) no(`site modify: ${f} is required and cannot be removed`);
        if (unsetDeep(raw, f.split("."))) {
          changes.push(`${f}=(removed)`);
          changed++;
        }
      }
      if (changed === 0) {
        info(`site: nothing to remove (${unset}); site.json unchanged`);
        return;
      }
    }

    if (changed === 0) no("site modify: no recognised --<field> given (see --help)");
    const what = `site: ${changes.join(", ")}; site.json otherwise unchanged`;
    if (check) {
      info(o.json ? JSON.stringify(raw, null, 2) : `[check] would modify ${what}`);
      return;
    }
    writeSite(siteFile, raw);
    info(`${GN}✓${CL} modified ${what} — run 'validate' to confirm`);
    // ADR-046 D3: the level reaches the Proxmox and PBS metric servers and every
    // guest's pipeline now, the retention the store — no rebuild.
    if (changes.some((c) => c.startsWith("performance.")) && o.configDir === defaultConfigDir()) {
      const r = spawnGuarded(process.env.SITE_METRICS_TARGET_BIN ?? "tappaas-metrics-target.sh", ["site", "apply"], { encoding: "utf8" });
      if (r.status === 0) info(`  ${(r.stdout ?? "").trim().split("\n").pop() ?? "the performance level is applied"}`);
      else warn("  the performance level is written but not applied everywhere yet — tappaas-metrics-target.sh site apply");
    }
    // ADR-017 D2: a new schedule takes effect now — re-render the timer. Only
    // for the site's own config, never for a --config-dir copy.
    if ((freq !== undefined || wday !== undefined || hour !== undefined) && o.configDir === defaultConfigDir()) {
      const r = spawnGuarded(process.env.SITE_SYSTEMCTL_BIN ?? "systemctl", ["start", "update-tappaas-schedule.service"], { encoding: "utf8" });
      if (r.status === 0) info("  update timer re-rendered from the new schedule");
      else warn("  could not re-render the update timer — it takes effect at the next boot or update (systemctl start update-tappaas-schedule.service)");
    }
    return;
  }

  die(`site ${sub}: unknown subcommand (expected 'show' | 'modify')`);
}

// Set raw[path...] = value, creating intermediate objects.
// updateSchedule in either shape (ADR-017 D7). The named object is what is
// written from here on; the legacy [frequency, weekday, hour] triple is still
// READ, because a restored backup or a site on an older release can hold one
// and a reader that refused it would take that site's updates away. Migration
// 0003 is what converts a site; this is what keeps the CLI honest until then.
//
// `weekday` comes back only where a reader honours it: under daily and none it
// was always inert, and showing it is how a site came to believe in a weekly
// update it was not getting (#447).
export function readSchedule(v: unknown): { frequency?: string; weekday?: string | null; hour?: number } {
  if (Array.isArray(v)) {
    const [f, d, h] = v as unknown[];
    const freq = typeof f === "string" ? f : undefined;
    const inert = freq === "daily" || freq === "none";
    return {
      frequency: freq,
      weekday: inert ? null : (typeof d === "string" ? d : null),
      hour: typeof h === "number" ? h : (typeof h === "string" && /^\d+$/.test(h) ? parseInt(h, 10) : undefined),
    };
  }
  if (v && typeof v === "object") {
    const o = v as Record<string, unknown>;
    const freq = typeof o.frequency === "string" ? o.frequency : undefined;
    const inert = freq === "daily" || freq === "none";
    return {
      frequency: freq,
      weekday: inert ? null : (typeof o.weekday === "string" ? o.weekday : null),
      hour: typeof o.hour === "number" ? o.hour : undefined,
    };
  }
  return {};
}

// The object a modify writes: no weekday under daily/none, no hour under none.
export function writeSchedule(f: string, d: string | null, h: number | undefined): Record<string, unknown> {
  const out: Record<string, unknown> = { frequency: f };
  if (f !== "daily" && f !== "none" && d) out.weekday = d;
  if (f !== "none") out.hour = h ?? 2;
  return out;
}

// One e-mail address: site-fields.json's pattern for supportEmail (the unit
// test holds the two together).
export const EMAIL = /^[^@\s<>,;"()]+@[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)+$/;

// Remove a dotted path; an object left empty by it goes too. False: not there.
function unsetDeep(obj: Record<string, unknown>, path: string[]): boolean {
  const [head, ...tail] = path;
  if (!(head in obj)) return false;
  if (tail.length === 0) {
    delete obj[head];
    return true;
  }
  const child = obj[head];
  if (child === null || typeof child !== "object" || Array.isArray(child)) return false;
  const gone = unsetDeep(child as Record<string, unknown>, tail);
  if (gone && Object.keys(child as object).length === 0) delete obj[head];
  return gone;
}

function setDeep(obj: Record<string, unknown>, path: string[], value: unknown): void {
  let cur = obj;
  for (let i = 0; i < path.length - 1; i++) {
    const k = path[i];
    if (typeof cur[k] !== "object" || cur[k] === null) cur[k] = {};
    cur = cur[k] as Record<string, unknown>;
  }
  cur[path[path.length - 1]] = value;
}

// ── `node` CRUD + reconcile (the pvehost instances, ADR-036 D6) ─────────
function cmdNode(o: Opts, client: SiteClient): void {
  const sub = o.rest[0];
  if (!sub) die("node: expected 'list' | 'add' | 'storage' | 'media' | 'usb' | 'delete' | 'reconcile' | 'reboot'");
  const siteFile = siteFileOf(o);
  // The nodes are the pvehost instances beside site.json (ADR-036 D6).
  const nodesDir = dirname(siteFile);

  if (sub === "reconcile") {
    // Capture cluster membership into site.json (docs/design/
    // node-provisioning.md N1): the scoped node slice of `reconcile`, exactly
    // as `repository reconcile` is the repo slice.
    const site: Site = loadSite(siteFile);
    const rec = recordingClient(client);
    const plan = computePlan(site, rec.client, {
      deep: false,
      apply: o.apply,
      siteFile,
      scope: "nodes",
    });
    reportMembership(nodesDir, rec);
    printPlan(plan, o.apply);
    if (o.apply && plan.actions.length > 0) {
      const res = applyPlan(client, plan);
      info("");
      for (const f of res.failures) warn(`${f.target} failed: ${f.error}`);
      info(`${GN}Applied ${res.applied} action(s) — check each new node's storage pools (node list) before installing modules on it.${CL}`);
    }
    return;
  }

  if (sub === "list") {
    const nodes = clusterNodes(nodesDir);
    if (o.json) {
      info(JSON.stringify(nodes, null, 2));
    } else if (nodes.length === 0) {
      info("(no nodes)");
    } else {
      for (const n of nodes) {
        info(`${n.name}\t[${n.storagePools.join(", ")}]${n.location ? `\t${n.location}` : ""}`);
      }
    }
    return;
  }

  if (sub === "add") {
    const name = o.flags.get("--name") ?? o.rest[1];
    if (!name) die("node add: expected --name <N> (or positional name)");
    if (!/^[A-Za-z0-9_-]+$/.test(name)) die(`node add: invalid name '${name}'`);
    // --pool may be given multiple times; parseOpts keeps only the last, so we
    // also accept trailing positionals after the name as pools.
    const pools = collectPools(o, name);
    // ADR-040 D8, asset first: the asset is checked before anything is
    // installed, and what its records say about its cabling fills in.
    const asset = o.flags.get("--asset");
    if (asset !== undefined) {
      const pdoc = readPositions();
      if (!pdoc) die(`node add: --asset needs config/positions.json (asset-manager asset add --kind server …)`);
      const bad = assetProblem(pdoc, asset);
      if (bad) die(`node add: ${bad}`);
      const cab = assetCabling(pdoc, asset);
      if (!o.flags.has("--switch-port") && cab.switchPort) {
        o.flags.set("--switch-port", cab.switchPort);
        info(`asset ${asset}'s recorded cable: port ${cab.port} to ${cab.switchPort} (--switch-port)`);
      }
      if (!o.flags.has("--mac") && cab.mac) {
        o.flags.set("--mac", cab.mac);
        info(`asset ${asset}'s MAC: ${cab.mac} (--mac)`);
      }
    }
    if (o.boolFlags.has("--config-only")) {
      // Just write the node's pvehost record (no machine contact).
      if (!existsSync(siteFile)) die(`site.json not found: ${siteFile}`);
      if (clusterNode(nodesDir, name)) die(`node '${name}' already exists`);
      if (existsSync(`${nodesDir}/${name}.json`)) die(`config/${name}.json already exists and is no pvehost instance — a node's instance is its node name`);
      writeNodeRecord(nodesDir, name, pools);
      info(`${GN}✓${CL} node '${name}' added as a pvehost instance (pools: ${pools.join(", ") || "none"})`);
      reportChange({ source: SOURCE, verb: `node add ${name}`, objects: [nodeObject(nodesDir, name)], configDir: nodesDir });
      // No machine to identify: only an asset named here is allocated.
      if (asset !== undefined) allocateNodeAsset(name, null, asset);
      return;
    }
    // Install is the default; --adopt <ipv4> joins a Proxmox installed by hand.
    // --install, --pxe and --provision are the former names of the default.
    const adopt = o.flags.get("--adopt");
    if (adopt !== undefined) {
      if (!/^(25[0-5]|2[0-4]\d|1?\d?\d)(\.(25[0-5]|2[0-4]\d|1?\d?\d)){3}$/.test(adopt)) {
        die(`node add: --adopt '${adopt}' is no IPv4 address — the address the hand-installed Proxmox answers ssh on`);
      }
      if (o.boolFlags.has("--install") || o.boolFlags.has("--pxe") || o.boolFlags.has("--provision")) {
        die("node add: --adopt joins a Proxmox installed by hand — it does not go with --install");
      }
      const installOnly = ["--switch-port", "--mac", "--boot-disk", "--boot-mirror", "--boot-filesystem", "--ttl"].filter((f) => o.flags.has(f));
      if (installOnly.length > 0) die(`node add: ${installOnly.join(", ")} ${installOnly.length > 1 ? "are" : "is"} for an install — --adopt joins a Proxmox installed by hand`);
    }
    // ADR-037 D4: a node joins on its boot pool; its data pools are a second step.
    if (pools.length > 0) {
      die(`node add: data pools are not part of the join any more — add the node, then: ` +
          `site-manager node storage add ${name} <pool> --disks <serial,...> --layout <l> (node storage ${name} lists its disks)`);
    }
    if (o.boolFlags.has("--provision")) {
      warn("--provision is deprecated — installing is node add's default");
    }
    const mac = o.flags.get("--mac");
    if (mac && !/^[0-9a-f]{2}([:-][0-9a-f]{2}){5}$/i.test(mac)) {
      die(`node add: --mac '${mac}' is no MAC — six hex pairs, e.g. aa:bb:cc:dd:ee:ff (blank: learned on --switch-port)`);
    }
    const opts = {
      name,
      bootDisk: o.flags.get("--boot-disk"),
      bootFilesystem: o.flags.get("--boot-filesystem"),
      bootMirror: o.flags.get("--boot-mirror"),
      macs: mac ? [mac.toLowerCase().replace(/-/g, ":")] : [],
      wanPort: o.boolFlags.has("--no-wan") ? "" : o.flags.get("--wan-port"),
      lanPorts: o.flags.get("--lan-ports"),
      lanMode: o.flags.get("--lan-mode"),
      lanPrimary: o.flags.get("--lan-primary"),
      switchPort: o.flags.get("--switch-port"),
      ttlSeconds: Number(o.flags.get("--ttl") ?? 7200),
      yes: o.boolFlags.has("--yes"),
      noReboot: o.boolFlags.has("--no-reboot"),
      links: o.flags.get("--links"),
    };
    if (opts.links !== undefined) {
      const la = corosyncLinkArgs(opts.links, "0.0.0.0");
      if ("problem" in la) die(`node add: ${la.problem}`);
    }
    if (adopt === undefined) {
      // Bare machine: install (network boot or the USB stick) → join → capture (design N3).
      provisionNode(opts);
    } else {
      // A Proxmox installed by hand at <ipv4>: verify it and run the join
      // pipeline over ssh; the join moves it to the node's mgmt address.
      adoptNode(opts, adopt);
    }
    if (existsSync(`${nodesDir}/${name}.json`)) {
      reportChange({ source: SOURCE, verb: `node add ${name}`, objects: [nodeObject(nodesDir, name)], configDir: nodesDir });
      // The asset behind the node (ADR-040 D8): matched by what the machine
      // says of itself, or made; then allocated to this role.
      info(`${name}'s asset:`);
      allocateNodeAsset(name, `${name}.${mgmtDomain()}`, asset);
    }
    return;
  }

  if (sub === "storage") {
    const verb = o.rest[1];
    if (verb === "add") {
      const [node, pool] = [o.rest[2], o.rest[3]];
      if (!node || !pool) die("node storage add: expected <node> <pool> --disks <d,d> --layout <l>");
      addNodeStorage({
        node, pool,
        disks: (o.flags.get("--disks") ?? "").split(",").map((d) => d.trim()).filter(Boolean),
        layout: o.flags.get("--layout") ?? "",
        wipe: o.boolFlags.has("--wipe"),
      });
      return;
    }
    if (!verb) die("node storage: expected <node> (its disks) or add <node> <pool> ...");
    listNodeStorage(verb, o.json);
    return;
  }

  if (sub === "media") {
    const verb = o.rest[1];
    if (verb === "prepare") prepareMedia(o.force);
    else if (verb) die("node media: expected nothing (the status) or prepare [--force]");
    else listMedia(o.json);
    return;
  }

  if (sub === "usb") {
    const verb = o.rest[1];
    if (verb === "write") {
      const [node, device] = [o.rest[2], o.rest[3]];
      if (!node || !device) die("node usb write: expected <node> <device> --yes (node usb <node> lists the sticks)");
      writeNodeUsb(node, device, o.boolFlags.has("--yes"));
      return;
    }
    if (!verb) die("node usb: expected <node> (its sticks) or write <node> <device> --yes");
    listNodeUsb(verb, o.json);
    return;
  }

  if (sub === "delete") {
    const name = o.rest[1];
    if (!name) die("node delete: expected <name>");
    const inSite = clusterNode(nodesDir, name) !== null;
    // --remove was the opt-in to deletion; deletion is the default now, and
    // --remove is still accepted for scripts that give it.
    const archive = o.boolFlags.has("--archive");
    if (archive && o.boolFlags.has("--remove")) die("node delete: --archive keeps the record, --remove deletes it — give one");
    if (o.boolFlags.has("--asset")) die("node delete: --asset is keep or remove");
    const fate = assetFate(o.flags.get("--asset"), o.boolFlags.has("--lost"));
    if (typeof fate !== "string") die(`node delete: ${fate.refused}`);
    const record = archive ? "archived" : "deleted";

    if (o.boolFlags.has("--config-only")) {
      if (!inSite) die(`node '${name}' not found (site-manager node list)`);
      const cis = nodeCisUnlessOff(name);
      unregisterNodeModule(name, nodesDir, archive);
      retireNodeCis(name, cis, nodesDir);
      releaseNodeAsset(name, true, fate, nodesDir);
      return;
    }

    // The cluster side is the cluster module's (#417), as reboot is: preview by
    // default, --execute only with --apply, and the script asks for the node
    // name — and for ERASE — on the operator's terminal.
    const script = clusterScript("remove-node.sh");
    if (!script) die("remove-node.sh not found — is the cluster module installed? (module-manager show cluster)");
    const args = [o.apply ? "--execute" : "--dry-run"];
    if (o.boolFlags.has("--shutdown")) args.push("--shutdown");
    if (o.boolFlags.has("--erase")) args.push("--erase");
    if (o.boolFlags.has("--lost")) args.push("--lost");
    // --yes: the caller asked for the confirmations itself (the console's typed name).
    if (o.apply && o.boolFlags.has("--yes")) args.push("--yes");
    args.push(name);
    info(`${o.apply ? "" : "[preview] "}node delete '${name}' → ${script} ${args.join(" ")}`);
    const r = spawnGuarded(script, args, { stdio: "inherit" });
    const rc = r.status ?? -1;
    if (rc !== 0) die(`remove-node.sh exited ${rc} — the node's record and its asset are unchanged`);
    const cis = nodeCisUnlessOff(name);
    if (!o.apply) {
      if (inSite) info(`  then: its node record '${name}' is ${record}`);
      if (cis) info(`  ${retireLine(name, cis, false)}`);
      releaseNodeAsset(name, false, fate, nodesDir);
      return;
    }
    unregisterNodeModule(name, nodesDir, archive);
    retireNodeCis(name, cis, nodesDir);
    // The role ends; the asset is kept for its next role or removed (ADR-040 D7).
    releaseNodeAsset(name, true, fate, nodesDir);
    // A node rebuilt under this name brings a new host key: no stale pin here.
    for (const h of [name, `${name}.${mgmtDomain()}`]) spawnGuarded("ssh-keygen", ["-R", h], { stdio: "ignore" });
    return;
  }

  if (sub === "reboot") {
    const name = o.rest[1];
    if (!name) die("node reboot: expected <name>");

    // Refuse a node this site does not own, rather than letting the script
    // discover it later: the pvehost instances are the register of what
    // belongs here, and a typo should not reach a command that drains HA services.
    if (!clusterNode(nodesDir, name)) {
      die(`node '${name}' is not one of this site's nodes (site-manager node list)`);
    }

    const script = clusterScript("reboot-node.sh");
    if (!script) {
      die("reboot-node.sh not found — is the cluster module installed? (module-manager show cluster)");
    }

    // --apply maps to the script's --execute; anything else previews. The
    // script's own default is --dry-run, and so is ours: a reboot drains HA
    // services off a node, which is not something to do by omission.
    // o.apply, not o.flags: the parser lifts --apply into a dedicated boolean
    // (same field `node reconcile` and `site reconcile` read), so it never
    // appears in the generic flags map.
    const apply = o.apply;
    const mode = apply ? "--execute" : "--dry-run";
    info(`${apply ? "" : "[preview] "}node reboot '${name}' → ${script} ${mode}`);

    // stdio inherit: the operator watches the drain/reboot/failback live, and
    // --execute prompts for confirmation in the script itself.
    const r = spawnGuarded(script, [mode, name], { stdio: "inherit" });
    const rc = r.status ?? -1;
    if (rc !== 0) die(`reboot-node.sh exited ${rc}`);
    return;
  }

  if (sub === "qdevice") {
    const action = o.rest[1];
    if (!["add", "remove", "status"].includes(action ?? "")) die("node qdevice: add <host> | remove | status");
    const script = clusterScript("qdevice.sh");
    if (!script) die("qdevice.sh not found — is the cluster module installed? (module-manager show cluster)");
    const args = [action as string];
    if (action === "add") {
      const host = o.rest[2];
      if (!host) die("node qdevice add <host>");
      args.push(host);
      if (o.force) args.push("--force");
    }
    const user = o.flags.get("--user");
    if (user && action !== "status") args.push("--user", user);
    const r = spawnGuarded(script, args, { stdio: "inherit" });
    const rc = r.status ?? -1;
    if (rc !== 0) die(`qdevice.sh exited ${rc}`);
    return;
  }

  if (sub === "network") {
    // #40: the lan uplink is the cluster module's (lan-uplink.sh), as qdevice is.
    const action = o.rest[1];
    const node = o.rest[2];
    if (!["show", "set", "test"].includes(action ?? "")) die("node network: show | set | test <node>");
    if (!node) die(`node network ${action}: expected <node>`);
    const script = clusterScript("lan-uplink.sh");
    if (!script) die("lan-uplink.sh not found — is the cluster module installed? (module-manager show cluster)");
    const args = [action as string, node];
    if (action === "show" && o.json) args.push("--json");
    if (action === "set") {
      // The switch side first, so the new leg has its VLANs when the node's
      // change is verified (preview: only said).
      const lanSw = o.flags.get("--switch-port");
      const wanSw = o.flags.get("--wan-switch-port");
      if (wanSw && !o.flags.get("--wan-port")) die("node network set: --wan-switch-port goes with --wan-port");
      if (lanSw && !o.flags.get("--lan-ports")) die("node network set: --switch-port is the switch port of a lan port being added — give --lan-ports");
      for (const [v, role] of [[lanSw, "lan"], [wanSw, "wan"]] as const) {
        if (!v) continue;
        const sp = parseSwitchPort(v);
        if (!sp) die(`node network set: '${v}' is no <switch>:<port>, e.g. "USW Pro XG 10 PoE:2"`);
        prepareUplinkPort(sp, node, role, !o.apply || o.boolFlags.has("--config-only"));
      }
      for (const f of ["--lan-ports", "--lan-mode", "--lan-primary", "--mtu", "--switch-wait", "--wan-port"]) {
        const v = o.flags.get(f);
        if (v) args.push(f, v);
      }
      if (o.boolFlags.has("--config-only")) args.push("--config-only");
      if (o.boolFlags.has("--no-wan")) args.push("--no-wan");
      if (o.boolFlags.has("--no-wan") && o.flags.get("--wan-port")) die("node network set: --no-wan and --wan-port are each other's opposite — give one");
    }
    if (action !== "show") {
      args.push(o.apply ? "--execute" : "--dry-run");
      if (o.boolFlags.has("--yes")) args.push("--yes");
    }
    const r = spawnGuarded(script, args, { stdio: "inherit" });
    const rc = r.status ?? -1;
    if (rc !== 0) process.exit(rc > 0 ? rc : 1);
    return;
  }

  die(`node ${sub}: unknown subcommand`);
}

function collectPools(o: Opts, name: string): string[] {
  const pools: string[] = [];
  for (const p of (o.flags.get("--storage-pools") ?? "").split(",")) if (p.trim()) pools.push(p.trim());
  // --pool <p> and extra positionals: the spelling before --storage-pools.
  const single = o.flags.get("--pool");
  if (single) pools.push(single);
  // positionals after the node name (rest[0]=node, rest[1]=name?) are pools.
  for (const r of o.rest.slice(1)) {
    if (r !== name) pools.push(r);
  }
  return Array.from(new Set(pools));
}

// ── `repository` CRUD + reconcile ──────────────────────────────────────
function cmdRepository(o: Opts, client: SiteClient): void {
  const sub = o.rest[0];
  if (!sub) die("repository: expected 'list' | 'add' | 'introduce' | 'modify' | 'delete' | 'reconcile' | 'sync' | 'hold' | 'release' | 'stash'");
  const siteFile = siteFileOf(o);

  if (sub === "list") {
    const site = loadSite(siteFile);
    if (o.json) {
      info(JSON.stringify(site.repositories, null, 2));
    } else if (site.repositories.length === 0) {
      info("(no repositories)");
    } else {
      const holds = readHolds(o.configDir);
      const now = Math.floor(Date.now() / 1000);
      for (const r of site.repositories) {
        const h = holds.get(r.name);
        info(`${r.name}\t${r.url}\t${r.branch ?? "stable"}\t${r.managed ?? "full"}${h ? `\t${describeHold(h, now)}` : ""}`);
      }
    }
    return;
  }

  // Rebuild "--key value" pairs from parsed flags for the bash delegations
  // (parseOpts captures valued flags into o.flags, so o.rest holds positionals
  // only — forwarding o.rest alone would silently drop --url/--branch/etc.).
  // --signer may be given once per key: forward every one.
  const fwdSigners = (): string[] => (o.flagLists.get("--signer") ?? []).flatMap((v) => ["--signer", v]);
  const fwdFlags = (keys: string[]): string[] => {
    const out: string[] = [];
    for (const k of keys) {
      const v = o.flags.get(k);
      if (v !== undefined) out.push(k, v);
    }
    return out;
  };

  if (sub === "stash") {
    // #681: what a sync had to set aside stays discoverable through the
    // sanctioned surface, not only through `git stash list` in a checkout the
    // operator is told not to edit. --force is a flag, so forward it explicitly.
    const rest = o.rest.slice(1);
    if (o.force) rest.push("--force");
    process.exit(client.repositoryStash(rest));
  }

  if (sub === "sync") {
    // #814: one repository to its branch tip, with the sweep's guards and
    // without the sweep. repository.sh owns it — the repo-sync, hold and
    // migration-ledger code it needs is bash. One name only: the whole site is
    // `site-manager update`, which also runs the migrations.
    const rest = o.rest.slice(1);
    if (rest.length !== 1) die("repository sync: expected exactly one <name> (every repository: site-manager update)");
    if (o.boolFlags.has("--dry-run")) rest.push("--dry-run");
    const rc = client.repositorySync(rest);
    if (rc !== 0) throw new DieError(`repository sync ${rest[0]}: not synced (repository.sh exited ${rc})`);
    return;
  }

  if (sub === "validate-catalog") {
    // #463: the check lives beside repository.sh, which owns every catalog path.
    const rest = o.rest.slice(1);
    if (o.flags.has("--strict")) rest.push("--strict");
    process.exit(client.repositoryValidateCatalog(rest));
  }

  if (sub === "add") {
    // Thin delegation: repository.sh still owns URL validation, git clone +
    // checkout, catalog validation, and the VMID/name conflict scan, and writes
    // the site.json .repositories entry. Forward <url> + its valued flags.
    const url = o.rest[1];
    if (!url) die("repository add: expected <url>");
    const args = [url, ...fwdFlags(["--branch", "--managed", "--catalog"]), ...fwdSigners()];
    if (o.boolFlags.has("--unsigned")) args.push("--unsigned");
    const rc = client.repositoryAdd(args);
    if (rc !== 0) throw new DieError(`repository.sh add exited ${rc}`);
    return;
  }

  if (sub === "probe") {
    const url = o.rest[1];
    if (!url) die("repository probe: expected <url>");
    const rc = client.repositoryProbe([url, ...fwdFlags(["--branch"])]);
    if (rc !== 0) throw new DieError(`repository probe ${url}: not looked at (repository.sh exited ${rc})`);
    return;
  }

  if (sub === "introduce") {
    const name = o.rest[1];
    if (!name) die("repository introduce: expected <name> [--signer SHA256:<fp>]...");
    const rc = client.repositoryIntroduce([name, ...fwdSigners()]);
    if (rc !== 0) throw new DieError(`repository introduce ${name}: not verified (repository.sh exited ${rc})`);
    return;
  }

  if (sub === "modify") {
    const name = o.rest[1];
    if (!name) die("repository modify: expected <name> [--url <url>] [--branch <branch>]");
    // Thin delegation: repository.sh modify re-points origin (forge migration:
    // github.com -> codeberg.org) and/or switches branch on the live checkout,
    // then edits site.json. Forward <name> + --url/--branch.
    const flags = fwdFlags(["--url", "--branch"]);
    if (flags.length === 0) die("repository modify: expected --url and/or --branch");
    const rc = client.repositoryModify([name, ...flags]);
    if (rc !== 0) throw new DieError(`repository.sh modify exited ${rc}`);
    return;
  }

  if (sub === "delete") {
    const name = o.rest[1];
    if (!name) die("repository delete: expected <name>");
    // Thin delegation: repository.sh remove checks installed-module dependents,
    // rm -rf's the clone, and edits site.json. --force forwards through.
    const rc = client.repositoryRemove(name, o.force);
    if (rc !== 0) throw new DieError(`repository.sh remove exited ${rc}`);
    return;
  }

  if (sub === "hold") {
    const name = o.rest[1];
    const reason = o.flags.get("--reason");
    if (!name || !reason) die("repository hold: expected <name> --reason <text> [--until <when>]");
    if (!validRepoName(name)) die(`repository hold: '${name}' is not a repository name`);
    const site = loadSite(siteFile);
    if (!site.repositories.some((r) => r.name === name)) {
      die(`repository hold: '${name}' is not a repository in ${siteFile}`);
    }
    const now = Math.floor(Date.now() / 1000);
    let until: number;
    try {
      until = parseUntil(o.flags.get("--until") ?? DEFAULT_HOLD, now);
    } catch (e) {
      die((e as Error).message);
    }
    const by = process.env.SUDO_USER || process.env.USER || "unknown";
    const h = makeHold(name, reason, by, until!, now);
    const f = writeHold(o.configDir, h);
    info(`${name}: ${describeHold(h, now)}`);
    info(`  marker: ${f} — release early with: site-manager repository release ${name}`);
    return;
  }

  if (sub === "release") {
    const name = o.rest[1];
    if (!name) die("repository release: expected <name>");
    if (!validRepoName(name)) die(`repository release: '${name}' is not a repository name`);
    info(releaseHold(o.configDir, name)
      ? `${name}: hold released — the next sweep pulls it again`
      : `${name}: no hold`);
    return;
  }

  if (sub === "reconcile") {
    // repository reconcile = converge repositories[] to live clones (the (1)
    // own-concern half of `reconcile`, scoped to repos). Reuses the engine with
    // deep=false; we still emit only the repo actions. Descriptive per-repo
    // output so the operator sees WHAT was checked, not just an action count.
    const site = loadSite(siteFile);
    const plan = computePlan(site, client, {
      deep: false,
      apply: o.apply,
      siteFile,
      scope: "repositories",
    });
    info("");
    info(
      `Reconciling ${site.repositories.length} repository(ies) from site.json → live git clones` +
        `${o.apply ? "" : " (preview)"}:`,
    );
    for (const w of plan.warnings) warn(w);
    // #814: present and on its branch is not up to date. Say how far behind
    // origin each checkout is (ls-remote; nothing is fetched or moved).
    let behindAny = 0;
    for (const repo of site.repositories) {
      const br = repo.branch ?? "stable";
      const act = plan.actions.find((a) => a.target.startsWith(`repository ${repo.name} `));
      if (!act) {
        const p = client.repoProbe(repo.path ?? `/home/tappaas/${repo.name}`, br);
        if (p.head && p.tip && p.head !== p.tip) {
          behindAny++;
          info(`  ${YW}↓${CL} ${repoStatusLine(repo.name, br, p.head, p.tip, p.behind, null)} — site-manager repository sync ${repo.name}`);
        } else {
          info(`  ${GN}✓${CL} ${repo.name} @ ${br} — present, on the declared branch${p.head && p.tip ? ", current" : ""}`);
        }
      } else if (act.kind === "clone-repo") {
        info(`  ${YW}+${CL} ${repo.name} @ ${br} — ${o.apply ? "cloning" : "not cloned; would clone"} ${repo.url}`);
      } else {
        // checkout-repo target: "repository <name> → checkout <branch> (was <cur>)"
        const detail = act.target.replace(`repository ${repo.name} → `, "");
        info(`  ${YW}⟳${CL} ${repo.name} — ${o.apply ? "" : "would "}${detail}`);
      }
    }
    info("");
    if (plan.actions.length === 0 && behindAny > 0) {
      info(`${YW}Every repository is present and on its declared branch; ${behindAny} is behind origin (sync it, or wait for the sweep).${CL}`);
    } else if (plan.actions.length === 0) {
      info(`${GN}Converged — every repository is present and on its declared branch. Nothing to do.${CL}`);
    } else if (o.apply) {
      const res = applyPlan(client, plan);
      for (const f of res.failures) warn(`${f.target} failed: ${f.error}`);
      info(`${GN}Applied ${res.applied} action(s).${CL}`);
    } else {
      info(`${plan.actions.length} change(s) needed — re-run with --apply to perform them.`);
    }
    return;
  }

  die(`repository ${sub}: unknown subcommand`);
}

// ── top-level lifecycle verbs ──────────────────────────────────────────

// `validate` — validate site.json (= validate-site.sh).
// evacuate <node> — clear a node for maintenance (ADR-019 scenario C).
// The orchestration itself is in src/evacuate.ts so it is testable without a
// cluster; this is the CLI shell around it.
function cmdEvacuate(o: Opts, client: SiteClient): number {
  const node = o.rest[0];
  if (!node) die("evacuate: expected <node>");

  const configDir = dirname(siteFileOf(o));
  const r = evacuateNode(node, client, o.force === true, {
    readModule: (name) => readJsonObject(join(configDir, `${name}.json`)),
    confirm: (module, target, why) => {
      warn(`${module} (the firewall) would move to ${target}, but ${why}:`);
      warn(`  the internet will be down until ${module} is back on ${node}.`);
      if (o.boolFlags.has("--internet-down")) {
        warn("  Going on: the internet may be down (--internet-down).");
        return true;
      }
      return askTerminal(`  Type 'internet down' to evacuate ${node} anyway (anything else stops): `) === "internet down";
    },
  });
  if (r.unreachable) {
    warn(`${RD}Could not ask the cluster what runs on ${node} — is it reachable?${CL}`);
    return 1;
  }
  if (r.wanBlocked) {
    warn(`Nothing was moved. Give ${r.wanBlocked.target} its WAN cable first (site-manager node network show ${r.wanBlocked.target}),`);
    warn("  or pass --internet-down to move the firewall there anyway.");
    return evacuateExitCode(r);
  }
  if (r.considered.length === 0) {
    info(`${node} has no guests — nothing to evacuate.`);
    return 0;
  }

  info(`Evacuated ${r.moved.length}/${r.considered.length} guest(s) from ${node}`);
  if (r.deferred.length > 0) {
    warn(`Still on ${node}, needing downtime you have not authorized: ${r.deferred.join(", ")}`);
    warn(`Re-run with --force to move them offline (they will stop and restart).`);
  }
  if (r.failed.length > 0) {
    warn(`${RD}Failed to move: ${r.failed.join(", ")}${CL}`);
  }
  if (r.deferred.length === 0 && r.failed.length === 0) info(`${GN}${node} is clear.${CL}`);
  return evacuateExitCode(r);
}

function cmdValidate(o: Opts, client: SiteClient): void {
  const siteFile = o.rest[0] ?? siteFileOf(o);
  const errs = client.validateSite(siteFile);
  // What the schema cannot say (ADR-036 D1): the primary location exists and
  // has the site's timezone, and every location something names exists. The
  // names are looked for beside the site.json validated.
  if (existsSync(siteFile)) {
    try {
      const raw = loadRaw(siteFile);
      errs.push(...locationErrors(raw, dirname(siteFile)), ...nodeErrors(raw));
    } catch {
      // not JSON: validate-site.sh has said so
    }
  }
  if (errs.length === 0) {
    info(`${GN}✓${CL} site.json valid: ${siteFile}`);
    return;
  }
  for (const e of errs) console.error(`${RD}[Error]${CL} VALIDATION: ${e}`);
  die(`site.json has ${errs.length} validation error(s)`);
}

// ── the CMDB (ADR-040 D4) ──────────────────────────────────────────────

// `report`: interrogate the cluster and send (or print) what config/ and the
// cluster say. A cluster that does not answer is a warning: the config part
// is reported all the same.
function cmdReport(o: Opts, client: SiteClient): number {
  const configDir = dirname(siteFileOf(o));
  const discover = o.boolFlags.has("--discover");
  const live = client.readCluster(clusterNodes(configDir).map((n) => n.name), discover);
  if (live === null) warn("no cluster node answered — reporting what config/ says, without guests");
  // What network-manager topology reads (ADR-040 step 4). A node that does not
  // answer is left out, and the CMDB keeps what it last heard.
  else {
    for (const { name } of live.members) {
      const network = client.nodeNetwork(name);
      if (network) live.hosts[name] = { ...live.hosts[name], network };
    }
  }
  const site = existsSync(siteFileOf(o)) ? (loadRaw(siteFileOf(o)) as { repositories?: { name?: string; path?: string }[] }) : {};
  const repo = (site.repositories ?? []).find((r) => r.name === "TAPPaaS")?.path ?? "/home/tappaas/TAPPaaS";
  const main = siteObservation(configDir, live, runningVersion(repo), discover);
  const legs = uplinkReports(configDir, live);
  if (o.json && legs.length) {
    info(JSON.stringify([main, ...legs].map((r) => withStubs({ kind: "observation", ...r })), null, 2));
    return 0;
  }
  const rc = sendObservation(main, o.json, configDir, info);
  // A leg the CMDB refuses (a port not reported yet) is a warning: the site went.
  for (const leg of o.json ? [] : legs) if (sendObservation(leg, false, configDir, () => undefined) !== 0) warn(`the CMDB refused the uplink cable ${describeLeg(leg)}; it is sent again on the next report`);
  return rc;
}

const describeLeg = (r: CmdbReport): string => {
  const n = (ref: string): string => r.objects?.find((x) => x.ref === ref)?.name ?? "?";
  return `${n("switch")}:${n("port")} — ${n("server")}:${n("nic")}`;
};

// What the node slice of a reconcile read, reported as a side effect.
function reportMembership(configDir: string, rec: ReturnType<typeof recordingClient>): void {
  const live = rec.live();
  if (live !== null) reportObservation(membershipObservation(configDir, live, rec.pools), configDir);
}

// A site or location verb wrote site.json: the site and its locations as they
// are now; a deleted location ends.
function reportSiteChange(o: Opts, verb: string): void {
  const configDir = dirname(siteFileOf(o));
  const objects = siteObjects(configDir);
  if (o.rest[0] === "delete" && o.rest[1]) objects.push({ class: "location", name: o.rest[1], end: true });
  reportChange({ source: SOURCE, verb, objects, configDir });
}

// `reconcile` — converge site config → live (+ --deep cascade). Returns the
// exit code: 1 when any action (notably a cascade) failed to converge.
function cmdReconcile(o: Opts, client: SiteClient): number {
  const siteFile = siteFileOf(o);
  const site = loadSite(siteFile);
  const rec = recordingClient(client);
  const plan = computePlan(site, rec.client, { deep: o.deep, apply: o.apply, siteFile });
  reportMembership(dirname(siteFile), rec);
  printPlan(plan, o.apply);
  if (!o.apply || plan.actions.length === 0) return 0;

  const res = applyPlan(client, plan);
  info("");
  // A cascade that ran and failed is named here rather than swallowed: the
  // whole point is that `Applied N action(s)` must stop being printed over a
  // run where nothing converged.
  for (const f of res.failures) warn(`${f.target} failed: ${f.error}`);
  if (res.failures.length > 0) {
    info(
      `${RD}Applied ${res.applied} action(s); ${res.failures.length} failed.${CL}`,
    );
    return 1;
  }
  info(`${GN}Applied ${res.applied} action(s).${CL}`);
  return 0;
}

function printPlan(plan: { actions: { kind: string; target: string }[]; warnings: string[] }, apply: boolean): void {
  info("");
  info(`Plan: ${plan.actions.length} action(s), ${plan.warnings.length} warning(s)`);
  for (const w of plan.warnings) warn(w);
  for (const a of plan.actions) info(`  ${apply ? "" : "[preview] would "}${a.kind}: ${a.target}`);
  if (!apply) {
    info("");
    info("(preview — pass --apply to commit)");
  } else if (plan.actions.length === 0) {
    info(`${GN}Nothing to do — already converged.${CL}`);
  }
}

// `update` — run the whole-site update now (#588) by starting update-tappaas.service,
// the unit the timer starts too (ADR-017 D4), and following its journal. The
// options travel in a one-shot request (unitrun.ts): --force updates every module
// even when its pre-update test fails and opens the disruption window for
// rebootOk modules only (ADR-020 D8); --no-git-pull runs on whatever is checked
// out. --dry-run starts nothing: repository drift, then the sweep's plan.
function cmdUpdate(o: Opts, client: SiteClient): number {
  const dryRun = o.boolFlags.has("--dry-run");
  const noGitPull = o.boolFlags.has("--no-git-pull");
  const force = o.force === true;
  const allowDisruption = o.boolFlags.has("--allow-disruption");
  const rebuildOs = o.boolFlags.has("--rebuild-os");
  const nowSec = Math.floor(Date.now() / 1000);
  const holds = readHolds(o.configDir);

  if (o.boolFlags.has("--stop")) return cmdUpdateStop(o, client);
  if (dryRun) {
    // ADR-017 D4: starts nothing. Where each repository stands against its
    // origin, then the sweep's plan.
    const site = loadSite(siteFileOf(o));
    info("Repositories:");
    for (const r of site.repositories) {
      const branch = r.branch ?? "stable";
      const h = holds.get(r.name);
      const hold = h ? describeHold(h, nowSec) : null;
      const p = hold ? { head: null, tip: null, behind: null } : client.repoProbe(r.path ?? `/home/tappaas/${r.name}`, branch);
      info(`  ${repoStatusLine(r.name, branch, p.head, p.tip, p.behind, hold)}`);
    }
    return client.runUpdateDryRun(force, allowDisruption);
  }

  for (const h of holds.values()) info(`${YW}${h.repository}: ${describeHold(h, nowSec)}${CL}`);
  if (force) {
    warn(`${YW}--force: every module updates even if its pre-update test failed fatally.${CL}`);
  }
  if (allowDisruption) {
    warn(`${YW}--allow-disruption: modules with rebootOk may be rebooted or migrated offline now; the others keep disruptive changes deferred.${CL}`);
  }
  const state = client.unitState();
  if (state === "active" || state === "activating" || state === "deactivating") {
    die(`${UNIT} is already running (${state}). Follow it: journalctl -fu ${UNIT} · ` +
      `stop it after the module in progress: site-manager update --stop`);
  }
  const by = process.env.SUDO_USER || process.env.USER || "unknown";
  if (rebuildOs) info("--rebuild-os: every NixOS guest's system is built and switched, and every dependency service re-applied, changed or not.");
  writeRequest(o.configDir, buildRequest(force, allowDisruption, noGitPull, by, new Date(), rebuildOs));
  const started = client.startUnit();
  if (!started.ok) {
    dropRequest(o.configDir);
    die(`could not start ${UNIT}: ${started.err}`);
  }
  infoTagged(`started ${UNIT} (this run continues if you detach — Ctrl-C only stops following; ` +
    `site-manager update --stop ends it after the module in progress)`);
  debug(`follow:   journalctl -fu ${UNIT}`);
  debug(`status:   systemctl status ${UNIT}`);
  const end = client.followUnit(started.invocationId);
  if (end === "detached") {
    infoTagged(`detached — the run continues: journalctl -fu ${UNIT} · to stop it: site-manager update --stop`);
    return 0;
  }
  if (end === "lost") {
    // Its result is unknown here, so not a success: a caller must not go on as if it were.
    warn(`systemd stopped answering, so the run's end could not be seen — it may still be running: ` +
      `systemctl status ${UNIT} · journalctl -fu ${UNIT}`);
    return 1;
  }
  const result = client.unitResult();
  const last0 = readResult(o.configDir);
  if (result === "success" && last0?.result === "interrupted") {
    infoTagged(summaryLine(last0));
    return 0;
  }
  // On success update-tappaas's own last line, just followed, is this summary.
  if (result !== "success") {
    infoTagged(summaryLine(readResult(o.configDir)));
    warn(`${UNIT} ended with result '${result}' — journalctl -u ${UNIT} -n 200; the site owner was notified`);
    return 1;
  }
  // Exit 3 of the sweep is a unit success (SuccessExitStatus): the run
  // completed, but app modules failed. Said here, and not exit 0.
  const last = readResult(o.configDir);
  if (last?.result === "degraded") {
    infoTagged(summaryLine(last));
    warn(`the run completed, but ${String(last.failed ?? "?")} app module(s) failed: ` +
      `${(Array.isArray(last.failed_modules) ? last.failed_modules : []).join(", ")} — the site owner was notified`);
    return 3;
  }
  debug("verify:   jq .ok ~/config/last-update-result.json     → true");
  debug("verify:   site-manager update --dry-run               → no repository drift remains");
  return 0;
}

// `update --stop` — ask the running sweep to stop after the module in progress.
// It cannot be told by signal (a SIGTERM kills that module mid-change, with no
// rollback), so it is told by a file it reads between modules, naming this
// invocation so a request that outlives its run stops nothing.
function cmdUpdateStop(o: Opts, client: SiteClient): number {
  const state = client.unitState();
  if (state !== "active" && state !== "activating") {
    info(`${UNIT} is not running (${state}) — nothing to stop.`);
    return 0;
  }
  const invocation = client.unitInvocationId();
  if (!invocation) die(`${UNIT} is ${state} but has no InvocationID — stop it at once with: sudo systemctl stop ${UNIT}`);
  const by = process.env.SUDO_USER || process.env.USER || "unknown";
  writeStop(o.configDir, { requestedBy: by, at: new Date().toISOString(), invocation });
  info(`Stop requested: the module in progress finishes, the rest are skipped and the run is recorded as interrupted.`);
  info(`  The run still has to reach its next module — a rebuild or a long module update first runs to its end.`);
  info(`  Follow it: journalctl -fu ${UNIT}`);
  info(`  At once instead (the module in progress is NOT rolled back): sudo systemctl stop ${UNIT}`);
  return 0;
}

// Modules with NO live lifecycle — decommissioned, their VM is gone — mirror
// update-tappaas's NON_LIFECYCLE_STATUSES (#441). Testing them always fails
// (dependency-service checks hit an absent VM), so they are skipped, not run.
const NON_LIFECYCLE_STATUSES = new Set(["archived", "external"]);

// `test` — run every deployed module's tests (#588). Iterates the module-manager
// module list (foundation + apps, from every registered repository), SKIPPING
// decommissioned (archived/external) modules, and runs `module-manager test
// <m>`, forwarding --deep. Continue-on-failure: one module's failure never stops
// the run; the summary + exit code report it.
function cmdTest(o: Opts, client: SiteClient): number {
  const all = client.listDeployedModules();
  if (all === null) {
    warn(`${RD}Could not list deployed modules (module-manager list --json failed).${CL}`);
    return 1;
  }
  const isDecommissioned = (m: { status: string }): boolean =>
    NON_LIFECYCLE_STATUSES.has(m.status.trim().toLowerCase());
  const skipped = all.filter(isDecommissioned);
  const names = all.filter((m) => !isDecommissioned(m)).map((m) => m.name);
  if (skipped.length > 0) {
    info(`Skipping ${skipped.length} decommissioned module(s): ${skipped.map((m) => `${m.name} (${m.status})`).join(", ")}`);
  }
  if (names.length === 0) {
    info("No deployed modules to test.");
    return 0;
  }
  const deep = o.deep === true;
  const verbose = o.boolFlags.has("--verbose");
  info(`Testing ${names.length} module(s)${deep ? " (deep)" : ""}: ${names.join(", ")}`);
  // Each module's output in a file of its own: a deep run prints far more than
  // a terminal keeps, and a failure that scrolled away cannot be read later.
  let dir = "";
  if (!verbose) {
    dir = join(process.env.TAPPAAS_LOG_DIR ?? join(homedir(), "logs"), runDirName(new Date()));
    mkdirSync(dir, { recursive: true });
    info(`  each module's output: ${dir}/<module>.log`);
  }
  const failed: string[] = [];
  for (const name of names) {
    if (verbose) {
      info("");
      info(`${GN}== test ${name}${deep ? " --deep" : ""} ==${CL}`);
      if (client.testModule(name, deep) !== 0) failed.push(name);
      continue;
    }
    const log = join(dir, `${name}.log`);
    const t0 = Date.now();
    const rc = client.testModule(name, deep, log);
    const took = duration(Date.now() - t0);
    if (rc === 0) {
      info(`  ${GN}✓${CL} ${name}  ${took}`);
      continue;
    }
    failed.push(name);
    warn(`  ${RD}✗ ${name}${CL}  ${took}  (exit ${rc}) — ${log}`);
    let text = "";
    try { text = readFileSync(log, "utf8"); } catch { /* the verdict stands without it */ }
    const lines = failingLines(text);
    if (lines.length === 0) warn("      no failed check named in its output — read the log");
    for (const l of lines) warn(`      ${l}`);
  }
  info("");
  if (failed.length > 0) {
    warn(`${RD}${failed.length}/${names.length} module test(s) FAILED: ${failed.join(", ")}${CL}`);
    if (dir) warn(`  logs: ${dir}`);
    return 1;
  }
  info(`${GN}✓ All ${names.length} module test(s) passed.${CL}`);
  return 0;
}

// `add` — create the site singleton (= create-site.sh). Thin delegation: the
// cluster-discovery write (ssh pvesh node/pool discovery, tz/locale detection,
// version-from-git, Proxmox email discovery, force-preserve-on-rerun) stays in
// create-site.sh. We forward the args verbatim so its full flag set
// (--name/--organization/--domain/--branch/--upstream-git/--email/--primary-node/
// --schedule/--weekday/--hour/--config-dir/--force) keeps working unchanged.
function cmdAdd(args: string[], client: SiteClient): void {
  const rc = client.createSite(args);
  if (rc !== 0) throw new DieError(`create-site.sh exited ${rc}`);
}

// ── dispatch ───────────────────────────────────────────────────────────
export function run(argv: string[], client: SiteClient): number {
  if (argv.length === 0) {
    usage();
    return 0;
  }
  let args = argv[0] === "repo" ? ["repository", ...argv.slice(1)] : argv;
  // #644: --help in any position prints help and runs nothing (`update --help`
  // used to start the sweep); an option the verb does not take is refused.
  const gate = checkArgs(HELP, args);
  if (gate !== undefined) return gate;
  // ADR-020 D11: `--set field=value` becomes the field's shortcut flag, so both
  // spellings run the code below. A field site modify does not set is refused
  // with its change class, as --name and friends are.
  if ((args[0] === "site" || args[0] === "location") && args[1] === "modify") {
    const kind = args[0];
    const sdi = args.indexOf("--schema-dir");
    const sd = sdi >= 0 && args[sdi + 1] ? args[sdi + 1] : defaultSchemaDir();
    try {
      args = expandSet(args, MODIFY_SHORTCUTS[kind], `${kind} modify`, {
        unset: "list",
        whyNot: kind === "site" ? (f) => refusedField(siteSchema(sd), f) : undefined,
      });
    } catch (e) {
      if (!(e instanceof SetError)) throw e;
      const msg = e.message;
      return guarded(() => (args.includes("--check") ? refused : die)(msg));
    }
  }
  const cmd = args[0];
  const o = parseOpts(args.slice(1));

  return guarded(() => {
    preflightGuard(); // #533: refuse root; self-heal config/repo ownership
    switch (cmd) {
      case "site":
        cmdSite(o);
        if (o.rest[0] === "modify" && !o.boolFlags.has("--check")) reportSiteChange(o, "site modify");
        return 0;
      case "location":
        cmdLocation(o, siteFileOf(o));
        if (["add", "modify", "delete"].includes(o.rest[0] ?? "") && !o.boolFlags.has("--check")) reportSiteChange(o, `location ${o.rest[0]} ${o.rest[1] ?? ""}`.trim());
        return 0;
      case "report":
        return cmdReport(o, client);
      case "node":
        cmdNode(o, client);
        return 0;
      case "repository":
        cmdRepository(o, client);
        return 0;
      case "subscription":
        // subscription.sh reads the token from the terminal itself — forward raw args.
        return runStreaming(process.env.SITE_SUBSCRIPTION_BIN ?? "subscription.sh", args.slice(1));
      case "add":
        // create-site.sh has its own flag set — forward raw args, not parsed.
        cmdAdd(args.slice(1), client);
        return 0;
      case "evacuate":
        return cmdEvacuate(o, client);
      case "validate":
        cmdValidate(o, client);
        return 0;
      case "reconcile":
        return cmdReconcile(o, client);
      case "update":
        return cmdUpdate(o, client);
      case "test":
        return cmdTest(o, client);
      case "support": {
        const raw = existsSync(siteFileOf(o)) ? (loadRaw(siteFileOf(o)) as { email?: unknown; supportEmail?: unknown }) : {};
        return cmdSupport({
          sub: o.rest[0],
          args: o.rest.slice(1),
          flags: o.flags,
          lists: o.flagLists,
          bools: o.boolFlags,
          json: o.json,
          site: {
            email: typeof raw.email === "string" ? raw.email : undefined,
            supportEmail: typeof raw.supportEmail === "string" && raw.supportEmail ? raw.supportEmail : undefined,
          },
        });
      }
      default:
        usage();
        die(`Unknown command: ${cmd}`);
    }
  });
}

// Entry point (only when run directly, not when imported by tests).
if (require.main === module) {
  const client = new CliSiteClient();
  // exitCode, not exit(): exit() ends the process before a large write to a pipe
  // has drained, cutting --json output at 65536 bytes (found with health-manager, #788).
  process.exitCode = run(process.argv.slice(2), client);
}
