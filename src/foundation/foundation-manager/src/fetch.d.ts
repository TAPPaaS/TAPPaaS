// Node 22's fetch, the part a Stack manager uses to reach its modules' APIs:
// lib/ts declares no DOM types (as ui/src/node.d.ts does for the console).
interface FetchResponse {
  ok: boolean;
  status: number;
  text(): Promise<string>;
  json(): Promise<unknown>;
}
interface AbortSignal {
  readonly aborted: boolean;
}
declare const AbortSignal: { timeout(ms: number): AbortSignal };
declare function fetch(url: string, init?: { method?: string; headers?: Record<string, string>; body?: string; signal?: AbortSignal }): Promise<FetchResponse>;
