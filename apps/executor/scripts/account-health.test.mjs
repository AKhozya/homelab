// node --test apps/executor/scripts/
// call-upstream-error.json: the structuredContent of a live beta.114 `call` (2026-12-27) whose
// upstream answered isError (a Context7 library that does not exist), in the beta.84 envelope.
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, readFileSync, rmSync, statSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { dueProbes, endpoint, isLocal, pickGrant, probeResult } from "./lib.mjs";

const fixture = (name) => readFileSync(new URL(`./fixtures/${name}`, import.meta.url), "utf8");

test("isLocal and endpoint send public URLs to the in-cluster Service", () => {
  const base = "http://executor.executor.svc.cluster.local:4400";
  assert.equal(isLocal(base), true);
  assert.equal(isLocal("https://executor.h0melab.work"), false);
  assert.equal(endpoint(base, "https://executor.h0melab.work/api/auth/oauth2/token"), `${base}/api/auth/oauth2/token`);
});

const g = (seed_id, refresh_token = `r-${seed_id}`) => ({ client_id: "c", refresh_token, seed_id });
const empty = { client_id: "", refresh_token: "", seed_id: "" };

test("pickGrant: an empty saved grant takes the seed", () => {
  assert.deepEqual(pickGrant(g("2026-12-27T10:00:00Z"), empty), { source: "seed", ...g("2026-12-27T10:00:00Z") });
});
test("pickGrant: a newer seed replaces the saved grant", () => {
  assert.equal(pickGrant(g("2026-12-28T10:00:00Z"), g("2026-12-27T10:00:00Z")).source, "seed");
});
test("pickGrant: an older seed never replaces the saved grant", () => {
  assert.deepEqual(pickGrant(g("2026-12-26T10:00:00Z"), g("2026-12-27T10:00:00Z")), { source: "saved", ...g("2026-12-27T10:00:00Z") });
});
test("pickGrant: an equal seed_id keeps the saved grant, whose token is the rotated one", () => {
  assert.deepEqual(pickGrant(g("2026-12-27T10:00:00Z", "old"), g("2026-12-27T10:00:00Z", "new")).refresh_token, "new");
});
test("pickGrant: a malformed seed_id stops the run", () => {
  assert.match(pickGrant(g("2026-12-27 10:00"), empty).error, /seed grant has a malformed seed_id/);
  assert.match(pickGrant(g("2026-12-27T10:00:00Z"), g("27-12-2026")).error, /saved grant has a malformed seed_id/);
});
test("pickGrant: no complete grant stops the run", () => {
  assert.match(pickGrant(empty, empty).error, /no grant/);
  assert.match(pickGrant({ ...g("2026-12-27T10:00:00Z"), refresh_token: "" }, empty).error, /no grant/);
});
test("pickGrant: a partly filled saved grant never lets an older or equal seed take over", () => {
  const partial = { client_id: "", refresh_token: "r", seed_id: "2026-12-27T10:00:00Z" };
  assert.match(pickGrant(g("2026-12-26T10:00:00Z"), partial).error, /saved grant is incomplete/);
  assert.match(pickGrant(g("2026-12-27T10:00:00Z"), partial).error, /saved grant is incomplete/);
  assert.match(pickGrant(g("2026-12-26T10:00:00Z"), { client_id: "c", refresh_token: "r", seed_id: "" }).error, /saved grant is incomplete/);
  assert.equal(pickGrant(g("2026-12-28T10:00:00Z"), partial).source, "seed");
});
test("pickGrant: an incomplete seed leaves a complete saved grant in use", () => {
  assert.equal(pickGrant({ ...g("2026-12-28T10:00:00Z"), client_id: "" }, g("2026-12-27T10:00:00Z")).source, "saved");
});

