#!/usr/bin/env bash
# The fixtures are stored copies of real repo files, so a valid change to a live file cannot break a
# test. Their .fixture suffix keeps the check run on the repo from reading them.
# If an edit matches zero or several places, the case fails, so a test cannot pass on an unedited file.
#
# Usage: test-check-embedded-shell.sh [repo-root]
set -euo pipefail

root=$(cd "${1:-$(git rev-parse --show-toplevel)}" && pwd)
check=$root/scripts/ci/check-embedded-shell.sh
fixtures=$root/scripts/ci/tests/fixtures/embedded-shell
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# If TMPDIR is inside a repo, a case without .git would otherwise find and stage that repo.
export GIT_CEILING_DIRECTORIES=$work

pass=0
fail=0
case_dir=""
drop_after_add=""

# new_repo [path ...]: a git repo holding the named fixtures, by repo path (default: all of them).
new_repo() {
	case_dir=$(mktemp -d "$work/case.XXXXXX")
	git -C "$case_dir" init -q
	local paths=("$@") f
	if [ "${#paths[@]}" -eq 0 ]; then
		mapfile -t paths < <(cd "$fixtures" && find . -name '*.fixture' | sed -e 's|^\./||' -e 's|\.fixture$||')
		wait "$!" || exit
	fi
	for f in "${paths[@]}"; do
		mkdir -p "$case_dir/$(dirname "$f")"
		cp "$fixtures/$f.fixture" "$case_dir/$f"
	done
}

edit() {
	python3 -I -c '
import sys
p, old, new = sys.argv[1:4]
s = open(p).read()
n = s.count(old)
if n != 1:
    sys.exit(f"edit: {old!r} occurs {n} times in {p}")
open(p, "w").write(s.replace(old, new))
' "$case_dir/$1" "$2" "$3"
}

# If drop_after_add names a file, the case deletes it after staging, so git still lists it.
expect() {
	local name=$1 want=$2 needle=$3 path=${4:-$PATH} got out
	git -C "$case_dir" add -A
	if [ -n "${drop_after_add:-}" ]; then
		rm "$case_dir/$drop_after_add"
		drop_after_add=""
	fi
	set +e
	out=$(PATH=$path "$check" "$case_dir" 2>&1)
	got=$?
	set -e
	if [ "$got" -eq "$want" ] && { [ -z "$needle" ] || grep -qF -- "$needle" <<<"$out"; }; then
		pass=$((pass + 1))
		echo "ok   $name"
	else
		fail=$((fail + 1))
		echo "FAIL $name: exit $got (want $want), output:"
		sed 's/^/     /' <<<"$out"
	fi
}

home=apps/homepage/deployment.yaml
trivy=monitoring/configs/trivy-scan/cronjob.yaml
immich=apps/immich/release.yaml
pvc=infrastructure/configs/backup/pvc-backup-cronjob.yaml
obsidian=apps/obsidian/init-script.yaml
mealie=apps/mealie/user-provision-script.yaml
action=.github/actions/install-yq/action.yml
sh_file=scripts/ci/vm-version-check.sh
coredns=infrastructure/coredns/daemonset.yaml
# scripts/analyze-update.sh before 3f73ffd1
incident_line='UPDATE_TYPE=$(echo "$PR_TITLE" | grep -iq "major" && echo "major" || echo "$PR_TITLE" | grep -iq "minor" && echo "minor" || echo "patch")'
home_head=$'            - sh\n            - -c\n            - |\n              set -eu\n'
trivy_sh_line=$'                  rc=0\n'
immich_line='echo "Waiting for Database CRD to create ${DB_DATABASE_NAME}..."'
obsidian_line='echo "Starting CouchDB database initialization..."'
action_line='chmod +x "$HOME/.local/bin/yq"'

new_repo
expect "the real files pass" 0 "checked 9 embedded scripts (6 inline) and 1 shell files"

new_repo
edit "$home" "$home_head" "$home_head"$'              echo "$unset_value"\n'
expect "a warning in an inline sh -c script fails, with its file and path" 1 "::error file=$home::document 0, spec.template.spec.initContainers.0, script line 2:"

new_repo
edit "$home" $'            - -c\n            - |\n              set -eu\n' $'            - -ec\n            - |\n              set -eu\n              echo "$unset_value"\n'
expect "a flag cluster such as -ec still marks the script" 1 "SC2154"

