import { StrictMode } from "react";
import { createRoot } from "react-dom/client";
import "@xyflow/react/dist/style.css";
import "./styles.css";
import { App } from "./App";
import { EnvApp, EnvDoc } from "./envapp";

// One web app for both consoles: GET /me says which this is (both answer it);
// an Environment Console (envserver.ts, ADR-054 D7) then gives its environment.
async function whichConsole(): Promise<EnvDoc | null> {
  try {
    const get = (p: string) => fetch(`/api/v1/${p}`, { credentials: "same-origin", headers: { Accept: "application/json" } });
    const me = await get("me");
    if (!me.ok || ((await me.json()) as { console?: string }).console !== "environment") return null;
    const r = await get("environment");
    return r.ok ? (((await r.json()) as { data?: EnvDoc }).data ?? null) : null;
  } catch {
    return null;
  }
}

void whichConsole().then((env) => {
  createRoot(document.getElementById("root")!).render(<StrictMode>{env ? <EnvApp env={env} /> : <App />}</StrictMode>);
});
