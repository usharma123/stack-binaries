#!/bin/bash
# Print what a run of the workflow builds, as a JSON list of targets: postgres-<major>, one for
# each postgres/<major>.env, and valkey.
#
#   plan.sh all
#   plan.sh unpublished          every target whose release tag does not exist yet
#   plan.sh changed              every target that the files changed since HEAD^1 can affect
#   plan.sh <target>...
#
# Environment: REPO (owner/name), read by "unpublished" only.
#
# Fails if a PostgreSQL major other than 17 has no revision. Stack 0.3.1 and older resolve
# "latest" to the highest tag postgres-<major>.<minor> and ignore tags with a revision.
set -euo pipefail
[ $# -ge 1 ] || { echo "usage: $0 all|unpublished|changed|<target>..." >&2; exit 2; }
cd -- "$(dirname -- "$0")/.." > /dev/null
fail() { echo "::error::plan: $*" >&2; exit 1; }

# tag <target>: the tag its release gets.
tag() {
  if [ "$1" = valkey ]; then sed -n 's/^VALKEY_VERSION=/valkey-/p' valkey/build-body.sh; return; fi
  sed -n 's/^PG_VERSION=/postgres-/p; s/^PG_REVISION=\(..*\)/-\1/p' "postgres/${1#postgres-}.env" | tr -d '\n'
}

all=() postgres=()
for env in postgres/[0-9]*.env; do
  major=$(basename "$env" .env)
  case "$(tag "postgres-$major")" in
    postgres-"$major".*-[1-9]* | postgres-17.*) postgres+=("postgres-$major") ;;
    *) fail "$env needs a PG_REVISION of 1 or more" ;;
  esac
done
all=("${postgres[@]}" valkey)

chosen=()
case "$1" in
  all) chosen=("${all[@]}") ;;
  unpublished)
    published=$(git ls-remote --tags "https://github.com/${REPO:?}.git")
    for t in "${all[@]}"; do
      grep -q "refs/tags/$(tag "$t")\$" <<< "$published" || chosen+=("$t")
    done ;;
  changed)
    files=$(git diff --name-only HEAD^1 HEAD)
    while IFS= read -r f; do
      case "$f" in
        ''|*.md|LICENSE|.gitignore|*/compat/*) ;;
        postgres/[0-9]*.env) if [ -f "$f" ]; then chosen+=("postgres-$(basename "$f" .env)"); fi ;;
        postgres/*) chosen+=("${postgres[@]}") ;;
        valkey/*) chosen+=(valkey) ;;
        *) chosen+=("${all[@]}") ;;
      esac
    done <<< "$files" ;;
  *)
    for t in "$@"; do
      case " ${all[*]} " in *" $t "*) chosen+=("$t") ;; *) fail "unknown target '$t' (known: ${all[*]})" ;; esac
    done ;;
esac
list=$(printf '%s\n' ${chosen[@]+"${chosen[@]}"} | jq -Rnc '[inputs | select(. != "")] | unique')
for t in $(jq -r '.[]' <<< "$list"); do echo "plan: $t -> $(tag "$t")" >&2; done
echo "$list"
