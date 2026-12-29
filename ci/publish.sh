#!/bin/bash
# Create the GitHub releases of a verified run. Called only by the workflow's release job, which
# runs only on a manually dispatched run on main, after every build, reproducibility check and
# smoke test of that run passed.
#
#   publish.sh <assets dir> <tag>...
#
# Environment: GH_TOKEN (contents: write), REPO (owner/name), GITHUB_SHA (the commit built).
# <assets dir> is the manifest job's output: one directory for each planned tag, holding the three
# tarballs, their .sha256 siblings and <tag>-manifest.json.
#
# A published release is never changed. The script
#   1. checks that there is one directory for each tag, with exactly the files of its manifest;
#   2. leaves a tag alone that an earlier attempt of this run published with the same files, and
#      publishes nothing if a tag exists that does not match;
#   3. creates a draft release for every other tag, replacing a draft that an earlier run left, and
#      checks the name, size and SHA-256 digest of all seven files GitHub stored;
#   4. only when all drafts are right, publishes one after the other (never marked "latest"). After
#      each it checks that the tag points at GITHUB_SHA, that GitHub reports the release as
#      immutable, and that every file downloads from its public URL with the right SHA-256.
# Run again after a failure, it continues where it stopped.
set -euo pipefail
export LC_ALL=C
[ $# -ge 2 ] || { echo "usage: $0 <assets dir> <tag>..." >&2; exit 2; }
assets=$1
shift
: "${GH_TOKEN:?}" "${REPO:?}" "${GITHUB_SHA:?}"
fail() { echo "::error::publish: $*" >&2; exit 1; }

# expected <tag>: the files its release must hold, one per line in order: name, size, digest.
# Fails unless the local files are the three platforms' tarballs and checksums of the manifest.
expected() {
  python3 -I - "$assets/$1" "$1" "$GITHUB_SHA" <<'PY'
import hashlib, json, os, sys
d, tag, sha = sys.argv[1:]
manifest = f"{tag}-manifest.json"
m = json.load(open(os.path.join(d, manifest), encoding="utf-8"))
tarballs = [f"{tag.replace('postgres-', 'postgresql-', 1)}-{p}.tar.gz" for p in ("linux-arm64", "linux-x64", "macos-arm64")]
found = {n: open(os.path.join(d, n), "rb").read() for n in sorted(os.listdir(d))}
lines = {n: (n, len(b), "sha256:" + hashlib.sha256(b).hexdigest()) for n, b in found.items()}
listed = {a["name"]: (a["name"], a["size"], "sha256:" + a["sha256"]) for a in m["assets"]}
if (m["tag"], m["commit"]) != (tag, sha) or set(found) != {manifest, *tarballs, *(t + ".sha256" for t in tarballs)} \
        or {**listed, manifest: lines[manifest]} != lines:
    sys.exit(f"publish: {tag}: the files, the manifest and the plan do not agree")
for line in lines.values(): print(*line, sep="\t")
PY
}

# stored <tag> <true|false>: the same lines for what GitHub holds in the draft or the release.
stored() {
  gh api --paginate "repos/$REPO/releases" --jq ".[] | select(.tag_name == \"$1\" and .draft == $2)
    | .assets[] | [.name, (.size | tostring), .digest // \"\"] | @tsv" | sort
}

# commit_of <tag>: the commit it points at, empty if there is no such tag.
commit_of() {
  local refs
  refs=$(git ls-remote --tags "https://github.com/$REPO.git") || return 1
  awk -v ref="refs/tags/$1" '$2 == ref { print $1 }' <<< "$refs"
}

[ "$(ls -A "$assets")" = "$(printf '%s\n' "$@" | sort)" ] || fail "$assets holds $(ls -A "$assets" | tr '\n' ' '), planned: $*"

pending=()
for tag in "$@"; do
  want=$(expected "$tag") || fail "$tag: nothing was published"
  commit=$(commit_of "$tag") || fail "cannot read the tags of $REPO; nothing was published"
  if [ -z "$commit" ]; then
    pending+=("$tag")
  elif [ "$commit" != "$GITHUB_SHA" ] || [ "$(stored "$tag" false)" != "$want" ]; then
    fail "the tag $tag already exists and is not this run's release; nothing was published now"
  fi
done

for tag in ${pending[@]+"${pending[@]}"}; do
  want=$(expected "$tag")
  drafts=$(gh api --paginate "repos/$REPO/releases" --jq ".[] | select(.tag_name == \"$tag\" and .draft) | .id")
  for id in $drafts; do
    echo "publish: deleting the draft $id that an earlier run left for $tag"
    gh api --method DELETE "repos/$REPO/releases/$id"
  done
  notes="Built from $REPO@$GITHUB_SHA by the workflow run that $tag-manifest.json names.

Each tarball has one top-level directory. Verify downloads against the \`.sha256\` files or the manifest.

| Asset | Bytes | SHA-256 |
| --- | ---: | --- |
$(awk -F'\t' '$1 ~ /\.tar\.gz$/ { printf "| `%s` | %s | `%s` |\n", $1, $2, substr($3, 8) }' <<< "$want")"
  echo "publish: creating the draft $tag at $GITHUB_SHA"
  gh release create "$tag" --repo "$REPO" --draft --target "$GITHUB_SHA" --title "$tag" \
    --notes "$notes" --latest=false "$assets/$tag"/*
  [ "$(stored "$tag" true)" = "$want" ] || fail "$tag: the draft does not hold the files of the manifest; no draft was published"
done

for tag in "$@"; do
  case " ${pending[*]-} " in
    *" $tag "*)
      commit=$(commit_of "$tag") || fail "cannot read the tags of $REPO"
      [ -z "$commit" ] || fail "the tag $tag appeared after its draft was made"
      gh release edit "$tag" --repo "$REPO" --draft=false --latest=false ;;
  esac
  commit=$(commit_of "$tag") || fail "cannot read the tags of $REPO"
  [ "$commit" = "$GITHUB_SHA" ] || fail "$tag points at '$commit', not $GITHUB_SHA: investigate before anything downloads it"
  immutable=$(gh api "repos/$REPO/releases/tags/$tag" --jq .immutable)
  [ "$immutable" = true ] || fail "GitHub does not report $tag as immutable: switch on immutable releases (README.md, \"Releases\")"
  want=$(expected "$tag")
  file=$(mktemp)
  while IFS=$'\t' read -r name _ digest; do
    url=https://github.com/$REPO/releases/download/$tag/$name
    curl -q -fsSL --proto '=https' --retry 5 --retry-all-errors -o "$file" "$url"
    got=$(sha256sum < "$file")
    [ "sha256:${got%% *}" = "$digest" ] || fail "$url downloads with sha256 ${got%% *}, not $digest"
  done <<< "$want"
  rm -f "$file"
  echo "publish: published and verified $tag"
done