const ok = (text) => probeResult({ status: 200, text });
const sc = (structuredContent) => JSON.stringify({ result: { structuredContent } });
test("probeResult: recorded replies", () => {
  assert.deepEqual(ok(fixture("call-ok.json")), { push: "up", reason: "OK" });
  assert.deepEqual(ok(fixture("call-upstream-error.json")), { push: "down", reason: "upstream error" });
  // GrantForbidden comes with execution.ok true: it must never read as up.
  assert.deepEqual(ok(fixture("call-grant-forbidden.json")), { push: null, reason: "GrantForbidden" });
});
test("probeResult: anything else pushes nothing", () => {
  assert.equal(probeResult({ status: 401, text: "" }).push, null);
  assert.equal(ok("not json").push, null);
  assert.equal(ok(sc({ execution: { ok: false, value: [{ ok: true, value: { content: [] } }] } })).push, null);
  assert.equal(ok(sc({ execution: { ok: true, value: { ok: true, value: { content: [] } } } })).push, null);
  const entry = { ok: true, value: { content: [] } };
  assert.equal(ok(sc({ execution: { ok: true, value: [entry, entry] } })).push, null);
  assert.equal(ok(sc({ execution: { ok: true, value: [{ ok: true, value: { text: "x" } }] } })).push, null);
  assert.equal(ok(sc({ execution: { ok: true, value: [{ ok: true, value: { content: [], isError: true } }] } })).push, "down");
});
test("probeResult: an error code that is not an identifier is not logged", () => {
  const err = (code) => ok(sc({ execution: { ok: true, value: [{ ok: false, error: { kind: "ToolFailure", response: { code } } }] } })).reason;
  assert.equal(err("Bearer sk-live-123 rejected"), "call failed");
  assert.equal(err("GrantForbidden"), "GrantForbidden");
});

test("the deployed probe list is exactly the approved probes", () => {
  const deployed = JSON.parse(readFileSync(new URL("./account-health-probes.json", import.meta.url), "utf8"));
  assert.deepEqual(deployed, [
    { app: "exa", tool: "web_search_exa", input: { query: "executor health probe", objective: "connection check", numResults: 1 }, everyMinutes: 60 },
    { app: "context7", tool: "resolve-library-id", input: { query: "Kustomization dependsOn", libraryName: "flux" }, everyMinutes: 360 },
    { app: "voiceflow", tool: "vf_workspace_list", input: {} },
    { app: "agentic-coding-school", tool: "list_classes", input: {} },
    { app: "superlogical", tool: "list_changelog", input: {} },
    { app: "revenuecat", tool: "list-projects", input: {} },
    { app: "expo", tool: "simulator_list", input: { appFullName: "@optivide/optivide-mobile", limit: 1 } },
    { app: "homeassistant", tool: "llm__GetDateTime", input: {} },
  ]);
});

// A whole run against one fake server that plays Executor, the Kubernetes API and Uptime Kuma.
const probes = [
  { app: "exa", tool: "web_search_exa", input: { query: "q", objective: "o" }, everyMinutes: 60 },
  { app: "context7", tool: "resolve-library-id", input: { query: "q", libraryName: "flux" } },
];
const b64 = (s) => Buffer.from(s).toString("base64");
const secret = (name, d) => ({ apiVersion: "v1", kind: "Secret", metadata: { name, resourceVersion: "7", annotations: { a: "kept" }, managedFields: [{ manager: "kustomize-controller" }] }, data: Object.fromEntries(Object.entries(d).map(([k, v]) => [k, b64(v)])) });

