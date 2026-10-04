#!/usr/bin/env bash
# Fetch the pinned offline sources into .cache/. Each is read-only input; nothing is vendored.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p .cache
fetch() { # name url commit [branch]
  local name=$1 url=$2 commit=$3 branch=${4:-}
  if [ -d ".cache/$name/.git" ] && [ "$(git -C ".cache/$name" rev-parse HEAD)" = "$commit" ]; then echo "ok   $name @ ${commit:0:8}"; return; fi
  rm -rf ".cache/$name"; git init -q ".cache/$name"; git -C ".cache/$name" remote add origin "$url"
  git -C ".cache/$name" fetch -q --depth 1 origin "$commit" 2>/dev/null || git -C ".cache/$name" fetch -q --depth 50 origin "${branch:-HEAD}"
  git -C ".cache/$name" checkout -q "$commit"; echo "got  $name @ ${commit:0:8}"
}
# E4: chain reads of the Morpho PT-reUSD markets (ISC licence)
fetch wamia https://github.com/HediKharouf0/Wamia f54a161e674126d72f2f8c7d25e498a8882ce955
# E1: Oct 10 Aave replay (PR #11 head)
fetch kaskad https://github.com/mryavascann/kaskad ae1a3e57645b1b9d082a128b441c2d6f85ccf79d refs/pull/11/head
# E1 census + harness (owner's repo, branch evm-migration)
fetch membrane-app https://github.com/The-Membrane/membrane-app 28c674d1 evm-migration
