// sigs.ts — the signatures of calling home.
//
// The site key and home's licence key are Ed25519. A key is named by its
// fingerprint, SHA256:<base64 of sha256 of the raw 32-byte public key>,
// unpadded, as ssh prints it. Public keys travel as the raw 32 bytes, base64.
//
// A request is signed over these lines, joined by \n:
//   tappaas-licence-v1, METHOD, path, hex sha256 of the body, time, nonce, fingerprint
// and carries X-Tappaas-Key, X-Tappaas-Time, X-Tappaas-Nonce and
// X-Tappaas-Signature (base64url). Home refuses a time more than five minutes
// off, a nonce it has seen, and a key it does not know or has revoked.
//
// A signed document (the licence, a revocation notice) is
// {payload: base64url(JSON), signature: base64url(Ed25519 over the payload's
// characters), key: <fingerprint of home's key that signed>}.

import { createHash, createPrivateKey, createPublicKey, generateKeyPairSync, KeyObject, randomBytes, sign, verify } from "crypto";

export const PROTOCOL = "tappaas-licence-v1";
export const ROTATE_PROOF = "tappaas-licence-v1-rotate";
export const FINGERPRINT_RE = /^SHA256:[A-Za-z0-9+/]{43}$/;

export function rawPublicKey(k: KeyObject): NodeBuffer {
  const pub = k.type === "private" ? createPublicKey(k) : k;
  const jwk = pub.export({ format: "jwk" });
  if (jwk.crv !== "Ed25519" || !jwk.x) throw new Error("not an Ed25519 key");
  return Buffer.from(jwk.x, "base64url");
}

export function publicKeyB64(k: KeyObject): string {
  return rawPublicKey(k).toString("base64");
}

export function publicKeyFromRaw(b64: string): KeyObject {
  const raw = Buffer.from(b64, "base64");
  if (raw.length !== 32) throw new Error("a public key is 32 bytes, base64");
  return createPublicKey({ key: { kty: "OKP", crv: "Ed25519", x: raw.toString("base64url") }, format: "jwk" });
}

// createHash as Node has it: bytes in, base64 out (the shared declaration is narrower).
const hash = createHash as unknown as (alg: string) => { update(d: NodeBuffer | string): { digest(e: "hex" | "base64"): string } };

export function fingerprint(k: KeyObject): string {
  return `SHA256:${hash("sha256").update(rawPublicKey(k)).digest("base64").replace(/=+$/, "")}`;
}

export function newPrivateKey(): KeyObject {
  return generateKeyPairSync("ed25519").privateKey;
}

export function privateKeyFromPem(pem: string): KeyObject {
  const k = createPrivateKey(pem);
  if (k.asymmetricKeyType !== "ed25519") throw new Error("the key is not Ed25519");
  return k;
}

export function privateKeyPem(k: KeyObject): string {
  return k.export({ format: "pem", type: "pkcs8" });
}

export function canonical(method: string, path: string, body: string, time: string, nonce: string, fp: string): string {
  return [PROTOCOL, method.toUpperCase(), path, createHash("sha256").update(body).digest("hex"), time, nonce, fp].join("\n");
}

export function signText(k: KeyObject, text: string): string {
  return sign(null, Buffer.from(text, "utf8"), k).toString("base64url");
}

export function verifyText(k: KeyObject, text: string, sig: string): boolean {
  try {
    const s = Buffer.from(sig, "base64url");
    return s.length === 64 && verify(null, Buffer.from(text, "utf8"), k, s);
  } catch {
    return false;
  }
}

export interface SignedHeaders {
  "X-Tappaas-Key": string;
  "X-Tappaas-Time": string;
  "X-Tappaas-Nonce": string;
  "X-Tappaas-Signature": string;
}

export function signRequest(k: KeyObject, method: string, path: string, body: string, now = Date.now()): SignedHeaders {
  const fp = fingerprint(k);
  const time = String(Math.floor(now / 1000));
  const nonce = randomBytes(16).toString("base64url");
  return { "X-Tappaas-Key": fp, "X-Tappaas-Time": time, "X-Tappaas-Nonce": nonce, "X-Tappaas-Signature": signText(k, canonical(method, path, body, time, nonce, fp)) };
}

// The proof a new key gives in rotate-key: it signs the old and new
// fingerprints with the request's time and nonce.
export function rotateProof(newKey: KeyObject, oldFp: string, h: SignedHeaders): string {
  return signText(newKey, [ROTATE_PROOF, oldFp, fingerprint(newKey), h["X-Tappaas-Time"], h["X-Tappaas-Nonce"]].join("\n"));
}

export interface SignedDoc {
  payload: string;
  signature: string;
  key: string;
}

// The payload of a document signed by one of the trusted keys, or null.
export function openDoc<T>(d: unknown, trusted: Map<string, KeyObject>): T | null {
  if (!d || typeof d !== "object") return null;
  const x = d as Partial<SignedDoc>;
  if (typeof x.payload !== "string" || typeof x.signature !== "string" || typeof x.key !== "string") return null;
  const k = trusted.get(x.key);
  if (!k || !verifyText(k, x.payload, x.signature)) return null;
  try {
    return JSON.parse(Buffer.from(x.payload, "base64url").toString("utf8")) as T;
  } catch {
    return null;
  }
}
