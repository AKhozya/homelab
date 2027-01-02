# Prepare a plan

`~/.codex/AGENTS.md`, heading "Plans", sends you here and keeps a short form of the six steps. This file holds the full rules. "Code review section" and "Verification rules" below mean those sections of `~/.codex/AGENTS.md`.

If you prepare a plan, brainstorm the approach first, then write the plan down. Treat the plan as a deliverable and check it as you would check code. Before any implementation:

1. **List assumptions, cut corners (shortcuts you chose) and open unknowns in a named section**, not inside the prose. Give each item a tier:

   | Tier | Means |
   | --- | --- |
   | ✅ | verified: a probe against the real system, official docs for the version in use, or two independent sources that agree, at least one of them primary |
   | 🟡 | one source that is not official docs |
   | ⚠️ | an assumption, an open unknown or your own decision |

   Put every item below ✅ on a "validate before build" list.
2. **Test that list with a spike instead of reasoning about it.** A spike is a runnable probe against the real system, or a regex or query run over the real tree. Research means official documentation, not the highlights of a blog post. Versions, API signatures and platform limits change fastest, so verify those first.
   **If the order of events could break a rule, the spike is a program that tries every order.** This covers retries, payments, background jobs, webhooks, and two writers of the same data. Write it before the first plan review, and follow "State models" in [reference-audit-evidence.md](reference-audit-evidence.md#state-models). A crash between two steps and a late or repeated message count as events. The item is ✅ for the explored bounds if both hold:

   - the planned rule passes every order within the stated bounds;
   - the program reports a failure if you break the rule on purpose. Break one step of the rule at a time. If the program still passes without a step, find out why: either the rule does not need that step, or the program cannot see what the step protects. Say which in the plan.

   Set the bounds so that each outside event, crash and retry can happen at least twice, and two runs can overlap. If that takes too long, lower the bounds, and say in the plan which orders the program did not try. Put the rule, the bounds and the result in the plan. If the plan later changes the order or the rule, run the program again.
3. **Update the plan with the findings.** If a spike confirms an item, record it as ✅, even if the plan does not change. If the spike refutes the item, change the plan and record what the spike showed. If the spike is inconclusive, keep the item's tier and say what the spike showed.
4. **Trace every change of meaning in a named section.** For each existing field, flag, message or setting whose meaning the plan changes, list every reader and what it does under the new meaning. Search the repo, the outside systems that read it (for example an agent platform's text search, or store and billing dashboards) and the docs.
5. **Before the plan review, run one fresh reader.** Dispatch an agent with the spec, the plan and one question: "What existing behaviour, outside system or earlier promise does this change that the plan does not mention?" A reader without your framing finds what you cannot.
6. **Then ask the peer reviewer for a static review of the plan** (Code review section). A plan review catches what a code review cannot: a wrong order of steps, a feature nobody needs, an assumption that nobody checked.

**Inherited assumptions are the dangerous class.** If a plan says "do it the same way as the existing X", it copies X's constraints too, and they may not hold for the new case. Check each one.

**If a plan adds a check that guards against a failure, state the check's scope in a named section.** The section lists the failures this check must catch:

- each failure the change introduces that the check can observe
- each older failure that the check can observe, and that the user asked the change to close or the plan commits to close

If the user asked the change to close an older failure, or the plan commits to closing one, and this check cannot observe it, name the check or test that closes it.

The Verification rules still cover every failure outside the check's scope. If the system before the change has the same exposure to another way around the check, and neither the user's request nor the plan commits to closing it, do not add it to the plan. Record it as a PRE-EXISTING finding (Code review → Round table).

**Write a measurement or experiment as its goal, the result that would refute the plan, and each condition needed to read the result**, such as the order of two pushes. Leave incidental commands to the run.

**If a plan pins a comparison to a commit, the plan says when to rewrite or remove that comparison**, for example when the migration merges. Then rewrite the comparison as a rule that stays true, or delete it. A pinned comparison can fail if the files change for reasons that have nothing to do with the plan.
