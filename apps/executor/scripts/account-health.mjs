#!/usr/bin/env node
// CronJob executor-account-health, every 5 minutes: refreshes the monitor bot's grant, saves the
// rotated refresh token, then makes one read call per due app (dueProbes) and pushes up or down
// to that app's Uptime Kuma push monitor. Design: docs/superpowers/specs/2026-12-27-executor-account-alerts-design.md.
// Exit codes: 0 every app pushed, 1 any app without a push or the grant step failed.
// Never logs a token or a reply text: an upstream reply can echo a key.
import { readFileSync } from "node:fs";
import { join } from "node:path";
import { dueProbes, endpoint, pickGrant, probeResult } from "./lib.mjs";

const env = (k, d) => process.env[k] ?? d;
const base = env("EXECUTOR_URL", "http://executor.executor.svc.cluster.local:4400").replace(/\/$/, "");
const kuma = env("KUMA_URL", "http://uptime-kuma.uptime-kuma.svc.cluster.local:3001").replace(/\/$/, "");
const kubeApi = env("KUBE_API", "https://kubernetes.default.svc").replace(/\/$/, "");
const kubeTokenFile = env("KUBE_TOKEN_FILE", "/var/run/secrets/kubernetes.io/serviceaccount/token");
const namespace = env("NAMESPACE", "executor");
const pushDir = env("PUSH_DIR", "/etc/executor-monitor-push");
const probesFile = env("PROBES_FILE", "/app/account-health-probes.json");
// The scheduled slot picks the due probes, not the pod's start: a slow pod start must not skip the
// hourly ones. A CronJob names each Job <cronjob>-<scheduled time in minutes since the epoch>.
const slot = /^executor-account-health-(\d{8,})$/.exec(process.env.JOB_NAME ?? "");
const [now, nowFrom] = process.env.NOW ? [new Date(process.env.NOW), "NOW"] : slot ? [new Date(Number(slot[1]) * 60_000), "job name"] : [new Date(), "clock"];
const SEED = "executor-monitor-seed";
const SAVED = "executor-monitor-grant";
const why = (e) => e.cause?.code ?? e.name ?? "error";
// The alert text names the same README paragraph.
const NEXT = 'Next step: apps/executor/README.md, "When an alert fires"';
const stop = (msg) => {
  console.error(`FAIL: ${msg}; pushed nothing. ${NEXT}`);
  process.exit(1);
};

let probes, due, connection, pushTokens, kubeToken;
try {
  probes = JSON.parse(readFileSync(probesFile, "utf8"));
  if (Number.isNaN(now.getTime())) throw new Error("NOW is not a date");
  due = dueProbes(probes, now);
  console.log(`slot: ${now.toISOString()} from the ${nowFrom}`);
  connection = readFileSync(join(pushDir, "connection"), "utf8").trim();
  pushTokens = Object.fromEntries(probes.map((p) => [p.app, readFileSync(join(pushDir, p.app), "utf8").trim()]));
  kubeToken = readFileSync(kubeTokenFile, "utf8").trim();
} catch (e) {
  stop(`config: ${e.code ?? e.message}`);
}
if (!connection || Object.values(pushTokens).some((t) => !t)) stop("config: an empty push Secret entry");

const kube = (method, name, body) =>
  fetch(`${kubeApi}/api/v1/namespaces/${namespace}/secrets/${name}`, {
    method,
    headers: { authorization: `Bearer ${kubeToken}`, "content-type": "application/json", accept: "application/json" },
    body: body && JSON.stringify(body),
    signal: AbortSignal.timeout(30_000),
  });
const decode = (obj) => {
  const d = obj.data ?? {};
  const get = (k) => (d[k] ? Buffer.from(d[k], "base64").toString("utf8") : "");
  return { client_id: get("client_id"), refresh_token: get("refresh_token"), seed_id: get("seed_id") };
};

let seedObj, savedObj;
try {
  const [a, b] = await Promise.all([kube("GET", SEED), kube("GET", SAVED)]);
  if (a.status !== 200 || b.status !== 200) stop(`read Secrets: HTTP ${a.status} ${b.status}`);
  [seedObj, savedObj] = [await a.json(), await b.json()];
} catch (e) {
  stop(`read Secrets: ${why(e)}`);
}
const grant = pickGrant(decode(seedObj), decode(savedObj));
if (grant.error) stop(grant.error);
console.log(`grant: ${grant.source} (seed_id ${grant.seed_id})`);

