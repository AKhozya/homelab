#!/usr/bin/env bash
# Lints the shell that YAML files in git carry, which the *.sh shellcheck step never reads:
#
# | Source | Script | Dialect |
# |---|---|---|
# | a command/args list whose first item is sh or bash (containers, exec probes, HelmRelease values) | the first operand, if the options include c (-c, -ec, -ce) | the shell's name |
# | a ConfigMap data key ending in .sh or .bash | the value | bash if the shebang names bash, else sh |
# | a composite action step | run | its shell |
#
# Each script gets shellcheck at the threshold of the *.sh step (-S warning) in its dialect. SC3043
# (local in sh) is off: dash, busybox ash and bash, the /bin/sh of the images here, all have local.
# The ast-grep rules in scripts/ci/ast-grep/ run over the same scripts and over every *.sh and
# *.bash file in git, which is the scope of the *.sh shellcheck step. A rule can leave out paths with `ignores`.
#
# YAML skipped: agents/ (a copy of skills from another repo), node-maintenance/ansible/ (ansible
# shell tasks hold Jinja), .github/workflows/ (actionlint lints them), objects a Helm chart renders.
# Two invocations are errors, because this check would not read their script:
#
# | Invocation | Limit |
# |---|---|
# | sh or bash with a c option after another program (tini -- sh -c) | every later item named sh or bash counts, because the check does not know each wrapper's own options (env -u sh bash -c). So a program that only takes sh -c as data, such as printf '%s\n' sh -c, also fails |
# | args that start with a c option under an absent or empty command, so the image entrypoint runs them | the first arg must be -c alone or combined with any of a, e, u, v or x. CoreDNS passes -conf, which sh would also read as a cluster, to a program that is not a shell. So args: [-o, pipefail, -c, ...] or [-fc, ...] under no command pass unread |
#
# yq prints an output that starts from a constant or a variable even after select() drops the
# document (probed on v4.54.3), so each output line starts from the node's path or a field. yq also
# decodes backslash escapes in its string literals (\b becomes a backspace), so the regexes avoid them.
#
# Usage: check-embedded-shell.sh [repo-root]
# Exit 0 if clean, 1 on a finding, an unsupported invocation or no inline script found, 2 on a setup error.
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
rules_dir="$here/ast-grep"
root=${1:-$(git rev-parse --show-toplevel)}
cd "$root"

for tool in yq shellcheck ast-grep; do
	command -v "$tool" >/dev/null || {
		echo "setup: $tool required" >&2
		exit 2
	}
