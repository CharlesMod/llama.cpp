#!/usr/bin/env bash
# Usage: pr.sh <easyengine-checkout> <plan-dir>
# Moves easyEngine's llama.cpp pin to the release just published: regenerates catalog/catalog.json with
# tools/gencatalog (fork rung <release>, stock rung derived by gencatalog, uv and catalogue version kept),
# runs the offline catalogue tests, and opens (or updates) one rolling PR from branch llama/follow.
# Env: REPO RELEASE TAG PATCHSET EE_REPO RUN_URL GH_TOKEN (push/PR token, also given to gencatalog)
set -euo pipefail
ee=$1 plan=$(cd "$2" && pwd)
say() { echo "easy-follow pr: $*" >&2; }
cd "$ee"
old=$(jq -r '.llama[0].tag' catalog/catalog.json)
ver=$(jq -r '.version' catalog/catalog.json)
uv=$(jq -r '.uv[0].url' catalog/catalog.json | sed -E 's#.*/releases/download/([^/]+)/.*#\1#')
cp catalog/catalog.json "$plan/catalog.old.json"
say "pin $old -> $RELEASE (catalogue version $ver, uv $uv)"
GITHUB_TOKEN=$GH_TOKEN go run ./tools/gencatalog -out catalog/catalog.json -version "$ver" -repo "$REPO" -llama-tag "$RELEASE" -uv-tag "$uv" 2>&1 | tail -40
new=$(jq -r '.llama[0].tag' catalog/catalog.json)
[ "$new" = "$RELEASE" ] || { echo "::error::gencatalog pinned $new, not $RELEASE"; exit 1; }
stock=$(jq -r '.llama[1].tag // "none"' catalog/catalog.json)
ids=$(jq -r '[.llama[0].assets[].id] | join(", ")' catalog/catalog.json)
moved=()
for k in models uv agent_runtime version; do
	[ "$(jq -S ".$k" "$plan/catalog.old.json")" = "$(jq -S ".$k" catalog/catalog.json)" ] || moved+=("$k")
done
set +e
go test ./catalog/... ./tools/gencatalog/... >"$plan/tests.txt" 2>&1; tests=$?
go test ./api/ -run TestMediaAuditMatchesPin >"$plan/audit.txt" 2>&1; audit=$?
set -e

git config user.name "easy-follow"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git switch -q -C llama/follow
git add catalog/catalog.json
git commit -q -m "catalog: pin llama.cpp $RELEASE (stock $stock)" -m "Fork release https://github.com/$REPO/releases/tag/$RELEASE (upstream $TAG + easy patch set $PATCHSET), made by easy-follow: $RUN_URL"
git push -q --force origin llama/follow

body=$plan/pr.md
{
	echo "Moves the llama.cpp pin from \`$old\` to [\`$RELEASE\`](https://github.com/$REPO/releases/tag/$RELEASE) (upstream \`$TAG\` + easy patch set \`$PATCHSET\`); the stock rung is now \`$stock\`."
	echo "Made by [easy-follow]($RUN_URL). This branch is force-updated by each new release; merge the one you want."
	echo
	echo "Fork rung ids: $ids."
	if [ "${#moved[@]}" -gt 0 ]; then
		echo
		echo "**Also moved by gencatalog** (it rebuilds the whole catalogue): ${moved[*]}. Read that part of the diff."
	fi
	echo
	echo "Tests: \`go test ./catalog/... ./tools/gencatalog/...\` $([ "$tests" = 0 ] && echo passed || echo "**FAILED** (tail below)")."
	echo "\`TestMediaAuditMatchesPin\` $([ "$audit" = 0 ] && echo passes || echo "fails, as it should until the media audit is redone for this build (docs/ENGINE.md 7h): then move \`api/media.go\` \`mediaAuditTag\` to \`$RELEASE\`")."
	echo
	echo "Before merging:"
	echo "- [ ] import and load on Poe (P40s): \`easy-engine import-build --id cuda-linux-x64 --tag $RELEASE <dir>\`, a real model, one call; and on any frame whose card is new to the set"
	echo "- [ ] media audit, then \`mediaAuditTag\`"
	echo "- [ ] docs/ENGINE.md lines that name the pin (the gencatalog example, \"Which llama.cpp build\", the media audit build)"
	echo "- [ ] owned flags: compare the new \`llama-server --help\` with \`run/testdata/help-b12651.txt\`"
	echo
	echo "<details><summary>Patch set</summary>"
	echo
	cat "$plan/patches.md"
	echo "</details>"
	if [ "$tests" != 0 ]; then
		echo
		echo '<details><summary>go test tail</summary>'
		echo
		echo '```'
		tail -40 "$plan/tests.txt"
		echo '```'
		echo '</details>'
	fi
} >"$body"
num=$(gh pr list -R "$EE_REPO" --head llama/follow --state open --json number -q '.[0].number // empty')
title="llama: pin $RELEASE"
if [ -n "$num" ]; then
	gh pr edit "$num" -R "$EE_REPO" --title "$title" --body-file "$body" >/dev/null
	say "updated $EE_REPO#$num"
else
	gh pr create -R "$EE_REPO" --base main --head llama/follow --title "$title" --body-file "$body"
fi
[ -z "${GITHUB_STEP_SUMMARY:-}" ] || { echo "### easyEngine"; cat "$body"; } >>"$GITHUB_STEP_SUMMARY"
