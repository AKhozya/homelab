// Agentic Coding School's hosted MCP server as an Executor app, signed in once with an app-level account.
import { defineApp, defineProvider, oauth2 } from "apps";
import { mcpHealth, mcpRouter } from "apps/mcp";

const url = "https://www.agenticcoding.school/api/mcp";

const headers = (account: { fields: { access_token: string } }) => ({
  Authorization: `Bearer ${account.fields.access_token}`,
});

export const service = defineProvider({
  name: "Agentic Coding School",
  hosts: ["www.agenticcoding.school"],
  auth: { oauth: oauth2({ discover: url }) },
  health: (check) => mcpHealth(check, { url, headers: headers(check.account) }),
});

export default defineApp({ app: { accounts: { service } } }, async ({ app, cache, signal }) => {
  if (app === undefined) return {};
  const account = app.accounts.service;
  return {
    tools: await mcpRouter({ url, account, headers: headers(account), cache, ...(signal === undefined ? {} : { signal }) }),
  };
});
