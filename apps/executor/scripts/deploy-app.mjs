#!/usr/bin/env node
// Deploys an app directory to Executor and prints the app ID.
// Usage: EXECUTOR_TOKEN=<owner PAT> node deploy-app.mjs --url <base> --org <orgId> [--app <appId> | --name <name>] <appDir>
// Without --app it creates an app, named after the directory unless --name says otherwise; an
// existing name fails with AppNameTaken. With --app it deploys a new version of that app.
import { basename, resolve } from "node:path";
import { parseArgs } from "node:util";
import { collectFiles } from "./lib.mjs";

const usage = "usage: EXECUTOR_TOKEN=<token> node deploy-app.mjs --url <base> --org <orgId> [--app <appId> | --name <name>] <appDir>";
let args;
try {
  args = parseArgs({ options: { url: { type: "string" }, org: { type: "string" }, app: { type: "string" }, name: { type: "string" } }, allowPositionals: true });
} catch (e) {
  console.error(`${e.message}\n${usage}`);
  process.exit(2);
}
const { values, positionals } = args;
const token = process.env.EXECUTOR_TOKEN;
if (!values.url || !values.org || positionals.length !== 1 || !token || (values.app && values.name)) {
  console.error(usage);
  process.exit(2);
}
const dir = resolve(positionals[0]);
const files = collectFiles(dir);
if (!files.some((f) => f.path === "package.json")) {
  console.error(`${dir} has no package.json`);
  process.exit(2);
}
const name = values.app ?? values.name ?? basename(dir);
const apps = `${values.url.replace(/\/$/, "")}/api/organizations/${encodeURIComponent(values.org)}/apps`;
const url = values.app ? `${apps}/${encodeURIComponent(values.app)}/deploy` : `${apps}/deploy`;
let r;
try {
  r = await fetch(url, {
    method: "POST",
    headers: { authorization: `Bearer ${token}`, "content-type": "application/json", accept: "application/json" },
    body: JSON.stringify(values.app ? { files } : { name, files }),
  });
} catch (e) {
  console.error(`deploy request failed: ${e.cause?.code ?? e.message}`);
  process.exit(1);
}
const text = await r.text();
if (!r.ok) {
  console.error(`deploy ${name}: HTTP ${r.status} ${text.slice(0, 500)}`);
  process.exit(1);
}
let id;
try {
  // A new app's reply carries its ID at the top; a new version's reply carries it under `app`.
  const j = JSON.parse(text);
  id = j.id ?? j.app?.id;
} catch {}
if (!id) {
  console.error(`deploy ${name}: HTTP ${r.status}, but the reply has no app ID`);
  process.exit(1);
}
console.log(id);
