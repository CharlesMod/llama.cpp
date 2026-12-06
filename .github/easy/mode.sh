#!/usr/bin/env bash
# How this run goes. Env in: EVENT, FOLLOW (vars.EASY_FOLLOW), IN_DRY, IN_TARGETS.
# Out: run (plan at all), build (build jobs), dry, targets (",a,b,")
set -euo pipefail
all="linux-cpu linux-vulkan linux-cuda mac-arm64 mac-x64 win-cpu win-vulkan win-cuda12 win-cuda13"
put() { echo "$1=$2" >>"${GITHUB_OUTPUT:-/dev/stdout}"; }
note() { [ -z "${GITHUB_STEP_SUMMARY:-}" ] || echo "$*" >>"$GITHUB_STEP_SUMMARY"; echo "$*"; }
run=true build=true dry=false t=all
case "$EVENT" in
schedule)
	if [ "${FOLLOW:-}" = off ]; then
		note "vars.EASY_FOLLOW is off: the schedule does nothing."
		run=false build=false dry=true
	fi ;;
workflow_dispatch)
	dry=${IN_DRY:-true}; t=${IN_TARGETS:-all} ;;
push)
	# a change to easy/ci: plan only (and so register the workflow), never build or publish
	build=false dry=true ;;
*)
	note "event $EVENT: nothing to do"; run=false build=false dry=true ;;
esac
t=$(tr ', ' '\n\n' <<<"$t" | sed '/^$/d' | sort -u | paste -sd' ' -)
[ "$t" != all ] || t=$all
for x in $t; do
	grep -qw -- "$x" <<<"$all" || { note "unknown target '$x' (know: $all)"; exit 1; }
done
# the backend zips for Windows are finished (llama-server put in) by the win-cpu job
if grep -qE 'win-(vulkan|cuda12|cuda13)' <<<"$t" && ! grep -qw win-cpu <<<"$t"; then t="$t win-cpu"; fi
if [ "$dry" = false ] && [ "$(tr ' ' '\n' <<<"$t" | sort | paste -sd' ')" != "$(tr ' ' '\n' <<<"$all" | sort | paste -sd' ')" ]; then
	note "a real (not dry) run builds every target: the catalogue needs them all"; exit 1
fi
put run "$run"
put build "$build"
put dry "$dry"
put targets ",$(tr ' ' ',' <<<"$t"),"
note "mode: event $EVENT, run $run, build $build, dry $dry, targets $t"
