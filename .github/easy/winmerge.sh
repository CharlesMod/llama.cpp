#!/usr/bin/env bash
# Usage: winmerge.sh <dir> <release>
# In <dir>: put the win-cpu zip's files (llama-server with the UI, ggml-cpu) into each Windows backend zip,
# as upstream's release does, then give every Windows zip its tagged name. Uses 7z (on the Windows runners).
set -euo pipefail
dir=$1 rel=$2
cd "$dir"
cpu=llama-bin-win-cpu-x64.zip
[ -f "$cpu" ] || { echo "winmerge: no $cpu" >&2; exit 1; }
rm -rf cpu-files && mkdir cpu-files
7z x -y -ocpu-files "$cpu" >/dev/null
for z in llama-bin-win-*-x64.zip; do
	[ "$z" != "$cpu" ] || continue
	echo "winmerge: llama-server and ggml-cpu into $z"
	(cd cpu-files && 7z a -y -snl "../$z" ./* >/dev/null)
done
rm -rf cpu-files
for z in llama-bin-win-*.zip; do
	mv -v "$z" "llama-$rel-${z#llama-}"
done
