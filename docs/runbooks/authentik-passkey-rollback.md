# Authentik Passkey-First — Rollback Runbook

**Owner**: akhozya
**Created**: 2026-04-19
**Passkey rollout completed**: 2026-04-20

## When to use

- Login broken for akadmin
- Conditional UI doesn't surface the credential + passwordless button missing
- Blueprint apply errors blocking other Authentik changes

## API endpoint cheatsheet

The server image has no curl. This function runs the request with Python inside the server pod. The API token stays in the pod, which already has it in its environment. The function needs the pod to be running.

```bash
# Usage: ak_api METHOD PATH [JSON]. It prints the reply. On an HTTP error it prints the status and the body, and fails.
ak_api() {
  kubectl exec -n authentik deploy/authentik-server -- python -c '
import os, sys, urllib.error, urllib.request
method, path, body = sys.argv[1:4]
req = urllib.request.Request(
    "http://localhost:9000/api/v3" + path,
    data=body.encode() or None,
    method=method,
    headers={
        "Authorization": "Bearer " + os.environ["AUTHENTIK_BOOTSTRAP_TOKEN"],
        "Content-Type": "application/json",
    },
)
try:
    print(urllib.request.urlopen(req, timeout=30).read().decode())
except urllib.error.HTTPError as e:
    sys.exit(f"HTTP {e.code}: {e.read().decode()}")
' "$1" "$2" "${3:-}"
}
```

Not run, because they need the token:

```bash
# Blueprint instances (note path: /api/v3/managed/blueprints/, paginated default page_size=20)
ak_api GET "/managed/blueprints/?page_size=100"

# WebAuthn devices (cluster-wide)
ak_api GET "/authenticators/admin/webauthn/"

# Identification stage
ak_api GET "/stages/identification/?name=default-authentication-identification"

# MFA validate
ak_api GET "/stages/authenticator/validate/?name=default-authentication-mfa-validation"
```

## Check that the password step is off

```bash
kubectl exec -n authentik deploy/authentik-worker -- ak shell -c "
from authentik.flows.models import FlowStageBinding
from authentik.policies.expression.models import ExpressionPolicy
from authentik.policies.models import PolicyBinding
steps = FlowStageBinding.objects.filter(
    target__slug='default-authentication-flow',
    stage__name='default-authentication-password')
never = ExpressionPolicy.objects.filter(name='homelab-never-ask-password', expression='return False')
on = [b for b in steps if b.policy_engine_mode != 'all' or not PolicyBinding.objects.filter(
    target=b, enabled=True, negate=False, policy__in=never).exists()]
print('password step:', 'ON' if on else 'off')
"
```

Expected: `password step: off`. Any other output, or none, means that the check failed or the step is on.

## One-time link for another user

A new user, or one who lost every passkey and TOTP device, cannot sign in. Give that user a one-time link, then ask them to enrol a passkey in the user settings. Replace `USERNAME`:

```bash
kubectl exec -n authentik deploy/authentik-worker -- ak create_recovery_key 60 USERNAME
```

The link signs in as `USERNAME` and is valid for 60 minutes. Read the name again before you run the command: never send anyone a link for `akadmin`. The command prints a path; the link is `https://authentik.h0melab.work<path>`.

If a link reaches the wrong person, open the user under **Directory → Users**, delete the link's token, the user's sessions, and each passkey or TOTP device that the user does not know.

## Quick rollback (single phase)

```bash
# --first-parent lists the PR merge commits; without it, git log shows the commits inside them.
git log --first-parent --oneline -5 -- apps/authentik/
# In a worktree from a freshly fetched origin/main, revert the offending merge commit.
# If the offending commit has one parent, drop -m 1.
git revert -m 1 --no-edit <merge-SHA>
agents/skills/_shared/merge-worktree.sh "$(git branch --show-current)"
# If it exits 0 or 3, go on; otherwise stop and read its message.
flux reconcile source git flux-system --timeout=90s
flux reconcile kustomization apps --timeout=120s
```

