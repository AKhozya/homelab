# NetworkPolicy debugging

Read this when a pod reports `connection refused` or `connection timed out` and a NetworkPolicy may be the cause.

**REJECT vs DROP — read the error verb (kube-router; memory `gotchas.md` "kube-router renders NP-blocked egress as connection refused (RST)"):**
- `connection refused` to a peer that is **Running+Ready and listening** = kube-router actively REJECTed a policy-blocked egress with a RST. It looks identical to "nothing is listening" / app-down — but the cause is a MISSING EGRESS rule on the SOURCE pod, not the destination. Check the source NP before touching the target.
- `connection timed out` = usually a dropped packet: a host firewall (UFW, for host-network targets) or an unreachable node. kube-router normally REJECTs NP-blocked traffic, but a timeout alone does not rule out a NetworkPolicy.
- Confirm causation: correlate the error's earliest log timestamp against the NP's apply time (`kubectl get netpol <x> -o jsonpath` AGE / Flux apply). F-48: 56 × "connection refused" to a 2/2-Running redis pod, earliest ts = exactly NP-apply → the NP, not redis.

**Commands:**

```bash
kubectl get networkpolicy -n <ns>
kubectl describe networkpolicy <name> -n <ns>
kubectl get pod -n <ns> -l <selector>          # the first command prints selectors, not pod names
kubectl exec -n <ns> <source-pod> -- nc -zv <target> <port>
```

If the container has no `nc`, the last command fails with `executable file not found`. That says nothing about the network.
