#!/usr/bin/env node
// Makes a new seed grant for the account-health CronJob: signs in with the device flow as a new
// public client, and the owner approves the user code while signed in to the dashboard as
// `monitor`, with Approvals "Automatic" and Tools "All tools".
// Usage: node seed-monitor-grant.mjs --connection <monitor connection id> --out <file> [--url <base>]
// Writes the plaintext Secret executor-monitor-seed to <file> (mode 600, refused if it exists).
// Encrypt it in place with `sops -e -i <file>` before `git add`. Prints no token.
// Exit codes: 0 written, 2 usage error or no grant.
import { existsSync, writeFileSync } from "node:fs";
import { parseArgs } from "node:util";
import { endpoint, isLocal, PUBLIC_URL } from "./lib.mjs";

const usage = "usage: node seed-monitor-grant.mjs --connection <id> --out <file> [--url <base>]";
const fail = (msg) => {
  console.error(msg);
  process.exit(2);
};
let values;
try {
  ({ values } = parseArgs({ options: { url: { type: "string", default: PUBLIC_URL }, connection: { type: "string" }, out: { type: "string" } } }));
} catch (e) {
  fail(`${e.message}\n${usage}`);
}
if (!values.connection || !values.out) fail(usage);
// Checked before the sign-in too, so a taken path does not waste an approved grant.
if (existsSync(values.out)) fail(`--out ${values.out} exists`);
const base = values.url.replace(/\/$/, "");
try {
  new URL(base);
} catch {
  fail(`--url is not a URL: ${values.url}`);
}
const resource = `${isLocal(base) ? PUBLIC_URL : base}/mcp?connection=${encodeURIComponent(values.connection)}`;
const seedId = new Date().toISOString().replace(/\.\d{3}Z$/, "Z");
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const why = (e) => e.cause?.code ?? e.message;

async function form(url, params) {
  const r = await fetch(endpoint(base, url), {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", accept: "application/json" },
    body: new URLSearchParams(params),
    signal: AbortSignal.timeout(60_000),
  });
  return { status: r.status, json: await r.json().catch(() => ({})) };
}

let client, tokens;
try {
  const metaR = await fetch(`${base}/.well-known/oauth-authorization-server`, { signal: AbortSignal.timeout(60_000) });
  if (!metaR.ok) fail(`metadata: HTTP ${metaR.status}`);
  const meta = await metaR.json();
  const reg = await fetch(endpoint(base, meta.registration_endpoint), {
    method: "POST",
    headers: { "content-type": "application/json" },
    body: JSON.stringify({
      client_name: `executor-account-health ${seedId}`,
      redirect_uris: ["http://127.0.0.1:1/cb"],
      grant_types: ["urn:ietf:params:oauth:grant-type:device_code", "refresh_token"],
      token_endpoint_auth_method: "none",
      response_types: [],
    }),
    signal: AbortSignal.timeout(60_000),
  });
  client = await reg.json().catch(() => ({}));
  if (!client.client_id) fail(`client registration: HTTP ${reg.status}`);
  const dev = await form(meta.device_authorization_endpoint, { client_id: client.client_id, scope: "mcp offline_access", resource });
  if (dev.status !== 200 || !dev.json.device_code) fail(`device authorization: HTTP ${dev.status} ${dev.json.error ?? ""}`);
  console.log(`Approve this sign-in as monitor (Approvals "Automatic", Tools "All tools"): ${endpoint(base, dev.json.verification_uri_complete ?? dev.json.verification_uri)}`);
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
if (!tokens.refresh_token) fail("the grant has no refresh token: was offline_access refused?");

const q = (s) => JSON.stringify(s);
const yaml = `apiVersion: v1
kind: Secret
metadata:
  name: executor-monitor-seed
  namespace: executor
type: Opaque
stringData:
  client_id: ${q(client.client_id)}
  refresh_token: ${q(tokens.refresh_token)}
  seed_id: ${q(seedId)}
`;
try {
  writeFileSync(values.out, yaml, { flag: "wx", mode: 0o600 });
} catch (e) {
  fail(`--out ${values.out}: ${e.code ?? e.message}`);
}
console.log(`wrote seed ${seedId} to ${values.out}; encrypt it with: sops -e -i ${values.out}`);
