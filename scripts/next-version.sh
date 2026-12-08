#!/usr/bin/env bash
# Conventional Commits -> next SemVer for the app (and therefore the image).
#   no vX.Y.Z tag yet            -> 1.0.0, release
#   nothing under app/ changed   -> last version, no release
#   type!: / BREAKING CHANGE:    -> major
#   feat:                        -> minor
#   anything else touching app/  -> patch (fix, chore, a base-image digest bump...)
# Prints version=X.Y.Z and release=true|false (also to $GITHUB_OUTPUT when set).
set -euo pipefail

# bump <X.Y.Z> <commit subjects and bodies> -> next version
bump() {
  local major minor patch
  IFS=. read -r major minor patch <<<"$1"
  if grep -qE '^[a-zA-Z]+(\([^)]*\))?!:|^BREAKING[ -]CHANGE:' <<<"$2"; then
    echo "$((major + 1)).0.0"
  elif grep -qE '^feat(\([^)]*\))?:' <<<"$2"; then
    echo "$major.$((minor + 1)).0"
  else
    echo "$major.$minor.$((patch + 1))"
  fi
}

self_test() {
  local failed=0
  check() { # check <expected> <version> <log>
    local got
    got=$(bump "$2" "$3")
    if [ "$got" = "$1" ]; then echo "ok   $2 + '${3%%$'\n'*}' -> $got"
    else echo "FAIL $2 + '$3': expected $1, got $got"; failed=1; fi
  }
  check 1.2.4 1.2.3 "fix: typo"
  check 1.2.4 1.2.3 "chore: tidy"
  check 1.2.4 1.2.3 "fix(deps): bump distroless digest"
  check 1.3.0 1.2.3 "feat: add /metrics"
  check 1.3.0 1.2.3 "feat(api): add /metrics"
  check 1.3.0 1.2.9 $'fix: one\nfeat: two\nchore: three'
  check 2.0.0 1.2.3 "feat!: drop /v1"
  check 2.0.0 1.2.3 "refactor(api)!: rename endpoint"
  check 2.0.0 1.2.3 $'fix: something\n\nBREAKING CHANGE: response is JSON now'
  check 1.2.4 1.2.3 "fix: mention feat: and BREAKING CHANGE: mid-line"
  check 0.1.10 0.1.9 "docs: readme"
  return $failed
}

if [ "${1:-}" = "--self-test" ]; then
  self_test
  exit
fi

last_tag=$(git describe --tags --abbrev=0 --match 'v[0-9]*' 2>/dev/null || true)
if [ -z "$last_tag" ]; then
  version=1.0.0
  release=true
elif ! [[ "$last_tag" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
  echo "error: last tag '$last_tag' is not vX.Y.Z" >&2
  exit 1
elif git diff --quiet "$last_tag" HEAD -- app/; then
  version=${last_tag#v}
  release=false
else
  version=$(bump "${last_tag#v}" "$(git log --format='%s%n%b' "$last_tag"..HEAD -- app/)")
  release=true
fi

echo "version=$version"
echo "release=$release"
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  { echo "version=$version"; echo "release=$release"; } >>"$GITHUB_OUTPUT"
fi
