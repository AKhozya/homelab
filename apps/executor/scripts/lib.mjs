// Helpers for deploy-app.mjs and check-connection.mjs. The reply shapes they read are those of
// Executor 2.0.0-beta.84 (fixtures/), and the search pages of beta.114 (search-page-*.json); a new
// image can change them.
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

// A search that skips an unavailable app does not show the whole tool set, so it cannot prove
// the set. Items left for a later page come through next (beta.114); a page that leaves items
// but gives no next would hide them.
export function parseSearch(text) {
  const s = structured(text);
  if (!Array.isArray(s?.items)) return { error: "unreadable search reply" };
  if (!Array.isArray(s.unavailableApps) || s.unavailableApps.length > 0) {
    return { error: `search reply has unavailable apps: ${JSON.stringify(s.unavailableApps)}` };
  }
  // If next is absent, only remaining 0 proves the list is whole.
  if (!("next" in s) && s.remaining !== 0) return { error: "search reply has neither next nor remaining 0" };
  const next = s.next ?? null;
  if (s.remaining > 0 && next === null) return { error: `search reply has ${s.remaining} more items but no next page` };
  return { listed: s.items.map((i) => toolName(i.path)), next };
}

// A slug or tool name that is not an identifier comes back bracketed: tools["agentic-coding-school"].list_classes,
// tools.context7["query-docs"]. A path of any other shape stays as it is, so the check reports it.
function toolName(path) {
  const p = String(path);
  if (!p.startsWith("tools")) return p;
  const rest = p.slice("tools".length);
  const segments = [...rest.matchAll(/\.([^.["\]]+)|\["([^"]+)"\]/g)];
  if (segments.length === 0 || segments.map((m) => m[0]).join("") !== rest) return p;
  return segments.map((m) => m[1] ?? m[2]).join(".");
}

// Executor's search says to send next back as the whole input. A next sent before would loop.
export async function listAll(send, maxPages = 50) {
  const listed = [];
  const seen = new Set();
  let input = { query: "" };
  for (let n = 1; ; n++) {
    if (n > maxPages) return { error: `search has more than ${maxPages} pages` };
    seen.add(JSON.stringify(input));
    const r = await send(input);
    if (r.status !== 200) return { error: `search page ${n}: HTTP ${r.status}` };
    const p = parseSearch(r.text);
    if (p.error) return { error: `search page ${n}: ${p.error}` };
    listed.push(...p.listed);
    if (p.next === null) return { listed };
    if (seen.has(JSON.stringify(p.next))) return { error: `search page ${n}: repeated next ${JSON.stringify(p.next)}` };
    input = p.next;
  }
}

// Of the allowed tools, only those in call run: an allowed tool can write, so the caller names
// the safe ones. The deny probe runs after them.
export async function runChecks(io, { call, deny, inputs }) {
  let listed = [];
  let searchError;
  try {
    const s = await listAll(io.send);
    listed = s.listed ?? [];
    searchError = s.error;
  } catch (e) {
    searchError = `search: ${e.cause?.code ?? e.message}`;
  }
  const calls = [];
  for (const tool of call) calls.push({ tool, ...(await io.callTool(tool, inputs[tool] ?? {})) });
  const refused = await io.callTool(deny, inputs[deny] ?? {});
  return { listed, calls, refused, searchError };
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

export function verdict(r, allow, deny, call) {
  const reasons = [];
  const listed = new Set(r.listed);
  for (const t of listed) if (!allow.includes(t)) reasons.push(`unexpected tool listed: ${t}`);
  for (const t of allow) if (!listed.has(t)) reasons.push(`allowed tool not listed: ${t}`);
  for (const t of call) {
    const c = r.calls.find((x) => x.tool === t);
    if (c === undefined) reasons.push(`allowed tool not called: ${t}`);
    else if (!c.ok) reasons.push(`allowed tool failed: ${t}${c.error ? ` (${c.error})` : ""}`);
  }
  if (r.refused.ok) reasons.push(`deny tool ran: ${deny}`);
  else if (r.refused.error !== "GrantForbidden") reasons.push(`deny call failed with ${r.refused.error}, not GrantForbidden`);
  if (!r.revocation.revoked) reasons.push(`grant not revoked${r.revocation.reason ? `: ${r.revocation.reason}` : ""}`);
  return { pass: reasons.length === 0, reasons };
}