// The metadata names the public host; endpoint() sends its URLs to the Service.
let tokens;
try {
  const m = await fetch(`${base}/.well-known/oauth-authorization-server`, { signal: AbortSignal.timeout(30_000) });
  if (m.status !== 200) stop(`metadata: HTTP ${m.status}`);
  const meta = await m.json();
  const r = await fetch(endpoint(base, meta.token_endpoint), {
    method: "POST",
    headers: { "content-type": "application/x-www-form-urlencoded", accept: "application/json" },
    body: new URLSearchParams({ grant_type: "refresh_token", refresh_token: grant.refresh_token, client_id: grant.client_id }),
    signal: AbortSignal.timeout(30_000),
  });
  tokens = await r.json().catch(() => ({}));
  // An OAuth error code is a short identifier; anything else in the reply stays out of the log.
  const code = /^[a-z_]{1,40}$/.test(tokens.error ?? "") ? tokens.error : "";
  if (r.status !== 200 || !tokens.access_token) stop(`refresh: HTTP ${r.status} ${code}`.trim());
} catch (e) {
  stop(`refresh: ${why(e)}`);
}

// Save before probing, because the refresh may have invalidated the old token. The
// resourceVersion keeps this update from overwriting a concurrent grant update.
const b64 = (s) => Buffer.from(s, "utf8").toString("base64");
// managedFields stay with the server: an update that sends them would replace them.
delete savedObj.metadata.managedFields;
savedObj.data = { client_id: b64(grant.client_id), refresh_token: b64(tokens.refresh_token ?? grant.refresh_token), seed_id: b64(grant.seed_id) };
try {
  const w = await kube("PUT", SAVED, savedObj);
  if (w.status !== 200) stop(`save grant: HTTP ${w.status}`);
} catch (e) {
  stop(`save grant: ${why(e)}`);
}
console.log("grant saved");

const mcpUrl = `${base}/mcp?connection=${encodeURIComponent(connection)}`;
async function probe({ app, tool, input }) {
  const meta = { "io.modelcontextprotocol/protocolVersion": "2026-07-28", "io.modelcontextprotocol/clientInfo": { name: "account-health", version: "1" }, "io.modelcontextprotocol/clientCapabilities": {} };
  try {
    const r = await fetch(mcpUrl, {
      method: "POST",
      headers: {
        authorization: `Bearer ${tokens.access_token}`,
        "content-type": "application/json",
        accept: "application/json, text/event-stream",
        "mcp-protocol-version": "2026-07-28",
        "mcp-method": "tools/call",
        "mcp-name": "call",
      },
      body: JSON.stringify({ jsonrpc: "2.0", id: 1, method: "tools/call", params: { name: "call", arguments: { calls: [{ path: `tools.${app}.${tool}`, input }] }, _meta: meta } }),
      signal: AbortSignal.timeout(60_000),
    });
    return probeResult({ status: r.status, text: await r.text() });
  } catch (e) {
    return { push: null, reason: why(e) };
  }
}
async function pushOnce(app, status, msg) {
  const q = new URLSearchParams({ status, msg, ping: "" });
  try {
    const r = await fetch(`${kuma}/api/push/${encodeURIComponent(pushTokens[app])}?${q}`, { signal: AbortSignal.timeout(10_000) });
    const j = await r.json().catch(() => ({}));
    return r.status === 200 && j.ok === true ? "" : `HTTP ${r.status}`;
  } catch (e) {
    return why(e);
  }
}
// One retry after 1 s: a single refused connection (2027-01-01) otherwise failed the run and
// kept JobFailed firing for 24 h. Worst case 60 s probe + 2 x 10 s push + 1 s fits the 240 s deadline.
async function push(app, status, msg) {
  const first = await pushOnce(app, status, msg);
  if (!first) return { err: "", retried: "" };
  await new Promise((r) => setTimeout(r, 1000));
  return { err: await pushOnce(app, status, msg), retried: first };
}

// In parallel, so one slow upstream cannot push the run past the next 5-minute start.
const results = await Promise.all(
  due.map(async (p) => {
    const res = await probe(p);
    return { p, res, ...(res.push === null ? { err: "", retried: "" } : await push(p.app, res.push, res.reason)) };
  }),
);
let missed = 0;
for (const { p, res, err, retried } of results) {
  if (res.push === null) {
    missed++;
    console.log(`${p.app}: no push (${res.reason})`);
    continue;
  }
  if (err) missed++;
  console.log(`${p.app}: ${res.push}${err ? `, push failed (${err})` : retried ? `, push retried (${retried})` : ""}`);
}
if (missed > 0) console.error(`${missed} app${missed > 1 ? "s" : ""} without a push. ${NEXT}`);
process.exit(missed > 0 ? 1 : 0);