**Important**: `state: present` updates only the fields it names. If you remove a key from a blueprint, the database field keeps its value. To clear a field a blueprint set, do one of these:

1. Use `state: absent` on the entry to fully delete the entity (only safe for entities the blueprint created — e.g. `homelab-*` flows/stages/bindings).
2. Patch the entity manually via API (see "Manual field reset" below).

## Manual field reset (e.g. unset `webauthn_stage` after Phase 2 revert)

Define `ak_api` from the [cheatsheet](#api-endpoint-cheatsheet) first. Not run:

```bash
ID_PK=$(ak_api GET "/stages/identification/?name=default-authentication-identification" | jq -r '.results[0].pk')

ak_api PATCH "/stages/identification/${ID_PK:?}/" \
  '{"webauthn_stage": null, "passwordless_flow": null, "user_fields": ["email", "username"], "sources": []}'
```

Every PATCH must include `user_fields` and `sources`: the serializer requires at least one of them to be non-empty, even on a partial update.

## Full rollback (phases 0-3)

This section reverts phases 0-3. It also removes blueprint `40-remove-password-binding.yaml` (added 2026-06-05, `5a79e178`) and restores the password step, first. It keeps `50-homepage-forward-auth.yaml` (added 2026-07-25, `21071530`).

Restore the **password** step first. The password stage is bound in `default-authentication-flow`, but blueprint 40 adds a policy to the binding that always skips it. Reverting phase 3 sets the MFA stage back to `not_configured_action: skip`. With `skip` and no password step, a user without an MFA device signs in with a username alone, on an internet-facing hostname. So before any revert below:

1. In a worktree, delete `apps/authentik/blueprints/40-remove-password-binding.yaml` and its line in `apps/authentik/kustomization.yaml`, so that blueprint 40 does not switch the step off again. Do not use `git revert`: blueprint 50 later added a neighbouring line, so reverting `5a79e178` can cause a conflict.
2. Commit, and merge with `agents/skills/_shared/merge-worktree.sh "$(git branch --show-current)"`. If it exits 0 or 3, go on; otherwise stop and read its message.
3. Run `flux reconcile kustomization apps --with-source`.
4. Switch the step on with step 2 of [Lockout recovery](#lockout-recovery-worst-case--cannot-log-in-at-all). Removing the file does not do that.
5. Check that a sign-in asks for the password before you revert the phases.

The phase commits edited `apps/base/authentik/`, before `b92a8032` moved it to `apps/authentik/`:

| Phase | Commit | Adds |
|---|---|---|
| 0, plumbing | `7d3d55d0` | the blueprint ConfigMap and its mount |
| 1 | `084c5641` | `10-voluntary-enrollment.yaml` |
| 2 | `55385305`, fixed by `6e4646c4` | `20-passkey-first.yaml` |
| 3 | `bada5b6a`, then `a2bf7649` added TOTP to `device_classes` | `30-enforce.yaml` |

Remove the phase blueprints by hand; do not `git revert` the phase commits. Later commits changed `30-enforce.yaml` and the kustomization, so a revert of `bada5b6a` stops on a conflict (tested 2026-10-04). Keep phase 0 (`7d3d55d0`): blueprint 50 still loads through its ConfigMap and mount, and it refers only to authentik's default flows.

```bash
git rm apps/authentik/blueprints/30-enforce.yaml apps/authentik/blueprints/20-passkey-first.yaml \
  apps/authentik/blueprints/10-voluntary-enrollment.yaml
# Then delete those three lines from configMapGenerator.files in apps/authentik/kustomization.yaml.
kustomize build apps/authentik >/dev/null
# git rm stages only the deletions; stage the kustomization edit too.
git add apps/authentik/kustomization.yaml
git commit -m "authentik: roll back passkey phases 1-3"

agents/skills/_shared/merge-worktree.sh "$(git branch --show-current)"   # a PR; run in a worktree
# If it exits 0 or 3, go on; otherwise stop and read its message.
flux reconcile source git flux-system --timeout=90s
flux reconcile kustomization apps --timeout=120s
# Delete pods, not `rollout restart`: Flux's drift correction reverts the restartedAt annotation.
agents/skills/_shared/restart-workload.sh authentik app=authentik,component=server 300 &&
  agents/skills/_shared/restart-workload.sh authentik app=authentik,component=worker 300
```

If a revert removes a key, or the whole blueprint, the field keeps the value that blueprint set: `state: present` leaves fields outside `attrs` unchanged (authentik blueprint docs, `structure.mdx`). Reset each such field by hand, as in [Manual field reset](#manual-field-reset-eg-unset-webauthn_stage-after-phase-2-revert). If the revert restores the key with an earlier value, the next blueprint apply writes that value, and no reset is needed.

## Verify post-rollback state

Define `ak_api` from the [cheatsheet](#api-endpoint-cheatsheet) first. Not run:

```bash
# Identification should be back to defaults
ak_api GET "/stages/identification/?name=default-authentication-identification" \
  | jq '.results[] | {webauthn_stage, passwordless_flow}'
# Expected: both null

# MFA validate back to skip
ak_api GET "/stages/authenticator/validate/?name=default-authentication-mfa-validation" \
  | jq '.results[] | {device_classes, not_configured_action}'
# Expected: device_classes includes all 6, not_configured_action: skip
```

## Cache caveat

Authentik server pods cache stage state in memory. After a blueprint that changes a stage reports `status: successful`, either server replica may still serve the old values. If `device_classes` or another field does not match the blueprint, restart the server:

```bash
agents/skills/_shared/restart-workload.sh authentik app=authentik,component=server 300
```

The database holds the real value. Check it directly:
```bash
kubectl exec -n authentik deploy/authentik-worker -- ak shell -c "
from authentik.stages.authenticator_validate.models import AuthenticatorValidateStage
v = AuthenticatorValidateStage.objects.get(name='default-authentication-mfa-validation')
print(v.device_classes, v.not_configured_action)
"
```

## Lockout recovery (worst case — cannot log in at all)

**Do these steps in order.** Step 3 lets an account without an MFA device skip the MFA check. If the sign-in does not ask for a password at that moment, such an account signs in with a username alone, on an internet-facing hostname. So step 2 switches the password step on first, and step 5 makes MFA required again. **If you ran step 3, you must finish step 5, even if you cannot sign in.** Until then, an account without an MFA device needs only its password.

**Nothing undoes step 3 for you.** These settings live in the Authentik database, which Flux does not manage. Authentik checks its blueprints when a worker starts and once an hour, but that check applies only a file whose content has changed. Do not merge a change to `apps/authentik/blueprints/` until you complete step 5: such a change has made Authentik re-apply the unchanged files too, and blueprint 40 switches the password step off.

Tests on 2026-12-25, on a local copy of Authentik 2026.11.1 with these blueprints:

| Tested | Not tested |
|---|---|
| the `ak` commands of steps 1, 2, 3 and 5 | the restart of the server pods, a passkey in a browser, step 6, and any step on the cluster |

1. Try a one-time sign-in link first. It changes no sign-in setting, and it works without a password or an MFA device:

   ```bash
   kubectl exec -n authentik deploy/authentik-worker -- ak create_recovery_key 10 akadmin
   ```

   The command prints a path. Open `https://authentik.h0melab.work<path>` within 10 minutes. Anyone who has the link can sign in as akadmin until it is used or expires, so do not share it. If you are in, register a new passkey in the user settings and stop here.

2. Switch the password step on. A second run changes nothing:

   ```bash
   kubectl exec -n authentik deploy/authentik-worker -- ak shell -c "
   from authentik.flows.models import Flow, FlowStageBinding
   from authentik.policies.models import PolicyBinding
   from authentik.stages.password.models import PasswordStage
   b, created = FlowStageBinding.objects.get_or_create(
       target=Flow.objects.get(slug='default-authentication-flow'),
       stage=PasswordStage.objects.get(name='default-authentication-password'),
       order=20)
   for p in PolicyBinding.objects.filter(target=b, policy__name='homelab-never-ask-password'):
       p.enabled = False
       p.save()
   b.save()
   print('password step on:', b.pk, 'created:', created)
   "
   ```

   Go on only if it prints a `password step on:` line. If you do not know the akadmin password, set a new one: `kubectl exec -it -n authentik deploy/authentik-worker -- ak changepassword akadmin`.

3. Reset the stages. The `assert` stops the script before any change if the password step is missing or switched off. The script makes all its changes or none:

   ```bash
   kubectl exec -n authentik deploy/authentik-worker -- ak shell -c "
   from django.db import transaction
   from authentik.flows.models import FlowStageBinding
   from authentik.policies.models import PolicyBinding
   from authentik.stages.identification.models import IdentificationStage
   from authentik.stages.authenticator_validate.models import AuthenticatorValidateStage
   b = FlowStageBinding.objects.filter(
       target__slug='default-authentication-flow',
       stage__name='default-authentication-password').first()
   assert b and not PolicyBinding.objects.filter(
       target=b, enabled=True, policy__name='homelab-never-ask-password').exists(), 'no password step: do step 2 first'
   with transaction.atomic():
       s = IdentificationStage.objects.get(name='default-authentication-identification')
       s.webauthn_stage = None
       s.passwordless_flow = None
       s.save()
       v = AuthenticatorValidateStage.objects.get(name='default-authentication-mfa-validation')
       v.not_configured_action = 'skip'
       v.device_classes = ['static', 'totp', 'webauthn', 'duo', 'sms', 'email']
       v.configuration_stages.clear()
       v.save()
   print('stages reset')
   "
   ```

   | If | Then |
   |---|---|
   | it prints `stages reset` | restart the server pods, because they can still serve the old settings: `agents/skills/_shared/restart-workload.sh authentik app=authentik,component=server 300`. Then go to step 4 |
   | it prints anything else, or the connection drops | MFA may already be off, even after an error: the database can save the change before the message reaches you. Run the script again; a second run gives the same result. If you give up instead, do step 5 |

4. Sign in with the username and the password. If the account has an MFA device, Authentik still asks for it: `skip` applies only to an account without one. For akadmin, use the TOTP code if the passkey does not work.

5. **Straight after you sign in, or if you give up**, put the enforced settings back. Blueprint 30 sets `not_configured_action` to `deny` again:

   ```bash
   kubectl exec -n authentik deploy/authentik-worker -- ak apply_blueprint custom/30-enforce.yaml
   ```

   The command can exit 0 without applying the file, so read the values back:

   ```bash
   kubectl exec -n authentik deploy/authentik-worker -- ak shell -c "
   from authentik.stages.authenticator_validate.models import AuthenticatorValidateStage
   v = AuthenticatorValidateStage.objects.get(name='default-authentication-mfa-validation')
   print(v.not_configured_action, v.device_classes, [x.name for x in v.configuration_stages.all()])
   "
   # Expected: deny ['webauthn', 'totp'] []
   ```

   If the values differ, write them without the blueprint, then read them back again with the command above:

   ```bash
   kubectl exec -n authentik deploy/authentik-worker -- ak shell -c "
   from django.db import transaction
   from authentik.stages.authenticator_validate.models import AuthenticatorValidateStage
   with transaction.atomic():
       v = AuthenticatorValidateStage.objects.get(name='default-authentication-mfa-validation')
       v.not_configured_action = 'deny'
       v.device_classes = ['webauthn', 'totp']
       v.save()
       v.configuration_stages.clear()
   print('enforcement restored')
   "
   ```

   If the values match, restart the server pods, because they can still serve the old ones ([Cache caveat](#cache-caveat)):

   ```bash
   agents/skills/_shared/restart-workload.sh authentik app=authentik,component=server 300
   ```

   If passkeys work again, bring back the passkey prompt and the button, then read both values back:

   ```bash
   kubectl exec -n authentik deploy/authentik-worker -- ak apply_blueprint custom/20-passkey-first.yaml
   kubectl exec -n authentik deploy/authentik-worker -- ak shell -c "
   from authentik.stages.identification.models import IdentificationStage
   s = IdentificationStage.objects.get(name='default-authentication-identification')
   print(s.webauthn_stage, '|', s.passwordless_flow)
   "
   # Expected: Stage homelab-passwordless-webauthn-validate | Flow Passwordless Authentication (homelab-authentication-webauthn-passwordless)
   ```

   | If the values | Then |
   |---|---|
   | match | restart the server pods again with the command above. In a private browser window, sign in with the passkey |
   | do not match, or the passkey sign-in fails | leave the password step on. Read the worker's log for the blueprint error, then check that you can sign in with the password and MFA |

   **Only if the passkey sign-in worked**, switch the password step off, then run the [check](#check-that-the-password-step-is-off):

   ```bash
   kubectl exec -n authentik deploy/authentik-worker -- ak apply_blueprint custom/40-remove-password-binding.yaml
   ```

6. Last resort: restore the `authentik` database from the nightly `pg_dump`. Changes since that night's 03:00 dump are lost. There is no point-in-time recovery: the cluster keeps logical dumps only, by design ([BACKUP_STRATEGY.md](../BACKUP_STRATEGY.md)).

   First stop Authentik, because a write during the restore can leave the database half old and half new. Flux must be suspended, or it starts the pods again within a minute. While it is suspended, no change to any app is applied:

   ```bash
   flux suspend kustomization apps &&
     kubectl scale deployment -n authentik authentik-server authentik-worker --replicas=0 &&
     kubectl wait --for=delete pod -n authentik -l app=authentik --timeout=180s &&
     echo "AUTHENTIK STOPPED"
   ```

   If it does not print `AUTHENTIK STOPPED`, do not start the restore. Fix the cause and run the block again.

   Then follow the [DR runbook's PostgreSQL steps](../disaster-recovery/README.md#postgresql). **Those steps restore every database in the archive, and that would discard the newer data of the other apps.** So in the workstation block, replace the line `for DUMP in "/tmp/$TS"/*.dump; do` with `for DUMP in "/tmp/$TS/authentik.dump"; do`.

   If the restore prints `RESTORE FAILED`, keep Authentik stopped, fix the cause and run the restore again. If it succeeds, start everything:

   ```bash
   kubectl scale deployment -n authentik authentik-server authentik-worker --replicas=2 &&
     flux resume kustomization apps
   ```

## Blueprint discovery troubleshooting

If a newly-pushed blueprint file doesn't appear in the API:

```bash
# Confirm file is mounted on worker
kubectl exec -n authentik deploy/authentik-worker -- ls -la /blueprints/custom/

# Queue a blueprint discovery. .send() only enqueues the dramatiq task and returns.
# The command does not wait for discovery to finish.
kubectl exec -n authentik deploy/authentik-worker -- ak shell -c "
from authentik.blueprints.v1.tasks import blueprints_discovery
blueprints_discovery.send()
"

# Or restart worker pod to trigger periodic discovery on boot
agents/skills/_shared/restart-workload.sh authentik app=authentik,component=worker 300
```

## Related issues

- Authentik upstream issues monitored: #19580, #20934, #21418
- Issue #20700 (client hints, 2026.5) — additive, not a rollback trigger

## Known behaviors / gotchas

- **WebAuthn devices API returns `rp_id: null` at registration**: the field is display-only and fills in after the first sign-in with that passkey. The credential works either way, so `rp_id: null` on a new enrolment does not mean it is broken.
- **`/api/v3/managed/blueprints/` is paginated**: default 20/page. Use `?page_size=100` to list all 25+ on a typical install (20 defaults + 5 custom).
