// Home Assistant's built-in MCP server as an Executor app, with a long-lived access token of the
// admin account. ha.h0melab.work is LAN-only: CoreDNS points it at Traefik, and the name must stay
// in EXECUTOR_APPS_ALLOW_PRIVATE_ORIGINS (deployment.yaml), or Executor refuses the private address.
import { defineApp, defineProvider, header, object, secrets, string, t } from "apps";
import { mcpHealth, mcpRouter } from "apps/mcp";

const url = "https://ha.h0melab.work/api/mcp";

export const homeassistant = defineProvider({
  name: "Home Assistant",
  hosts: ["ha.h0melab.work"],
  auth: {
    token: secrets({
      label: "Home Assistant long-lived access token",
      fields: object({ token: string({ description: "Long-lived access token of the admin account, named executor" }) }),
      request: ({ token }) => [header("authorization", t`Bearer ${token}`)],
    }),
  },
  health: (check) => mcpHealth(check, { url, headers: check.account.headers() }),
});

export default defineApp({ app: { accounts: { homeassistant } } }, async ({ app, cache, signal }) => {
  if (app === undefined) return {};
  const account = app.accounts.homeassistant;
  return {
    tools: await mcpRouter({ url, account, headers: account.headers(), cache, ...(signal === undefined ? {} : { signal }) }),
  };
});