new_repo
edit "$home" $'            - -c\n            - |\n              set -eu\n' $'            - -ce\n            - |\n              set -eu\n              echo "$unset_value"\n'
expect "a flag cluster with c before another option (-ce) still marks the script" 1 "SC2154"

new_repo
edit "$home" $'            - sh\n            - -c\n            - |\n              set -eu\n' $'            - sh\n            - -o\n            - pipefail\n            - -c\n            - |\n              set -eu\n              echo "$unset_value"\n'
expect "an -o value before -c is not read as the script" 1 "SC2154"

new_repo
edit "$trivy" $'              command: ["/bin/sh", "-c"]\n              args:\n' $'              command: ["/bin/sh", "-c"]\n              x-args:\n'
expect "sh -c without a script fails" 1 "runs sh -c without a script"

new_repo
edit "$coredns" 'args: ["-conf", "/etc/coredns/Corefile"]' $'command: ["python3", "-c", "print(1)"]\n          args: ["-conf", "/etc/coredns/Corefile"]'
expect "another program's -c passes" 0 "checked 9 embedded scripts (6 inline)"

add_list() {
	edit "$coredns" '          args: ["-conf", "/etc/coredns/Corefile"]' \
		"          x-test:"$'\n'"            command: $1"$'\n'"          args: [\"-conf\", \"/etc/coredns/Corefile\"]"
}

new_repo
add_list '["/bin/sh", "/scripts/run.sh"]'
expect "a shell that runs a file is not an inline script" 0 "checked 9 embedded scripts (6 inline)"

new_repo
add_list '["/bin/sh", "-c", ""]'
expect "an empty script is a script" 0 "checked 10 embedded scripts (7 inline)"

new_repo
add_list '["bash", "-c", "echo \"$0\"", "bash"]'
expect "the shell name passed as \$0 is not a wrapper" 0 "checked 10 embedded scripts (7 inline)"

new_repo
edit "$coredns" '          args: ["-conf", "/etc/coredns/Corefile"]' $'          x-test:\n            command: /bin/sh\n            args: ["-c", "echo \\"$unset_value\\""]\n          args: ["-conf", "/etc/coredns/Corefile"]'
expect "the check reads a string command as one item" 1 "x-test, script line 1:"

new_repo
edit "$coredns" '          args: ["-conf", "/etc/coredns/Corefile"]' $'          x-test:\n            command: ["/bin/sh", "-c"]\n            args: \'echo "$unset_value"\'\n          args: ["-conf", "/etc/coredns/Corefile"]'
expect "the check reads a string args as one item" 1 "x-test, script line 1:"

new_repo
add_list '["test", "-x", "/bin/sh"]'
expect "a shell path as another program's argument passes" 0 "checked 9 embedded scripts (6 inline)"

new_repo
add_list '["python3", "-c", "import sys", "sh"]'
expect "a -c before a later sh item is not a wrapper" 0 "checked 9 embedded scripts (6 inline)"

new_repo
add_list '["bash", "--rcfile", "/etc/bashrc", "-c", "echo \"$unset_value\""]'
expect "the check reports the script warning after --rcfile FILE" 1 "x-test, script line 1:"

new_repo
edit "$coredns" '          args: ["-conf", "/etc/coredns/Corefile"]' $'          x-test:\n            args: ["-c", "echo hi"]\n          args: ["-conf", "/etc/coredns/Corefile"]'
expect "args that start with -c under no command fail" 1 "x-test starts its args with a shell c option under no command"

new_repo
edit "$coredns" '          args: ["-conf", "/etc/coredns/Corefile"]' $'          x-test:\n            command: []\n            args: ["-ec", "echo hi"]\n          args: ["-conf", "/etc/coredns/Corefile"]'
expect "args that start with -ec under an empty command fail" 1 "x-test starts its args with a shell c option under no command"

new_repo
add_list '["tini", "--", "sh", "/scripts/run.sh", "-c"]'
expect "the check ignores -c after the script path" 0 "checked 9 embedded scripts (6 inline)"

new_repo
add_list '["env", "-u", "sh", "bash", "-c", "echo hi"]'
expect "the check reads every shell item after a wrapper" 1 "x-test has sh or bash with a c option after another program"

new_repo
add_list '["report\t1"]'
expect "the check keeps the record fields if an item holds a tab" 0 "checked 9 embedded scripts (6 inline)"

