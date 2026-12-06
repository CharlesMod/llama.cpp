#!/usr/bin/env bash
# easy-follow plan: decide which upstream build to follow, then carry the easy
# patch set onto it. Never pushes anything; it leaves a git bundle for the
# build jobs and, on a patch that will not apply, an issue body.
#
# Env in:
#   REPO          the fork, owner/name (CharlesMod/llama.cpp)
#   UPSTREAM      upstream, owner/name (default ggml-org/llama.cpp)
#   TRACK         release: upstream's Latest release (v1.x), as the bNNNNN build at its commit (default)
#                 build:   upstream's newest bNNNNN build
#   UP_TAG        follow this upstream build tag (bNNNNN) instead of TRACK
#   PATCHES_FROM  ref in the fork holding the patch set (tag or branch).
#                 Default: branch easy/<tag> if it exists, else our newest bN-easyK release.
#   PATCHES_BASE  the upstream tag PATCHES_FROM sits on (default: the bNNNNN in its name)
#   FORCE         true: go on even when ours is current or an issue is open
#   EVENT         github.event_name (push: carry ours onto its own base, as a check)
#   ISSUE_REPO    where failure issues go (default REPO)
#   WORK          directory for the source repo (made fresh)
#   OUT           directory for outputs: easy.bundle, patches/, notes.md, issue.md
#   GH_TOKEN      token for reads
# Out: key=value lines appended to $GITHUB_OUTPUT (stdout when unset), as they become known.
# Exit: 0 when planned (go=true or go=false), 1 on any failure (issue.md written when it is a patch failure).
set -euo pipefail

: "${REPO:?REPO not set}"
UPSTREAM=${UPSTREAM:-ggml-org/llama.cpp}
TRACK=${TRACK:-release}
UP_TAG=${UP_TAG:-}
PATCHES_FROM=${PATCHES_FROM:-}
PATCHES_BASE=${PATCHES_BASE:-}
FORCE=${FORCE:-false}
EVENT=${EVENT:-workflow_dispatch}
ISSUE_REPO=${ISSUE_REPO:-$REPO}
WORK=${WORK:-$PWD/easy-src}
OUT=${OUT:-$PWD/easy-plan}

mkdir -p "$OUT"
OUT=$(cd "$OUT" && pwd)
outfile=${GITHUB_OUTPUT:-/dev/stdout}
put() { echo "$1=$2" >>"$outfile"; echo "$1=$2" >>"$OUT/plan.env"; }
say() { echo "easy-follow: $*" >&2; }
note() { [ -n "${GITHUB_STEP_SUMMARY:-}" ] && echo "$*" >>"$GITHUB_STEP_SUMMARY"; echo "$*" >>"$OUT/summary.md"; }
die() { say "FAILED: $*"; note "**Failed:** $*"; exit 1; }
num() { local t=${1#b}; echo "${t%%-*}"; }   # b12651-easy3 -> 12651
: >"$OUT/plan.env"; : >"$OUT/summary.md"

case "$TRACK" in release|build) ;; *) die "TRACK must be release or build, not '$TRACK'";; esac
if [ -n "$UP_TAG" ] && ! [[ $UP_TAG =~ ^b[0-9]+$ ]]; then die "upstream_tag must look like b12977, not '$UP_TAG'"; fi

# --- ours: the newest published bN-easyK release in the fork -----------------
ours=$(gh api "repos/$REPO/releases?per_page=100" --paginate -q '.[] | select(.draft|not) | .tag_name' |
	grep -E '^b[0-9]+-easy[0-9]+$' | sed -E 's/^b([0-9]+)-easy([0-9]+)$/\1 \2 &/' |
	sort -k1,1n -k2,2n | tail -1 | cut -d' ' -f3) || true
[ -n "$ours" ] || die "no bN-easyK release in $REPO to carry the patch set from"
put ours "$ours"

# --- upstream: every tag with the commit it names ----------------------------
git ls-remote --tags "https://github.com/$UPSTREAM.git" |
	awk '{r=$2; sub("^refs/tags/","",r); if (r ~ /\^\{\}$/) {sub(/\^\{\}$/,"",r); p[r]=$1} else d[r]=$1}
	     END {for (t in d) print t, (t in p ? p[t] : d[t])}' >"$OUT/upstream-tags.txt"
