// node --test apps/executor/scripts/
// fixtures/ holds replies from Executor 2.0.0-beta.84 on a drill instance, with IDs replaced.
// search-page-1/2.json: the text of two live beta.114 search pages (limit 2), put into the
// beta.84 reply envelope; the live check-connection run covers the beta.114 envelope.
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { spawn } from "node:child_process";
import { createServer } from "node:http";
import { collectFiles, endpoint, listAll, parseCall, parseSearch, revocationState, runChecks, verdict } from "./lib.mjs";

const fixture = (name) => readFileSync(new URL(`./fixtures/${name}`, import.meta.url), "utf8");

test("collectFiles skips node_modules and dotfiles", (t) => {
  const d = mkdtempSync(join(tmpdir(), "collect-"));
  t.after(() => rmSync(d, { recursive: true, force: true }));
  mkdirSync(join(d, "sub"));
  mkdirSync(join(d, "node_modules"));
  writeFileSync(join(d, "a.ts"), "A");
  writeFileSync(join(d, "sub", "b.json"), "{}");
  writeFileSync(join(d, "node_modules", "x.js"), "x");
  writeFileSync(join(d, ".env"), "SECRET=1");
  assert.deepEqual(collectFiles(d), [
    { path: "a.ts", content: "A" },
    { path: "sub/b.json", content: "{}" },
  ]);
});

test("endpoint sends public URLs to a local base and refuses other hosts", () => {
  const base = "http://localhost:14400";
  assert.equal(endpoint(base, "https://executor.h0melab.work/api/auth/oauth2/revoke"), "http://localhost:14400/api/auth/oauth2/revoke");
  assert.throws(() => endpoint(base, "https://elsewhere.example/api/auth/oauth2/token"), /other than/);
  assert.equal(endpoint("https://executor.h0melab.work", "https://executor.h0melab.work/x"), "https://executor.h0melab.work/x");
});

test("parseSearch reads the tool paths of a scoped connection", () => {
  assert.deepEqual(parseSearch(fixture("search-scoped.json")), { listed: ["exa.web_fetch_exa", "exa.web_search_exa"], next: null });
  assert.equal(parseSearch(fixture("search-wide.json")).listed.length, 4);
  assert.match(parseSearch("not json").error, /unreadable/);
});

test("parseSearch reads bracketed paths of an app slug with a hyphen", () => {
  assert.deepEqual(parseSearch(fixture("search-bracketed.json")), {
    listed: ["agentic-coding-school.ask_course", "agentic-coding-school.get_lesson_still"],
    next: { namespace: "agentic-coding-school", limit: 2, offset: 2 },
  });
});

test("parseSearch reads bracketed paths of a tool name with a hyphen", () => {
  assert.deepEqual(parseSearch(fixture("search-bracketed-tool.json")), {
    listed: ["context7.diff-code", "context7.find-symbol"],
    next: { namespace: "context7", limit: 2, offset: 2 },
  });
});

test("parseSearch keeps a path of an unknown shape whole, so the check reports it", () => {
  const reply = JSON.parse(fixture("search-scoped.json"));
  reply.result.structuredContent.items[0].path = 'tools.exa[web_fetch_exa]';
  assert.deepEqual(parseSearch(JSON.stringify(reply)).listed, ["tools.exa[web_fetch_exa]", "exa.web_search_exa"]);
});

test("parseSearch reads two bracketed segments and keeps paths outside tools whole", () => {
  const reply = JSON.parse(fixture("search-scoped.json"));
  const paths = ['tools["agentic-coding-school"]["ask-course"]', "exa.web_fetch_exa", "tools"];
  reply.result.structuredContent.items = paths.map((path) => ({ path }));
  assert.deepEqual(parseSearch(JSON.stringify(reply)).listed, ["agentic-coding-school.ask-course", "exa.web_fetch_exa", "tools"]);
});

test("parseSearch returns next on a first page", () => {
  assert.deepEqual(parseSearch(fixture("search-page-1.json")), {
    listed: ["exa.agent_run", "exa.agent_run_status"],
    next: { query: "", limit: 2, offset: 2 },
  });
});

test("parseSearch returns null next on the last page", () => {
  assert.deepEqual(parseSearch(fixture("search-page-2.json")), { listed: ["exa.web_fetch_exa", "exa.web_search_exa"], next: null });
});