async function runJob({ now = "2027-01-01T17:02:10Z", jobName, list = probes, holdFirstCall = false, seed = g("2026-12-27T10:00:00Z", "seed-rt"), saved = empty, refreshStatus = 200, refreshError = "invalid_grant", putStatus = 200, replies = {}, pushStatus = 200, pushFirst } = {}) {
  const log = [];
  let put;
  // holdFirstCall: the first probe call waits up to 2 s for a second one, so a serial run fails.
  let releaseFirst;
  let calls = 0;
  const pushed = new Set();
  const pushes = [];
  const json = (res, status, body) => {
    res.writeHead(status, { "content-type": "application/json" });
    res.end(typeof body === "string" ? body : JSON.stringify(body));
  };
  const P = "https://executor.h0melab.work";
  const server = createServer(async (req, res) => {
    let body = "";
    for await (const c of req) body += c;
    const url = new URL(req.url, "http://x");
    const s = url.pathname.match(/^\/api\/v1\/namespaces\/executor\/secrets\/(.+)$/);
    if (s) {
      if (req.headers.authorization !== "Bearer kt") return json(res, 401, {});
      log.push(`${req.method} ${s[1]}`);
      if (req.method === "PUT") {
        put = JSON.parse(body);
        return json(res, putStatus, {});
      }
      return json(res, 200, s[1] === "executor-monitor-seed" ? secret(s[1], seed) : secret(s[1], saved));
    }
    if (url.pathname === "/.well-known/oauth-authorization-server") return json(res, 200, { token_endpoint: `${P}/token` });
    if (url.pathname === "/token") {
      const f = new URLSearchParams(body);
      // Log attempts before validation so the tests detect refused requests too.
      log.push(`refresh ${f.get("client_id")} ${f.get("refresh_token")}`);
      const pair = [seed, saved].some((x) => x.client_id === f.get("client_id") && x.refresh_token === f.get("refresh_token") && x.refresh_token !== "");
      if (f.get("grant_type") !== "refresh_token" || !pair) return json(res, 400, { error: "invalid_grant" });
      return refreshStatus === 200 ? json(res, 200, { access_token: "at", refresh_token: "rotated-rt" }) : json(res, refreshStatus, { error: refreshError });
    }
    if (url.pathname === "/mcp") {
      const { params } = JSON.parse(body);
      const call = params.arguments.calls[0];
      const probe = list.find((p) => `tools.${p.app}.${p.tool}` === call.path);
      log.push(`call ${call.path}`);
      if (holdFirstCall && ++calls === 1) {
        const second = await new Promise((r) => ((releaseFirst = r), setTimeout(() => r(false), 2000)));
        if (!second) return json(res, 500, {});
      } else if (holdFirstCall && calls === 2) releaseFirst(true);
      if (req.headers.authorization !== "Bearer at" || url.searchParams.get("connection") !== "conn1") return json(res, 401, {});
      if (params.name !== "call" || params.arguments.calls.length !== 1 || !probe || JSON.stringify(call.input) !== JSON.stringify(probe.input)) return json(res, 400, {});
      return json(res, 200, fixture(replies[call.path] ?? "call-ok.json"));
    }
    const push = url.pathname.match(/^\/api\/push\/(.+)$/);
    if (push) {
      log.push(`push ${push[1]} ${url.searchParams.get("status")}`);
      pushes.push({ token: push[1], status: url.searchParams.get("status"), msg: url.searchParams.get("msg"), at: Date.now() });
      if (pushFirst !== undefined && !pushed.has(push[1])) {
        pushed.add(push[1]);
        if (pushFirst === "reset") return req.socket.destroy();
        return json(res, pushFirst, { ok: false });
      }
      return json(res, pushStatus, { ok: pushStatus === 200 });
    }
    json(res, 404, {});
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const d = mkdtempSync(join(tmpdir(), "health-"));
  writeFileSync(join(d, "probes.json"), JSON.stringify(list));
  writeFileSync(join(d, "connection"), "conn1\n");
  for (const p of list) writeFileSync(join(d, p.app), { exa: "tok-exa", context7: "tok-c7" }[p.app] ?? `tok-${p.app}`);
  writeFileSync(join(d, "kube-token"), "kt");
  const origin = `http://127.0.0.1:${server.address().port}`;
  const env = { ...process.env, EXECUTOR_URL: origin.replace("127.0.0.1", "localhost"), KUMA_URL: origin, KUBE_API: origin, KUBE_TOKEN_FILE: join(d, "kube-token"), PUSH_DIR: d, PROBES_FILE: join(d, "probes.json") };
  delete env.NOW;
  delete env.JOB_NAME;
  if (now !== null) env.NOW = now;
  if (jobName) env.JOB_NAME = jobName;
  const child = spawn(process.execPath, [new URL("./account-health.mjs", import.meta.url).pathname], { env, stdio: ["ignore", "pipe", "pipe"] });
  let out = "";
  let err = "";
  child.stdout.on("data", (x) => (out += x));
  child.stderr.on("data", (x) => ((out += x), (err += x)));
  const code = await new Promise((r) => child.on("close", r));
  server.close();
  rmSync(d, { recursive: true, force: true });
  return { code, out, err, log, put, pushes };
}

test("job: seeds, saves the rotated grant before any call, then pushes up per app", async () => {
  const r = await runJob({ holdFirstCall: true });
  assert.equal(r.code, 0);
  const rest = r.log.filter((l) => !l.startsWith("GET"));
  assert.deepEqual(rest.slice(0, 2), ["refresh c seed-rt", "PUT executor-monitor-grant"]);
  // The probes run in parallel: each app's push follows its own call.
  assert.deepEqual([...rest.slice(2)].sort(), ["call tools.context7.resolve-library-id", "call tools.exa.web_search_exa", "push tok-c7 up", "push tok-exa up"]);
  for (const [call, push] of [["call tools.exa.web_search_exa", "push tok-exa up"], ["call tools.context7.resolve-library-id", "push tok-c7 up"]]) assert.ok(rest.indexOf(call) < rest.indexOf(push));
  assert.equal(r.put.metadata.resourceVersion, "7");
  assert.deepEqual(r.put.metadata.annotations, { a: "kept" });
  assert.equal(r.put.metadata.managedFields, undefined);
  assert.deepEqual(Object.fromEntries(Object.entries(r.put.data).map(([k, v]) => [k, Buffer.from(v, "base64").toString()])), { client_id: "c", refresh_token: "rotated-rt", seed_id: "2026-12-27T10:00:00Z" });
  assert.match(r.out, /grant: seed/);
  assert.doesNotMatch(r.out, /Next step/);
  for (const secretText of ["seed-rt", "rotated-rt", "at", "tok-exa"]) assert.doesNotMatch(r.out, new RegExp(`\\b${secretText}\\b`));
});

test("job: the saved grant is used when the seed is older", async () => {
  const r = await runJob({ seed: { ...g("2026-12-26T10:00:00Z", "old-seed"), client_id: "seed-client" }, saved: { ...g("2026-12-27T10:00:00Z", "saved-rt"), client_id: "saved-client" } });
  assert.deepEqual(r.log.filter((l) => l.startsWith("refresh")), ["refresh saved-client saved-rt"]);
  assert.equal(Buffer.from(r.put.data.client_id, "base64").toString(), "saved-client");
  assert.equal(r.code, 0);
  assert.match(r.out, /grant: saved/);
});

test("job: an upstream error pushes down; an Executor error pushes nothing and fails the run", async () => {
  const r = await runJob({ replies: { "tools.exa.web_search_exa": "call-upstream-error.json", "tools.context7.resolve-library-id": "call-grant-forbidden.json" } });
  assert.ok(r.log.includes("push tok-exa down"));
  assert.ok(!r.log.some((l) => l.startsWith("push tok-c7")));
  assert.match(r.out, /context7: no push \(GrantForbidden\)/);
  assert.match(r.err, /^1 app without a push\. Next step: apps\/executor\/README\.md, "When an alert fires"$/m);
  assert.equal(r.code, 1);
});

test("job: a failed save pushes nothing and makes no call", async () => {
  const r = await runJob({ putStatus: 409 });
  assert.equal(r.code, 1);
  assert.ok(!r.log.some((l) => l.startsWith("call") || l.startsWith("push")));
  assert.match(r.err, /^FAIL: save grant: HTTP 409; pushed nothing\. Next step: apps\/executor\/README\.md, "When an alert fires"$/m);
});

test("job: a failed refresh writes nothing and pushes nothing", async () => {
  const r = await runJob({ refreshStatus: 400 });
  assert.equal(r.code, 1);
  assert.equal(r.put, undefined);
  assert.ok(!r.log.some((l) => l.startsWith("push")));
});

test("job: a malformed seed_id stops before the refresh", async () => {
  const r = await runJob({ seed: g("yesterday") });
  assert.equal(r.code, 1);
  assert.ok(!r.log.some((l) => l.startsWith("refresh")));
});

test("job: a refused push fails the run after one retry", async () => {
  const r = await runJob({ pushStatus: 404 });
  assert.equal(r.code, 1);
  assert.match(r.out, /push failed \(HTTP 404\)/);
  assert.equal(r.log.filter((l) => l === "push tok-exa up").length, 2);
  assert.match(r.err, /^2 apps without a push\. Next step: apps\/executor\/README\.md, "When an alert fires"$/m);
});

test("job: a dropped connection on the first push is retried once and the run passes", async () => {
  const r = await runJob({ pushFirst: "reset" });
  assert.equal(r.code, 0, r.out);
  assert.equal(r.log.filter((l) => l === "push tok-exa up").length, 2);
  assert.equal(r.log.filter((l) => l === "push tok-c7 up").length, 2);
  assert.match(r.out, /^exa: up, push retried \(.+\)$/m);
  assert.doesNotMatch(r.out, /push failed|without a push/);
});

test("job: a refused first push (HTTP 503) is retried once and the run passes", async () => {
  const r = await runJob({ pushFirst: 503 });
  assert.equal(r.code, 0, r.out);
  assert.match(r.out, /^context7: up, push retried \(HTTP 503\)$/m);
});

test("job: the retry waits about 1 s and resends the same down status and message", async () => {
  const r = await runJob({ pushFirst: 503, replies: { "tools.exa.web_search_exa": "call-upstream-error.json" } });
  assert.equal(r.code, 0, r.out);
  const exa = r.pushes.filter((x) => x.token === "tok-exa");
  assert.equal(exa.length, 2);
  for (const x of exa) assert.deepEqual([x.status, x.msg], ["down", "upstream error"]);
  assert.ok(exa[1].at - exa[0].at >= 900, `retry after ${exa[1].at - exa[0].at} ms`);
  assert.match(r.out, /^exa: down, push retried \(HTTP 503\)$/m);
});

test("job: when both tries fail, the log gives the second reason", async () => {
  const r = await runJob({ pushFirst: 503, pushStatus: 404 });
  assert.equal(r.code, 1);
  assert.match(r.out, /^exa: up, push failed \(HTTP 404\)$/m);
});

test("job: a push that works first time is sent once", async () => {
  const r = await runJob();
  assert.equal(r.log.filter((l) => l.startsWith("push tok-exa")).length, 1);
  assert.doesNotMatch(r.out, /retried/);
});

test("dueProbes: every-5 probes run on every start; an hourly probe only in the first 5 minutes of the hour", () => {
  const ps = [{ app: "a" }, { app: "h", everyMinutes: 60 }, { app: "d", everyMinutes: 1440 }];
  const at = (iso) => dueProbes(ps, new Date(iso)).map((p) => p.app);
  assert.deepEqual(at("2027-01-01T00:02:30Z"), ["a", "h", "d"]);
  assert.deepEqual(at("2027-01-01T13:04:59Z"), ["a", "h"]);
  assert.deepEqual(at("2027-01-01T13:05:00Z"), ["a"]);
  assert.deepEqual(at("2027-01-01T13:57:00Z"), ["a"]);
  assert.deepEqual(at("2027-01-01T23:57:00Z"), ["a"]);
  assert.deepEqual(dueProbes([{ app: "half", everyMinutes: 30 }], new Date("2027-01-01T13:32:00Z")).map((p) => p.app), ["half"]);
  assert.deepEqual(dueProbes([{ app: "q", everyMinutes: 15 }], new Date("2027-01-01T13:07:00Z")), []);
});

test("dueProbes: blocks follow the UTC day, whatever the process time zone", () => {
  const tz = process.env.TZ;
  process.env.TZ = "America/New_York";
  try {
    assert.deepEqual(dueProbes([{ app: "d", everyMinutes: 1440 }], new Date("2027-01-01T00:02:00Z")).map((p) => p.app), ["d"]);
  } finally {
    if (tz === undefined) delete process.env.TZ;
    else process.env.TZ = tz;
  }
});

test("dueProbes: an everyMinutes that is not a multiple of 5 dividing 1440 stops the run", () => {
  for (const m of [0, 3, 7, 35, 2880, 12.5, "60", null]) assert.throws(() => dueProbes([{ app: "x", everyMinutes: m }], new Date()), /everyMinutes/);
});

test("job: a start that is not in the hour's first 5 minutes skips the hourly probe and pushes the rest", async () => {
  const r = await runJob({ now: "2027-01-01T17:07:10Z" });
  assert.equal(r.code, 0);
  assert.ok(!r.log.some((l) => l.includes("exa")));
  assert.ok(r.log.includes("push tok-c7 up"));
  assert.doesNotMatch(r.out, /exa/);
});

test("job: the Job name's scheduled minute picks the probes, not the clock", async () => {
  const hourly = await runJob({ now: null, jobName: "executor-account-health-29980382" });
  assert.ok(hourly.log.includes("push tok-exa up"));
  assert.match(hourly.out, /slot: 2027-01-01T17:02:00\.000Z from the job name/);
  const five = await runJob({ now: null, jobName: "executor-account-health-29980387" });
  assert.ok(!five.log.some((l) => l.includes("exa")));
  assert.ok(five.log.includes("push tok-c7 up"));
  const march = await runJob({ now: null, jobName: "executor-account-health-30077762" });
  assert.match(march.out, /slot: 2027-03-10T08:02:00\.000Z from the job name/);
  assert.ok(march.log.includes("push tok-exa up"));
});

test("job: NOW wins over a CronJob Job name", async () => {
  const r = await runJob({ now: "2027-03-10T08:12:00Z", jobName: "executor-account-health-30077762" });
  assert.match(r.out, /slot: 2027-03-10T08:12:00\.000Z from the NOW/);
  assert.ok(!r.log.some((l) => l.includes("exa")));
});

test("job: without NOW or a CronJob Job name, the clock picks the probes", async () => {
  for (const jobName of ["manual-run", "manual-29980382", "executor-account-health-manual", "manual-executor-account-health-29980382", "executor-account-health-29980382-retry"]) {
    const r = await runJob({ now: null, jobName });
    assert.match(r.out, /slot: \S+ from the clock/);
    const slot = new Date(/slot: (\S+)/.exec(r.out)[1]);
    assert.ok(Math.abs(slot.getTime() - Date.now()) < 60_000);
    assert.equal(r.log.some((l) => l.includes("exa")), slot.getUTCMinutes() < 5);
  }
});

test("job: every due app of eight gets a push", async () => {
  const eight = ["a1", "a2", "a3", "a4", "a5", "a6", "a7", "a8"].map((app) => ({ app, tool: "t", input: {} }));
  const r = await runJob({ list: eight });
  assert.equal(r.code, 0);
  assert.deepEqual(r.log.filter((l) => l.startsWith("push")).sort(), eight.map((p) => `push tok-${p.app} up`));
});

test("job: an unreadable NOW stops the run before the refresh", async () => {
  const r = await runJob({ now: "yesterday" });
  assert.equal(r.code, 1);
  assert.ok(!r.log.some((l) => l.startsWith("refresh")));
  assert.match(r.err, /config: NOW is not a date/);
});

async function runSeed(out, url) {
  const reqs = [];
  const P = "https://executor.h0melab.work";
  const json = (res, body) => {
    res.writeHead(200, { "content-type": "application/json" });
    res.end(JSON.stringify(body));
  };
  const server = createServer(async (req, res) => {
    let body = "";
    for await (const c of req) body += c;
    const url = new URL(req.url, "http://x");
    const f = new URLSearchParams(body);
    reqs.push(url.pathname);
    if (url.pathname === "/.well-known/oauth-authorization-server") return json(res, { registration_endpoint: `${P}/reg`, device_authorization_endpoint: `${P}/dev`, token_endpoint: `${P}/token` });
    if (url.pathname === "/reg") return json(res, { client_id: "cid" });
    if (url.pathname === "/dev" && (f.get("client_id") !== "cid" || f.get("scope") !== "mcp offline_access" || f.get("resource") !== `${P}/mcp?connection=conn1`)) return json(res, { error: "bad_device_request" });
    if (url.pathname === "/dev") return json(res, { device_code: "d", user_code: "U", verification_uri: `${P}/device`, interval: 0, expires_in: 60 });
    if (url.pathname === "/token") {
      if (f.get("grant_type") !== "urn:ietf:params:oauth:grant-type:device_code" || f.get("device_code") !== "d" || f.get("client_id") !== "cid") return json(res, { error: "invalid_grant" });
      return json(res, { access_token: "seed-at", refresh_token: "seed-refresh" });
    }
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const child = spawn(process.execPath, [new URL("./seed-monitor-grant.mjs", import.meta.url).pathname, "--url", url ?? `http://localhost:${server.address().port}`, "--connection", "conn1", "--out", out], { stdio: ["ignore", "pipe", "pipe"] });
  let text = "";
  child.stdout.on("data", (x) => (text += x));
  child.stderr.on("data", (x) => (text += x));
  const code = await new Promise((r) => child.on("close", r));
  server.close();
  return { code, text, reqs };
}

test("seed: writes the seed Secret with mode 600 and prints no token", async (t) => {
  const d = mkdtempSync(join(tmpdir(), "seed-"));
  t.after(() => rmSync(d, { recursive: true, force: true }));
  const out = join(d, "seed.yaml");
  const r = await runSeed(out);
  assert.equal(r.code, 0);
  assert.equal(statSync(out).mode & 0o777, 0o600);
  const y = readFileSync(out, "utf8");
  assert.match(y, /name: executor-monitor-seed/);
  assert.match(y, /client_id: "cid"/);
  assert.match(y, /refresh_token: "seed-refresh"/);
  assert.match(y, /seed_id: "\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}Z"/);
  assert.doesNotMatch(r.text, /seed-refresh|seed-at/);
});

test("seed: an existing --out stops before the sign-in", async (t) => {
  const d = mkdtempSync(join(tmpdir(), "seed-"));
  t.after(() => rmSync(d, { recursive: true, force: true }));
  const out = join(d, "seed.yaml");
  writeFileSync(out, "keep");
  const r = await runSeed(out);
  assert.equal(r.code, 2);
  assert.deepEqual(r.reqs, []);
  assert.equal(readFileSync(out, "utf8"), "keep");
});

test("seed: an invalid --url is a usage error", async (t) => {
  const d = mkdtempSync(join(tmpdir(), "seed-"));
  t.after(() => rmSync(d, { recursive: true, force: true }));
  const r = await runSeed(join(d, "seed.yaml"), "not a url");
  assert.equal(r.code, 2);
  assert.match(r.text, /--url is not a URL/);
});

test("job: a refresh error that is not an OAuth code stays out of the log", async () => {
  const r = await runJob({ refreshStatus: 400, refreshError: "token sk-live-abc expired" });
  assert.equal(r.code, 1);
  assert.doesNotMatch(r.out, /sk-live-abc/);
  const plain = await runJob({ refreshStatus: 400 });
  assert.match(plain.out, /refresh: HTTP 400 invalid_grant/);
});