commit_of() { awk -v t="$1" '$1==t {print $2}' "$OUT/upstream-tags.txt"; }

if [ "$EVENT" = push ] && [ -z "$UP_TAG" ]; then
	# a push to easy/ci checks the plan on a known input: ours carried onto its own base
	UP_TAG=$(grep -oE '^b[0-9]+' <<<"$ours")
	tag=$UP_TAG; why="push: ours onto its own base, a check of the plan"
elif [ -n "$UP_TAG" ]; then
	tag=$UP_TAG; why="asked for $UP_TAG"
elif [ "$TRACK" = build ]; then
	tag=$(gh api "repos/$UPSTREAM/releases?per_page=40" -q '.[] | select(.draft|not) | .tag_name' |
		grep -E '^b[0-9]+$' | sort -t b -k2,2n | tail -1) || true
	why="upstream's newest build"
else
	latest=$(gh api "repos/$UPSTREAM/releases/latest" -q .tag_name)
	if [[ $latest =~ ^b[0-9]+$ ]]; then
		tag=$latest
	else
		lc=$(commit_of "$latest")
		[ -n "$lc" ] || die "upstream's latest release $latest has no tag in git"
		tag=$(awk -v s="$lc" '$2==s && $1 ~ /^b[0-9]+$/ {print $1}' "$OUT/upstream-tags.txt" | sort -t b -k2,2n | tail -1)
		[ -n "$tag" ] || die "upstream's latest release $latest ($lc) has no bNNNNN build tag at its commit; dispatch with upstream_tag"
	fi
	why="upstream's latest release $latest"
fi
[ -n "${tag:-}" ] || die "could not find an upstream build tag ($why)"
upcommit=$(commit_of "$tag")
[ -n "$upcommit" ] || die "upstream has no tag $tag"
put tag "$tag"
put upcommit "$upcommit"
say "ours $ours; target $tag ($why) at $upcommit"

# --- go or not ---------------------------------------------------------------
go=true; reason="$why: $tag; ours: $ours"
if [ -z "$UP_TAG" ] && [ "$FORCE" != true ] && [ "$(num "$tag")" -le "$(num "$ours")" ]; then
	go=false; reason="ours $ours is current ($why is $tag)"
fi
title="[easy-follow] $tag"
if [ "$go" = true ] && [ "$EVENT" = schedule ] && [ "$FORCE" != true ]; then
	open=$(gh issue list -R "$ISSUE_REPO" --state open --search "in:title \"$title\"" --json title \
		-q "[.[] | select(.title | startswith(\"$title\"))] | length" 2>/dev/null || echo 0)
	if [ "${open:-0}" != 0 ]; then go=false; reason="an open issue in $ISSUE_REPO already holds $tag; fix it or dispatch with force"; fi
fi
# a release needs binaries upstream too: the catalogue's stock rung and arm64 ids come from upstream's release
if [ "$go" = true ]; then
	n=$(gh api "repos/$UPSTREAM/releases/tags/$tag" -q '.assets | length' 2>/dev/null || echo 0)
	[ "${n:-0}" -gt 0 ] || die "upstream $tag has no release with binaries (the stock rung needs one); wait or pick another tag"
fi
put go "$go"
put reason "$reason"
note "### Plan"
note "- ours: \`$ours\`; target: \`$tag\` ($why) at \`${upcommit:0:12}\`"
note "- go: **$go** ($reason)"
[ "$go" = true ] || { say "nothing to do: $reason"; exit 0; }
# the smoke tests' model, fetched once here and carried in the plan, so no build runner needs Hugging Face
bash "$(dirname "$0")/smoke.sh" --fetch "$OUT/stories260K.gguf" || die "could not fetch the smoke test model"

# --- the patch set -------------------------------------------------------------
src=$PATCHES_FROM
if [ -z "$src" ]; then
	# a branch easy/<tag> (carried by hand, say) is the set, unless we already released on <tag>
	if [ "$(num "$ours")" -lt "$(num "$tag")" ] &&
		git ls-remote --exit-code --heads "https://github.com/$REPO.git" "refs/heads/easy/$tag" >/dev/null 2>&1; then
		src="easy/$tag"
	else
		src=$ours
	fi
