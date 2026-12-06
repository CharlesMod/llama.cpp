#!/usr/bin/env bash
# Usage: source.sh <src> <plan-dir> <tag> <head>
# In <src> (upstream checked out at <tag>, full history), fetch the plan's bundle and check out
# easy/<tag>, which must be <head>.
set -euo pipefail
src=$1 tag=$3 head=$4
plan=$(cd "$2" && pwd)
cd "$src"
git config --global --add safe.directory "$PWD" 2>/dev/null || true
git fetch -q "$plan/easy.bundle" "+refs/heads/easy/$tag:refs/heads/easy/$tag"
git -c advice.detachedHead=false checkout -q "easy/$tag"
got=$(git rev-parse HEAD)
if [ "$got" != "$head" ]; then
	echo "easy source: easy/$tag is $got, the plan said $head" >&2
	exit 1
fi
echo "easy source: easy/$tag at ${head:0:12}, build $(git rev-list --count HEAD)"
