#!/usr/bin/env bash
# 发布 VERSION 里写的版本：全部核对通过后打 tag 并推送，剩下的由 Release 工作流做。
# release.sh --check：只核对，不打 tag。
set -euo pipefail
cd "$(dirname "$0")/.."
case "${1:-}" in "" | --check) ;; *) echo "usage: release.sh [--check]" >&2; exit 64 ;; esac

version=$(cat VERSION)
tag="v$version"
problems=()

[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || problems+=("VERSION is not like 1.2.3: $version")
[ -s "docs/releases/$tag.md" ] || problems+=("no release notes: docs/releases/$tag.md")
[ -s Resources/update-public-key.txt ] || problems+=("no update public key: Resources/update-public-key.txt")
[ -s Resources/update-public-key-windows.pem ] || problems+=("no update public key: Resources/update-public-key-windows.pem")
[ -z "$(git status --porcelain)" ] || problems+=("there are uncommitted changes")

git fetch --quiet origin main
commit=$(git rev-parse HEAD)
[ "$commit" = "$(git rev-parse origin/main)" ] || problems+=("HEAD is not origin/main")
[ -z "$(git ls-remote --tags origin "refs/tags/$tag")" ] || problems+=("$tag is already on GitHub; raise VERSION")
newest=$(git ls-remote --tags --refs origin 'v*' | sed 's|.*refs/tags/v||' | sort -V | tail -1)
[ "$(printf '%s\n' "$newest" "$version" | sort -V | tail -1)" = "$version" ] || problems+=("$version is older than v$newest")

ci=$(gh run list --workflow ci.yml --commit "$commit" --event push --limit 1 --json status,conclusion --jq '.[0] | if .status == "completed" then .conclusion else .status end // "not run"')
[ "$ci" = success ] || problems+=("CI on this commit: ${ci:-not run}")

secrets=$(gh secret list --env release --json name --jq '.[].name' 2> /dev/null || true)
for name in $(cat Scripts/release-secrets.txt); do
  grep -qx "$name" <<< "$secrets" || problems+=("no secret in the GitHub environment \"release\": $name")
done

if [ ${#problems[@]} -gt 0 ]; then
  echo "$tag is not ready:"
  printf '  - %s\n' "${problems[@]}"
  exit 1
fi
echo "$tag is ready ($commit)"
[ "${1:-}" != --check ] || exit 0

git tag "$tag"
git push origin "refs/tags/$tag"
echo "Pushed $tag. Next: gh run list --workflow release.yml"