fi
base=${PATCHES_BASE:-$(grep -oE 'b[0-9]+' <<<"$src" | head -1 || true)}
[ -n "$base" ] || die "cannot tell which upstream tag $src sits on; set patches_base"
basecommit=$(commit_of "$base")
[ -n "$basecommit" ] || die "upstream has no tag $base (the base of $src)"
put patches_from "$src"
put base "$base"

srcref=$(git ls-remote "https://github.com/$REPO.git" "refs/tags/$src" "refs/heads/$src" | head -1 | cut -f2)
[ -n "$srcref" ] || die "the fork has no tag or branch '$src'"

rm -rf "$WORK"
git init -q "$WORK"
cd "$WORK"
git config user.name "easy-follow"
git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
git config advice.detachedHead false
git remote add upstream "https://github.com/$UPSTREAM.git"
git remote add origin "https://github.com/$REPO.git"
git fetch -q --no-tags --depth=1 upstream "$upcommit"
[ "$basecommit" = "$upcommit" ] || git fetch -q --no-tags --depth=1 upstream "$basecommit"
git fetch -q --no-tags --depth=100 origin "+$srcref:refs/easy/src"
srccommit=$(git rev-parse "refs/easy/src^{commit}")
git merge-base --is-ancestor "$basecommit" "$srccommit" || die "$src does not sit on upstream $base"
[ -z "$(git rev-list --merges "$basecommit..$srccommit")" ] || die "$src has merge commits above $base; the patch set must be a straight line"
mapfile -t all < <(git rev-list --reverse "$basecommit..$srccommit")
[ "${#all[@]}" -gt 0 ] || die "$src has no commits above $base"
[ "${#all[@]}" -le 60 ] || die "$src has ${#all[@]} commits above $base; that is not a patch set"

patches=(); skipped=()
for c in "${all[@]}"; do
	files=$(git diff-tree --no-commit-id --name-only -r "$c")
	if [ -n "$files" ] && ! grep -qv '^\.github/' <<<"$files"; then skipped+=("$c"); else patches+=("$c"); fi
done
[ "${#patches[@]}" -gt 0 ] || die "$src carries only CI commits above $base"
say "patch set from $src on $base: ${#patches[@]} patches, ${#skipped[@]} CI-only commits not carried"

# --- carry it onto the target ------------------------------------------------------
git checkout -q -b "easy/$tag" "$upcommit"
i=0
for c in "${patches[@]}"; do
	i=$((i + 1))
	subj=$(git log -1 --format=%s "$c")
	# keep the committer of the patch, so carrying a set onto the base it already sits on gives the same shas
	if ! GIT_COMMITTER_NAME=$(git log -1 --format=%cn "$c") GIT_COMMITTER_EMAIL=$(git log -1 --format=%ce "$c") \
		GIT_COMMITTER_DATE=$(git log -1 --format=%cI "$c") git cherry-pick "$c" >"$OUT/pick.log" 2>&1; then
		unmerged=$(git diff --name-only --diff-filter=U)
		if [ -n "$unmerged" ]; then kind="does not apply"; else kind="is empty (upstream may have taken it)"; fi
		put conflict true
		echo "$title: patch $kind" >"$OUT/issue-title.txt"
		{
			echo "The easy patch set could not be carried onto upstream \`$tag\` (\`${upcommit:0:12}\`, $why)."
			echo
			echo "- patch $i of ${#patches[@]}: **$subj** (\`${c:0:12}\` from \`$src\`, which sits on \`$base\`)"
			echo "- it $kind"
			[ -z "$unmerged" ] || echo "- files in conflict: $(tr '\n' ' ' <<<"$unmerged")"
			echo "- run: ${RUN_URL:-local}"
			echo
			echo "Nothing was pushed or published. The fork stays on \`$ours\`."
			echo
			echo "To mend it by hand (easyEngine docs/LLAMA-BUILD.md, \"A patch no longer applies\"): carry the set onto \`$tag\`"
			echo "on a branch \`easy/$tag\`, push it to the fork, and the next run builds it as it is."
			echo
			echo "<details><summary>git cherry-pick</summary>"
			echo
			echo '```'
			head -c 4000 "$OUT/pick.log"
			echo '```'
			echo "</details>"
			if [ -n "$unmerged" ]; then
				echo
				echo "<details><summary>conflict (first 40 KB)</summary>"
				echo
				echo '```diff'
				git diff | head -c 40000
				echo '```'
				echo "</details>"
			fi
		} >"$OUT/issue.md"
		cat "$OUT/issue.md" >&2
		[ -n "${GITHUB_STEP_SUMMARY:-}" ] && cat "$OUT/issue.md" >>"$GITHUB_STEP_SUMMARY"
		git cherry-pick --abort >/dev/null 2>&1 || true
		exit 1
	fi
