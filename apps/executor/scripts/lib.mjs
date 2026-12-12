// Helpers for deploy-app.mjs and check-connection.mjs. The reply shapes they read are those of
// Executor 2.0.0-beta.84 (fixtures/); a new image can change them.
import { readdirSync, readFileSync } from "node:fs";
import { join } from "node:path";

export const PUBLIC_URL = "https://executor.h0melab.work";

// A dotfile can hold local secrets (.env), so it never leaves the machine.
export function collectFiles(dir) {
  const out = [];
  const walk = (rel) => {
    for (const e of readdirSync(join(dir, rel), { withFileTypes: true })) {
      if (e.name === "node_modules" || e.name.startsWith(".")) continue;
      const path = rel ? `${rel}/${e.name}` : e.name;
      if (e.isDirectory()) walk(path);
      else if (e.isFile()) out.push({ path, content: readFileSync(join(dir, path), "utf8") });
    }
  };
  walk("");
  return out.sort((a, b) => (a.path < b.path ? -1 : a.path > b.path ? 1 : 0));
}

// The instance builds its OAuth URLs from BETTER_AUTH_URL. If the base is a port-forward on
// this machine, its metadata still names the public host, so endpoints are sent to the base.
export function isLocal(base) {
  return ["localhost", "127.0.0.1", "[::1]"].includes(new URL(base).hostname);
}
export function endpoint(base, url) {
  if (!isLocal(base)) return url;
  if (url.startsWith(PUBLIC_URL + "/")) return new URL(base).origin + url.slice(PUBLIC_URL.length);
  throw new Error(`metadata names a host other than ${PUBLIC_URL}: ${new URL(url).origin}`);
}

function structured(text) {
  try {
    return JSON.parse(text).result.structuredContent;
  } catch {
    return undefined;
  }
}

// A search that skips an unavailable app or leaves items for a later page does not show the
// whole tool set, so it cannot prove the set.
export function parseSearch(text) {
  const s = structured(text);
  if (!Array.isArray(s?.items)) return { error: "unreadable search reply" };
  if (s.remaining !== 0) return { error: `search reply has ${s.remaining} more items` };
  if (!Array.isArray(s.unavailableApps) || s.unavailableApps.length > 0) {
    return { error: `search reply has unavailable apps: ${JSON.stringify(s.unavailableApps)}` };
  }
  return { listed: s.items.map((i) => String(i.path).replace(/^tools\./, "")) };
}

// error is Executor's code (GrantForbidden, InputInvalid) or, if it has none, the error kind
// (UnknownTool). The kind of a coded error is the generic ToolFailure.
export function parseCall(text) {
  const v = structured(text)?.execution?.value?.[0];
  if (v === undefined) return { ok: false, error: "unreadable call reply" };
  if (v.ok === true) return { ok: true };
  return { ok: false, error: v.error?.response?.code ?? v.error?.kind ?? "unknown error" };
}

// A live refresh token can still produce new access tokens after a 401.
// If the server issued a refresh token, it must also reject it with invalid_grant.
export function revocationState({ accessStatus, refreshIssued, refresh }) {
  if (accessStatus !== 401) return { revoked: false, reason: `old access token got ${accessStatus}` };
  if (!refreshIssued) return { revoked: true };
  if (refresh === undefined) return { revoked: false, reason: "refresh token not tried" };
  if (refresh.status !== 400 || refresh.error !== "invalid_grant") {
    return { revoked: false, reason: `refresh got ${refresh.status} ${refresh.error ?? ""}`.trim() };
  }
  return { revoked: true };
}

export function verdict(r, allow, deny) {
  const reasons = [];
  const listed = new Set(r.listed);
  for (const t of listed) if (!allow.includes(t)) reasons.push(`unexpected tool listed: ${t}`);
  for (const t of allow) if (!listed.has(t)) reasons.push(`allowed tool not listed: ${t}`);
  for (const t of allow) {
    const c = r.calls.find((x) => x.tool === t);
    if (c === undefined) reasons.push(`allowed tool not called: ${t}`);
    else if (!c.ok) reasons.push(`allowed tool failed: ${t}${c.error ? ` (${c.error})` : ""}`);
  }
  if (r.refused.ok) reasons.push(`deny tool ran: ${deny}`);
  else if (r.refused.error !== "GrantForbidden") reasons.push(`deny call failed with ${r.refused.error}, not GrantForbidden`);
  if (!r.revocation.revoked) reasons.push(`grant not revoked${r.revocation.reason ? `: ${r.revocation.reason}` : ""}`);
  return { pass: reasons.length === 0, reasons };
}
