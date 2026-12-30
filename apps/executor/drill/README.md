# Executor drill instance

A disposable Executor on Rancher Desktop, for checks that must not touch the homelab instance: the tooling checks in `../scripts/` and the rebuild drill. No Flux root and no CI root lists this directory.

The render keeps the production Deployment and NetworkPolicy, with two changes:

| Change | Why |
| --- | --- |
| the owner guard runs with `ALLOW_NO_OWNER=true` | an empty volume has no `.owner-set` marker |
| the NetworkPolicy has no ingress rule | the first caller can claim an unowned instance, so only `kubectl port-forward` reaches it |

The SOPS Secret, the Ingress and the Certificate stay out. Keys come from `drill.env`, which Git ignores.

**If Rancher Desktop's Kubernetes is off,** run the image as a plain container on Rancher's Docker instead (`docker --context rancher-desktop`), as the phase 2 spikes did on 2026-12-26 and 27. Not run as a command from this file.

1. Make the keys: step 2 of "Bring it up". Skip its other steps.
2. Start the container:

   | Setting | Value |
   | --- | --- |
   | image | the `executor` container's image in `deployment.yaml` |
   | environment | the two keys from `drill.env`, and the `env` values of the `executor` container in `deployment.yaml` |
   | port | `127.0.0.1:14400` to the container's `4400` |
   | volumes | two named volumes, at `/app/data` and `/app/motel-data` |

3. Follow the rest of this file against `localhost:14400` with no port-forward. Skip "Check that the pod takes no outside traffic" and "Turn the guard on": a plain container has no NetworkPolicy and no owner guard, so the drill does not test them.
4. Tear down: remove the container and both volumes, then delete `drill.env` and `owner.pw` as "Tear down" says.

**Every command names `--context rancher-desktop`.** The kubeconfig's `default` context is the homelab cluster. Do not run `kubectl config use-context`: other sessions share the kubeconfig. Run the commands from the repo root.

## Bring it up

1. Check that the cluster's PriorityClasses exist. The Deployment uses `homelab-standard`:

   ```sh
   kubectl --context rancher-desktop get priorityclass homelab-standard
   ```

   If it is missing, apply the repo's PriorityClasses:

   ```sh
   kubectl --context rancher-desktop apply -f infrastructure/controllers/priority-classes/priority-classes.yaml
   ```

2. Make throwaway keys:

   ```sh
   umask 077
   printf 'EXECUTOR_ENCRYPTION_KEY=%s\nBETTER_AUTH_SECRET=%s\n' "$(openssl rand -hex 32)" "$(openssl rand -hex 32)" > apps/executor/drill/drill.env
   ```

3. Apply. `kubectl apply -k` cannot load files above the kustomization root, so build with `kustomize`:

   ```sh
   kustomize build --load-restrictor LoadRestrictionsNone apps/executor/drill | kubectl --context rancher-desktop apply -f -
   ```

4. Wait for the `executor` container. The pod stays not Ready until setup, because the `owner-ready` sidecar fails while setup is open:

   ```sh
   kubectl --context rancher-desktop -n executor wait pod -l app=executor --timeout=300s \
     --for=jsonpath='{.status.containerStatuses[?(@.name=="executor")].ready}'=true
   ```

## Set up the owner

Run a port-forward in its own terminal and keep it open:

```sh
kubectl --context rancher-desktop -n executor port-forward deploy/executor 14400:4400
```

`BETTER_AUTH_URL` is `https://executor.h0melab.work`. The login API refuses a request whose `Origin` header names another site. A browser on `localhost` sends `localhost` as its origin, so set up the owner with `curl`:

```sh
curl -fsS localhost:14400/api/auth/self-host/config
```

Expected: `{"setup":true,"sso":false}`. If `setup` is `false`, someone owns the instance already: stop and tear it down.

```sh
umask 077
openssl rand -hex 16 > apps/executor/drill/owner.pw
curl -fsS -o /dev/null -w '%{http_code}\n' localhost:14400/api/auth/self-host/setup \
  -H 'content-type: application/json' -H 'origin: https://executor.h0melab.work' \
  -d "{\"organizationName\":\"drill\",\"name\":\"owner\",\"email\":\"owner@example.test\",\"password\":\"$(cat apps/executor/drill/owner.pw)\"}"
```

Expected: `200`. Then `self-host/config` returns `"setup":false`, and the pod turns Ready within about 20 s.

