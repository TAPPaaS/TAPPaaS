// stack.ts — the Stack managers an Environment Console offers (ADR-054 D7).
//
// There is no registry: each Stack manager module's install puts its
// executables and a descriptor in one directory on env-control, and its delete
// removes them. The console scans that directory, and runs every verb as the
// manager's own user (D5: a manager never runs as tappaas):
//
//   /var/lib/tappaas/stack/<component>/descriptor.json
//     {"descriptor": 1, "component": "household-manager", "role": "manager",
//      "module": "household-manager", "stack": "home", "version": "0.1.0",
//      "repository": "TAPPaaS/household-manager", "bin": "bin/household-manager"}
//
// A component is known to the jobs layer by its component name, as the site
// console knows a manager by its binary's name; the runner turns that name into
// `sudo -n -u <component> <dir>/<component>/<bin> …`. What is not in the
// directory is not run: the manifests (manifest.ts) come from these binaries
// only, and the jobs layer runs nothing a manifest does not declare.

import { existsSync, readFileSync, readdirSync, statSync } from "fs";
import { join } from "path";
import { Runner, Streamer } from "./run";

export const STACK_DIR = "/var/lib/tappaas/stack";

// A component's name is also its user's name on env-control (stackHost).
const COMPONENT = /^[a-z][a-z0-9-]{0,31}$/;

export interface StackComponent {
  component: string;
  role: "manager" | "controller";
  module: string;
  stack: string;
  version: string;
  repository: string | null;
  bin: string; // absolute path of its executable
}

export interface StackScan {
  dir: string;
  components: StackComponent[];
  errors: { component: string; error: string }[];
  scannedAt: string;
}

function str(v: unknown): string | null {
  return typeof v === "string" && v.length > 0 ? v : null;
}

// One descriptor, checked: its component is its directory's name, and its bin
// stays inside that directory.
export function readDescriptor(dir: string, name: string): StackComponent {
  if (!COMPONENT.test(name)) throw new Error(`'${name}' is not a component name`);
  const file = join(dir, name, "descriptor.json");
  if (!existsSync(file)) throw new Error("no descriptor.json");
  const d = JSON.parse(readFileSync(file, "utf8")) as Record<string, unknown>;
  if (d.descriptor !== 1) throw new Error("not a version-1 descriptor");
  if (d.component !== name) throw new Error(`its descriptor names '${String(d.component)}', not its directory '${name}'`);
  const role = d.role === "controller" ? "controller" : d.role === "manager" ? "manager" : null;
  if (!role) throw new Error(`role '${String(d.role)}' is not manager or controller`);
  const bin = str(d.bin);
  if (!bin || bin.startsWith("/") || bin.split("/").some((p) => p === ".." || p === "") || bin.includes("\u0000")) {
    throw new Error(`bin '${String(d.bin)}' is not a path inside its directory`);
  }
  const path = join(dir, name, bin);
  if (!existsSync(path) || !statSync(path).isFile()) throw new Error(`its bin ${bin} is missing`);
  return {
    component: name,
    role,
    module: str(d.module) ?? name,
    stack: str(d.stack) ?? "",
    version: str(d.version) ?? "",
    repository: str(d.repository),
    bin: path,
  };
}

export function scanStack(dir: string = STACK_DIR, now: () => number = Date.now): StackScan {
  const components: StackComponent[] = [];
  const errors: { component: string; error: string }[] = [];
  let names: string[] = [];
  try {
    names = readdirSync(dir).filter((n) => statSync(join(dir, n)).isDirectory()).sort();
  } catch (e) {
    errors.push({ component: "", error: `${dir}: ${(e as Error).message}` });
  }
  for (const n of names) {
    try {
      components.push(readDescriptor(dir, n));
    } catch (e) {
      // A directory stackHost has made before the manager's install put its
      // files there is not an error worth showing twice: it says so once.
      errors.push({ component: n, error: (e as Error).message });
    }
  }
  return { dir, components, errors, scannedAt: new Date(now()).toISOString() };
}

// What a scan depends on, as one string: the directory, each manager's own
// directory and its descriptor, with their change times. A manager's install
// makes its directory first and puts the descriptor in it a moment later, and
// an update rewrites the descriptor in place; neither changes the stack
// directory's own time, so that alone does not say a scan is stale.
export function stackStamp(dir: string = STACK_DIR): string {
  const at = (p: string): string => {
    try {
      return String(statSync(p).mtimeMs);
    } catch {
      return "-";
    }
  };
  let names: string[] = [];
  try {
    names = readdirSync(dir).sort();
  } catch {
    return `${dir}:-`;
  }
  return [`${dir}:${at(dir)}`, ...names.map((n) => `${n}:${at(join(dir, n))}:${at(join(dir, n, "descriptor.json"))}`)].join("|");
}

// The argv a component's verb runs with: as its own user, never a shell.
export function stackArgv(c: StackComponent, args: string[]): { bin: string; args: string[] } {
  return { bin: "sudo", args: ["-n", "-u", c.component, "--", c.bin, ...args] };
}

// A Runner and a Streamer over the components: a component's name runs it as
// its user; any other name (systemctl, for the jobs layer's sweep check) goes
// to the base as it is. The jobs layer never asks for a name a manifest does
// not declare, and the manifests come from the components only.
export function stackRunner(components: () => StackComponent[], base: Runner): Runner {
  return (bin, args, timeoutMs) => {
    const c = components().find((x) => x.component === bin);
    if (!c) return base(bin, args, timeoutMs);
    const a = stackArgv(c, args);
    return base(a.bin, a.args, timeoutMs);
  };
}

export function stackStreamer(components: () => StackComponent[], base: Streamer): Streamer {
  return (bin, args, onOutput, timeoutMs, ctl) => {
    const c = components().find((x) => x.component === bin);
    if (!c) return base(bin, args, onOutput, timeoutMs, ctl);
    const a = stackArgv(c, args);
    return base(a.bin, a.args, onOutput, timeoutMs, ctl);
  };
}
