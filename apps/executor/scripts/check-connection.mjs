#!/usr/bin/env node
// Proves that an MCP connection exposes exactly the allowed tools, refuses one outside them, and
// that its grant can be revoked. Signs in with the device flow as a new public client, so a
// person approves the user code as the account the connection belongs to.
// Usage: node check-connection.mjs --url <base> --connection <id> --allow <tool>[,<tool>...]
//          --call <tool>[,<tool>...]|none [--input <tool>=<json> ...] --deny <tool>
// --call picks which allowed tools the check runs, each with its --input: an allowed tool can
// write, so name only tools that are safe to run. Every allowed tool must still appear in the
// paged tool list. The deny probe runs separately.
// Tools are named by path without "tools.": exa.web_search_exa. Prints PASS or FAIL: <reasons>.
// Exit codes: 0 PASS, 1 FAIL, 2 usage error or no grant, 130 interrupted.
// The deny tool is called for real if the grant lets it through: name one that is safe to run.
// Executor answers GrantForbidden for a misspelled tool too, so only the tool list proves the
// grant holds no extra tool.
import { parseArgs } from "node:util";
import { endpoint, isLocal, parseCall, PUBLIC_URL, revocationState, runChecks, verdict } from "./lib.mjs";

const usage = "usage: node check-connection.mjs --url <base> --connection <id> --allow <tool>[,<tool>...] --call <tool>[,<tool>...]|none [--input <tool>=<json> ...] --deny <tool>";
const fail = (msg, code = 2) => {
  console.error(msg);
  process.exit(code);
};
let values;
try {
  ({ values } = parseArgs({
    options: {
      url: { type: "string" },
      connection: { type: "string" },
      allow: { type: "string" },
      // multiple, so a second --call is refused instead of silently replacing the first.
      call: { type: "string", multiple: true },
      input: { type: "string", multiple: true, default: [] },
      deny: { type: "string" },
    },
  }));
} catch (e) {
  fail(`${e.message}\n${usage}`);
}
if (!values.url || !values.connection || !values.allow || !values.call || !values.deny) fail(usage);
if (values.call.length !== 1) fail("--call given more than once: list the tools in one --call");
const base = values.url.replace(/\/$/, "");
try {
  new URL(base);
} catch {
  fail(`--url is not a URL: ${values.url}`);
}
const allow = values.allow.split(",").filter(Boolean);
if (allow.length === 0) fail("--allow names no tool");
if (new Set(allow).size !== allow.length) fail("--allow names a tool twice");
if (allow.includes(values.deny)) fail(`--deny ${values.deny} is also in --allow`);
const callArg = values.call[0];
const call = callArg === "none" ? [] : callArg.split(",").filter(Boolean);
if (callArg !== "none" && call.length === 0) fail("--call names no tool; use --call none");
if (new Set(call).size !== call.length) fail("--call names a tool twice");
for (const t of call) if (!allow.includes(t)) fail(`--call ${t} is not in --allow`);
const inputs = {};
for (const kv of values.input) {
  const i = kv.indexOf("=");
  if (i < 1) fail(`--input needs <tool>=<json>: ${kv}`);
  try {
    inputs[kv.slice(0, i)] = JSON.parse(kv.slice(i + 1));
  } catch {
    fail(`--input ${kv.slice(0, i)} is not JSON`);
  }
}
for (const t of call) if (!(t in inputs)) fail(`--call ${t} has no --input`);

// A port-forward reaches an instance whose BETTER_AUTH_URL is the public host: the OAuth
// resource must name that host, and every endpoint goes to the port-forward instead.
const local = isLocal(base);
const resource = `${local ? PUBLIC_URL : base}/mcp?connection=${encodeURIComponent(values.connection)}`;
const mcpUrl = `${base}/mcp?connection=${encodeURIComponent(values.connection)}`;
const POLL_MS = 5000;
const REVOKE_WAIT_MS = 10 * 60 * 1000;
// A tool call can run long upstream; without a bound, a hung call would keep the grant alive.
const REQUEST_TIMEOUT_MS = 120 * 1000;
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const why = (e) => e.cause?.code ?? e.message;

async function form(url, params) {
  const r = await fetch(endpoint(base, url), {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", accept: "application/json" },
    body: new URLSearchParams(params),
    signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  });
  const text = await r.text();
  let json = {};
  try {
    json = JSON.parse(text);
  } catch {}
  return { status: r.status, json };
}

async function mcpCall(token, name, args) {
  const meta = { "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientInfo": { name: "check-connection", version: "1" }, "io.modelcontextprotocol/clientCapabilities": {} };
  const r = await fetch(mcpUrl, {
    method: "POST",
    headers: {
      authorization: `Bearer ${token}`,
      "content-type": "application/json",
      accept: "application/json, text/event-stream",
      "mcp-protocol-version": "2026-07-28",
      "mcp-method": "tools/call",
      "mcp-name": name,
    },
    body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name, arguments: args, _meta: meta } }),
    signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  });
  return { status: r.status, text: await r.text() };
}

async function callTool(token, tool, input) {
  try {
    const r = await mcpCall(token, "call", { calls: [{ path: `tools.${tool}`, input }] });
    if (r.status !== 200) return { ok: false, error: `HTTP ${r.status}` };
    return parseCall(r.text);
  } catch (e) {
    return { ok: false, error: why(e) };
  }
}

