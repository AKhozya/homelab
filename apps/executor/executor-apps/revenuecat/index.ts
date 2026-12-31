// A key, not OAuth: RevenueCat accepts only OAuth clients it allowlisted (invalid_client:
// "The client is not registered", 2026-12-31). Executor attaches the key only to HTTPS requests
// to the provider's `hosts`.
import { defineApp, defineProvider, header, object, secrets, string, t } from "apps";
import { mcpHealth, mcpRouter } from "apps/mcp";

const url = "https://mcp.revenuecat.ai/mcp";

export const revenuecat = defineProvider({
  name: "RevenueCat",
  hosts: ["mcp.revenuecat.ai"],
  auth: {
    apiKey: secrets({
      label: "RevenueCat API v2 secret key",
      fields: object({ apiKey: string({ description: "API v2 secret key, read-only, for the Optivide project" }) }),
      request: ({ apiKey }) => [header("authorization", t`Bearer ${apiKey}`)],
    }),
  },
  health: (check) => mcpHealth(check, { url, headers: check.account.headers() }),
});

export default defineApp({ app: { accounts: { revenuecat } } }, async ({ app, cache, signal }) => {
  if (app === undefined) return {};
  const account = app.accounts.revenuecat;
  return {
    tools: await mcpRouter({ url, account, headers: account.headers(), cache, ...(signal === undefined ? {} : { signal }) }),
  };
});
