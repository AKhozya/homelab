// node --test apps/executor/scripts/
// fixtures/ holds replies from Executor 2.0.0-beta.84 on a drill instance, with IDs replaced.
import { test } from "node:test";
import assert from "node:assert/strict";
import { mkdtempSync, mkdirSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { collectFiles, endpoint, parseCall, parseSearch, revocationState, verdict } from "./lib.mjs";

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
  assert.deepEqual(parseSearch(fixture("search-scoped.json")), { listed: ["exa.web_fetch_exa", "exa.web_search_exa"] });
  assert.equal(parseSearch(fixture("search-wide.json")).listed.length, 4);
  assert.match(parseSearch("not json").error, /unreadable/);
});

test("parseSearch refuses a reply with more pages", () => {
  const more = JSON.parse(fixture("search-scoped.json"));
  more.result.structuredContent.remaining = 3;
  assert.deepEqual(parseSearch(JSON.stringify(more)), { error: "search reply has 3 more items" });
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

const allow = ["exa.web_search_exa", "exa.web_fetch_exa"];
const deny = "exa.agent_run";
const good = () => ({
  listed: ["exa.web_fetch_exa", "exa.web_search_exa"],
  calls: allow.map((tool) => ({ tool, ok: true })),
  refused: { ok: false, error: "GrantForbidden" },
  revocation: { revoked: true },
});

test("verdict passes on the exact allowed set", () => {
  assert.deepEqual(verdict(good(), allow, deny), { pass: true, reasons: [] });
});

test("verdict fails if the tool list contains an extra tool", () => {
  const r = { ...good(), listed: [...good().listed, "exa.agent_run"] };
  const v = verdict(r, allow, deny);
  assert.equal(v.pass, false);
  assert.deepEqual(v.reasons, ["unexpected tool listed: exa.agent_run"]);
});

test("verdict fails when an allowed tool is missing or its call fails", () => {
  const missing = verdict({ ...good(), listed: ["exa.web_search_exa"] }, allow, deny);
  assert.deepEqual(missing.reasons, ["allowed tool not listed: exa.web_fetch_exa"]);
  const failed = verdict({ ...good(), calls: [{ tool: "exa.web_search_exa", ok: true }, { tool: "exa.web_fetch_exa", ok: false, error: "InputInvalid" }] }, allow, deny);
  assert.deepEqual(failed.reasons, ["allowed tool failed: exa.web_fetch_exa (InputInvalid)"]);
  const notCalled = verdict({ ...good(), calls: [{ tool: "exa.web_search_exa", ok: true }] }, allow, deny);
  assert.deepEqual(notCalled.reasons, ["allowed tool not called: exa.web_fetch_exa"]);
});

test("verdict fails when the deny call succeeds", () => {
  const v = verdict({ ...good(), refused: { ok: true } }, allow, deny);
  assert.deepEqual(v.reasons, ["deny tool ran: exa.agent_run"]);
});

test("verdict fails if the deny error is not GrantForbidden", () => {
  for (const error of ["UnknownTool", "ECONNREFUSED"]) {
    const v = verdict({ ...good(), refused: { ok: false, error } }, allow, deny);
    assert.equal(v.pass, false, error);
    assert.deepEqual(v.reasons, [`deny call failed with ${error}, not GrantForbidden`]);
  }
});

test("verdict fails if the grant remains active", () => {
  const v = verdict({ ...good(), revocation: { revoked: false, reason: "old access token got 200" } }, allow, deny);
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
