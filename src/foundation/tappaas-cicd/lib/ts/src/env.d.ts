// env.d.ts — shared ambient declarations for the Node globals + built-in
// modules the TAPPaaS managers use, so `tsc` compiles with ZERO npm
// dependencies (no @types/node). This is the UNION of what the managers need;
// it replaces the per-manager vendored copies (ADR-007 post-implementation
// refactor, Phase 3). Everything is typed (no implicit `any`) to satisfy
// strict mode.
//
// NOTE on spawnSync: stdout/stderr are truthfully `string | null` (null when
// stdio is "inherit" — the child wrote straight to the terminal). Prefer the
// lib/ts/src/exec.ts helpers, which normalise, over reading them raw.

declare const console: {
  log(...args: unknown[]): void;
  error(...args: unknown[]): void;
};

declare const process: {
  argv: string[];
  // Absolute path to the node binary. Used to re-enter node for a blocking
  // public-DNS probe (ADR-021 D5 split-horizon-target) without making every
  // CLI verb async for one lookup.
  execPath: string;
  env: Record<string, string | undefined>;
  exit(code?: number): never;
  // Set instead of exit() where output may be large: exit() cuts a pipe at 64 KiB.
  exitCode?: number;
  pid: number;
  ppid: number;
  // kill(pid, 0) probes whether a process exists (the console's job lock).
  kill(pid: number, signal?: string | number): boolean;
  // A signal handler (node add ignores SIGINT while its boot window is open).
  on(event: "SIGINT" | "SIGTERM", listener: () => void): unknown;
  off(event: "SIGINT" | "SIGTERM", listener: () => void): unknown;
  stdout: { write(s: string): void };
  stderr: { write(s: string): void };
  // getuid: POSIX-only (undefined on non-POSIX platforms). Used by the #533
  // preflight guard (cli.ts requireOperator) to refuse running as root.
  // Optional to match Node's own typing and the `typeof … === "function"` guard.
  getuid?(): number;
};

// __dirname is available under CommonJS output.
declare const __dirname: string;

// CommonJS require for the Node built-ins below (module: commonjs output).
declare const require: {
  (id: string): unknown;
  main: unknown;
};
// CommonJS module ref (used for the `require.main === module` entry guard).
declare const module: unknown;

// ── node:fs ──────────────────────────────────────────────────────────
// Minimal Buffer surface — only what the managers actually use. There is no
// @types/node here on purpose (the managers build with types: []), so every
// runtime type this code touches is declared explicitly.
interface NodeBuffer {
  subarray(start?: number, end?: number): NodeBuffer;
  toString(encoding?: string): string;
  readonly length: number;
}

