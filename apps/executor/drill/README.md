# Executor drill instance

A disposable Executor on Rancher Desktop, for checks that must not touch the homelab instance: the tooling checks in `../scripts/` and the rebuild drill. No Flux root and no CI root lists this directory.

The render keeps the production Deployment and NetworkPolicy, with two changes:

| Change | Why |
| --- | --- |
| the owner guard runs with `ALLOW_NO_OWNER=true` | an empty volume has no `.owner-set` marker |
| the NetworkPolicy has no ingress rule | the first caller can claim an unowned instance, so only `kubectl port-forward` reaches it |

The SOPS Secret, the Ingress and the Certificate stay out. Keys come from `drill.env`, which Git ignores.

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

Expected: a new pod starts and turns Ready, and `owner-guard` logs nothing. The Deployment uses `strategy: Recreate`, so the port-forward stops. Start it again.

## Tear down

Deleting the namespace deletes the volume: the `local-path` reclaim policy is `Delete`.

```sh
kubectl --context rancher-desktop delete namespace executor
rm -f apps/executor/drill/drill.env apps/executor/drill/owner.pw
```

Leave the PriorityClasses in place. The next drill uses them.
