// home.ts — what the platform release says about home: where it answers, the
// public parts of its licence keys (a list, so a new key can overlap the old
// one for a release), and the signers of the repository of paid modules.
//
// Home's key can only state what a site may run. It cannot make a site run
// code: what a repository holds is still decided by its release signatures,
// and those signers ship here, in the platform release, never in a licence.

import { KeyObject } from "crypto";
import { FINGERPRINT_RE, fingerprint, publicKeyFromRaw } from "./sigs";

export const HOME_URL = "https://licence.tappaas.org/api/licence/v1/";

// Home's licence keys: the raw Ed25519 public key, base64. Filled in when
// home's key is made on its VM (`subscriptions licence key show`).
export const HOME_KEYS: string[] = [];

// The release signers of the repositories a licence may name, by repository
// path: what `site-manager repository add --signer` pins.
export const REPOSITORY_SIGNERS: Record<string, string[]> = {
  "TAPPaaSBiz/TAPPaaSBiz": [],
};

// The platform's own subscriber line: the licence gives its credentials, but
// moving a site between lines stays its operator's act — sync never registers it.
export const PLATFORM_REPOSITORY = "TAPPaaSBiz/TAPPaaS";

export function homeUrl(): string {
  const u = process.env.TAPPAAS_LICENCE_HOME_URL || HOME_URL;
  return u.endsWith("/") ? u : `${u}/`;
}

// TAPPAAS_LICENCE_HOME_KEYS (comma-separated, base64) replaces the shipped
// list: for an offline test against a home of its own.
export function trustedKeys(): Map<string, KeyObject> {
  const list = process.env.TAPPAAS_LICENCE_HOME_KEYS ? process.env.TAPPAAS_LICENCE_HOME_KEYS.split(",").map((s) => s.trim()).filter(Boolean) : HOME_KEYS;
  const m = new Map<string, KeyObject>();
  for (const b64 of list) {
    const k = publicKeyFromRaw(b64);
    const fp = fingerprint(k);
    if (FINGERPRINT_RE.test(fp)) m.set(fp, k);
  }
  return m;
}

export function signersFor(repoPath: string): string[] {
  const env = process.env[`TAPPAAS_LICENCE_SIGNERS_${repoPath.replace(/[^A-Za-z0-9]/g, "_").toUpperCase()}`];
  if (env) return env.split(",").map((s) => s.trim()).filter(Boolean);
  return REPOSITORY_SIGNERS[repoPath] ?? [];
}
