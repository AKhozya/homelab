# Good and bad nodes (from the "Rewriting CLAUDE.md Files as Nodes" lesson)

## Bad: well-meant, generic

```markdown
- Write tests
- Don't commit secrets
- Keep functions small
- Follow REST conventions
- Use proper error handling
- Don't repeat yourself
```

Nothing here is specific to the project: no test location or library, no example to copy, "small"
undefined, and most lines are already default behaviour. Too many rules compete for attention, so the
ones that matter get ignored. Move enforcement out: a hook that blocks commits to main, a forked skill
that documents changes, the simplify skill instead of "don't repeat yourself".

## Good: short, specific, with the why

```markdown
Monorepo: `apps/web` (React 18), `apps/api` (Express, Node 20), Postgres 15.

- `pnpm dev` — both apps · `pnpm test:unit <path>` — one file · `pnpm db:migrate`

API: each feature in `apps/api/src/features/<name>/` holds router, service, repository and tests.

- Never bypass `requireAuth` (`apps/api/src/middleware/auth.ts`): audit logs depend on `req.user`.
- Feature flags via `apps/api/src/lib/flags.ts`, never env vars directly.
- DB writes go through repositories: they apply soft-delete.
```

Versions and structure, real commands, and invariants with their reason. The reason lets the agent
apply the rule where you did not list it.

## Compressing an agent-written note

Asked to "document this so you don't repeat the mistake", an agent wrote ~80 lines: crash signature, the
fix, a walkthrough. Keep the rule, point at the detail (illustrative names):

```markdown
- Never call `AudioEngine.stop()` from the capture thread; post it to the main queue (deadlock, see
  `docs/incidents/audio-stop-deadlock.md`).
```

## A subsystem node

```markdown
Payments: authorize, capture, refund. Settlement is `../settlement/`.

- New payment type: copy `src/processors/CreditCardProcessor.ts`; implement `PaymentProcessor`.
- Gateway only through `GatewayClient` (circuit breaker + idempotency key on every mutation).
- Amounts are integer cents.
- `PaymentStatus.PENDING` also means awaiting capture: check `isAwaitingCapture`.
- 3 retries because the gateway times out ~15% at peak (INC-2341).
```

## The five tests (the lesson's closing slide)

Specific over generic · commands over descriptions · why over what · pointers over explanations ·
ruthlessly edited.
