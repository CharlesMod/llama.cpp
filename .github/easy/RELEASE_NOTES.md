# llama.cpp b12651 with easy patches

Unsigned community builds of [ggml-org/llama.cpp](https://github.com/ggml-org/llama.cpp) (MIT) tag **b12651** (commit f5e6915c28f10330885fcb9243a93ae98d3115ab) with the patches below, built by GitHub Actions on CharlesMod/llama.cpp. Not an official ggml-org release. The binaries are not code-signed.

Patch set id: `4649c201` (first 8 hex of sha256 over the sorted lines `name<TAB>sha256` of the source patch files)

| Source patch file | sha256 | Here |
|---|---|---|
| cuda-chunk-views.patch | 9cd35d3b88ed32abb54dc09e11d0c23e0213cbeedd83c95c149415a99cd51cc4 | ported (to ggml-backend.cpp, where b12651 plans buffers): a zero-size view never starts a new buffer, so KV views trailing a context are initialized with 256 MiB chunks (fixes the prompt-cache save assert with 2+ slots and a K/V tensor over 256 MiB) |
| cuda-buffer-chunks.patch | 033035fa6c977b8a86b9bb828b61e1899464d7ffe1544dde445ee6e15b9b3ea8 | ported: one CUDA buffer capped at 256 MiB (`GGML_CUDA_MAX_BUFFER_MIB`) |
| cuda-vmm-buffers.patch | ce35bd879db21bb2f7910f73329941d135aab06d9ececde5b8b4b43b87913ff5 | ported: device buffers laid by the driver's VMM, single GPU, on by default (`GGML_CUDA_VMM_BUFFERS=0` turns it off) |
| gemma4-tool-args.patch | 7883f3377301b6121d59c5e51a0ed9047a5935056d4c89141bea577698a6b86a | partly upstream (object keys, #31915); ported: string enums and typed values in Gemma 4 tool arguments |
| pascal-fattn-gemm.patch | b539a1ee4f61c464307fe3f5f807c5b882bbe952eeae8a9aa37f224eb551c775 | new: on NVIDIA cards without fast fp16 or tensor cores (P40, Maxwell), flash attention of a prompt batch at head size 512 (Gemma 4's full-attention layers) as cuBLAS products, S = K^T Q, softmax, O = V P, in token chunks of bounded scratch; `GGML_CUDA_FATTN_GEMM=0` turns it off. Gemma 4 26B-A4B prefill on a P40: +27 % at 4k of depth, +53 % at 16k, +62 % at 32k |
| pascal-iq-mmvq.patch | 069fb902d408b1e4328fc9fd4cdc9e92c482198da56c7a032bbe2d4f68d70269 | new: on Pascal the IQ1/IQ2/IQ3 mat-vec kernels read their grid tables from shared memory, two rows a block, with the byte-sign helpers in plain integer ops. Qwen3.8-27B UD-Q3_K_XL decode on a P40: 14.3 -> 16.2 tokens/s |
| slot-checkpoint.patch | 848b0cd233219849143a0b85784151bdc270e47fedbbf3ad460bab903941a789 | already upstream (#26004: context checkpoints are saved inside the slot file) |
| slot-released-line.patch | e2b2ddc620b2ae9dac6ba87336470c9a82c8322de947b807e2dacdd0f8ce18e8 | ported: the server prints `easy: slot N released, idle` when a slot goes idle |
| sm61-kquant-fp32-scale.patch | b49613265e2047585b59b5ac55b6882c52dbac6ac4dc7dbd497eb1c86cf6e007 | ported (ik_llama.cpp #2876): Q4_K/Q5_K/Q6_K MMQ scale multiply in fp32 on sm_61 |

The Linux CUDA 12.8 build carries native SASS for sm_60 and sm_61 (Tesla P100, P40) beside upstream's default arch set.
