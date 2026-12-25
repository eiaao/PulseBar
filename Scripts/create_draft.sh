#!/usr/bin/env bash
# create_draft.sh <tag> <说明文件> <文件>...：建草稿 Release。
# 有文件传不上去就删掉这个 tag 的草稿并失败，重跑时从头再建；不动 tag，不动已发布的版本。
set -euo pipefail
export TAG=$1
notes=$2
shift 2

gh release create "$TAG" --draft --verify-tag --title "PulseBar ${TAG#v}" --notes-file "$notes" -- "$@" && exit 0

echo "::error::Could not create the draft with all its files. Deleting it."
# 不用 gh release delete：它按 tag 找，会先找到已发布的那个。
ids=$(gh api --paginate "repos/$GH_REPO/releases" --jq '.[] | select(.draft and .tag_name == env.TAG) | .id')
for id in $ids; do gh api --method DELETE "repos/$GH_REPO/releases/$id"; done
exit 1
