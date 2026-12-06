#!/usr/bin/env bash
# Usage: release.sh <assets-dir> <plan-dir> <src>
# Checks the assets are exactly the set easyEngine's catalogue reads, writes SHA256SUMS and the notes, then
# (DRY=false) pushes the tag <release> (and branch easy/<tag> unless it exists) and creates the release.
# Never publishes over an existing release and never moves a tag.
# Env: REPO TAG UPCOMMIT RELEASE HEAD_SHA PATCHSET DRY RUN_URL CI_SHA TARGETS GH_TOKEN PUSH_TOKEN
set -euo pipefail
assets=$1 plan=$2 src=$3
say() { echo "easy-follow release: $*" >&2; }
die() { echo "::error::$*"; [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "**Failed:** $*" >>"$GITHUB_STEP_SUMMARY"; exit 1; }
R=$RELEASE
declare -A want=(
	[linux-cpu]="llama-$R-bin-ubuntu-x64.tar.gz"
	[linux-vulkan]="llama-$R-bin-ubuntu-vulkan-x64.tar.gz"
	[linux-cuda]="llama-$R-bin-ubuntu-cuda-12.8-x64.tar.gz cudart-llama-$R-bin-ubuntu-cuda-12.8-x64.tar.gz"
	[mac-arm64]="llama-$R-bin-macos-arm64.tar.gz"
	[mac-x64]="llama-$R-bin-macos-x64.tar.gz"
	[win-cpu]="llama-$R-bin-win-cpu-x64.zip"
	[win-vulkan]="llama-$R-bin-win-vulkan-x64.zip"
	[win-cuda12]="llama-$R-bin-win-cuda-12.4-x64.zip cudart-llama-bin-win-cuda-12.4-x64.zip"
	[win-cuda13]="llama-$R-bin-win-cuda-13.5-x64.zip cudart-llama-bin-win-cuda-13.5-x64.zip"
)
expected=()
for t in $(tr ',' ' ' <<<"$TARGETS"); do expected+=(${want[$t]}); done
for f in "${expected[@]}"; do [ -f "$assets/$f" ] || die "missing asset $f"; done
for f in "$assets"/*; do
	b=$(basename "$f")
	printf '%s\n' "${expected[@]}" | grep -qxF "$b" || die "unexpected file $b among the assets"
done
tar -czf "$assets/easy-patches-$R.tar.gz" -C "$plan" patches
(cd "$assets" && sha256sum -- * >SHA256SUMS)
say "assets: $(ls "$assets" | wc -l) files"

notes=$plan/notes.md
{
	echo "llama.cpp upstream [\`$TAG\`](https://github.com/ggml-org/llama.cpp/releases/tag/$TAG) (\`${UPCOMMIT:0:12}\`) with the Hive's easy patch set \`$PATCHSET\`, built by [easy-follow]($RUN_URL) from \`easy/ci\` \`${CI_SHA:0:12}\`."
	echo
	tail -n +3 "$plan/patches.md"   # its first line says what the line above says
	echo
	echo "### Smoke tests (on the build runners, no GPU: \`--version\`, \`--list-devices\`, a tiny model on the CPU)"
	echo
	echo "| build | version | devices | completion | easy lines |"
	echo "|---|---|---|---|---|"
	cat "$plan"/smoke/*.md 2>/dev/null | sort || true
	echo
	echo "CUDA (Linux, 12.8): \`50-virtual;60-real;61-real;61-virtual;70-virtual;75-real;80-virtual;86-real;89-real;90-virtual;120a-real\` (P100/P40, GTX 1650 Ti, RTX 3050, RTX 5080 native). Windows CUDA 12.4 and 13.5: upstream's default sets."
	echo
	echo "Checksums: \`SHA256SUMS\` (sha256sum format). GitHub's per-asset sha256 digests carry the same values; easyEngine's \`tools/gencatalog\` reads those."
	echo "The patch series itself: \`easy-patches-$R.tar.gz\` (git format-patch, apply with \`git am\` on \`$TAG\`)."
} >"$notes"
[ -z "${GITHUB_STEP_SUMMARY:-}" ] || { echo "### Release notes ($R)"; cat "$notes"; } >>"$GITHUB_STEP_SUMMARY"

if gh release view "$R" -R "$REPO" >/dev/null 2>&1; then die "release $R already exists in $REPO: never publish over it"; fi
remote=$(git ls-remote "https://github.com/$REPO.git" "refs/tags/$R" "refs/tags/$R^{}")
tagat=$(awk '$2 ~ /\^\{\}$/ {p=$1} $2 !~ /\^\{\}$/ {d=$1} END {print (p ? p : d)}' <<<"$remote")
[ -z "$tagat" ] || [ "$tagat" = "$HEAD_SHA" ] || die "tag $R exists at $tagat, not $HEAD_SHA: never move a tag"
branch=$(git ls-remote --heads "https://github.com/$REPO.git" "refs/heads/easy/$TAG" | cut -f1)

if [ "$DRY" != false ]; then
	say "dry run: would push tag $R -> ${HEAD_SHA:0:12}${tagat:+ (already there)}"
	if [ -n "$branch" ]; then say "dry run: branch easy/$TAG exists at ${branch:0:12}; left as it is"; else say "dry run: would push branch easy/$TAG -> ${HEAD_SHA:0:12}"; fi
	say "dry run: would create release $R with $(ls "$assets" | wc -l) files"
	[ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "**Dry run:** nothing pushed or published. A real run would tag \`$R\` at \`${HEAD_SHA:0:12}\` and publish $(ls "$assets" | wc -l) files." >>"$GITHUB_STEP_SUMMARY"
	exit 0
fi

refs=()
cd "$src"
git config user.name "easy-follow"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
if [ -z "$tagat" ]; then
	git tag -a "$R" -m "$R: llama.cpp $TAG with the easy patch set $PATCHSET" -m "easy-follow run: $RUN_URL" "$HEAD_SHA"
	refs+=("refs/tags/$R")
fi
[ -n "$branch" ] || refs+=("$HEAD_SHA:refs/heads/easy/$TAG")
if [ "${#refs[@]}" -gt 0 ]; then
	[ -n "${PUSH_TOKEN:-}" ] || die "secret EASY_KEEPER_TOKEN is not set: cannot push ${refs[*]} (push them by hand at ${HEAD_SHA:0:12} and run again)"
	auth=$(printf 'x-access-token:%s' "$PUSH_TOKEN" | base64 | tr -d '\n')
	echo "::add-mask::$auth"
	git -c "http.https://github.com/.extraheader=AUTHORIZATION: basic $auth" push "https://github.com/$REPO.git" "${refs[@]}"
fi
cd - >/dev/null
gh release create "$R" -R "$REPO" --verify-tag --latest --title "$R" --notes-file "$notes" "$assets"/*
# GitHub's digests are what the catalogue pins: they must be ours
gh api "repos/$REPO/releases/tags/$R" -q '.assets[] | select(.name != "SHA256SUMS") | "\(.digest | ltrimstr("sha256:"))  \(.name)"' | sort -k2 >"$plan/digests.txt"
grep -v '  SHA256SUMS$' "$assets/SHA256SUMS" | sort -k2 | diff - "$plan/digests.txt" || die "GitHub's asset digests differ from SHA256SUMS"
say "published $R: https://github.com/$REPO/releases/tag/$R"
[ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "**Published** [\`$R\`](https://github.com/$REPO/releases/tag/$R)." >>"$GITHUB_STEP_SUMMARY"
if [ -z "${PUSH_TOKEN:-}" ]; then
	say "no EASY_KEEPER_TOKEN: the easyEngine PR is not opened; pin_check=$R shows the move"
	[ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "No \`EASY_KEEPER_TOKEN\`: the easyEngine pin PR was not opened. \`-f pin_check=$R\` shows the move." >>"$GITHUB_STEP_SUMMARY"
fi
