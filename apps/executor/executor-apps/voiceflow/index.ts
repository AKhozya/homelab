// A key, not OAuth: Voiceflow's client registration refuses Executor's callback URL
// (invalid_redirect_uri, 2026-12-27). Executor attaches the key only to HTTPS requests
// to the provider's `hosts`.
import { defineApp, defineProvider, header, object, secrets, string, t } from "apps";
import { mcpHealth, mcpRouter } from "apps/mcp";

const url = "https://mcp.voiceflow.com/mcp";

export const voiceflow = defineProvider({
  name: "Voiceflow",
  hosts: ["mcp.voiceflow.com"],
  auth: {
    apiKey: secrets({
      label: "Voiceflow key",
      fields: object({ apiKey: string({ description: "Voiceflow service key or personal key" }) }),
      request: ({ apiKey }) => [header("authorization", t`Bearer ${apiKey}`)],
    }),
  },
  health: (check) => mcpHealth(check, { url, headers: check.account.headers() }),
});

export default defineApp({ app: { accounts: { voiceflow } } }, async ({ app, cache, signal }) => {
  if (app === undefined) return {};
  const account = app.accounts.voiceflow;
  return {
    tools: await mcpRouter({ url, account, headers: account.headers(), cache, ...(signal === undefined ? {} : { signal }) }),
  };
});
