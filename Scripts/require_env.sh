#!/usr/bin/env bash
# require_env.sh <变量名>...：有没设的就全部列出来，退出码为 1。只写名字，不写值。
set -euo pipefail
missing=()
for name in "$@"; do [ -n "${!name:-}" ] || missing+=("$name"); done
[ ${#missing[@]} -eq 0 ] && exit 0
echo "::error::Missing secrets: ${missing[*]}. See docs/release.md."
exit 1