test("parseSearch fails when a reply has neither next nor remaining", () => {
  const bare = JSON.parse(fixture("search-page-2.json"));
  delete bare.result.structuredContent.next;
  delete bare.result.structuredContent.remaining;
  assert.deepEqual(parseSearch(JSON.stringify(bare)), { error: "search reply has neither next nor remaining 0" });
});

test("parseSearch accepts a last page without next if remaining is 0", () => {
  const bare = JSON.parse(fixture("search-page-2.json"));
  delete bare.result.structuredContent.next;
  assert.deepEqual(parseSearch(JSON.stringify(bare)), { listed: ["exa.web_fetch_exa", "exa.web_search_exa"], next: null });
});

test("parseSearch fails without next if remaining is not a number", () => {
  const odd = JSON.parse(fixture("search-page-2.json"));
  delete odd.result.structuredContent.next;
  odd.result.structuredContent.remaining = null;
  assert.match(parseSearch(JSON.stringify(odd)).error, /neither next nor remaining 0/);
});

test("parseSearch fails when items remain but next is null", () => {
  const more = JSON.parse(fixture("search-page-1.json"));
  more.result.structuredContent.next = null;
  assert.deepEqual(parseSearch(JSON.stringify(more)), { error: "search reply has 2 more items but no next page" });
});

test("parseSearch refuses a reply that skips an unavailable app", () => {
  const partial = JSON.parse(fixture("search-scoped.json"));
  partial.result.structuredContent.unavailableApps = ["other"];
  assert.match(parseSearch(JSON.stringify(partial)).error, /unavailable apps/);
});

test("parseCall reads success and each error code", () => {
  assert.deepEqual(parseCall(fixture("call-ok.json")), { ok: true });
  assert.deepEqual(parseCall(fixture("call-grant-forbidden.json")), { ok: false, error: "GrantForbidden" });
  assert.deepEqual(parseCall(fixture("call-misspelled-tool.json")), { ok: false, error: "GrantForbidden" });
  assert.deepEqual(parseCall(fixture("call-unknown-app.json")), { ok: false, error: "UnknownTool" });
  assert.deepEqual(parseCall(fixture("call-input-invalid.json")), { ok: false, error: "InputInvalid" });
  assert.deepEqual(parseCall(""), { ok: false, error: "unreadable call reply" });
});

const page = (name) => ({ status: 200, text: fixture(name) });
const recorder = (replies) => {
  const sent = [];
  return { sent, send: async (input) => (sent.push(input), replies[sent.length - 1] ?? { status: 500, text: "" }) };
};

test("listAll joins pages", async () => {
  const { send } = recorder([page("search-page-1.json"), page("search-page-2.json")]);
  assert.deepEqual(await listAll(send), { listed: ["exa.agent_run", "exa.agent_run_status", "exa.web_fetch_exa", "exa.web_search_exa"] });
});

test("listAll passes next back unchanged", async () => {
  const r = recorder([page("search-page-1.json"), page("search-page-2.json")]);
  await listAll(r.send);
  assert.deepEqual(r.sent, [{ query: "" }, { query: "", limit: 2, offset: 2 }]);
});

test("listAll fails on a failed later page", async () => {
  const { send } = recorder([page("search-page-1.json"), { status: 500, text: "" }]);
  assert.match((await listAll(send)).error, /page 2: HTTP 500/);
});

test("listAll fails on an unreadable later page", async () => {
  const { send } = recorder([page("search-page-1.json"), { status: 200, text: "not json" }]);
  assert.match((await listAll(send)).error, /page 2: unreadable/);
});

const chain = (nexts) =>
  nexts.map((next) => {
    const p = JSON.parse(fixture("search-page-1.json"));
    p.result.structuredContent.next = next;
    p.result.structuredContent.remaining = next ? 2 : 0;
    return { status: 200, text: JSON.stringify(p) };
  });

const cursors = (n, limit = 2) => Array.from({ length: n }, (_, i) => ({ query: "", limit, offset: limit * (i + 1) }));

test("listAll reads fifty pages with the default limit", async () => {
  const { send } = recorder(chain([...cursors(49), null]));
  assert.equal((await listAll(send)).listed.length, 100);
});