done
mapfile -t rules < <(find "$rules_dir" -maxdepth 1 -name '*.yml' | sort)
wait "$!" || exit 2
[ "${#rules[@]}" -gt 0 ] || {
	echo "setup: no ast-grep rules in $rules_dir" >&2
	exit 2
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Files, not process substitution, so a failed listing stops the run instead of yielding a short list.
if ! git ls-files -z -- '*.yaml' '*.yml' ':!agents' ':!node-maintenance/ansible' ':!.github/workflows' >"$work/yaml.lst" ||
	! git ls-files -z -- '*.sh' '*.bash' >"$work/sh.lst"; then
	echo "setup: git ls-files failed" >&2
	exit 2
fi
mapfile -d '' files <"$work/yaml.lst"
mapfile -d '' shell_files <"$work/sh.lst"
[ "${#files[@]}" -gt 0 ] || {
	echo "setup: git ls-files found no YAML" >&2
	exit 2
}
# ast-grep exits 0 for a path that does not exist, so a file deleted but not staged would pass unread.
for f in "${shell_files[@]}"; do
	[ -f "$f" ] || {
		echo "setup: $f is in git but not in the working tree" >&2
		exit 2
	}
done

if ! yq e 'true' "${files[@]}" >/dev/null 2>&1; then
	for f in "${files[@]}"; do
		if ! err=$(yq e 'true' "$f" 2>&1 >/dev/null); then
			echo "::error file=$f::yq could not parse the file: ${err%%$'\n'*}"
		fi
	done
	exit 2
fi

# One record per command/args list: path, document index, file, sh, bash or other for the first item, 1 if
# the args start with a short c cluster under an absent or empty command, then each later item as
# base64 with an x prefix, so an empty item keeps its tab field.
list_expr='filename as $f | document_index as $d |
.. | select(tag == "!!map" and ([.command, .args] | any_c(tag == "!!seq" or tag == "!!str"))) |
[((.command | if tag == "!!str" then [.] else (. // []) end) +
  (.args | if tag == "!!str" then [.] else (. // []) end))[] | tostring] as $s |
select(($s | length) > 0) |
# read drops a leading tab, so an empty root path would shift every field.
(path | join(".") | sub("^$"; "(root)")) + "\t" + ($d | tostring) + "\t" + $f + "\t" +
($s[0] | sub(".*/"; "") | select(. == "sh" or . == "bash") // "other") + "\t" +
(if (.command | tag) != "!!str" and ((.command // []) | length) == 0 and ($s[0] | test("^-[aeuvx]*c[aeuvx]*$"))
 then "1" else "0" end) + "\t" +
([$s[1:][] | "x" + (. | @base64)] | join("\t"))'

configmap_expr='filename as $f | document_index as $d |
select(.kind == "ConfigMap") | (.data // {}) | to_entries[] | select(.key | test("[.](sh|bash)$")) |
(.key | "data." + .) + "\t" + ($d | tostring) + "\t" + $f + "\t" +
(if (.value | test("^#![^\n]*bash")) then "bash" else "sh" end) + "\t" + (.value | @base64)'

composite_expr='filename as $f | document_index as $d |
select(.runs.using == "composite") | .runs.steps[] | select(has("run")) |
(path | join(".")) + "\t" + ($d | tostring) + "\t" + $f + "\t" + (.shell // "") + "\t" + (.run | @base64)'

actions=()
for f in "${files[@]}"; do
	case "$f" in .github/actions/*/action.yml | .github/actions/*/action.yaml) actions+=("$f") ;; esac
done

run_yq() {
	local out=$1 expr=$2
	shift 2
	yq e -N "$expr" "$@" >"$out" || {
		echo "setup: yq failed on an extraction expression" >&2
		exit 2
	}
}
run_yq "$work/lists.tsv" "$list_expr" "${files[@]}"
run_yq "$work/configmap.tsv" "$configmap_expr" "${files[@]}"
: >"$work/composite.tsv"
if [ "${#actions[@]}" -gt 0 ]; then
	run_yq "$work/composite.tsv" "$composite_expr" "${actions[@]}"
fi

status=0

# A script file N.<dialect> keeps the extension ast-grep uses to pick its language.
mkdir "$work/scripts"
n=0
inline_count=0
declare -a origin dialect

# parse_opts <index>: reads enc from <index> the way sh and bash read their options. Sets opt_end
# to the index of the first operand and cflag to 1 if an option cluster holds c. -o, -O, --rcfile
# and --init-file take the next item as their value.
parse_opts() {
	local item
	opt_end=$1
	cflag=0
	while [ "$opt_end" -lt "${#enc[@]}" ]; do
		item=$(printf '%s' "${enc[opt_end]#x}" | base64 -d)
		case "$item" in
		--)
			opt_end=$((opt_end + 1))
			return
			;;
		--rcfile | --init-file) opt_end=$((opt_end + 2)) ;;
		--*) opt_end=$((opt_end + 1)) ;;
		[-+]*[oO]*)
			[[ "$item" != -*c* ]] || cflag=1
			opt_end=$((opt_end + 2))
			;;
		[-+]?*)
			[[ "$item" != -*c* ]] || cflag=1
			opt_end=$((opt_end + 1))
			;;
		*) return ;;
		esac
	done
}

while IFS=$'\t' read -r ypath doc file exe argsonly rest; do
	enc=()
	[ -z "$rest" ] || IFS=$'\t' read -r -a enc <<<"$rest"
	if [ "$exe" != sh ] && [ "$exe" != bash ]; then
		if [ "$argsonly" = 1 ]; then
			echo "::error file=$file::document $doc, $ypath starts its args with a shell c option under no command; set command to the image's executable so this check knows whether a shell reads them"
			status=1
			continue
		fi
		for ((k = 0; k < ${#enc[@]}; k++)); do
			item=$(printf '%s' "${enc[k]#x}" | base64 -d)
			case "${item##*/}" in
			sh | bash)
				parse_opts $((k + 1))
				if [ "$cflag" -eq 1 ]; then
					echo "::error file=$file::document $doc, $ypath has sh or bash with a c option after another program. If that program starts the shell, call the shell first so this check reads its script"
					status=1
					break
				fi
				;;
			esac
		done
		continue
	fi
	parse_opts 0
	[ "$cflag" -eq 1 ] || continue
	if [ "$opt_end" -ge "${#enc[@]}" ]; then
		echo "::error file=$file::document $doc, $ypath runs $exe -c without a script"
		status=1
		continue
	fi
	n=$((n + 1))
	inline_count=$((inline_count + 1))
	origin[n]="document $doc, $ypath"
	dialect[n]=$exe
	printf '%s' "${enc[opt_end]#x}" | base64 -d >"$work/scripts/$n.$exe"
	printf '%s\n' "$file" >"$work/scripts/$n.file"
done <"$work/lists.tsv"

if [ "$inline_count" -eq 0 ]; then
	echo "::error::found no inline sh -c or bash -c script; the extraction is broken"
	status=1
fi

cat "$work/configmap.tsv" "$work/composite.tsv" >"$work/records.tsv"
# Each record: path, document index, file, dialect, base64 body.
while IFS=$'\t' read -r ypath doc file shell b64; do
	case "$shell" in
	sh | bash) ;;
	*)
		echo "::error file=$file::$ypath runs under shell '$shell', which this check cannot lint"
		status=1
		continue
		;;
	esac
	n=$((n + 1))
	origin[n]="document $doc, $ypath"
	dialect[n]=$shell
	printf '%s' "$b64" | base64 -d >"$work/scripts/$n.$shell"
	printf '%s\n' "$file" >"$work/scripts/$n.file"
done <"$work/records.tsv"

for ((i = 1; i <= n; i++)); do
	script="$work/scripts/$i.${dialect[i]}"
	file=$(cat "$work/scripts/$i.file")
	rc=0
	out=$(shellcheck -S warning -e SC3043 -s "${dialect[i]}" -f gcc "$script" 2>&1) || rc=$?
	case "$rc" in
	0) ;;
	1)
		status=1
		while IFS= read -r line; do
			[ -n "$line" ] || continue
			echo "::error file=$file::${origin[i]}, script line ${line#"$script":}"
		done <<<"$out"
		;;
	*)
		echo "setup: shellcheck exited $rc on ${origin[i]}: $out" >&2
		exit 2
		;;
	esac
	for rule in "${rules[@]}"; do
		rc=0
		out=$(ast-grep scan --rule "$rule" --format github "$script" 2>/dev/null) || rc=$?
		case "$rc" in
		0) ;;
		1)
			status=1
			while IFS= read -r line; do
				[[ "$line" =~ ^::error\ file=[^,]*,line=([0-9]+),[^:]*::(.*)$ ]] || continue
				echo "::error file=$file::${origin[i]}, script line ${BASH_REMATCH[1]}: ${BASH_REMATCH[2]}"
			done <<<"$out"
			;;
		*)
			echo "setup: ast-grep exited $rc on ${origin[i]} with rule $rule" >&2
			exit 2
			;;
		esac
	done
done

if [ "${#shell_files[@]}" -gt 0 ]; then
	for rule in "${rules[@]}"; do
		rc=0
		ast-grep scan --rule "$rule" --format github "${shell_files[@]}" 2>/dev/null || rc=$?
		case "$rc" in
		0) ;;
		1) status=1 ;;
		*)
			echo "setup: ast-grep exited $rc on the *.sh files with rule $rule" >&2
			exit 2
			;;
		esac
	done
fi

echo "checked $n embedded scripts ($inline_count inline) and ${#shell_files[@]} shell files"
exit "$status"
