# `git push` hangs after the upload

`~/.codex/AGENTS.md`, heading "Git and commits", sends you here.

**If `git push` hangs after it authenticated and uploaded the pack**, stop it. Check the destination branch, `<branch>`, at every push URL with one command. It prints one line per URL and never the URL itself, because a push URL can hold a token: `git remote get-url --push --all <remote> | while read -r u; do git ls-remote --exit-code "$u" refs/heads/<branch> 2>/dev/null || echo "missing or failed"; done`. If the push names a URL instead of a remote, check that URL. If every line holds the commit you pushed, the branch push succeeded. Otherwise stop and ask. An HTTP/2 stall can cause the hang. The user decides whether to repeat the same push as `git -c http.version=HTTP/1.1 push <same arguments>`.