test("listAll follows each next and keeps every page's tools", async () => {
  const pages = chain([...cursors(2), null]).map((p, i) => {
    const j = JSON.parse(p.text);
    j.result.structuredContent.items = [{ path: `tools.x.t${i}` }];
    return { status: 200, text: JSON.stringify(j) };
  });
  const r = recorder(pages);
  assert.deepEqual(await listAll(r.send), { listed: ["x.t0", "x.t1", "x.t2"] });
  assert.deepEqual(r.sent, [{ query: "" }, ...cursors(2)]);
});

test("listAll stops at the default limit of fifty pages", async () => {
  const r = recorder(chain(cursors(60)));
  assert.match((await listAll(r.send)).error, /more than 50 pages/);
  assert.equal(r.sent.length, 50);
});

test("listAll sends the server's page size back unchanged", async () => {
  const r = recorder(chain([...cursors(1, 25), null]));
  await listAll(r.send);
  assert.deepEqual(r.sent[1], { query: "", limit: 25, offset: 25 });
});

test("listAll fails on a cycle of two cursors", async () => {
  const a = { query: "", limit: 2, offset: 2 };
  const b = { query: "", limit: 2, offset: 4 };
  const { send } = recorder(chain([a, b, a, b, a, b]));
  assert.match((await listAll(send)).error, /page 3: repeated next/);
});

test("listAll fails on a repeated next", async () => {
  const { send } = recorder([page("search-page-1.json"), page("search-page-1.json")]);
  assert.match((await listAll(send)).error, /repeated next/);
});

test("listAll fails after maxPages", async () => {
  const pages = [];
  for (let i = 0; i < 4; i++) {
    const p = JSON.parse(fixture("search-page-1.json"));
    p.result.structuredContent.next = { query: "", limit: 2, offset: 2 * (i + 1) };
    pages.push({ status: 200, text: JSON.stringify(p) });
  }
  const r = recorder(pages);
  assert.match((await listAll(r.send, 3)).error, /more than 3 pages/);
  assert.equal(r.sent.length, 3);
});

const fakeIo = () => {
  const toolCalls = [];
  return {
    toolCalls,
    send: async () => page("search-scoped.json"),
    callTool: async (tool) => (toolCalls.push(tool), { ok: true }),
  };
};

test("runChecks calls only the call list", async () => {
  const io = fakeIo();
  const r = await runChecks(io, { allow: ["x.a", "x.b"], call: ["x.a"], deny: "x.d", inputs: { "x.a": {} } });
  assert.deepEqual(io.toolCalls, ["x.a", "x.d"]);
  assert.deepEqual(r.calls.map((c) => c.tool), ["x.a"]);
});

test("runChecks with call none calls only the deny tool", async () => {
  const io = fakeIo();
  await runChecks(io, { allow: ["x.a", "x.b"], call: [], deny: "x.d", inputs: {} });
  assert.deepEqual(io.toolCalls, ["x.d"]);
});

const allow = ["exa.web_search_exa", "exa.web_fetch_exa"];
const deny = "exa.agent_run";
const good = () => ({
  listed: ["exa.web_fetch_exa", "exa.web_search_exa"],
  calls: allow.map((tool) => ({ tool, ok: true })),
  refused: { ok: false, error: "GrantForbidden" },
  revocation: { revoked: true },
});

test("verdict passes on the exact allowed set", () => {
  assert.deepEqual(verdict(good(), allow, deny, allow), { pass: true, reasons: [] });
});

test("verdict fails if the tool list contains an extra tool", () => {
  const r = { ...good(), listed: [...good().listed, "exa.agent_run"] };
  const v = verdict(r, allow, deny, allow);
  assert.equal(v.pass, false);
  assert.deepEqual(v.reasons, ["unexpected tool listed: exa.agent_run"]);
});

test("verdict fails when an allowed tool is missing or its call fails", () => {
  const missing = verdict({ ...good(), listed: ["exa.web_search_exa"] }, allow, deny, allow);
  assert.deepEqual(missing.reasons, ["allowed tool not listed: exa.web_fetch_exa"]);
  const failed = verdict({ ...good(), calls: [{ tool: "exa.web_search_exa", ok: true }, { tool: "exa.web_fetch_exa", ok: false, error: "InputInvalid" }] }, allow, deny, allow);
  assert.deepEqual(failed.reasons, ["allowed tool failed: exa.web_fetch_exa (InputInvalid)"]);
  const notCalled = verdict({ ...good(), calls: [{ tool: "exa.web_search_exa", ok: true }] }, allow, deny, allow);
  assert.deepEqual(notCalled.reasons, ["allowed tool not called: exa.web_fetch_exa"]);
});

