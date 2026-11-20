// After an update the console restarts and the gate may want a new sign-in:
// a request with no answer waits, then asks again or reloads the page.
import { buildAssets, isNoAnswer, isStale, mayReload, nextStep } from "../../web/src/reconnect";
import { check, done } from "./check";

const L = 180_000;
check(nextStep({ kind: "none" }, 0, L) === "wait", "no answer while restarting: wait");
check(nextStep({ kind: "none" }, L, L) === "give-up", "no answer after the limit: give up");
check(nextStep({ kind: "status", status: 502 }, 1000, L) === "wait", "the proxy's 502 while the console starts: wait");
check(nextStep({ kind: "status", status: 504 }, L + 1, L) === "give-up", "a 504 after the limit: give up");
check(nextStep({ kind: "redirect" }, 0, L) === "reload", "the gate redirects to its sign-in: reload");
check(nextStep({ kind: "status", status: 401 }, 0, L) === "reload", "401 without the gate's token: reload");
check(nextStep({ kind: "status", status: 200 }, 0, L) === "compare", "the console answers: compare the build");
check(nextStep({ kind: "status", status: 403 }, 0, L) === "give-up", "403 is not cured by a reload");

const oldIdx = '<script type="module" crossorigin src="/assets/index-C4Hu4jtr.js"></script>\n<link rel="stylesheet" crossorigin href="/assets/index-Dt_Cshgc.css">';
const newIdx = '<script type="module" crossorigin src="/assets/index-Zz9Yy8Xx.js"></script>\n<link rel="stylesheet" crossorigin href="/assets/index-Dt_Cshgc.css">';
check(buildAssets(oldIdx).join() === "/assets/index-C4Hu4jtr.js,/assets/index-Dt_Cshgc.css", "index.html's hashed files are found");
check(!isStale(buildAssets(oldIdx), buildAssets(oldIdx)), "the same build is not stale");
check(isStale(buildAssets(oldIdx), buildAssets(newIdx)), "a new build after an update is stale");
check(!isStale(buildAssets(oldIdx), []), "an unreadable index is not taken for a new build");
check(!isStale([], buildAssets(newIdx)), "the dev server's page (no hashed files) is never stale");

check(mayReload(null, 1000, 30_000), "the first reload is allowed");
check(!mayReload(1000, 20_000, 30_000), "a second reload within the guard is not");
check(mayReload(1000, 40_000, 30_000), "after the guard a reload is allowed again");

check(isNoAnswer(new TypeError("NetworkError when attempting to fetch resource.")), "fetch's TypeError is no answer");
check(!isNoAnswer(new Error("HTTP 500")), "an HTTP error is an answer");
done("reconnect");
