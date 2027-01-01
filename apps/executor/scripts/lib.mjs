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
// this machine or the in-cluster Service, its metadata still names the public host, so
// endpoints are sent to the base.
export const SERVICE_HOST = "executor.executor.svc.cluster.local";
export function isLocal(base) {
  return ["localhost", "127.0.0.1", "[::1]", SERVICE_HOST].includes(new URL(base).hostname);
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

// account-health.mjs. A seed_id is the UTC time the seed was made, so a later seed sorts higher.
const SEED_ID = /^\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z$/;

// A refresh may invalidate older tokens. Keep the saved grant unless it is
// empty or the seed is newer. If Git reverts the seed, keep the newer saved grant.
export function pickGrant(seed, saved) {
  for (const [name, g] of [["seed", seed], ["saved", saved]]) {
    if (g.seed_id !== "" && !SEED_ID.test(g.seed_id)) return { error: `${name} grant has a malformed seed_id` };
  }
  const whole = (g) => g.client_id !== "" && g.refresh_token !== "" && g.seed_id !== "";
  const empty = saved.client_id === "" && saved.refresh_token === "" && saved.seed_id === "";
  const seedNewer = whole(seed) && (empty || (saved.seed_id !== "" && seed.seed_id > saved.seed_id));
  if (seedNewer) return { source: "seed", ...seed };
  if (whole(saved)) return { source: "saved", ...saved };
  return { error: empty ? "no grant: the seed is incomplete and nothing is saved" : "the saved grant is incomplete and no newer seed replaces it" };
}

// What a probe call's reply means for the app's push monitor. Only the upstream's own refusal
// pushes down. Anything else that is not a clear success pushes nothing (push null), so the
// monitor goes down when its heartbeat is missed. GrantForbidden comes with an outer ok of true.
// A reason is a fixed text or an identifier-shaped error code: reply text can echo a key.
const CODE = /^[A-Za-z][A-Za-z0-9_]{0,63}$/;
export function probeResult({ status, text }) {
  if (status !== 200) return { push: null, reason: `HTTP ${status}` };
  const e = structured(text)?.execution;
  if (e === undefined) return { push: null, reason: "unreadable call reply" };
  if (e.ok !== true) return { push: null, reason: "execution failed" };
  if (!Array.isArray(e.value) || e.value.length !== 1) return { push: null, reason: "not one call result" };
  const v = e.value[0];
  if (v?.ok !== true) {
    const code = v?.error?.response?.code ?? v?.error?.kind;
    return { push: null, reason: CODE.test(code ?? "") ? code : "call failed" };
  }
  if (v.value?.isError === true) return { push: "down", reason: "upstream error" };
  if (Array.isArray(v.value?.content)) return { push: "up", reason: "OK" };
  return { push: null, reason: "unrecognised call result" };
}

// The CronJob runs every 5 minutes at minute 2, 7, ... A probe with everyMinutes m (default 5) is
// due on the run that starts in the first 5 minutes of each m-minute block of the UTC day, so a
// start delayed past minute 4 of the block skips it. m must be a multiple of 5 that divides 1440.
export function dueProbes(probes, now) {
  const minute = now.getUTCHours() * 60 + now.getUTCMinutes();
  return probes.filter((p) => {
    const m = "everyMinutes" in p ? p.everyMinutes : 5;
    if (!Number.isInteger(m) || m < 5 || m % 5 !== 0 || 1440 % m !== 0) throw new Error(`${p.app}: everyMinutes must be a multiple of 5 that divides 1440`);
    return minute % m < 5;
  });
}
