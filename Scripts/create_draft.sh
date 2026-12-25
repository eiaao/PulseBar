#!/usr/bin/env bash
# create_draft.sh <tag> <说明文件> <文件>...：建草稿 Release。
# 先删掉这个 tag 已有的草稿（上次中途超时留下的）再建；有文件传不上去也删掉并失败。不动 tag，不动已发布的版本。
set -euo pipefail
export TAG=$1
notes=$2
shift 2

# 不用 gh release delete：它按 tag 找，会先找到已发布的那个。
delete_drafts() {
  ids=$(gh api --paginate "repos/$GH_REPO/releases" --jq '.[] | select(.draft and .tag_name == env.TAG) | .id')
  for id in $ids; do gh api --method DELETE "repos/$GH_REPO/releases/$id"; done
}

delete_drafts
gh release create "$TAG" --draft --verify-tag --title "PulseBar ${TAG#v}" --notes-file "$notes" -- "$@" && exit 0

echo "::error::Could not create the draft with all its files. Deleting it."
delete_drafts
exit 1
