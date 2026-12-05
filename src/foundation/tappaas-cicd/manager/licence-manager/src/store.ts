// store.ts — what the licence manager keeps on the site.
//
//   ~/secrets/licence/            0700, this account only
//     site-key.pem                0600: the site key; it never leaves the site
//     licence.json                the signed licence as home sent it
//     tokens.json                 0600: the forge token (current, and one being taken over)
//     state.json                  the name, the last call (what was sent, the result),
//                                 a revocation notice, what sync set up
//   ~/secrets/artifact-keeper.json  the Artifact Keeper token, where it has always
//                                 been, so a module's install script does not change

import { existsSync, readFileSync } from "fs";
import { chmodGuarded, mkdirGuarded, renameGuarded, rmGuarded, writeFileGuarded } from "../../../lib/ts/src/config-io";
import { join } from "path";
import { KeyObject } from "crypto";
import { privateKeyFromPem, privateKeyPem } from "./sigs";

export type System = "forge" | "artifact-keeper";

export interface HeldToken {
  name: string;
  value: string;
  account: string;
  host: string;
  since: string;
}

export interface Tokens {
  forge?: HeldToken;
  forgePending?: HeldToken;
  akPending?: HeldToken; // an Artifact Keeper token being taken over, until home has the ack
}

export interface LastCall {
  at: string;
  call: string;
  sent: Record<string, unknown>;
  ok: boolean;
  result: string;
}

export interface State {
  name?: string;
  email?: string; // the contact e-mail sent with the request
  registeredAt?: string;
  homeState?: "pending" | "licensed" | "revoked";
  lastCall?: LastCall;
  lastSuccess?: string;
  revoked?: unknown; // the signed notice
  repositoriesAdded?: string[]; // what sync registered (and so may unregister)
  helpers?: string[]; // the repository URLs whose credential helper sync set
  dropped?: string[]; // repositories the licence stopped naming that site.json still lists (added by hand)
  platformHelper?: string;
  subscribe?: boolean; // the operator asked (subscribe --apply): move what TAPPaaS controls once the licence names it // the platform's own repository on the forge, once the site moved to it
  akWritten?: boolean; // ~/secrets/artifact-keeper.json is ours
}

export function secretsDir(): string {
  return process.env.TAPPAAS_SECRETS_DIR ?? "/home/tappaas/secrets";
}

export class Store {
  readonly dir: string;
  constructor(readonly secrets = secretsDir()) {
    this.dir = join(secrets, "licence");
  }

  private ensure(): void {
    if (!existsSync(this.secrets)) mkdirGuarded(this.secrets, { recursive: true });
    chmodGuarded(this.secrets, 0o700);
    if (!existsSync(this.dir)) mkdirGuarded(this.dir, { recursive: true });
    chmodGuarded(this.dir, 0o700);
  }

  // Into a 0700 directory, then 0600 before it takes the file's name.
  private write(file: string, text: string): void {
    this.ensure();
    const tmp = `${file}.tmp`;
    writeFileGuarded(tmp, text);
    chmodGuarded(tmp, 0o600);
    renameGuarded(tmp, file);
  }

  private read<T>(file: string): T | null {
    if (!existsSync(file)) return null;
    try {
      return JSON.parse(readFileSync(file, "utf8")) as T;
    } catch {
      throw new Error(`malformed JSON in ${file}`);
    }
  }

  get keyFile(): string {
    return join(this.dir, "site-key.pem");
  }
  hasKey(): boolean {
    return existsSync(this.keyFile);
  }
  key(): KeyObject {
    return privateKeyFromPem(readFileSync(this.keyFile, "utf8"));
  }
  saveKey(k: KeyObject, file = this.keyFile): void {
    this.write(file, privateKeyPem(k));
  }
  replaceKey(next: KeyObject): void {
    const old = `${this.keyFile}.old`;
    this.saveKey(next, `${this.keyFile}.new`);
    if (existsSync(this.keyFile)) renameGuarded(this.keyFile, old);
    renameGuarded(`${this.keyFile}.new`, this.keyFile);
    rmGuarded(old, { force: true });
  }

  licenceDoc(): unknown {
    return this.read<{ doc: unknown }>(join(this.dir, "licence.json"))?.doc ?? null;
  }
  saveLicence(doc: unknown): void {
    this.write(join(this.dir, "licence.json"), `${JSON.stringify({ doc, storedAt: new Date().toISOString() }, null, 2)}\n`);
  }

  tokens(): Tokens {
    return this.read<Tokens>(join(this.dir, "tokens.json")) ?? {};
  }
  saveTokens(t: Tokens): void {
    this.write(join(this.dir, "tokens.json"), `${JSON.stringify(t, null, 2)}\n`);
  }

  state(): State {
    return this.read<State>(join(this.dir, "state.json")) ?? {};
  }
  saveState(s: State): void {
    this.write(join(this.dir, "state.json"), `${JSON.stringify(s, null, 2)}\n`);
  }
  updateState(f: (s: State) => void): State {
    const s = this.state();
    f(s);
    this.saveState(s);
    return s;
  }

  get akFile(): string {
    return join(this.secrets, "artifact-keeper.json");
  }
  akToken(): { host: string; user: string; token: string; since?: string } | null {
    return this.read(this.akFile);
  }
  saveAk(t: HeldToken): void {
    this.write(this.akFile, `${JSON.stringify({ host: t.host, user: t.account, token: t.value, since: t.since.slice(0, 10), name: t.name })}\n`);
  }
  forgetAk(): void {
    rmGuarded(this.akFile, { force: true });
  }

  forget(): void {
    rmGuarded(this.dir, { recursive: true, force: true });
  }
}
