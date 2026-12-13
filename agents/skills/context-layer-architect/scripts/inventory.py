#!/usr/bin/env python3
"""Inventory a repo's Claude Code context layer.

Usage: python3 inventory.py [repo_root] [--json]

Lists every instruction file, when it loads (launch / on demand / on invoke), its size and an
estimated token cost, @imports (and broken ones), backticked paths that do not exist, files over
the on-demand size cap, and AGENTS.md files hidden by a CLAUDE.md. Read-only.
"""
import json
import os
import re
import subprocess
import sys

CAP_CHARS = 40_000          # on-demand cap, 200K-context sessions
CAP_CHARS_1M = 150_000      # on-demand cap, 1M-context sessions on current models
MAX_IMPORT_HOPS = 4
HOOK_CAP_CHARS = 10_000     # hook stdout over this is saved to a file
HOOK_PREVIEW_CHARS = 2_000  # what Claude then sees in place of the output
CHARS_PER_TOKEN = 3.7       # rough for English markdown with code
SKIP_DIRS = {".git", "node_modules", "dist", "build", ".next", "target", "vendor", ".venv", "venv", "__pycache__"}
NAMES = {"CLAUDE.md", "CLAUDE.local.md", "AGENTS.md"}


def tokens(n_chars):
    return round(n_chars / CHARS_PER_TOKEN)


def strip_comments(text):
    return re.sub(r"(?m)^\s*<!--.*?-->\s*$", "", text, flags=re.DOTALL)


def read_text(path):
    with open(path, encoding="utf-8", errors="replace") as fh:
        return fh.read()


def tracked_files(root):
    try:
        out = subprocess.run(["git", "-C", root, "ls-files", "-co", "--exclude-standard"],
                             capture_output=True, text=True, check=True).stdout
        return [p for p in out.splitlines() if p]
    except (OSError, subprocess.CalledProcessError):
        files = []
        for d, dirs, fs in os.walk(root):
            dirs[:] = [x for x in dirs if x not in SKIP_DIRS]
            for f in fs:
                files.append(os.path.relpath(os.path.join(d, f), root))
        return files


def frontmatter(text):
    m = re.match(r"^---\n(.*?)\n---\n", text, flags=re.DOTALL)
    return m.group(1) if m else ""


IMPORT_RE = re.compile(r"(?<![`\w])@((?:~/|\.{0,2}/)?[\w.\-/\\ ]+?\.[\w]+)")


def imports_of(text):
    body = re.sub(r"```.*?```", "", text, flags=re.DOTALL)
    body = re.sub(r"`[^`]*`", "", body)
    return [m.group(1).replace("\\ ", " ") for m in IMPORT_RE.finditer(body)]


PATH_RE = re.compile(r"`([\w.\-]+(?:/[\w.\-\[\]*]+)+/?)`")


def cap_note(chars):
    if chars > CAP_CHARS_1M:
        return f"over the on-demand cap in every session ({CAP_CHARS} chars at 200K context, {CAP_CHARS_1M} at 1M)"
    return f"over the {CAP_CHARS}-char on-demand cap of 200K-context sessions (within the {CAP_CHARS_1M} cap at 1M)"


def import_chain(path, problems, label):
    """Return [(abs_path, stripped_chars)] for every file `path` imports, up to MAX_IMPORT_HOPS deep.

    The traversal is breadth-first, so it expands each file along its shortest route.
    Import order therefore cannot change the hop count left for that file's own imports.
    """
    seen = {os.path.realpath(path)}
    out = []
    frontier = [path]
    for _ in range(MAX_IMPORT_HOPS):
        nxt = []
        for src in frontier:
            try:
                text = strip_comments(read_text(src))
            except OSError as e:
                problems.append(f"{label}: cannot read {src}: {e.strerror}")
                continue
            for imp in imports_of(text):
                base = os.path.dirname(src)
                target = os.path.expanduser(imp) if imp.startswith("~") else os.path.normpath(os.path.join(base, imp))
                real = os.path.realpath(target)
                if real in seen:
                    continue
                if not os.path.isfile(target):
                    problems.append(f"{label}: @import not found: {imp}")
                    continue
                seen.add(real)
                try:
                    out.append((real, len(strip_comments(read_text(target)))))
                except OSError as e:
                    problems.append(f"{label}: @import unreadable: {imp} ({e.strerror})")
                    continue
                nxt.append(target)
        frontier = nxt
    return out