const clientName = `check-connection ${values.connection} ${new Date().toISOString()}`;
let meta, client, tokens;
try {
  const metaR = await fetch(`${base}/.well-known/oauth-authorization-server`, { signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS) });
  if (!metaR.ok) fail(`metadata: HTTP ${metaR.status}`);
  meta = await metaR.json();
  const reg = await fetch(endpoint(base, meta.registration_endpoint), {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      client_name: clientName,
      redirect_uris: ["http://127.0.0.1:1/cb"],
      grant_types: ["urn:ietf:params:oauth:grant-type:device_code", "refresh_token"],
      token_endpoint_auth_method: "none",
      response_types: [],
    }),
    signal: AbortSignal.timeout(REQUEST_TIMEOUT_MS),
  });
  client = await reg.json().catch(() => ({}));
  if (!client.client_id) fail(`client registration: HTTP ${reg.status}`);
  const dev = await form(meta.device_authorization_endpoint, { client_id: client.client_id, scope: "mcp offline_access", resource });
  if (dev.status !== 200 || !dev.json.device_code) fail(`device authorization: HTTP ${dev.status} ${dev.json.error ?? ""}`);
  console.log(`Approve this sign-in as the connection's account: ${endpoint(base, dev.json.verification_uri_complete ?? dev.json.verification_uri)}`);
  if (local) console.log("On a port-forward, the sign-in API refuses a browser on localhost (origin check): approve the code by API.");
  console.log(`user code: ${dev.json.user_code}`);

  let interval = (dev.json.interval ?? 5) * 1000;
  const deadline = Date.now() + (dev.json.expires_in ?? 600) * 1000;
  while (Date.now() < deadline) {
    await sleep(interval);
    const t = await form(meta.token_endpoint, { grant_type: "urn:ietf:params:oauth:grant-type:device_code", device_code: dev.json.device_code, client_id: client.client_id });
    if (t.status === 200 && t.json.access_token) {
      tokens = t.json;
      break;
    }
    if (t.json.error === "slow_down") interval += 5000;
    else if (t.json.error !== "authorization_pending") fail(`device flow: HTTP ${t.status} ${t.json.error ?? ""}`);
  }
} catch (e) {
  fail(`no grant: ${why(e)}`);
}
if (!tokens) fail("device flow: the user code expired before approval");
console.log(`signed in as client "${clientName}"`);

// Both callers await one promise: an interrupt during the revocation must not exit before the
// revocation requests reach the server.
let revoking;
const revoke = () => (revoking ??= revokeOnce());
async function revokeOnce() {
  if (!meta.revocation_endpoint) {
    console.log(`The server has no revocation endpoint. Revoke the grant of client "${clientName}" in the dashboard.`);
    return;
  }
  // Revoking the refresh token ends the whole grant, so the access token's own revocation can
  // then answer 400; the proof below decides.
  for (const [hint, token] of [["refresh_token", tokens.refresh_token], ["access_token", tokens.access_token]]) {
    if (!token) continue;
    const r = await form(meta.revocation_endpoint, { token, token_type_hint: hint, client_id: client.client_id }).catch((e) => ({ status: why(e) }));
    console.log(`revoke ${hint}: ${r.status}`);
  }
}
for (const sig of ["SIGINT", "SIGTERM"]) {
  process.once(sig, async () => {
    console.log(`${sig}: revoking the grant before exit`);
    await revoke();
    console.log(`If the revocation failed, revoke the grant of client "${clientName}" in the dashboard.`);
    process.exit(130);
  });
}

let result;
try {
  result = await runChecks(
    { send: (input) => mcpCall(tokens.access_token, "search", input), callTool: (tool, input) => callTool(tokens.access_token, tool, input) },
    { allow, call, deny: values.deny, inputs },
  );
} finally {
  await revoke();
}

let revocation = { revoked: false, reason: "not checked" };
let refreshToken = tokens.refresh_token;
const revokeDeadline = Date.now() + REVOKE_WAIT_MS;
for (;;) {
  const access = await mcpCall(tokens.access_token, "search", { query: "" }).catch((e) => ({ status: why(e) }));
  let refresh;
  if (refreshToken) {
    const r = await form(meta.token_endpoint, { grant_type: "refresh_token", refresh_token: refreshToken, client_id: client.client_id }).catch((e) => ({ status: why(e), json: {} }));
    refresh = { status: r.status, error: r.json.error };
    // A refresh that still works rotates the token: keep the new one, so the next try tests the live grant.
    if (r.json.refresh_token) refreshToken = r.json.refresh_token;
  }
  revocation = revocationState({ accessStatus: access.status, refreshIssued: Boolean(tokens.refresh_token), refresh });
  if (revocation.revoked || Date.now() >= revokeDeadline) break;
  await sleep(POLL_MS);
}
if (!revocation.revoked) console.log(`Revoke the grant of client "${clientName}" in the dashboard.`);

const v = verdict({ ...result, revocation }, allow, values.deny, call);
if (result.searchError) v.reasons.unshift(result.searchError);
if (v.pass && !result.searchError) {
  console.log("PASS");
  process.exit(0);
}
console.log(`FAIL: ${v.reasons.join("; ")}`);
process.exit(1);