new_repo
add_list '["tini", "--", "/bin/sh", "-fc", "echo hi"]'
expect "a wrapper before sh -fc fails" 1 "x-test has sh or bash with a c option after another program"

new_repo
printf '%s\n' 'command: [sh, -c, '"'"'echo "$unset_value"'"'"']' >"$case_dir/values.yaml"
expect "a map at the document root keeps its fields" 1 "::error file=values.yaml::document 0, (root), script line 1:"

new_repo
printf '%s\n' 'command: [env, sh, -c, x]' >"$case_dir/values.yaml"
expect "a wrapper at the document root names the file" 1 "::error file=values.yaml::document 0, (root) has sh or bash with a c option after another program"

new_repo
edit "$trivy" "$trivy_sh_line" "$trivy_sh_line"$'                  grep -q x <<<"$HOME"\n'
expect "a here-string in a /bin/sh script carried in args fails as sh" 1 "SC3011"

new_repo
edit "$mealie" $'    #!/bin/bash\n' $'    #!/bin/bash\n    grep -q x <<<"$HOME"\n'
expect "a here-string in a ConfigMap script with a bash shebang passes" 0 ""

new_repo
edit "$obsidian" "    $obsidian_line" "    grep -q x <<<\"\$HOME\""$'\n'"    $obsidian_line"
expect "a here-string in a ConfigMap script with a sh shebang fails" 1 "::error file=$obsidian::document 0, data.init.sh"

new_repo
edit "$obsidian" "  init.sh: |" "  init.bash: |"
edit "$obsidian" "    $obsidian_line" "    grep -q x <<<\"\$HOME\""$'\n'"    $obsidian_line"
expect "a ConfigMap key ending in .bash is read, in its shebang's dialect" 1 "::error file=$obsidian::document 0, data.init.bash"

new_repo
edit "$obsidian" "    $obsidian_line" $'    f() { local x=1; echo "$x"; }\n    f\n'"    $obsidian_line"
expect "local in a sh script passes (SC3043 is off)" 0 ""

new_repo
edit "$immich" "$immich_line" $'echo "$unset_value"\n                  '"$immich_line"
expect "a warning in a HelmRelease values script fails" 1 "::error file=$immich::"

new_repo
edit "$action" "$action_line" $'echo "$unset_value"\n        '"$action_line"
expect "a warning in a composite action step fails" 1 "::error file=$action::document 0, runs.steps.0"

new_repo
edit "$action" "    - shell: bash" "    - shell: pwsh"
expect "a composite step under another shell fails" 1 "runs under shell 'pwsh'"

new_repo
edit "$pvc" $'                  # shellcheck disable=SC2010 # log display only; a name with a newline would only garble this listing\n' ""
expect "the SC2010 directive is what keeps the backup listing clean" 1 "SC2010"

new_repo
edit "$home" "$home_head" "$home_head"$'              true && echo a || echo b && echo c\n'
expect "an and-or elif chain in an embedded script fails" 1 "script line 2: \`A && B || C && D\` is not if/elif"

new_repo
edit "$home" "$home_head" "$home_head"$'              [ -n "$HOME" ] && echo a || echo b\n'
expect "a two-branch and-or passes" 0 ""

new_repo
edit "$sh_file" $'set -euo pipefail\n' $'set -euo pipefail\ntrue && echo a || echo b && echo c\n'
expect "an and-or elif chain in a *.sh file fails" 1 "title=and-or-elif"

new_repo
edit "$sh_file" $'set -euo pipefail\n' $'set -euo pipefail\n'"$incident_line"$'\n'
expect "the 3f73ffd1 incident line fails" 1 "title=and-or-elif"