test("verdict fails when the deny call succeeds", () => {
  const v = verdict({ ...good(), refused: { ok: true } }, allow, deny, allow);
  assert.deepEqual(v.reasons, ["deny tool ran: exa.agent_run"]);
});

test("verdict fails if the deny error is not GrantForbidden", () => {
  for (const error of ["UnknownTool", "ECONNREFUSED"]) {
    const v = verdict({ ...good(), refused: { ok: false, error } }, allow, deny, allow);
    assert.equal(v.pass, false, error);
    assert.deepEqual(v.reasons, [`deny call failed with ${error}, not GrantForbidden`]);
  }
});

test("verdict passes with a partial call list", () => {
  const r = { ...good(), calls: [{ tool: "exa.web_search_exa", ok: true }] };
  assert.deepEqual(verdict(r, allow, deny, ["exa.web_search_exa"]), { pass: true, reasons: [] });
});

test("verdict fails when a call-list tool fails", () => {
  const r = { ...good(), calls: [{ tool: "exa.web_search_exa", ok: false, error: "InputInvalid" }] };
  assert.deepEqual(verdict(r, allow, deny, ["exa.web_search_exa"]).reasons, ["allowed tool failed: exa.web_search_exa (InputInvalid)"]);
});

test("verdict fails when a later call-list tool fails", () => {
  const r = { ...good(), calls: [{ tool: "exa.web_search_exa", ok: true }, { tool: "exa.web_fetch_exa", ok: false, error: "InputInvalid" }] };
  assert.deepEqual(verdict(r, [...allow, "exa.agent_run_status"], deny, allow).reasons, ["allowed tool not listed: exa.agent_run_status", "allowed tool failed: exa.web_fetch_exa (InputInvalid)"]);
});

test("verdict fails on an extra tool listed on the last page", async () => {
  const { send } = recorder([page("search-page-1.json"), page("search-page-2.json")]);
  const { listed } = await listAll(send);
  const firstPage = ["exa.agent_run", "exa.agent_run_status", "exa.web_fetch_exa"];
  const v = verdict({ ...good(), listed, calls: [] }, firstPage, deny, []);
  assert.deepEqual(v.reasons, ["unexpected tool listed: exa.web_search_exa"]);
});

test("verdict fails when an allowed tool that is not called is missing from the list", () => {
  const r = { ...good(), listed: ["exa.web_search_exa"], calls: [{ tool: "exa.web_search_exa", ok: true }] };
  assert.deepEqual(verdict(r, allow, deny, ["exa.web_search_exa"]).reasons, ["allowed tool not listed: exa.web_fetch_exa"]);
});

test("verdict fails if the grant remains active", () => {
  const v = verdict({ ...good(), revocation: { revoked: false, reason: "old access token got 200" } }, allow, deny, allow);
  assert.deepEqual(v.reasons, ["grant not revoked: old access token got 200"]);
});

const refreshAfterRevoke = { status: 400, ...JSON.parse(fixture("refresh-after-revoke.json")) };
const cases = [
  ["401, refresh issued, refresh 400 invalid_grant", { accessStatus: 401, refreshIssued: true, refresh: refreshAfterRevoke }, true],
  ["401, no refresh token", { accessStatus: 401, refreshIssued: false }, true],
  ["401, refresh issued, refresh 200", { accessStatus: 401, refreshIssued: true, refresh: { status: 200 } }, false],
  ["401, refresh issued, refresh 400 invalid_request", { accessStatus: 401, refreshIssued: true, refresh: { status: 400, error: "invalid_request" } }, false],
  ["401, refresh issued, no refresh reply", { accessStatus: 401, refreshIssued: true }, false],
  ["200, no refresh token", { accessStatus: 200, refreshIssued: false }, false],
  ["200, refresh issued, refresh 400 invalid_grant", { accessStatus: 200, refreshIssued: true, refresh: refreshAfterRevoke }, false],
];
for (const [name, input, revoked] of cases) {
  test(`revocationState: ${name}`, () => {
    assert.equal(revocationState(input).revoked, revoked);
  });
}

