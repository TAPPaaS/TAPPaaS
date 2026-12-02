// node.d.ts — the Node built-ins licence-manager uses beyond what the managers
// share (lib/ts/src/env.d.ts): Ed25519 keys, signatures and bytes. No
// @types/node: every type the code touches is declared here and merged into
// the lib's ambient modules (as cmdb-controller and the console do).

interface NodeBuffer {
  equals(other: NodeBuffer): boolean;
}

declare const Buffer: {
  from(s: string, encoding?: string): NodeBuffer;
  isBuffer(v: unknown): v is NodeBuffer;
};

declare module "crypto" {
  export interface KeyObject {
    readonly type: "private" | "public" | "secret";
    readonly asymmetricKeyType?: string;
    export(o: { format: "pem"; type: "pkcs8" | "spki" }): string;
    export(o: { format: "jwk" }): { kty?: string; crv?: string; x?: string };
  }
  export function generateKeyPairSync(type: "ed25519"): { publicKey: KeyObject; privateKey: KeyObject };
  export function createPrivateKey(pem: string): KeyObject;
  export function createPublicKey(k: KeyObject | string | { key: { kty: string; crv: string; x: string }; format: "jwk" }): KeyObject;
  export function sign(alg: null, data: NodeBuffer, key: KeyObject): NodeBuffer;
  export function verify(alg: null, data: NodeBuffer, key: KeyObject, sig: NodeBuffer): boolean;
  export function randomBytes(n: number): NodeBuffer;
}

declare module "fs" {
}

declare class URL {
  constructor(url: string);
  readonly host: string;
  readonly origin: string;
  readonly pathname: string;
  readonly protocol: string;
}