done
put conflict false

head=$(git rev-parse HEAD)
patchset=$(git diff "$upcommit" "$head" | sha256sum | cut -c1-8)
put head "$head"
put patchset "$patchset"
put count "${#patches[@]}"

# --- release name: K counts our releases over every upstream build (the next number above every
#     bN-easyK release and tag on the fork); a tag of this build left without its release, at this very
#     commit, is finished instead
gh api "repos/$REPO/releases?per_page=100" --paginate -q '.[].tag_name' | grep -E '^b[0-9]+-easy[0-9]+$' >"$OUT/fork-releases.txt" || true
git ls-remote --tags origin 'refs/tags/b*-easy*' |
	awk '{r=$2; sub("^refs/tags/","",r); if (r ~ /\^\{\}$/) {sub(/\^\{\}$/,"",r); p[r]=$1} else d[r]=$1}
	     END {for (t in d) print t, (t in p ? p[t] : d[t])}' | grep -E '^b[0-9]+-easy[0-9]+ ' >"$OUT/fork-tags.txt" || true
resume=$(awk -v h="$head" -v pre="$tag-easy" 'index($1, pre) == 1 && $2 == h {print $1}' "$OUT/fork-tags.txt" |
	while read -r t; do grep -qxF "$t" "$OUT/fork-releases.txt" || echo "$t"; done | head -1)
if [ -n "$resume" ]; then
	release=$resume; put resume true
else
	k=$({ sed -E 's/^b[0-9]+-easy([0-9]+)$/\1/' "$OUT/fork-releases.txt"; sed -E 's/^b[0-9]+-easy([0-9]+) .*/\1/' "$OUT/fork-tags.txt"; } | sort -n | tail -1)
	release="$tag-easy$((${k:-0} + 1))"; put resume false
fi
put release "$release"

# --- what the build jobs and the release need ---------------------------------------
git bundle create -q "$OUT/easy.bundle" "refs/heads/easy/$tag" "^$upcommit"
rm -rf "$OUT/patches"
git format-patch -q -o "$OUT/patches" "$upcommit..$head"
{
	echo "Upstream \`$tag\` (\`${upcommit:0:12}\`) with the easy patch set \`$patchset\`: ${#patches[@]} patches carried from \`$src\` (on \`$base\`)."
	echo
	echo "| # | patch | commit | from | files |"
	echo "|---|---|---|---|---|"
	j=0
	for c in $(git rev-list --reverse "$upcommit..$head"); do
		j=$((j + 1))
		f=$(git diff-tree --no-commit-id --name-only -r "$c" | sed 's/.*/`&`/' | paste -sd' ' -)
		echo "| $j | $(git log -1 --format=%s "$c" | sed 's/|/\\|/g') | \`${c:0:10}\` | \`${patches[$((j - 1))]:0:10}\` | $f |"
	done
	if [ "${#skipped[@]}" -gt 0 ]; then
		echo
		echo "Not carried (CI only; the fork's builds come from \`easy/ci\`):"
		for c in "${skipped[@]}"; do echo "- \`${c:0:10}\` $(git log -1 --format=%s "$c")"; done
	fi
} >"$OUT/patches.md"
note "- patch set \`$patchset\` from \`$src\` (on \`$base\`): ${#patches[@]} patches carried, ${#skipped[@]} CI-only left out; head \`${head:0:12}\`; release would be \`$release\`"
say "planned $release at $head (patch set $patchset)"