// The CLI must refuse bad arguments before it makes any request; the listener records each one.
async function runCli(args) {
  const requests = [];
  const server = createServer((req, res) => {
    requests.push(req.url);
    res.statusCode = 404;
    res.end();
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const url = `http://127.0.0.1:${server.address().port}`;
  const child = spawn(process.execPath, [new URL("./check-connection.mjs", import.meta.url).pathname, "--url", url, ...args], { stdio: "ignore" });
  const code = await new Promise((r) => child.on("exit", r));
  server.close();
  return { code, requests };
}
const base = ["--connection", "c1", "--allow", "x.a", "--deny", "x.d"];

test("CLI exits 2 without --call and makes no request", async () => {
  assert.deepEqual(await runCli(base), { code: 2, requests: [] });
});

test("CLI exits 2 when a --call tool is not allowed", async () => {
  assert.deepEqual(await runCli([...base, "--call", "x.c", "--input", "x.c={}"]), { code: 2, requests: [] });
});

test("CLI exits 2 when a --call tool has no --input", async () => {
  assert.deepEqual(await runCli([...base, "--call", "x.a"]), { code: 2, requests: [] });
});

test("CLI exits 2 when --call names a tool twice", async () => {
  assert.deepEqual(await runCli([...base, "--call", "x.a,x.a", "--input", "x.a={}"]), { code: 2, requests: [] });
});

test("CLI exits 2 when --call is given twice", async () => {
  assert.deepEqual(await runCli([...base, "--call", "x.a", "--call", "x.a", "--input", "x.a={}"]), { code: 2, requests: [] });
  assert.deepEqual(await runCli([...base, "--call", "x.a", "--call", "none", "--input", "x.a={}"]), { code: 2, requests: [] });
  assert.deepEqual(await runCli([...base, "--call", "x.a", "--call", "x.a", "--call", "x.a", "--input", "x.a={}"]), { code: 2, requests: [] });
});

test("CLI with --call none needs no --input and requests the metadata", async () => {
  const r = await runCli([...base, "--call", "none"]);
  assert.deepEqual(r.requests, ["/.well-known/oauth-authorization-server"]);
});

test("CLI with valid arguments requests the metadata", async () => {
  const r = await runCli([...base, "--call", "x.a", "--input", "x.a={}"]);
  assert.deepEqual(r.requests, ["/.well-known/oauth-authorization-server"]);
});

// The CLI wires runChecks to the network after OAuth, so only a whole run against a fake
// Executor shows which tools it really calls.
async function runFakeExecutor(args) {
  const calls = [];
  let revoked = false;
  const P = "https://executor.h0melab.work";
  const json = (res, status, body) => {
    res.writeHead(status, { "content-type": "application/json" });
    res.end(typeof body === "string" ? body : JSON.stringify(body));
  };
  const server = createServer(async (req, res) => {
    let body = "";
    for await (const c of req) body += c;
    const url = new URL(req.url, "http://x");
    if (url.pathname === "/.well-known/oauth-authorization-server") {
      return json(res, 200, { registration_endpoint: `${P}/reg`, device_authorization_endpoint: `${P}/dev`, token_endpoint: `${P}/token`, revocation_endpoint: `${P}/revoke` });
    }
    if (url.pathname === "/reg") return json(res, 200, { client_id: "c" });
    if (url.pathname === "/dev") return json(res, 200, { device_code: "d", user_code: "U", verification_uri: `${P}/device`, interval: 0, expires_in: 60 });
    if (url.pathname === "/token") {
      const f = new URLSearchParams(body);
      if (f.get("grant_type") === "refresh_token") return revoked ? json(res, 400, fixture("refresh-after-revoke.json")) : json(res, 200, { access_token: "a", refresh_token: "r" });
      return json(res, 200, { access_token: "a", refresh_token: "r" });
    }
    if (url.pathname === "/revoke") {
      revoked = true;
      return json(res, 200, {});
    }
    if (url.pathname === "/mcp") {
      if (revoked) return json(res, 401, {});
      const { params } = JSON.parse(body);
      if (params.name === "search") return json(res, 200, fixture(params.arguments.offset ? "search-page-2.json" : "search-page-1.json"));
      for (const c of params.arguments.calls) calls.push({ path: c.path, input: c.input });
      const listed = ["tools.exa.agent_run", "tools.exa.agent_run_status", "tools.exa.web_fetch_exa", "tools.exa.web_search_exa"];
      return json(res, 200, fixture(listed.includes(params.arguments.calls[0].path) ? "call-ok.json" : "call-grant-forbidden.json"));
    }
    json(res, 404, {});
  });
  await new Promise((r) => server.listen(0, "127.0.0.1", r));
  const child = spawn(process.execPath, [new URL("./check-connection.mjs", import.meta.url).pathname, "--url", `http://127.0.0.1:${server.address().port}`, "--connection", "c1", ...args], { stdio: ["ignore", "pipe", "ignore"] });
  let out = "";
  child.stdout.on("data", (d) => (out += d));
  // close, not exit: exit can come before stdout has drained.
  const code = await new Promise((r) => child.on("close", r));
  server.close();
  return { code, out, calls };
}
const allFour = "exa.agent_run,exa.agent_run_status,exa.web_fetch_exa,exa.web_search_exa";
const fakeArgs = ["--allow", allFour, "--deny", "exa.other", "--input", 'exa.other={"q":"deny"}'];
const searchIn = ["--input", 'exa.web_search_exa={"query":"q","objective":"o"}'];
const fetchIn = ["--input", 'exa.web_fetch_exa={"urls":["https://example.com"]}'];

test("CLI runs only the --call tools, with their inputs, then the deny probe, and passes", async () => {
  const r = await runFakeExecutor([...fakeArgs, "--call", "exa.web_search_exa", ...searchIn, ...fetchIn]);
  assert.deepEqual(r.calls, [
    { path: "tools.exa.web_search_exa", input: { query: "q", objective: "o" } },
    { path: "tools.exa.other", input: { q: "deny" } },
  ]);
  assert.match(r.out, /^PASS$/m);
  assert.equal(r.code, 0);
});

test("CLI runs every --call tool in order, each with its own input", async () => {
  const statusIn = ["--input", 'exa.agent_run_status={"runId":"r1"}'];
  const r = await runFakeExecutor([...fakeArgs, "--call", "exa.web_search_exa,exa.web_fetch_exa,exa.agent_run_status", ...searchIn, ...fetchIn, ...statusIn]);
  assert.deepEqual(r.calls, [
    { path: "tools.exa.web_search_exa", input: { query: "q", objective: "o" } },
    { path: "tools.exa.web_fetch_exa", input: { urls: ["https://example.com"] } },
    { path: "tools.exa.agent_run_status", input: { runId: "r1" } },
    { path: "tools.exa.other", input: { q: "deny" } },
  ]);
  assert.equal(r.code, 0);
});

test("CLI sends the deny probe an empty input if it has none", async () => {
  const r = await runFakeExecutor(["--allow", allFour, "--deny", "exa.other", "--call", "exa.web_search_exa", ...searchIn]);
  assert.deepEqual(r.calls.at(-1), { path: "tools.exa.other", input: {} });
  const none = await runFakeExecutor(["--allow", allFour, "--deny", "exa.other", "--call", "none"]);
  assert.deepEqual(none.calls, [{ path: "tools.exa.other", input: {} }]);
});

test("CLI with --call none runs only the deny probe and passes", async () => {
  const r = await runFakeExecutor([...fakeArgs, "--call", "none"]);
  assert.deepEqual(r.calls, [{ path: "tools.exa.other", input: { q: "deny" } }]);
  assert.equal(r.code, 0);
});

test("CLI checks every --call tool before any request", async () => {
  assert.deepEqual(await runCli([...base, "--call", "x.a,x.c", "--input", "x.a={}", "--input", "x.c={}"]), { code: 2, requests: [] });
  const both = ["--connection", "c1", "--allow", "x.a,x.b", "--deny", "x.d"];
  assert.deepEqual(await runCli([...both, "--call", "x.a,x.b", "--input", "x.a={}"]), { code: 2, requests: [] });
  assert.deepEqual(await runCli([...base, "--call", ","]), { code: 2, requests: [] });
});
