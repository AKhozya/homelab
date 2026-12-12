// Exa's hosted MCP server as an Executor app. Executor attaches the key only to HTTPS
// requests to the provider's `hosts`: a new Exa host must be added there.
import { defineApp, defineProvider, header, object, secrets, string } from "apps";
import { mcpHealth, mcpRouter } from "apps/mcp";

const url = "https://mcp.exa.ai/mcp";

export const exa = defineProvider({
  name: "Exa",
  hosts: ["mcp.exa.ai"],
  auth: {
    apiKey: secrets({
      label: "Exa API key",
      fields: object({ apiKey: string({ description: "Exa API key" }) }),
      request: ({ apiKey }) => [header("x-api-key", apiKey)],
    }),
  },
  health: (check) => mcpHealth(check, { url, headers: check.account.headers() }),
});

export default defineApp({ app: { accounts: { exa } } }, async ({ app, cache, signal }) => {
  if (app === undefined) return {};
  const account = app.accounts.exa;
  return {
    tools: await mcpRouter({ url, account, headers: account.headers(), cache, ...(signal === undefined ? {} : { signal }) }),
  };
});