def codex_notes(root, fileset, rows, problems):
    """In a repo with a root AGENTS.md, mark the nodes Codex never reads from a root launch.

    Codex reads AGENTS.md files only, from the project root down to its launch folder, so a nested
    node reaches a Codex session started at the root only if the root AGENTS.md names that file.
    """
    if "AGENTS.md" not in fileset:
        return
    try:
        root_agents = strip_comments(read_text(os.path.join(root, "AGENTS.md")))
    except OSError:
        return
    for r in rows:
        f, d = r["file"], os.path.dirname(r["file"])
        claude_only = r["kind"] in ("CLAUDE.md", "CLAUDE.local.md", "rule")
        if claude_only:
            r["loads"] += "; Claude-only"
        nested_node = r["kind"] in ("CLAUDE.md", "CLAUDE.local.md", "AGENTS.md") and d not in ("", ".claude")
        named = re.search(r"(?<![\w./-])" + re.escape(f) + r"(?![\w/-]|\.\w)", root_agents)
        if nested_node and not named:
            who = "Codex never reads it" if claude_only else "a Codex session started at the root never loads it"
            problems.append(f"{f}: the root AGENTS.md does not name this file, and {who}; "
                            f"add a routing line there if Codex needs these rules")


HOOK_EVENTS = {"SessionStart": "launch (hook)", "UserPromptSubmit": "every prompt (hook)"}
CAT_RE = re.compile(r'^\s*cat\s+"?(?:\$\{?CLAUDE_PROJECT_DIR\}?/)?([^"\s|;&<>]+)"?\s*$')


def hook_target(root, h):
    """Return the repo file a hook only `cat`s, or None. Never a path outside the repo or a non-file."""
    cmd, args = h.get("command"), h.get("args") or []
    if not isinstance(cmd, str) or not isinstance(args, list) or not all(isinstance(a, str) for a in args):
        return None
    if cmd == "cat" and len(args) == 1:
        target = args[0].replace("${CLAUDE_PROJECT_DIR}/", "").replace("$CLAUDE_PROJECT_DIR/", "")
    else:
        m = CAT_RE.match(cmd) if not args else None
        target = m.group(1) if m else None
    if target is None:
        return None
    # An absolute path, `..` or a symlink could point outside the repo, or at a pipe that never ends.
    real, top = os.path.realpath(os.path.join(root, target)), os.path.realpath(root)
    if os.path.commonpath([real, top]) != top or not os.path.isfile(real):
        return None
    return target


def hook_rows(root, problems):
    """Rows for command hooks whose stdout Claude Code adds to the context. Never runs a hook."""
    out = []
    for name in (".claude/settings.json", ".claude/settings.local.json"):
        path = os.path.join(root, name)
        if not os.path.isfile(path):
            continue
        try:
            cfg = json.loads(read_text(path))
        except (OSError, ValueError) as e:
            problems.append(f"{name}: cannot read hooks: {e}")
            continue
        hooks = cfg.get("hooks") if isinstance(cfg, dict) else None
        if hooks is None:
            continue
        if not isinstance(hooks, dict):
            problems.append(f"{name}: `hooks` is not an object; hooks not inventoried")
            continue
        for event, load in HOOK_EVENTS.items():
            groups = hooks.get(event, [])
            if not isinstance(groups, list):
                problems.append(f"{name}: `hooks.{event}` is not a list; skipped")
                continue
            entries = []
            for group in groups:
                handlers = group.get("hooks") if isinstance(group, dict) else None
                if not isinstance(handlers, list) or not all(isinstance(h, dict) for h in handlers):
                    problems.append(f"{name}: a {event} entry has an unexpected shape; skipped")
                    continue
                entries.extend(handlers)
            for h in entries:
                if h.get("type", "command") != "command":
                    continue
                args = h.get("args") or []
                shown = " ".join(str(x) for x in [h.get("command", "")] + (args if isinstance(args, list) else [args]))
                label = f"{name}: {event} `{shown.strip()[:60]}`"
                target = hook_target(root, h)
                if target is None:
                    out.append({"file": label, "kind": "hook", "loads": load + "; not measured",
                                "chars": 0, "lines": 0, "tokens": 0, "import_tokens": 0, "imports": []})
                    continue
                try:
                    n = len(read_text(os.path.join(root, target)))
                except OSError as e:
                    problems.append(f"{label}: cannot read {target}: {e.strerror}")
                    continue
                seen = n
                if n > HOOK_CAP_CHARS:
                    seen = HOOK_PREVIEW_CHARS
                    problems.append(f"{label}: prints {target}, {n} chars, over the {HOOK_CAP_CHARS}-char hook "
                                    f"output cap; Claude gets a file path and a preview of up to "
                                    f"{HOOK_PREVIEW_CHARS} chars (counted as {HOOK_PREVIEW_CHARS})")
                out.append({"file": label, "kind": "hook", "loads": load, "chars": n, "lines": 0,
                            "tokens": tokens(seen), "import_tokens": 0, "imports": []})
    return out