The metadata at `/.well-known/oauth-authorization-server` also names `https://executor.h0melab.work`. A script that follows its endpoints must send them to `localhost:14400` instead.

## Check that the pod takes no outside traffic

Run this check after owner setup. The control's allow rule opens the pod to the `default` namespace. Before setup, any caller there could claim the instance. Call the pod IP from another namespace, then repeat with the allow rule as the control.

```sh
POD_IP=$(kubectl --context rancher-desktop -n executor get pod -l app=executor -o jsonpath='{.items[0].status.podIP}')
kubectl --context rancher-desktop -n default run np-probe --rm -i --restart=Never --image=busybox:1.38.0 \
  -- wget -qO- -T 5 "http://$POD_IP:4400/health"
```

Expected: the request fails (refused or timed out). For the control, allow the `default` namespace and call again:

```sh
kubectl --context rancher-desktop apply -f - <<'YAML'
apiVersion: networking.k8s.io/v1
kind: NetworkPolicy
metadata:
  name: drill-allow-default
  namespace: executor
spec:
  podSelector:
    matchLabels:
      app: executor
  policyTypes: [Ingress]
  ingress:
    - from:
        - namespaceSelector:
            matchLabels:
              kubernetes.io/metadata.name: default
      ports:
        - protocol: TCP
          port: 4400
YAML
kubectl --context rancher-desktop -n default run np-probe --rm -i --restart=Never --image=busybox:1.38.0 \
  -- wget -qO- -T 5 "http://$POD_IP:4400/health"; \
  kubectl --context rancher-desktop -n executor delete networkpolicy drill-allow-default
```

The `;` removes the allow rule even if the probe fails. Expected: the control returns the health reply. Read the two results together:

| First request | Control | Means |
| --- | --- | --- |
| fails | succeeds | the NetworkPolicy blocks outside traffic: pass |
| succeeds | succeeds | isolation failed. List the policies that select the pod (`kubectl --context rancher-desktop -n executor get networkpolicy`) before you suspect that the cluster ignores NetworkPolicies |
| fails | fails | the probe cannot reach the pod at all, for example a wrong IP: the check proved nothing |

## Turn the guard on

Write the owner marker, then re-apply with `ALLOW_NO_OWNER=false`:

```sh
kubectl --context rancher-desktop -n executor exec deploy/executor -c executor -- /bin/sh -c ': > /app/data/.owner-set'
kustomize build --load-restrictor LoadRestrictionsNone apps/executor/drill \
  | yq '(select(.kind == "Deployment") | .spec.template.spec.initContainers[0].env[0].value) = "false"' \
  | kubectl --context rancher-desktop apply -f -
```

Expected: a new pod starts and turns Ready, and `owner-guard` logs nothing. The Deployment uses `strategy: Recreate`, so the old pod goes away. The old port-forward process can keep the port and answer with an empty reply. Stop it and start it again.

## Recreate the state by API

Rebuild steps 8 and 9 in [`../README.md`](../README.md) use the dashboard, which refuses a browser on `localhost` (the origin check above). The drill makes the same objects with these calls. Send each one to `localhost:14400` with the header `Origin: https://executor.h0melab.work`. The drill on 2026-12-13 ran them on beta.84; each returned 200.

| Step | Call | Caller | Body | Reply |
| --- | --- | --- | --- | --- |
| sign in | `POST /api/auth/sign-in/email` | none | `{"email":"<email>","password":"<password>"}` | a session cookie: keep it |
| organization ID | `GET /api/auth/organization/list` | the owner's cookie | none | `[0].id` |
| token | `POST /api/auth/api-key/create` | the owner's cookie | `{"name":"drill deploy","metadata":{"organization":"<org ID>"}}` | `key` and `id`. The key is `EXECUTOR_TOKEN` for `deploy-app.mjs` and the token calls below |
| invite the bot | `POST /api/auth/organization/invite-member` | the owner's cookie | `{"email":"bot@example.test","role":"member","organizationId":"<org ID>"}` | `id` of the invitation |
| make the bot's account | `POST /api/auth/self-host/register` | none | `{"name":"DrillBot","email":"bot@example.test","password":"<random>","invitation":"<invitation ID>"}` | the account joins as Member: the API form of **Join with this invitation** |
| member IDs | `GET /api/organizations/<org ID>/groups` | the token | none | `members[]`, each with `id` and `name` |
| a group | `POST /api/organizations/<org ID>/groups` | the token | `{"name":"bots","description":"<text>","memberIds":["<member ID>"]}` | `id` of the group |

