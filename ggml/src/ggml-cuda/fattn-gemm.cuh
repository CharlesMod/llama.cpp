#pragma once

#include "common.cuh"

// flash attention as cuBLAS products for prompt batches on NVIDIA without fast fp16 or tensor cores
bool ggml_cuda_flash_attn_ext_gemm_ok(int cc, const ggml_tensor * dst);
void ggml_cuda_flash_attn_ext_gemm(ggml_backend_cuda_context & ctx, ggml_tensor * dst);