declare module "fs" {
  export function existsSync(path: string): boolean;
  // A file by path, or an open descriptor (0: stdin, which may be a pipe or
  // a socket — /dev/stdin cannot be opened on a socket).
  export function readFileSync(path: string | number, encoding: "utf8"): string;
  // No encoding => raw bytes. Used by reconcile.ts hasShebang() to read the
  // first two bytes of a script without decoding a possibly-binary file.
  export function readFileSync(path: string): NodeBuffer;
  export function writeFileSync(path: string, data: string, encoding?: "utf8" | { mode?: number }): void;
  export function appendFileSync(path: string, data: string, encoding?: "utf8" | { mode?: number }): void;
  // A file descriptor for a child's stdio (exec.ts streamToFile).
  export function openSync(path: string, flags: string): number;
  export function closeSync(fd: number): void;
  export function renameSync(oldPath: string, newPath: string): void;
  export function mkdtempSync(prefix: string): string;
  export function readdirSync(path: string): string[];
  export function mkdirSync(path: string, options?: { recursive?: boolean; mode?: number }): void;
  export function unlinkSync(path: string): void;
  export function rmSync(path: string, options?: { recursive?: boolean; force?: boolean }): void;
  export function rmdirSync(path: string): void;
  export function copyFileSync(src: string, dest: string): void;
  // chmodSync: used by module-manager's reconcile (the ensure_scripts_executable
  // port) to mark module/service scripts executable before spawning them.
  export function chmodSync(path: string, mode: number): void;
  export interface StatLike {
    isDirectory(): boolean;
    isFile(): boolean;
    // Modification time — health-manager's security scan compares its last
    // run against the sweep's result file (ADR-011 §9).
    mtimeMs: number;
    size: number; // bytes — the console rotates jobs.jsonl past a size
    mode: number; // permission bits — ca-manager checks its keys are private
    // When it was made, and its status last changed — an Environment CMDB orders
    // its Stack managers by when their folders were made (ADR-054 D13).
    birthtimeMs: number;
    ctimeMs: number;
  }
  export function statSync(path: string): StatLike;
  // Free space on the filesystem holding `path` (the scan checks its scanner
  // databases fit before downloading them, ADR-011 §5).
  export function statfsSync(path: string): { bavail: number; bsize: number; blocks: number };
  // Tests set a file's times to order it against another.
  export function utimesSync(path: string, atime: Date, mtime: Date): void;
  // Polls a file's stat — the console reloads its verb manifests when the
  // control plane's registry is rewritten. A stat of a missing file has mtimeMs 0.
  export function watchFile(
    path: string,
    options: { interval?: number; persistent?: boolean },
    listener: (cur: StatLike, prev: StatLike) => void,
  ): void;
}

// ── node:path ──────────────────────────────────────────────────────────
declare module "path" {
  export function basename(p: string, ext?: string): string;
  export function dirname(p: string): string;
  export function join(...parts: string[]): string;
}

// ── node:os (unit tests' writable temp trees) ──────────────────────────
declare module "crypto" {
  export function createHash(algorithm: string): { update(data: string): { digest(encoding: "hex"): string } };
  // ca-manager reads the certificates it made (ADR-043).
  export class X509Certificate {
    constructor(pem: string);
    readonly fingerprint256: string;
    readonly validFrom: string;
    readonly validTo: string;
    readonly subject: string;
    readonly subjectAltName: string | undefined;
    readonly ca: boolean;
  }
}

declare module "os" {
  export function tmpdir(): string;
  export function hostname(): string;
  export function homedir(): string;
  // The OS user a verb runs as: a change report's actor outside the console (job.ts).
  export function userInfo(): { username: string };
}

// ── node:child_process (the manager → controller/bash FFI boundary) ────
declare module "child_process" {
  export interface SpawnSyncReturn {
    status: number | null;
    // null when stdio is "inherit" (the child wrote straight to the terminal).
    stdout: string | null;
    stderr: string | null;
    error?: Error;
    // The signal that ended the child, e.g. "SIGINT" when the operator pressed
    // Ctrl-C (site-manager update's follow loop detaches on it).
    signal?: string | null;
  }
  export interface ChildProcess {
    kill(signal?: string): boolean;
  }
  // Asynchronous start, for a child that runs alongside a synchronous loop
  // (site-manager update streams journalctl while it polls the unit).
  export function spawn(command: string, args: string[], options: SpawnSyncOptions): ChildProcess;
  export interface SpawnSyncOptions {
    encoding?: "utf8";
    env?: Record<string, string | undefined>;
    maxBuffer?: number;
    // "inherit" streams the child's stdio to the operator's terminal (used for
    // long-running scripts so their step-by-step output is visible, exactly as
    // the bash orchestrators do).
    stdio?: "inherit" | "pipe" | string | (string | number)[];
    // Working directory for the child (module-manager reconcile runs a module's
    // ./update.sh from the module directory, as the bash orchestrator did).
    cwd?: string;
    // Written to the child's stdin (a probe script piped to `ssh … sh -s`).
    input?: string;
    // Milliseconds before the child is killed (a scanner that hangs on a
    // registry must not hold the scan unit forever).
    timeout?: number;
  }
  export function spawnSync(
    command: string,
    args: string[],
    options: SpawnSyncOptions,
  ): SpawnSyncReturn;
}
