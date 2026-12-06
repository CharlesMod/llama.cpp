#!/usr/bin/env bash
# Usage: smoke.sh <archive> <label> [extra-archive]
#        smoke.sh --fetch <path>   (get the test model to <path> and check it; the plan job does this once)
# Unpacks <archive> (and an extra such as the CUDA runtime, flat beside llama-server, as easyEngine does),
# runs llama-server --version and --list-devices, then loads a tiny model on the CPU and asks one completion.
# Env: SMOKE_LIB (dirs put first on LD_LIBRARY_PATH, e.g. a libcuda stub), RUNNER_TEMP.
# Writes smoke-<label>.md (one table row) in the current directory. Exit 1 on any failure.
set -euo pipefail
MODEL_URL=https://huggingface.co/ggml-org/models/resolve/main/tinyllamas/stories260K.gguf
MODEL_SHA=270cba1bd5109f42d03350f60406024560464db173c0e387d91f0426d3bd256d
# from stdin: sha256sum escapes its line when a path holds a backslash (Windows), which broke the compare
sha() { if command -v sha256sum >/dev/null; then sha256sum <"$1"; else shasum -a 256 <"$1"; fi | cut -d' ' -f1; }
fetch() { curl -fsSL --retry 6 --retry-all-errors --retry-delay 5 -o "$1" "$MODEL_URL" && [ "$(sha "$1")" = "$MODEL_SHA" ]; }
if [ "${1:-}" = --fetch ]; then
	fetch "$2" || { rm -f "$2"; echo "smoke: could not fetch the test model" >&2; exit 1; }
	exit 0
fi
arc=$1 label=$2 extra=${3:-}
here=$PWD
base=${RUNNER_TEMP:-$PWD}
# Windows runners: RUNNER_TEMP is D:\a\_temp; a POSIX form keeps PATH and the like whole
! command -v cygpath >/dev/null 2>&1 || base=$(cygpath -u "$base")
tmp=$base/smoke-$label
rm -rf "$tmp"; mkdir -p "$tmp/x"
die() { echo "::error::smoke $label: $*"; echo "| $label | FAILED: $* | | | |" >"$here/smoke-$label.md"; exit 1; }
unpack() {
	case "$1" in
	*.zip) if command -v unzip >/dev/null; then unzip -q -o "$1" -d "$2"; else 7z x -y -o"$(cygpath -w "$2" 2>/dev/null || echo "$2")" "$1" >/dev/null; fi ;;
	*) tar -xzf "$1" -C "$2" ;;
	esac
}

unpack "$arc" "$tmp/x"
srv=$(find "$tmp/x" -type f \( -name llama-server -o -name llama-server.exe \) | head -1)
[ -n "$srv" ] || die "no llama-server in $(basename "$arc")"
dir=$(dirname "$srv")
if [ -n "$extra" ]; then
	mkdir -p "$tmp/extra"; unpack "$extra" "$tmp/extra"
	find "$tmp/extra" -type f -exec cp {} "$dir/" \;
fi
model=$base/stories260K.gguf
# the plan job fetched it once (easy-plan/); a runner fetches its own only without that
planned=${GITHUB_WORKSPACE:-$PWD}/easy-plan/stories260K.gguf
! command -v cygpath >/dev/null 2>&1 || planned=$(cygpath -u "$planned")
[ -f "$model" ] || [ ! -f "$planned" ] || cp "$planned" "$model"
[ -f "$model" ] || fetch "$model" || die "could not fetch the test model"
[ "$(sha "$model")" = "$MODEL_SHA" ] || { rm -f "$model"; die "test model checksum"; }
export LD_LIBRARY_PATH="${SMOKE_LIB:+$SMOKE_LIB:}$dir${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
export PATH="$dir:$PATH"   # Windows finds DLLs beside the exe anyway; harmless elsewhere

"$srv" --version >"$tmp/version.txt" 2>&1 || { cat "$tmp/version.txt"; die "--version failed"; }
cat "$tmp/version.txt"
version=$(grep -m1 -E '^version:' "$tmp/version.txt" | sed 's/^version: *//' || true)
"$srv" --list-devices >"$tmp/devices.txt" 2>&1 || echo "::warning::smoke $label: --list-devices exited non-zero"
cat "$tmp/devices.txt"
devices=$(grep -E '^ +[A-Za-z]+[0-9]+:' "$tmp/devices.txt" | sed 's/^ *//; s/ (.*//' | paste -sd' ' - || true)
loaded=$(grep -oE 'load_backend: loaded [A-Za-z]+ backend' "$tmp/devices.txt" "$tmp/version.txt" | sed 's/.*loaded //; s/ backend//' | sort -u | paste -sd' ' - || true)

port=$((18080 + RANDOM % 900))
"$srv" -m "$model" --host 127.0.0.1 --port "$port" --device none -ngl 0 -c 512 -np 1 >"$tmp/server.log" 2>&1 &
pid=$!
stop() {
	kill "$pid" 2>/dev/null || true
	case "${OSTYPE:-}" in msys* | cygwin*) taskkill //F //IM llama-server.exe >/dev/null 2>&1 || true ;; esac
	wait "$pid" 2>/dev/null || true
}
ok=
for _ in $(seq 1 120); do
	if curl -fs "http://127.0.0.1:$port/health" >/dev/null 2>&1; then ok=1; break; fi
	kill -0 "$pid" 2>/dev/null || break
	sleep 1
done
if [ -z "$ok" ]; then stop; tail -60 "$tmp/server.log"; die "llama-server never became healthy"; fi
resp=$(curl -fsS -X POST "http://127.0.0.1:$port/completion" -H 'Content-Type: application/json' \
	-d '{"prompt":"Once upon a time","n_predict":16,"temperature":0}') || { stop; tail -60 "$tmp/server.log"; die "completion failed"; }
sleep 1
stop
n=$(grep -oE '"tokens_predicted": *[0-9]+' <<<"$resp" | grep -oE '[0-9]+$' || echo 0)
text=$(sed -n 's/.*"content": *"\([^"]*\)".*/\1/p' <<<"$resp" | head -c 80 | tr -d '|`')
[ "${n:-0}" -gt 0 ] || { tail -60 "$tmp/server.log"; die "no tokens in the completion: $resp"; }
easy=$(grep -oE 'easy: [a-z].*' "$tmp/server.log" | sed 's/[0-9][0-9]*/N/g' | sort -u | paste -sd';' - || true)
[ -n "$easy" ] || echo "::warning::smoke $label: no 'easy:' line in the server log (is the slot-released patch still in the set?)"
echo "smoke $label: version '$version'; devices '$devices'; $n tokens: $text"
echo "| $label | $version | ${devices:-none} ${loaded:+(loaded: $loaded)} | $n tokens: \"$text\" | ${easy:-none} |" >"$here/smoke-$label.md"
