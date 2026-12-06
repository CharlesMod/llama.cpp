#!/usr/bin/env bash
# Usage: issue.sh <title> <body-file>    env: ISSUE_REPO, GH_TOKEN
# Opens an issue, or comments on the open one with the same title.
set -uo pipefail
title=$1 body=$2
num=$(gh issue list -R "$ISSUE_REPO" --state open --limit 100 --json number,title 2>/dev/null |
	jq -r --arg t "$title" '[.[] | select(.title == $t)][0].number // empty')
if [ -n "$num" ]; then
	gh issue comment "$num" -R "$ISSUE_REPO" --body-file "$body" && { echo "commented on $ISSUE_REPO#$num"; exit 0; }
else
	url=$(gh issue create -R "$ISSUE_REPO" --title "$title" --body-file "$body" --label easy-follow 2>/dev/null ||
		gh issue create -R "$ISSUE_REPO" --title "$title" --body-file "$body") && { echo "opened $url"; exit 0; }
fi
echo "::error::could not open an issue in $ISSUE_REPO (issues off? token?): $title"
exit 1
