---
name: brave-automation
description: Use to attach a file to a GitHub PR if it is not a picture, a video, a Markdown report or an HTML page (a ZIP, for example), or if you need to automate a browser (claude-in-chrome / mcp__claude-in-chrome__* tools, driving a web UI, authed admin pages) or if the extension reports "Browser extension is not connected" — this machine's automation browser is Brave, not Chrome.
---

# Brave Browser Automation

The claude-in-chrome extension lives in **Brave Browser** on this Mac. Chrome is not the automation target. Authed sessions (Immich/Authentik OIDC, passkey-gated admin UIs) live in the Brave profile — UI automation works without re-login.

## Rules (operator-authorized 2026-07-23)

1. **Never prompt the user to open a browser.** Launch and take control autonomously.
2. **"Browser extension is not connected"** = Brave not running, still starting, or a stale instance (ladder below). NOT a missing extension — don't report failure after one try.
3. **Never spawn a second window**: if `pgrep` matches, skip `open -a` (extra window + focus steal). Work only inside the MCP tab group (`tabs_context_mcp {createIfEmpty: true}`); never drive the user's own tabs unless asked.

## Connection ladder (bounded, ~40s worst case)

```bash
# Rung 1 — not running → launch. open failure must surface, not vanish into sleep's exit code.
if ! pgrep -x "Brave Browser" >/dev/null; then
	open -a "Brave Browser" || { echo "Brave launch FAILED" >&2; exit 1; }
	sleep 5
fi
```

Retry `tabs_context_mcp`; still not connected → one more retry after ~5s (extension registers shortly after startup).

**Rung 2 — running but still disconnected = stale instance.** Known cause: `brew upgrade` replaces `Brave Browser.app` while Brave is open — the running process keeps the old unlinked binaries, the extension host dies, and the UI misbehaves for the user too. Fix is ONE graceful restart cycle (quit = Cmd-Q equivalent; session/tabs restore on relaunch):

```bash
osascript -e 'quit app "Brave Browser"'
for _ in 1 2 3 4 5 6; do pgrep -x "Brave Browser" >/dev/null || break; sleep 2; done
open -a "Brave Browser" && sleep 5
```

Retry `tabs_context_mcp` once. Still dead → stop and report (extension genuinely broken); no restart loop.

## Attach a file to a GitHub PR

| File | Way |
| --- | --- |
| picture or video | the `pr-artifacts` skill, step 2 (inspect) and step 3 (`gh pr edit --attach`) |
| Markdown report or HTML page | the `pr-artifacts` skill |
| anything else, such as a ZIP | the browser, as below |

If the user asks for an attachment, check the destination repository and its audience. Inspect the selected file for credentials or personal data outside the request. If the file contains raw logs, scan them. If the audience or contents fall outside the request, ask the user before uploading. Open the requested PR in Brave and attach the file in the comment composer. If the extension cannot operate the file chooser or is unavailable, use the native Mac file picker through Computer Use if that tool is available and permitted for the task. Leave the attached file out of Git.

Wait until the composer shows the uploaded link before submitting. Reopen the posted comment, download its attachment and compare its SHA-256 with the local file. Use the posted comment's permalink in requested docs and related issues. If download or readback fails, report which check remains open.

## Common mistakes

- Retrying against a closed browser, then asking the user to open "Chrome" (live failure 2026-07-23 — three dead calls + a needless user round-trip).
- Treating pgrep-matches as "browser healthy": a brew-upgraded-underneath instance runs and matches pgrep but the extension is dead — that's rung 2, not an error report.
- `open -a` while Brave already runs → extra window and focus steal.

## Pages that hold secrets

| Trap | What to do |
| --- | --- |
| A masked secret field (`••••`, "Click to reveal") shows the value in plain text when clicked, and the next screenshot or zoom captures it. Seen on a hosted service's Secrets page, 2026-12-04 | never click the masked cell. Check state with `javascript_tool` returning only derived facts (masked yes/no, length, the row's "Updated" text). If a value got revealed, reload the page to mask it again and tell the user |
| `javascript_tool` returns `[BLOCKED: Base64 encoded data]` or `[BLOCKED: Cookie/query string data]` instead of the result. The extension withholds output that looks like a token, base64 or a URL with a query string | return derived values instead: lengths, booleans, `location.pathname` split into parts, ids cut from the text. Do not retry the same expression |
| Typing goes to whichever field has focus, which may not be the one you clicked. On 2026-12-04 text typed for a key name landed in the Expires box and set it to "Never" | after typing into a form, read every field back (screenshot or `javascript_tool`) before you hand off or submit |
| The user pastes a key into a page you opened | stop taking screenshots of that tab until the user says the dialog is closed |