# expect_line <name> <exit> <needle> <shell lines>: the lines go into a *.sh file under set -e.
expect_line() {
	new_repo
	edit "$sh_file" $'set -euo pipefail\n' $'set -euo pipefail\n'"$4"$'\n'
	expect "$1" "$2" "$3"
}
list='mapfile -t files < <(git ls-files | sort)'
expect_line "mapfile over a command whose failure nobody sees fails" 1 "title=mapfile-hides-failure" "$list"
expect_line "readarray over such a command fails" 1 "title=mapfile-hides-failure" "${list/mapfile/readarray}"
expect_line "a bare wait after mapfile fails: a function in a condition ignores it" 1 "title=mapfile-hides-failure" "$list"$'\nwait "$!"'
expect_line "a wait for another process after mapfile fails" 1 "title=mapfile-hides-failure" "$list"$'\nwait "$pid" || exit'
expect_line "a wait that is not the next command fails" 1 "title=mapfile-hides-failure" "$list"$'\necho "${files[@]}"\nwait "$!" || exit'
expect_line "mapfile with a checked wait passes" 0 "" "$list"$'\nwait "$!" || exit'
expect_line "a wait that throws the failure away with true fails" 1 "title=mapfile-hides-failure" "$list"$'\nwait "$!" || true'
expect_line "a wait that throws the failure away with : fails" 1 "title=mapfile-hides-failure" "$list"$'\nwait "$!" || :'
expect_line "two spaces before true change nothing" 1 "title=mapfile-hides-failure" "$list"$'\nwait "$!" ||  true'
expect_line "find alone fails" 1 "title=mapfile-hides-failure" 'mapfile -t files < <(find . -name x)'
expect_line "a comment may stand before the checked wait" 0 "" "$list"$'\n# why\nwait "$!" || exit 2'
expect_line "mapfile over a list of the shell's own functions passes" 0 "" 'mapfile -t tests < <(compgen -A function t_)'
expect_line "compgen in a pipe fails" 1 "title=mapfile-hides-failure" 'mapfile -t tests < <(compgen -A function t_ | grep x)'
expect_line "a second command on a new line after compgen fails" 1 "title=mapfile-hides-failure" $'mapfile -t tests < <(compgen -A function t_\n  git ls-files)'
expect_line "a redirect with a descriptor fails" 1 "title=mapfile-hides-failure" 'mapfile -t -u 3 files 3< <(git ls-files)'
expect_line "a wait for a later process substitution fails" 1 "title=mapfile-hides-failure" $'mapfile -t files < <(git ls-files) > >(cat)\nwait "$!" || exit'
expect_line "compgen that runs a command fails" 1 "title=mapfile-hides-failure" 'mapfile -t tests < <(compgen -C "git ls-files")'
expect_line "mapfile over a file passes" 0 "" 'mapfile -t files <"$list"'
expect_line "mapfile over a file that also writes to a command passes" 0 "" 'mapfile -t files <"$list" > >(cat)'
new_repo
mkdir "$case_dir/agents"
printf '%s\n' "$list" >"$case_dir/agents/copy.sh"
expect "mapfile in the copied skills passes" 0 ""

group='( set -e; cd "$dir"; make )'
errexit=title=errexit-off-in-condition
expect_line "a set -e group before || fails" 1 "$errexit" "$group || rc=\$?"
expect_line "a set -e group before && fails" 1 "$errexit" "$group && echo ok"
expect_line "a set -e group that if tests fails" 1 "$errexit" "if $group; then echo ok; fi"
expect_line "a set -e group that while tests fails" 1 "$errexit" "while $group; do sleep 1; done"
expect_line "a negated set -e group fails" 1 "$errexit" "! $group"
expect_line "set -euo pipefail in braces before || fails" 1 "$errexit" '{ set -euo pipefail; make; } || echo no'
expect_line "a second space in set  -e changes nothing" 1 "$errexit" '( set  -e; cd "$dir"; make ) || rc=$?'
expect_line "set -u -e before || fails" 1 "$errexit" '( set -u -e; cd "$dir"; make ) || rc=$?'
expect_line "set -o pipefail -o errexit before || fails" 1 "$errexit" '( set -o pipefail -o errexit; make ) || rc=$?'
expect_line "a quoted pipefail before -e fails" 1 "$errexit" "( set -o 'pipefail' -e; make ) || rc=\$?"
expect_line "set +u -uo pipefail -e before || fails" 1 "$errexit" '( set +u -uo pipefail -e; make ) || rc=$?'
expect_line "a tested group with set -uo pipefail only passes" 0 "" '( set -uo pipefail; make ) || rc=$?'
expect_line "set +u -e before || fails" 1 "$errexit" '( set +u -e; make ) || rc=$?'
expect_line "set - -e passes: -e is an argument" 0 "" '( set - -e; make "$@" ) || rc=$?'
expect_line "a function definition in a condition passes" 0 "" 'f() { set -e; make; } && echo defined'
expect_line "set -- -e passes: -e is an argument" 0 "" '( set -- -e; make "$@" ) || rc=$?'
expect_line "a set -e group on its own passes" 0 "" "$group"
expect_line "a set -e group after || passes" 0 "" "[ -d x ] || $group"
expect_line "a tested group without set -e passes" 0 "" '( cd "$dir" && make ) || rc=$?'

