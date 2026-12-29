#!/bin/bash
# Print what a run of the workflow builds, as a JSON object from target to release tag, such as
# {"postgres-18":"postgres-18.7-1"}. The targets are postgres-<major>, one for each
# postgres/<major>.env, and valkey. Every later stage takes its file names from these tags.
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

# tag <target>: the tag of its release, from the values the recipe itself reads.
tag() (
  PG_VERSION='' PG_REVISION='' VALKEY_VERSION='' VALKEY_REVISION=''
  # shellcheck disable=SC1090,SC1091
  case "$1" in
    valkey) . valkey/version.env; echo "valkey-$VALKEY_VERSION${VALKEY_REVISION:+-$VALKEY_REVISION}" ;;
    *) . "postgres/${1#postgres-}.env"; echo "postgres-$PG_VERSION${PG_REVISION:+-$PG_REVISION}" ;;
  esac
)

postgres=()
for env in postgres/[0-9]*.env; do
  major=$(basename "$env" .env) revision='-[1-9][0-9]*'
  [ "$major" != 17 ] || revision="($revision)?"
  [[ "$(tag "postgres-$major")" =~ ^postgres-$major\.[0-9]+$revision$ ]] || fail "$env gives the tag '$(tag "postgres-$major")'; it needs PG_VERSION=$major.<minor> and a PG_REVISION of 1 or more"
  postgres+=("postgres-$major")
done
[[ "$(tag valkey)" =~ ^valkey-[0-9]+\.[0-9]+\.[0-9]+(-[1-9][0-9]*)?$ ]] || fail "valkey/version.env gives the tag '$(tag valkey)'"
all=("${postgres[@]}" valkey)

chosen=()
case "$1" in
  all) chosen=("${all[@]}") ;;
  unpublished)
    published=$(git ls-remote --tags "https://github.com/${REPO:?}.git" | cut -f2)
    for t in "${all[@]}"; do
      grep -Fxq "refs/tags/$(tag "$t")" <<< "$published" || chosen+=("$t")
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
for t in $(printf '%s\n' ${chosen[@]+"${chosen[@]}"} | sort -u); do
  echo "$t $(tag "$t")"
done | tee /dev/stderr | jq -Rnc '[inputs | split(" ") | {(.[0]): .[1]}] | add // {}'
