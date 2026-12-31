// Expo's hosted MCP server as an Executor app, signed in once with an app-level account.
import { defineApp, defineProvider, oauth2 } from "apps";
import { mcpHealth, mcpRouter } from "apps/mcp";

const url = "https://mcp.expo.dev/mcp";

const headers = (account: { fields: { access_token: string } }) => ({
  Authorization: `Bearer ${account.fields.access_token}`,
});

export const service = defineProvider({
  name: "Expo",
  hosts: ["mcp.expo.dev"],
  // A secret client makes Executor register by RFC 7591: the service cannot fetch a client
  // metadata document from this LAN-only host ("invalid_client: The client is not registered").
  auth: { oauth: oauth2({ discover: url, tokenEndpointAuthMethod: "client_secret_basic" }) },
  health: (check) => mcpHealth(check, { url, headers: headers(check.account) }),
});

export default defineApp({ app: { accounts: { service } } }, async ({ app, cache, signal }) => {
  if (app === undefined) return {};
  const account = app.accounts.service;
  return {
    tools: await mcpRouter({ url, account, headers: headers(account), cache, ...(signal === undefined ? {} : { signal }) }),
  };
});