for dir in agents node-maintenance; do
	new_repo
	mkdir -p "$case_dir/$dir"
	printf '#!/usr/bin/env bash\n%s\n' "$list" >"$case_dir/$dir/a.sh"
	if [ "$dir" = agents ]; then
		expect "mapfile in the copied skills passes" 0 ""
	else
		expect "mapfile in $dir/ fails" 1 "title=mapfile-hides-failure"
	fi
done

new_repo
drop_after_add=$sh_file
expect "a shell file in git but not in the working tree stops the run" 2 "setup: $sh_file is in git but not in the working tree"

new_repo
edit "$home" "$home_head" "$home_head"$'              echo "x && y || z && w"\n'
expect "an and-or chain inside a string passes" 0 ""

new_repo
edit "$home" $'            - sh\n            - -c\n' $'            - env\n            - sh\n            - -c\n'
expect "a shell behind a wrapper fails, with its file and path" 1 "::error file=$home::document 0, spec.template.spec.initContainers.0 has sh or bash with a c option after another program"

new_repo "$obsidian" "$mealie"
expect "no inline script fails" 1 "found no inline sh -c or bash -c script"

new_repo
edit "$home" "kind: Deployment" $'kind: Deployment\nbad: [unclosed'
expect "a YAML parse error stops the run and names the file" 2 "::error file=$home::yq could not parse"

new_repo
shim=$work/shim
mkdir -p "$shim"
for t in bash env yq shellcheck git base64 mktemp find sort cat wc tr awk seq dirname rm mkdir; do
	ln -sf "$(command -v "$t")" "$shim/$t"
done
# fake_ast_grep <case pattern>: exit 8 if an argument matches the pattern, else run the real ast-grep.
# The check passes extracted scripts by absolute path and repo files by relative path.
fake_ast_grep() {
	# rm first: the link points at the real binary, and a write would go through the link.
	rm -f "$shim/ast-grep"
	printf '#!/bin/sh\nfor a in "$@"; do case "$a" in %s) exit 8 ;; esac; done\nexec %s "$@"\n' \
		"$1" "$(command -v ast-grep)" >"$shim/ast-grep"
	chmod +x "$shim/ast-grep"
}
fake_ast_grep '/*.sh | /*.bash'
expect "an ast-grep error on an extracted script stops the run" 2 "setup: ast-grep exited 8 on document" "$shim"

new_repo
rm -f "$shim/find" "$shim/ast-grep"
ln -s "$(command -v ast-grep)" "$shim/ast-grep"
# No rule at all also returns 2, so find must print one before it fails.
printf '#!/bin/sh\n%s "$@" | head -n 1 | tee "%s"\nexit 1\n' "$(command -v find)" "$work/found" >"$shim/find"
chmod +x "$shim/find"
ln -sf "$(command -v head)" "$shim/head"
ln -sf "$(command -v tee)" "$shim/tee"
expect "a find that fails after the first rule stops the run" 2 "" "$shim"
[ -s "$work/found" ] || {
	fail=$((fail + 1))
	echo "FAIL the find above printed no rule"
}
ln -sf "$(command -v find)" "$shim/find"

new_repo
fake_ast_grep '[!/]*.sh'
expect "an ast-grep error on the *.sh files stops the run" 2 "setup: ast-grep exited 8 on the *.sh files" "$shim"

new_repo
rm -f "$shim/shellcheck" "$shim/ast-grep"
printf '#!/bin/sh\nexit 3\n' >"$shim/shellcheck"
chmod +x "$shim/shellcheck"
ln -s "$(command -v ast-grep)" "$shim/ast-grep"
expect "a shellcheck error stops the run" 2 "setup: shellcheck exited 3" "$shim"

new_repo
rm -f "$shim/shellcheck" "$shim/yq"
ln -s "$(command -v shellcheck)" "$shim/shellcheck"
# The parse check runs yq with the expression `true`; each extraction expression reads document_index.
printf '#!/bin/sh\nfor a in "$@"; do case "$a" in *document_index*) exit 3 ;; esac; done\nexec %s "$@"\n' \
	"$(command -v yq)" >"$shim/yq"
chmod +x "$shim/yq"
expect "a yq error during extraction stops the run" 2 "setup: yq failed on an extraction expression" "$shim"

echo "---- $pass passed, $fail failed ----"
[ "$fail" -eq 0 ]
