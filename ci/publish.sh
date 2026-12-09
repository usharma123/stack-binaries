#!/bin/bash
# Create the GitHub release(s) for a verified run. Called only by the workflow's release job,
# which runs only on a manually dispatched run on main, after every build, reproducibility
# check and smoke test of that run passed.
#
#   publish.sh <assets dir> <postgres|valkey|both>
#
# Environment: GH_TOKEN (contents: write), REPO (owner/name), GITHUB_SHA (the commit built).
# <assets dir> is the manifest job's output: one directory per tag (postgres-<ver>,
# valkey-<ver>) holding the tarballs, their .sha256 siblings and <tag>-manifest.json.
#
# Releases are immutable. For each selected tag this script:
#   1. checks every file against the manifest (name, SHA-256, size; nothing extra or missing);
#   2. refuses to continue if the tag exists or any release (draft included) uses it;
#   3. creates a draft release targeting GITHUB_SHA with all files, never replacing an asset;
#   4. checks the draft's assets (names, sizes, and GitHub's SHA-256 digests) against the
#      manifest, and only then publishes it, without marking it "latest";
#   5. checks the tag now points at GITHUB_SHA and downloads every asset from its public URL
#      to compare its SHA-256 with the manifest.
set -euo pipefail
[ $# -eq 2 ] || { echo "usage: $0 <assets dir> <postgres|valkey|both>" >&2; exit 2; }
assets=$1 selection=$2
: "${GH_TOKEN:?}" "${REPO:?}" "${GITHUB_SHA:?}"
fail() { echo "::error::publish: $*" >&2; exit 1; }

case "$selection" in
  postgres) prefixes=(postgres) ;;
  valkey) prefixes=(valkey) ;;
  both) prefixes=(postgres valkey) ;;
  *) fail "unknown selection '$selection'" ;;
esac
[[ "$GITHUB_SHA" =~ ^[0-9a-f]{40}$ ]] || fail "GITHUB_SHA is not a commit"

tags=()
for p in "${prefixes[@]}"; do
  found=()
  for d in "$assets/$p"-*/; do [ -d "$d" ] && found+=("$(basename "$d")"); done
  [ ${#found[@]} = 1 ] || fail "expected one $p-<version> directory in $assets, found ${#found[@]}"
  [[ "${found[0]}" =~ ^(postgres|valkey)-[0-9][0-9A-Za-z.]*$ ]] || fail "bad tag ${found[0]}"
  tags+=("${found[0]}")
done

# verify_files <tag>: the directory holds exactly the manifest's files, each matching.
verify_files() {
  local tag=$1 dir=$assets/$1 manifest=$assets/$1/$1-manifest.json
  python3 -I - "$dir" "$manifest" "$tag" "$GITHUB_SHA" <<'PY'
import hashlib, json, os, sys
d, manifest, tag, sha = sys.argv[1:]
m = json.load(open(manifest, encoding="utf-8"))
problems = []
if m["tag"] != tag: problems.append(f"manifest tag {m['tag']!r}")
if m["commit"] != sha: problems.append(f"manifest commit {m['commit']} is not {sha}")
listed = {a["name"]: a for a in m["assets"]}
present = set(os.listdir(d)) - {os.path.basename(manifest)}
if present != set(listed): problems.append(f"files {sorted(present)} != manifest {sorted(listed)}")
for name, a in listed.items():
    p = os.path.join(d, name)
    if not os.path.isfile(p): continue
    h = hashlib.sha256(open(p, "rb").read()).hexdigest()
    if h != a["sha256"] or os.path.getsize(p) != a["size"]: problems.append(f"{name} does not match the manifest")
for p in problems: print(f"publish: {tag}: {p}", file=sys.stderr)
sys.exit(1 if problems else 0)
PY
}

for tag in "${tags[@]}"; do
  verify_files "$tag" || fail "$tag: the files do not match the manifest"
  if [ -n "$(git ls-remote --tags "https://github.com/$REPO.git" "refs/tags/$tag")" ]; then
    fail "the tag $tag already exists; releases are immutable, so nothing was published"
  fi
  existing=$(gh api --paginate "repos/$REPO/releases" --jq ".[] | select(.tag_name == \"$tag\") | .id")
  [ -z "$existing" ] || fail "a release (possibly a draft) for $tag already exists (id $existing); delete a stale draft by hand"
done

for tag in "${tags[@]}"; do
  dir=$assets/$tag
  manifest=$dir/$tag-manifest.json
  notes=$(mktemp)
  python3 -I - "$manifest" > "$notes" <<'PY'
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
print(f"{m['tool']} {m['version']}, built from {m['repository']}@{m['commit']} by {m['workflow_run']}.")
print()
print("Each tarball has one top-level directory. Verify downloads against the `.sha256` files or the manifest.")
print()
print("| Asset | Bytes | SHA-256 |")
print("| --- | ---: | --- |")
for a in m["assets"]:
    if a["name"].endswith(".tar.gz"):
        print(f"| `{a['name']}` | {a['size']:,} | `{a['sha256']}` |")
PY
  files=()
  while IFS= read -r f; do files+=("$dir/$f"); done < <(ls "$dir")
  echo "publish: creating draft release $tag at $GITHUB_SHA with ${#files[@]} assets"
  gh release create "$tag" --repo "$REPO" --draft --target "$GITHUB_SHA" --title "$tag" \
    --notes-file "$notes" --latest=false "${files[@]}"

  # The draft's assets as GitHub stored them: name, size, digest ("sha256:<hex>" or null).
  stored=$(gh api --paginate "repos/$REPO/releases" \
    --jq ".[] | select(.tag_name == \"$tag\" and .draft) | .assets[] | [.name, (.size|tostring), (.digest // \"\")] | @tsv")
  python3 -I - "$manifest" "$stored" <<'PY' || fail "$tag: the draft's assets do not match the manifest; the draft was left for inspection"
import json, sys
m = json.load(open(sys.argv[1], encoding="utf-8"))
want = {a["name"]: a for a in m["assets"]}
want[m["tag"] + "-manifest.json"] = None
got = {}
for line in sys.argv[2].splitlines():
    name, size, digest = (line.split("\t") + ["", "", ""])[:3]
    got[name] = (int(size), digest)
bad = sorted(set(want) ^ set(got))
for name, a in want.items():
    if a is None or name not in got: continue
    size, digest = got[name]
    if size != a["size"] or (digest and digest != "sha256:" + a["sha256"]):
        bad.append(name)
for name in bad: print(f"publish: {m['tag']}: asset {name} differs or is missing", file=sys.stderr)
sys.exit(1 if bad else 0)
PY
  gh release edit "$tag" --repo "$REPO" --draft=false --latest=false
  echo "publish: published $tag"

  points=$(git ls-remote --tags "https://github.com/$REPO.git" "refs/tags/$tag" | cut -f1)
  [ "$points" = "$GITHUB_SHA" ] || fail "$tag points at '$points', not $GITHUB_SHA: investigate before anything downloads it"
  check=$(mktemp -d)
  python3 -I -c 'import json, sys
for a in json.load(open(sys.argv[1]))["assets"]: print(a["name"], a["sha256"], a["url"])' "$manifest" |
  while read -r name want url; do
    curl -q -fsSL --proto '=https' --retry 5 --retry-all-errors -o "$check/$name" "$url"
    got=$(sha256sum "$check/$name" | cut -d' ' -f1)
    [ "$got" = "$want" ] || fail "$url downloads with sha256 $got, the manifest says $want"
    echo "publish: verified $url"
  done
  rm -rf "$check" "$notes"
done