def main():
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    as_json = "--json" in sys.argv
    root = os.path.abspath(args[0] if args else ".")
    files = tracked_files(root)
    # A gitignored CLAUDE.local.md still loads and still hides AGENTS.md.
    for local in ("CLAUDE.local.md",):
        if local not in files and os.path.isfile(os.path.join(root, local)):
            files.append(local)
    fileset = set(files)
    dirset = {os.path.dirname(f) for f in files}
    for f in list(dirset):
        while f:
            f = os.path.dirname(f)
            dirset.add(f)

    rows, problems = [], []

    def exists(rel):
        rel = rel.rstrip("/")
        return rel in fileset or rel in dirset or os.path.exists(os.path.join(root, rel))

    allpaths = ["/" + x for x in list(fileset) + [x for x in dirset if x]]

    def loose_exists(rel):
        # a path written relative to some package dir, or a prefix like docs/decisions/0222
        needle = "/" + rel.rstrip("/")
        return any(needle in p for p in allpaths)

    root_claude = [p for p in ("CLAUDE.md", ".claude/CLAUDE.md", "CLAUDE.local.md") if p in fileset]
    root_imported = {real for p in root_claude for real, _ in import_chain(os.path.join(root, p), [], p)}

    def imported_by_sibling(d):
        sib = [os.path.join(d, n) for n in ("CLAUDE.md", "CLAUDE.local.md") if os.path.join(d, n) in fileset]
        return sib, {real for p in sib for real, _ in import_chain(os.path.join(root, p), [], p)}

    # A tracked symlink to a skill folder shows up in git as one path, not as <name>/SKILL.md.
    scan = set(files)
    for f in files:
        if re.match(r"(.*/)?\.claude/skills/[^/]+$", f) and os.path.isfile(os.path.join(root, f, "SKILL.md")):
            scan.add(f + "/SKILL.md")

    for f in sorted(scan):
        base = os.path.basename(f)
        d = os.path.dirname(f)
        kind = None
        if base in NAMES and not f.startswith(".claude/skills/") and "/.claude/skills/" not in f:
            kind = base
        elif re.match(r"(.*/)?\.claude/rules/.*\.md$", f):
            kind = "rule"
        elif re.match(r"(.*/)?\.claude/skills/[^/]+/SKILL\.md$", f):
            kind = "skill"
        if not kind:
            continue
        path = os.path.join(root, f)
        try:
            text = read_text(path)
        except OSError:
            continue
        chars = len(strip_comments(text))
        fm = frontmatter(text)
        at_root = d in ("", ".claude")
        if kind == "skill":
            m = re.search(r"(?ms)^description:\s*(.*?)(?=^\w[\w-]*:|\Z)", fm)
            desc = (m.group(1).strip() if m else "")[:1536]
            if f.startswith(".claude/skills/"):
                load = "listing at launch; body on invoke"
            else:
                load = "nested: listed after work in its subtree"
            cost = tokens(len(desc))
        elif kind == "rule":
            scoped = bool(re.search(r"(?m)^paths\s*:", fm))
            load = "on matching file" if scoped else ("launch" if f.startswith(".claude/rules/") else "on demand (nested)")
            cost = tokens(chars)
        elif kind == "AGENTS.md":
            real = os.path.realpath(path)
            if real in root_imported:
                load = "imported by root CLAUDE.md (counted there)"
            elif at_root and root_claude:
                load = "HIDDEN (a root CLAUDE.md exists; import it with @AGENTS.md)"
                problems.append(f"{f}: not read by Claude Code: a root CLAUDE.md exists and does not import it")
            elif not at_root and real in imported_by_sibling(d)[1]:
                load = "imported by sibling CLAUDE.md"
            elif not at_root and (root_claude or imported_by_sibling(d)[0]):
                # By default a CLAUDE.md at the launch dir or above stops Claude reading any AGENTS.md natively.
                load = "HIDDEN (a CLAUDE.md exists; import it)"
                problems.append(f"{f}: not read by Claude Code: a CLAUDE.md exists and does not import it")
            else:
                load = "launch" if at_root else "on demand"
            cost = tokens(chars)
        else:
            load = "launch" if at_root else "on demand"
            cost = tokens(chars)

        stripped = strip_comments(text)
        imps = imports_of(stripped) if kind != "skill" else []
        chain = import_chain(path, problems, f) if imps else []
        imp_cost = sum(tokens(n) for _, n in chain)
        if load.startswith("on") and chars > CAP_CHARS:
            problems.append(f"{f}: {chars} chars, {cap_note(chars)}; there Claude sees only the start")
        if load.startswith("on"):
            for real, n in chain:
                if n > CAP_CHARS:
                    problems.append(f"{f}: imports {os.path.relpath(real, os.path.realpath(root))}, {n} chars, {cap_note(n)}")
        for p in sorted(set(PATH_RE.findall(stripped))):
            if any(ch in p for ch in "*[<{") or p.startswith(("http", "~")):
                continue
            if not (exists(p) or exists(os.path.join(d, p)) or loose_exists(p)):
                problems.append(f"{f}: mentions `{p}`; no such path in the repo (check: it may be a git ref, "
                                "an API path or a build output rather than a repo path)")
        rows.append({"file": f, "kind": kind, "loads": load, "chars": chars, "lines": text.count("\n") + 1,
                     "tokens": cost, "import_tokens": imp_cost, "imports": imps})

    codex_notes(root, fileset, rows, problems)
    rows.extend(hook_rows(root, problems))

    launch = sum(r["tokens"] + r["import_tokens"] for r in rows if r["loads"].startswith("launch"))
    listing = sum(r["tokens"] for r in rows if r["kind"] == "skill" and r["loads"].startswith("listing"))
    per_prompt = sum(r["tokens"] for r in rows if r["loads"].startswith("every prompt"))
    others = [p for p in (".cursorrules", ".github/copilot-instructions.md", "CONTRIBUTING.md") if p in fileset]
    others += sorted({f.split("/")[0] + "/" for f in files if f.startswith((".cursor/rules/", ".windsurf/"))})

    if as_json:
        print(json.dumps({"root": root, "files": rows, "launch_tokens": launch,
                          "skill_listing_tokens": listing, "per_prompt_tokens": per_prompt, "problems": problems, "other_agent_files": others}, indent=2))
        return
    print(f"{'file':60} {'loads':38} {'lines':>5} {'tokens':>7}")
    for r in rows:
        extra = f" (+{r['import_tokens']} via @import)" if r["import_tokens"] else ""
        print(f"{r['file'][:60]:60} {r['loads'][:38]:38} {r['lines']:>5} {r['tokens']:>7}{extra}")
    print(f"\nLaunch cost (from repo root): ~{launch} tokens of instructions + ~{listing} tokens of skill listing")
    if per_prompt:
        print(f"Per prompt: ~{per_prompt} tokens from UserPromptSubmit hooks")
    if others:
        print("Other agents' instruction files:", ", ".join(others))
    print("\nProblems:" if problems else "\nProblems: none found")
    for p in problems:
        print(" -", p)


if __name__ == "__main__":
    main()
