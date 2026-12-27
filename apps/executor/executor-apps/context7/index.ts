// Context7's hosted MCP server as an Executor app. Executor attaches the key only to HTTPS
// requests to the provider's `hosts`.
import { defineApp, defineProvider, header, object, secrets, string } from "apps";
import { mcpHealth, mcpRouter } from "apps/mcp";

const url = "https://mcp.context7.com/mcp";

export const context7 = defineProvider({
  name: "Context7",
  hosts: ["mcp.context7.com"],
  auth: {
    apiKey: secrets({
      label: "Context7 API key",
      fields: object({ apiKey: string({ description: "Context7 API key" }) }),
      request: ({ apiKey }) => [header("CONTEXT7_API_KEY", apiKey)],
    }),
  },
  health: (check) => mcpHealth(check, { url, headers: check.account.headers() }),
});

export default defineApp({ app: { accounts: { context7 } } }, async ({ app, cache, signal }) => {
  if (app === undefined) return {};
  const account = app.accounts.context7;
  return {
    tools: await mcpRouter({ url, account, headers: account.headers(), cache, ...(signal === undefined ? {} : { signal }) }),
  };
});
