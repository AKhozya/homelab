#!/usr/bin/env bash
#
# Tests scripts/sync-agents.sh against fake trees. Each case builds a fresh
# fixture under its own HOME and TMPDIR, with a uname shim first on PATH; nothing
# reads the real dotfiles or writes the repo's agents/.
# Run: bash scripts/sync-agents.test.sh

set -uo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)
SCRIPT=$HERE/sync-agents.sh
REPO_ROOT=$(dirname "$HERE")
ORIG_PATH=$PATH
ROOT=$(cd "$(mktemp -d)" && pwd -P)
trap 'rm -rf "$ROOT"' EXIT
case $ROOT/ in
  "$REPO_ROOT"/*)
    echo "refusing: test root $ROOT resolves inside the repo" >&2
    exit 2
    ;;
esac

n=0
passed=0
failed=0
bad() {
  failed=$((failed + 1))
  echo "FAIL: $*" >&2
}

# Only the first model line after the heredoc opener; a trailing comment stays.
pod_fixture() { # pod_fixture <tracked deployment> <fixture>
  awk '/cat > ~\/\.codex\/config\.toml <</ { inside = 1 }
    inside && !done && /^[[:space:]]*model[[:space:]]*=[[:space:]]*"/ { sub(/"[^"]*"/, "\"m1\""); done = 1 }
    { print }' "$1" >"$2"
  if [ "$(grep -c '^[[:space:]]*model = "m1"\([[:space:]]*#.*\)\{0,1\}$' "$2")" -ne 1 ]; then
    bad "setup: $1 no longer has exactly one model line to set"
  fi
}

setup() {
  n=$((n + 1))
  W=$ROOT/case$n
  DST=$W/repo/agents
  SRC=$W/src
  mkdir -p "$W/home" "$W/bin" "$W/tmp" "$SRC/_shared" "$SRC/alpha/scripts" "$SRC/beta" "$SRC/gamma" \
    "$DST/sync" "$DST/rules"
  printf '#!/bin/sh\necho "${FAKE_UNAME:-Darwin}"\n' >"$W/bin/uname"
  printf '#!/bin/sh\nexit 1\n' >"$W/bin/fail-rsync"
  chmod +x "$W/bin/uname" "$W/bin/fail-rsync"

  printf 'alpha skill\n' >"$SRC/alpha/SKILL.md"
  printf '#!/usr/bin/env bash\necho alpha\n' >"$SRC/alpha/scripts/run"
  printf 'beta skill\n' >"$SRC/beta/SKILL.md"
  printf 'gamma skill\n' >"$SRC/gamma/SKILL.md"
  printf '#!/usr/bin/env bash\necho help\n' >"$SRC/_shared/help.sh"
  printf '#!/usr/bin/env bash\necho deny\n' >"$SRC/_shared/deny.sh"
  chmod +x "$SRC/alpha/scripts/run" "$SRC/_shared/help.sh" "$SRC/_shared/deny.sh"

  printf 'alpha\nbeta\n_shared/help.sh\n' >"$DST/sync/allowlist.txt"
  printf 'readme\n' >"$DST/README.md"
  printf 'gamma\tthird-party\n_shared/deny.sh\tno caller\n' >"$W/denylist.txt"
  printf 'zqprivateterm\n' >"$W/terms.txt"
  printf 'claude rules\n' >"$W/claude.md"
  printf 'codex rules\n' >"$W/codex.md"
  printf 'model = "m1"\nmodel_reasoning_effort = "high"\n\n[profiles.other]\nmodel = "m9"\n' >"$W/codex-config.toml"
  pod_fixture "$REPO_ROOT/apps/claude-telegram/deployment.yaml" "$W/deployment.yaml"
  git -C "$W/repo" init -q

  export HOME=$W/home PATH=$W/bin:$ORIG_PATH TMPDIR=$W/tmp AGENTS_SRC=$SRC AGENTS_DST=$DST \
    RULES_SRC_CLAUDE=$W/claude.md RULES_SRC_CODEX=$W/codex.md PRIVATE_TERMS=$W/terms.txt \
    DENYLIST=$W/denylist.txt CODEX_CONFIG=$W/codex-config.toml DEPLOYMENT=$W/deployment.yaml
  unset RSYNC FAKE_UNAME
}

run() { # run <--check|--update>; sets out and code
  out=$("$SCRIPT" "$1" 2>&1)
  code=$?
}

write_export() {
  printf '<!-- Source-sha256: %s -->\nhand-edited export\n' \
    "$(shasum -a 256 "$RULES_SRC_CLAUDE" | cut -d' ' -f1)" >"$DST/rules/CLAUDE.global.md"
}

# A fixture after a clean --update and a current CLAUDE.global.md.
baseline() {
  setup
  run --update
  if [ "$code" -ne 0 ]; then bad "baseline --update: exit $code: $out"; fi
  write_export
}

sig() { # everything git or the script could care about in the target
  (cd "$DST" && find . | sort && find . -type f -exec shasum -a 256 {} + | sort && find . -type f -perm -0100 | sort)
}

expect() { # expect <label> <mode> <exit code>
  run "$2"
  if [ "$code" -eq "$3" ]; then
    passed=$((passed + 1))
  else
    bad "$1: $2 exited $code, want $3. Output: $out"
  fi
  # Also fail on an "internal error" line under any exit code but 70.
  # An internal failure that does not reach the exit code would otherwise pass.
  case $3:$out in 70:*) ;; *"internal error"*) bad "$1: $2 reported an internal error: $out" ;; esac
}

# --update exits <code> and leaves agents/ unchanged.
expect_update_refused() { # expect_update_refused <label> <exit code>
  local before
  before=$(sig)
  expect "$1" --update "$2"
  if [ "$(sig)" != "$before" ]; then bad "$1: --update changed agents/"; fi
}

has_line() { # has_line <exact|prefix> <text>
  local line
  while IFS= read -r line; do
    case $1 in
      exact) [ "$line" = "sync-agents: $2" ] && return 0 ;;
      prefix) case $line in "sync-agents: $2"*) return 0 ;; esac ;;
    esac
  done <<<"$out"
  return 1
}

rand() { # rand <charset> <length>
  head -c 4096 /dev/urandom | LC_ALL=C tr -dc "$1" | head -c "$2"
}

baseline
expect "second --update" --update 0
expect "second --update" --check 0

# A new mtime or a group-write bit is not drift: git records neither.
baseline
touch -t 202001010000 "$DST/skills/beta/SKILL.md"
chmod 664 "$DST/skills/alpha/SKILL.md"
expect "mtime and mode 664" --check 0

for c in byte exec deleted extra-file extra-folder; do
  baseline
  case $c in
    byte) printf 'x' >>"$DST/skills/alpha/SKILL.md" ;;
    exec) chmod -x "$DST/skills/alpha/scripts/run" ;;
    deleted) rm "$DST/skills/beta/SKILL.md" ;;
    extra-file) printf 'x\n' >"$DST/skills/alpha/extra.md" ;;
    extra-folder) mkdir -p "$DST/skills/stray" && printf 'x\n' >"$DST/skills/stray/f.md" ;;
  esac
  expect "drift $c" --check 1
  expect "repair $c" --update 0
  expect "after repair $c" --check 0
done

# --update never writes the hand-written files.
baseline
printf 'alpha skill, changed\n' >"$SRC/alpha/SKILL.md"
cp "$DST/README.md" "$W/readme.before"
cp "$DST/sync/allowlist.txt" "$W/allow.before"
cp "$DST/rules/CLAUDE.global.md" "$W/export.before"
expect "update with hand-written files" --update 0
for pair in "README.md readme.before" "sync/allowlist.txt allow.before" "rules/CLAUDE.global.md export.before"; do
  set -- $pair
  if ! cmp -s "$DST/$1" "$W/$2"; then bad "--update changed $1"; fi
done

# An allowlist whose last line has no newline still copies that entry.
baseline
printf 'alpha\nbeta\n_shared/help.sh' >"$DST/sync/allowlist.txt"
rm -r "$DST/skills/_shared"
expect "allowlist without a final newline" --update 0
if [ ! -f "$DST/skills/_shared/help.sh" ]; then bad "last allowlist line skipped"; fi

baseline
rm "$SRC/alpha/scripts/run"
expect "file deleted from source" --update 0
if [ -e "$DST/skills/alpha/scripts/run" ]; then bad "deleted source file still in agents/"; fi
baseline
printf 'alpha\n_shared/help.sh\n' >"$DST/sync/allowlist.txt"
printf 'beta\tmoved\n' >>"$W/denylist.txt"
expect "skill moved to the denylist" --update 0
if [ -e "$DST/skills/beta" ]; then bad "denylisted skill still in agents/"; fi

# Tests are not published, so no list needs them and a helper that only a test names may stay out.
baseline
mkdir "$SRC/alpha/scripts/tests" "$SRC/alpha/tests-guide"
for f in alpha/scripts/tests/case.sh alpha/run-selfcheck alpha/pin.test.sh _shared/help-selfcheck.sh; do printf 'x\n' >"$SRC/$f"; done
printf '_shared/deny.sh\n' >>"$SRC/alpha/scripts/tests/case.sh"
printf '_shared/deny.sh\n' >>"$SRC/alpha/pin.test.sh"
printf 'x\n' >"$SRC/alpha/tests-guide/keep.md"
printf 'Run ~/.agents/skills/_shared/help-selfcheck.sh.\n' >>"$SRC/alpha/SKILL.md"
expect "tests in the source" --update 0
expect "tests in the source" --check 0
got=$(cd "$DST/skills" && find . -type f | LC_ALL=C sort | tr '\n' ' ')
if [ "$got" != "./_shared/help.sh ./alpha/SKILL.md ./alpha/scripts/run ./alpha/tests-guide/keep.md ./beta/SKILL.md " ]; then bad "published files: $got"; fi

for c in new-skill new-helper both-lists missing-denied; do
  baseline
  case $c in
    new-skill) mkdir "$SRC/delta" && printf 'delta\n' >"$SRC/delta/SKILL.md" ;;
    new-helper) printf 'x\n' >"$SRC/_shared/new.sh" ;;
    both-lists) printf 'beta\tboth\n' >>"$W/denylist.txt" ;;
    missing-denied) rm -r "$SRC/gamma" ;;
  esac
  expect "list $c" --check 1
  expect_update_refused "list $c" 1
done

# Finder writes .DS_Store anywhere; it is not an entry in either tree.
baseline
for d in "$SRC" "$SRC/_shared" "$SRC/alpha" "$DST/skills" "$DST/skills/alpha"; do printf 'x' >"$d/.DS_Store"; done
expect "Finder files" --check 0

# A mention of a denylisted helper is a call; a placeholder that names no real file is not.
for c in skill helper dirname; do
  baseline
  case $c in
    skill) printf 'Run ~/.agents/skills/_shared/deny.sh first.\n' >>"$SRC/alpha/SKILL.md" ;;
    helper) printf '# see deny.sh\n' >>"$SRC/_shared/help.sh" ;;
    dirname) printf '"$(dirname "$0")/deny.sh"\n' >>"$SRC/_shared/help.sh" ;;
  esac
  expect "mention $c" --check 1
  # --update has no drift phase, so only the list finding can make it exit 1.
  expect_update_refused "mention $c" 1
done
baseline
printf 'Put a new helper in _shared/x.sh.\n' >>"$SRC/alpha/SKILL.md"
run --update
expect "placeholder mention" --check 0

# A renamed skill exits 2, and the report also names the new, unlisted entry.
baseline
mv "$SRC/alpha" "$SRC/alpha2"
expect "renamed skill" --check 2
case $out in *"$SRC/alpha2"*) ;; *) bad "renamed skill: report does not name alpha2: $out" ;; esac

for c in symlink claude agents dot-claude dotfile; do
  baseline
  case $c in
    symlink) ln -s /etc/hosts "$SRC/alpha/link" ;;
    claude) printf 'x\n' >"$SRC/alpha/CLAUDE.md" ;;
    agents) printf 'x\n' >"$SRC/beta/AGENTS.md" ;;
    dot-claude) mkdir "$SRC/alpha/.claude" && printf '{}\n' >"$SRC/alpha/.claude/settings.json" ;;
    dotfile) printf 'x\n' >"$SRC/alpha/.env" ;;
  esac
  expect "forbidden $c" --check 3
  expect_update_refused "forbidden $c" 3
done

# .gitignore does not untrack a .DS_Store that git already tracks.
baseline
printf 'x' >"$DST/skills/.DS_Store"
git -C "$W/repo" add -f agents/skills/.DS_Store
expect "tracked .DS_Store" --check 3
expect_update_refused "tracked .DS_Store" 3
rm "$DST/skills/.DS_Store"
expect "tracked .DS_Store, deleted but not unstaged" --check 3
expect_update_refused "tracked .DS_Store, deleted but not unstaged" 3
git -C "$W/repo" rm -q --cached agents/skills/.DS_Store
expect "tracked .DS_Store after git rm --cached" --check 0

baseline
printf 'zqprivateterm' >"$DST/.DS_Store"
printf 'zqprivateterm' >"$DST/skills/alpha/.DS_Store"
expect "untracked .DS_Store with a private term" --check 0

baseline
printf 'x\n' >"$DST/rules/CLAUDE.md"
expect "CLAUDE.md in the target" --check 3
expect "CLAUDE.md in the target" --update 3

for c in allowed-source claude-src codex-src terms-missing terms-empty terms-blank terms-space \
  deny-missing deny-empty deny-blank linux linux-no-tmp; do
  baseline
  case $c in
    allowed-source) rm -r "$SRC/beta" ;;
    claude-src) rm "$W/claude.md" ;;
    codex-src) rm "$W/codex.md" ;;
    terms-missing) rm "$W/terms.txt" ;;
    terms-empty) : >"$W/terms.txt" ;;
    terms-blank) printf 'zqprivateterm\n\n' >"$W/terms.txt" ;;
    terms-space) printf 'zqprivateterm\n  \n' >"$W/terms.txt" ;;
    deny-missing) rm "$W/denylist.txt" ;;
    deny-empty) : >"$W/denylist.txt" ;;
    deny-blank) printf 'gamma\tx\n\n_shared/deny.sh\tx\n' >"$W/denylist.txt" ;;
    linux) export FAKE_UNAME=Linux ;;
    # The host check runs before anything needs a temporary folder.
    linux-no-tmp) export FAKE_UNAME=Linux TMPDIR=$W/none ;;
  esac
  expect "input $c" --check 2
  expect_update_refused "input $c" 2
done

key=AKIA$(rand 'A-Z2-7' 16)
sqlvalue=$(rand 'a-z0-9' 12)
if [ ${#key} -ne 20 ] || [ ${#sqlvalue} -ne 12 ]; then bad "could not build test values"; fi
for c in term key key-in-codex-rules sql; do
  baseline
  case $c in
    term) printf 'Ask ZQPrivateTerm.\n' >>"$SRC/alpha/SKILL.md" ;;
    key) printf 'aws_access_key_id = %s\n' "$key" >>"$SRC/beta/SKILL.md" ;;
    key-in-codex-rules) printf 'aws_access_key_id = %s\n' "$key" >>"$W/codex.md" ;;
    # Assembled here so this file never holds a line the repo's rule matches.
    sql) printf '%s %s %s %s\n' "ALTER USER app" "IDENTIFIED" "BY" "'$sqlvalue';" >"$SRC/alpha/notes.sql" ;;
  esac
  expect_update_refused "publication $c" 4
  expect "publication $c" --check 4
done
# A finding names the source path even when it holds sed syntax.
baseline
mv "$SRC" "$W/s&r|c"
SRC="$W/s&r|c"
export AGENTS_SRC=$SRC
printf 'Ask zqprivateterm.\n' >>"$SRC/alpha/SKILL.md"
expect "private term under a path with & and |" --update 4
case $out in *"private term at $SRC/alpha/SKILL.md:2"*) ;; *) bad "finding does not name the source path: $out" ;; esac
baseline
printf 'Built for zqprivateterm.\n' >>"$DST/README.md"
expect "private term in README.md" --check 4
expect "private term in README.md" --update 4

# The shebang identifies a shell script that has no file extension.
for c in env bash-e env-assignment; do
  baseline
  case $c in
    env) printf '#!/usr/bin/env bash\nunused=1\n' >"$SRC/alpha/scripts/tool" ;;
    bash-e) printf '#!/bin/bash -e\nunused=1\n' >"$SRC/alpha/scripts/tool" ;;
    env-assignment) printf '#!/usr/bin/env -S FOO=bar bash\ncd "$1"\n' >"$SRC/alpha/scripts/tool" ;;
  esac
  expect_update_refused "shellcheck $c" 5
done
baseline
printf '#!/usr/bin/env python3\nimport os\ncd "$1"\n' >"$SRC/alpha/scripts/tool"
expect "python script is not shellchecked" --update 0

baseline
rm "$DST/rules/CLAUDE.global.md"
expect "CLAUDE.global.md missing" --check 1
baseline
printf 'changed\n' >>"$W/claude.md"
expect "CLAUDE.md source changed" --check 1
expect "CLAUDE.md source changed, --update still copies" --update 0
baseline
printf 'changed\n' >>"$W/codex.md"
expect "AGENTS.md source changed" --check 1

# The pod's Codex model, from the deployment heredoc, must match the Mac's top-level model.
# The tracked model line may carry a trailing comment; group 2 keeps it.
pod_model_line='^\([[:space:]]*\)model = "m1"\([[:space:]]*#.*\)\{0,1\}$'
for c in mac-model pod-model; do
  baseline
  case $c in
    mac-model)
      sed -i '' '1s/m1/m2/' "$W/codex-config.toml"
      want="pod Codex model m1 in $W/deployment.yaml differs from m2 in $W/codex-config.toml"
      ;;
    pod-model)
      sed -i '' "s/$pod_model_line/\\1model = \"m2\"\\2/" "$W/deployment.yaml"
      want="pod Codex model m2 in $W/deployment.yaml differs from m1 in $W/codex-config.toml"
      ;;
  esac
  expect "model drift $c" --check 1
  has_line exact "$want" || bad "model drift $c: no line 'sync-agents: $want' in: $out"
  expect "model drift $c, --update does not check it" --update 0
done
baseline
sed -i '' "s/$pod_model_line/&\\
\\1[profiles.other]\\
\\1model = \"m9\"/" "$W/deployment.yaml"
expect "pod table with its own model" --check 0
for c in pod-no-model pod-model-outside pod-model-in-table-only pod-two-models pod-opener-commented \
  pod-no-terminator pod-terminator-trailing-space pod-terminator-indented pod-second-heredoc \
  pod-trailing-text pod-empty-value pod-unquoted mac-model-in-table-only mac-model-in-multiline-string \
  mac-two-models both-unquoted; do
  baseline
  match=exact
  case $c in
    pod-no-model)
      sed -i '' "/$pod_model_line/d" "$W/deployment.yaml"
      want="$W/deployment.yaml: no non-empty top-level model string"
      ;;
    pod-model-outside)
      sed -i '' "/$pod_model_line/d" "$W/deployment.yaml"
      sed -i '' 's/^\([[:space:]]*\)CODEXCFG$/&\
\1model = "m1"/' "$W/deployment.yaml"
      want="$W/deployment.yaml: no non-empty top-level model string"
      ;;
    pod-model-in-table-only)
      sed -i '' "s/$pod_model_line/\\1[profiles.other]\\
\\1model = \"m1\"/" "$W/deployment.yaml"
      want="$W/deployment.yaml: no non-empty top-level model string"
      ;;
    pod-two-models)
      sed -i '' "s/$pod_model_line/&\\
&/" "$W/deployment.yaml"
      match=prefix want="$W/deployment.yaml: not valid TOML: "
      ;;
    pod-opener-commented)
      sed -i '' 's/^\([[:space:]]*\)cat > ~\/\.codex\/config\.toml/\1# cat > ~\/.codex\/config.toml/' "$W/deployment.yaml"
      want="$W/deployment.yaml: 0 Codex config.toml heredocs, want 1"
      ;;
    pod-no-terminator)
      sed -i '' '/^[[:space:]]*CODEXCFG$/d' "$W/deployment.yaml"
      want="$W/deployment.yaml: the Codex config.toml heredoc has no CODEXCFG terminator"
      ;;
    pod-terminator-trailing-space)
      sed -i '' 's/^\([[:space:]]*CODEXCFG\)$/\1 /' "$W/deployment.yaml"
      want="$W/deployment.yaml: the Codex config.toml heredoc has no CODEXCFG terminator"
      ;;
    pod-terminator-indented)
      sed -i '' 's/^\([[:space:]]*\)CODEXCFG$/\1 CODEXCFG/' "$W/deployment.yaml"
      want="$W/deployment.yaml: the Codex config.toml heredoc has no CODEXCFG terminator"
      ;;
    pod-second-heredoc)
      sed -i '' "s/^\\([[:space:]]*\\)CODEXCFG\$/&\\
\\1cat > ~\\/.codex\\/config.toml <<'CODEXCFG'\\
\\1model = \"m1\"\\
\\1CODEXCFG/" "$W/deployment.yaml"
      want="$W/deployment.yaml: 2 Codex config.toml heredocs, want 1"
      ;;
    pod-trailing-text)
      sed -i '' "s/$pod_model_line/\\1model = \"m1\" invalid/" "$W/deployment.yaml"
      match=prefix want="$W/deployment.yaml: not valid TOML: "
      ;;
    pod-empty-value)
      sed -i '' "s/$pod_model_line/\\1model = \"\"/" "$W/deployment.yaml"
      want="$W/deployment.yaml: no non-empty top-level model string"
      ;;
    pod-unquoted)
      sed -i '' "s/$pod_model_line/\\1model = m1/" "$W/deployment.yaml"
      match=prefix want="$W/deployment.yaml: not valid TOML: "
      ;;
    mac-model-in-table-only)
      sed -i '' '1d' "$W/codex-config.toml"
      want="$W/codex-config.toml: no non-empty top-level model string"
      ;;
    mac-model-in-multiline-string)
      printf 'developer_instructions = """\nmodel = "m1"\n"""\n' >"$W/codex-config.toml"
      want="$W/codex-config.toml: no non-empty top-level model string"
      ;;
    mac-two-models)
      printf 'model = "m1"\n%s' "$(cat "$W/codex-config.toml")" >"$W/codex-config.toml"
      match=prefix want="$W/codex-config.toml: not valid TOML: "
      ;;
    both-unquoted)
      sed -i '' '1s/"m1"/m1/' "$W/codex-config.toml"
      sed -i '' "s/$pod_model_line/\\1model = m1/" "$W/deployment.yaml"
      match=prefix want="$W/codex-config.toml: not valid TOML: "
      ;;
  esac
  expect "model lines $c" --check 1
  has_line "$match" "$want" || bad "model lines $c: no $match line 'sync-agents: $want' in: $out"
done
# Only the chezmoi-init container's command writes the file; an annotation copy does not count.
baseline
COPY=$(printf '%s\n' "cat > ~/.codex/config.toml <<'CODEXCFG'" 'model = "m2"' CODEXCFG) yq -i '.metadata.annotations.copy = strenv(COPY)' "$W/deployment.yaml"
if [ "$(yq '.metadata.annotations.copy' "$W/deployment.yaml" | head -1)" != "cat > ~/.codex/config.toml <<'CODEXCFG'" ]; then bad "annotation copy: opener not stored"; fi
expect "heredoc copy in an annotation" --check 0
baseline
sed -i '' 's/^\([[:space:]]*\)cat > ~\/\.codex\/config\.toml/\1# cat > ~\/.codex\/config.toml/' "$W/deployment.yaml"
COPY=$(printf '%s\n' "cat > ~/.codex/config.toml <<'CODEXCFG'" 'model = "m1"' CODEXCFG) yq -i '.metadata.annotations.copy = strenv(COPY)' "$W/deployment.yaml"
if [ "$(yq '.metadata.annotations.copy' "$W/deployment.yaml" | head -1)" != "cat > ~/.codex/config.toml <<'CODEXCFG'" ]; then bad "annotation copy: opener not stored"; fi
expect "heredoc only in an annotation" --check 1
has_line exact "$W/deployment.yaml: 0 Codex config.toml heredocs, want 1" || bad "heredoc only in an annotation: $out"

# Use the tracked heredoc so a change to its format also exercises pod_fixture.
baseline
sed "s/^\([[:space:]]*model = \)\"[^\"]*\".*\$/\1\"x\" # pinned/" "$REPO_ROOT/apps/claude-telegram/deployment.yaml" >"$W/commented.yaml"
pod_fixture "$W/commented.yaml" "$W/deployment.yaml"
expect "model line with a trailing comment" --check 0
sed -i '' 's/^\([[:space:]]*model = \)"m1"/\1"m2"/' "$W/deployment.yaml"
grep -q '^[[:space:]]*model = "m2" # pinned$' "$W/deployment.yaml" || bad "drift with a trailing comment: the edit lost the comment"
expect "drift with a trailing comment" --check 1
has_line exact "pod Codex model m2 in $W/deployment.yaml differs from m1 in $W/codex-config.toml" ||
  bad "drift with a trailing comment: $out"

for c in config-missing deployment-missing config-unreadable config-not-utf8 deployment-unreadable deployment-not-yaml; do
  baseline
  case $c in
    config-missing) rm "$W/codex-config.toml" && want="cannot read: $W/codex-config.toml" ;;
    deployment-missing) rm "$W/deployment.yaml" && want="cannot read: $W/deployment.yaml" ;;
    config-unreadable) chmod 200 "$W/codex-config.toml" && want="cannot read: $W/codex-config.toml" ;;
    config-not-utf8) printf 'model = "\377"\n' >"$W/codex-config.toml" && want="cannot read: $W/codex-config.toml" ;;
    deployment-unreadable) chmod 200 "$W/deployment.yaml" && want="cannot read: $W/deployment.yaml" ;;
    deployment-not-yaml) printf 'a: [\n' >"$W/deployment.yaml" && want="cannot read: $W/deployment.yaml" ;;
  esac
  expect "model input $c" --check 2
  has_line exact "$want" || bad "model input $c: no line 'sync-agents: $want' in: $out"
done

setup
out=$("$SCRIPT" 2>&1)
code=$?
if [ "$code" -eq 2 ] && [ "$(printf '%s\n' "$out" | tail -1)" = "it was edited from, so --check can tell when the export needs another hand edit." ]; then
  passed=$((passed + 1))
else
  bad "usage: exit $code, last line: $(printf '%s\n' "$out" | tail -1)"
fi

# A failure inside the model check is an internal error, not a finding.
baseline
printf '#!/bin/sh\nexit 1\n' >"$W/bin/python3"
chmod +x "$W/bin/python3"
expect "model check crashes" --check 70
has_line exact "internal error: the Codex model check exited 1" || bad "model check crashes: $out"

# An internal error leaves no staging folder.
for mode in --check --update; do
  baseline
  export RSYNC=$W/bin/fail-rsync
  expect "rsync fails" "$mode" 70
  if [ -n "$(ls -A "$TMPDIR")" ]; then bad "rsync fails $mode: left $(ls -A "$TMPDIR") in TMPDIR"; fi
done

echo "sync-agents tests: $passed passed, $failed failed"
[ "$failed" -eq 0 ]
