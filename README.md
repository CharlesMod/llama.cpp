# easy/ci: the Hive's llama.cpp build

This branch holds no llama.cpp source. It holds the workflow that keeps the Hive's llama.cpp
(upstream ggml-org/llama.cpp plus the "easy" patch set) on upstream's newest release:

- `.github/workflows/easy-follow.yml`: hourly (from the default branch) and by hand
  (`gh workflow run easy-follow.yml -R CharlesMod/llama.cpp --ref easy/ci -f dry_run=true`).
- `.github/easy/`: the scripts it runs (plan, source, smoke, winmerge, release, pr, issue, mode).

What a run does: find upstream's newest release (`vars.EASY_TRACK`: `release`, the default, follows
upstream's Latest release at its `bNNNNN` build; `build` follows every build), carry the patch set
(the commits of our newest `bN-easyK` release above `bN`, CI-only commits left out) onto it as
`easy/<tag>`, build the backends easyEngine's catalogue names, smoke-test each on its runner,
publish `<tag>-easy<K>` with `SHA256SUMS`, and open one rolling PR in easyEngine moving its pin.
A patch that no longer applies stops the run and opens an issue; nothing is dropped quietly.

Owner, settings, and how to add or drop a patch, cut a release by hand, or roll a frame back:
easyEngine `docs/LLAMA-BUILD.md`.