Then, in this order:

1. Deploy the Exa, Voiceflow and Context7 apps, enter their keys and set their audiences with the token: steps 2–5 of "Deploy an app from Git" in [`../README.md`](../README.md), with `--url http://localhost:14400`. For Voiceflow, the owner creates a temporary personal key in Voiceflow for the drill and deletes it at tear-down. Never use or delete `executor-homelab`, which production uses. The step 4 key calls have run only for Exa. For Voiceflow, put `voiceflow` in place of `exa` in the first path (the app's account is named `voiceflow` in `index.ts`); the field is also `apiKey`. For Context7, put `context7` in place of `exa`; the owner enters the Context7 key from 1Password. The quarterly drill has yet to test Context7.

   Deploy agentic-coding-school and superlogical too, set their audiences, and read their tool lists. Sign their accounts in only if the owner joins the drill: each sign-in leaves an upstream grant that neither service lets the owner revoke (phase 2 spike S7, 2026-12-27). Their accounts sign in through OAuth in the dashboard, which refuses a browser on `localhost` while `BETTER_AUTH_URL` names production (the origin check above). If the owner joins:

   1. Set `BETTER_AUTH_URL` to `http://localhost:14400` on the drill's Deployment, or recreate the Docker container with that value, the same keys and the same volumes. Keep the volume. On Kubernetes, wait until the new pod is Ready, then stop the port-forward and start it again (see "Turn the guard on").
   2. The owner signs in to the dashboard at `http://localhost:14400` and signs in each app's `service` account. Send `Origin: http://localhost:14400` on any API call while this value is set.
   3. Set `BETTER_AUTH_URL` back to `https://executor.h0melab.work` in the same way. On Kubernetes, wait until the new pod is Ready, then restart the port-forward. Go back to the production `Origin` header. `check-connection.mjs` in step 3 needs it: with a local `--url` it refuses metadata that names any host but production.

   Evidence: on 2026-12-27 a throwaway's sign-ins to agentic-coding-school and superlogical at `http://localhost:14400` accepted the `localhost` redirect, and the owner and bot sign-ins kept working on the same volume after the switch to that value. That spike ran a Docker container (top of this file) and never switched back, so step 3 above and the upstream accounts after it have not run.
2. Create the connections with the call in rebuild step 9, each with the cookie of the connection's account. Give each connection only its `exa`, `voiceflow` and `context7` entries, plus its agentic-coding-school and superlogical entries if the owner signed those accounts in.
3. Run `check-connection.mjs` on the bot's connection: the command in "Grant a bot", step 3, with these changes. Not run in this form yet.
   - `--url http://localhost:14400`, so the device sign-in goes to the drill, not production.
   - `--connection` is the UUID of the drill bot's connection.
   - If the owner did not sign their accounts in, take `superlogical` and `agentic-coding-school` out of the `for` loop, and remove their `--call` names and `--input` lines.

   To approve the device code it prints, send `POST /api/auth/device/decide` with the bot's cookie and the body `{"user_code":"<code>","accept":true}`.
4. Re-read the tools on Percy's lists for agentic-coding-school, superlogical and Context7 in the production dashboard (Apps → the app → Tools): each tool's description and input fields (phase 2 design, "What a named list does not catch"). If a Context7 tool on Percy's list can now create, change, delete or send anything, tell the owner. After the drill, take it off `percy` in the production dashboard, and in one PR take it out of `executor-apps/context7/percy-tools.txt`. In the same PR, remove it from the bot check in [`../README.md`](../README.md) ("Grant a bot", step 3: its `--call` name and its `--input` line) and from Percy's tool list there; the check refuses a `--call` tool that `--allow` lacks. For the other two apps, tell the owner what changed.
5. Delete the token: `POST /api/auth/api-key/delete` with the owner's cookie and the body `{"keyId":"<token ID>"}`. Afterwards the token gets 401.

Executor's source (export of 2026-12-11) limits `self-host/setup` and `self-host/register` to 3 requests in 10 s. The drill did not reach the limit.

## Tear down

Deleting the namespace deletes the volume: the `local-path` reclaim policy is `Delete`.

```sh
kubectl --context rancher-desktop delete namespace executor
rm -f apps/executor/drill/drill.env apps/executor/drill/owner.pw
```

Leave the PriorityClasses in place. The next drill uses them.
