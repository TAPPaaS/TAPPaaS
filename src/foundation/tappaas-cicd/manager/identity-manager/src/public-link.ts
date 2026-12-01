// public-link.ts — a recovery link the user can open from where they are.
//
// Authentik builds the link of POST /core/users/<pk>/recovery/ from the address
// the API was called on: authentik-controller's base_url, the internal
// http://identity.mgmt.internal:9000. Nobody outside the site opens that, so
// the link is moved to the identity module's PUBLIC sign-in address (path and
// flow_token kept, https). The public name is derived as
// module_public_domain (lib/common-install-routines.sh) derives it:
//   1. the base domain is the module's environment's domains.primary — else,
//      legacy, configuration.json's .tappaas.domain; no base → not published;
//   2. an explicit proxyDomain wins (config."network:proxy" or top level);
//   3. else proxyName.<base> (<proxyName>-<env> for a per-Environment
//      foundation module in the default Environment);
//   4. else <vmname>.<base>.
// A name in a private-use domain (home.arpa, internal, …: domain_is_public)
// is not public either. With no public name the internal link stays, and the
// caller says it only works inside the site.

import { join } from "path";
import { readJsonObject } from "../../../lib/ts/src/config-io";

const IDENTITY_MODULE = "identity";

function str(v: unknown): string {
  return typeof v === "string" ? v : "";
}

function obj(v: unknown): Record<string, unknown> {
  return v !== null && typeof v === "object" && !Array.isArray(v) ? (v as Record<string, unknown>) : {};
}

// Never throws: a missing or unreadable file is "no answer", as in the shell.
function readQuiet(file: string): Record<string, unknown> | null {
  try {
    return readJsonObject(file);
  } catch {
    return null;
  }
}

// domain_is_public: false for a name no public DNS serves.
export function domainIsPublic(name: string): boolean {
  const d = name.toLowerCase().replace(/\.$/, "");
  if (!d) return false;
  return !/(^|\.)(home\.arpa|internal|local|lan|test|localhost)$/.test(d);
}

// module_public_domain for a module's config record, or null.
export function modulePublicDomain(configRoot: string, module: Record<string, unknown>): string | null {
  const site = readQuiet(join(configRoot, "site.json")) ?? {};
  const defaultEnv = str(site.defaultEnvironment) || str(site.name);
  const environment = str(module.environment) || defaultEnv || "default";
  const env = readQuiet(join(configRoot, "environments", `${environment}.json`));
  let base = str(obj(env?.domains).primary);
  if (!base) base = str(obj(readQuiet(join(configRoot, "configuration.json"))?.tappaas).domain);
  if (!base) return null;
  const proxy = obj(obj(module.config)["network:proxy"]);
  const explicit = str(proxy.proxyDomain) || str(module.proxyDomain);
  if (explicit) return explicit;
  let name = str(proxy.proxyName) || str(module.proxyName);
  if (name) {
    if (defaultEnv && environment === defaultEnv && str(module.stack) === "foundation" && str(module.scope) === "environment") {
      name = `${name}-${environment}`;
    }
    return `${name}.${base}`;
  }
  const vmname = str(module.vmname);
  return vmname ? `${vmname}.${base}` : null;
}

export interface PublicLink {
  link: string;
  public: boolean; // false: the internal link, which only works inside the site
}

// The link on the identity module's public address; the link as given when
// the site publishes no public name for it (or the link is not a URL).
export function publicRecoveryLink(link: string, configRoot: string): PublicLink {
  const module = readQuiet(join(configRoot, `${IDENTITY_MODULE}.json`)) ?? {};
  const domain = modulePublicDomain(configRoot, { vmname: IDENTITY_MODULE, ...module });
  if (!domain || !domainIsPublic(domain)) return { link, public: false };
  // scheme://authority, then the path, query and fragment exactly as given.
  const m = /^[a-z][a-z0-9+.-]*:\/\/[^/?#]*(.*)$/i.exec(link.trim());
  if (!m) return { link, public: false };
  return { link: `https://${domain}${m[1].startsWith("/") ? "" : "/"}${m[1]}`, public: true };
}
