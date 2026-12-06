// Flash attention for long prompts on NVIDIA cards without fast fp16 and without tensor cores
// (Tesla P40 and other sm_61 cards, Maxwell), as cuBLAS matrix products.
//
// There the tile kernel is the only one that handles a prompt batch, and for a head size of 512
// (Gemma 4's full-attention layers) its fp32 Q tile fits 16 columns in a block's 48 KiB of shared
// memory, so every K/V byte is read again for each 16 of the batch's query columns: at 16k of
// context a 512-token batch reaches about a quarter of the card's fp32 rate. Here the same result
// is computed per K/V head and chunk of query tokens as S = K^T Q (f16 inputs, f32 accumulate),
// a masked softmax of S into P (f16), and O = V P (f32 accumulate), written in place. Scratch is
// bounded (about 128 MiB a chunk; past about 87k of context, where a chunk would be under 32
// tokens, the tile kernel keeps the work) whatever the context.

#include "fattn-gemm.cuh"
#include "fattn-common.cuh"
#include "convert.cuh"

#include <cstdlib>

// scratch for S (f32) and P (f16) of one token chunk
#define FATTN_GEMM_BUDGET ((size_t) 128*1024*1024)

// Q (f32, [D, n_tok, n_head], any strides) -> Qh (f16): for the gqa heads of one K/V head, a chunk
// of ct tokens each, laid [D, ct] per head, heads one after another.
static __global__ void fattn_gemm_q_to_f16(
        const char * __restrict__ Q, half * __restrict__ Qh, const int D, const int ct, const int t0, const int n_tok,
        const int h0, const size_t nbq1, const size_t nbq2, const float scale) {
    const int t = blockIdx.x;      // token in the chunk
    const int j = blockIdx.y;      // head of the group
    const float * q = (const float *) (Q + (size_t)(h0 + j)*nbq2 + (size_t)(t0 + t)*nbq1);
    half * o = Qh + ((size_t) j*ct + t)*D;
    const bool valid = t0 + t < n_tok;
    for (int d = threadIdx.x; d < D; d += blockDim.x) {
        o[d] = __float2half(valid ? q[d]*scale : 0.0f);
    }
}

// Ot [Dv, gqa*ct] (head j, token t at column j*ct + t) -> dst [Dv, n_head, n_tok]
static __global__ void fattn_gemm_o_scatter(
        const float * __restrict__ Ot, const float * __restrict__ inv_sum, float * __restrict__ dst, const int Dv, const int ct, const int nh, const int h0, const int t0) {
    const int t = blockIdx.x;
    const int j = blockIdx.y;
    const float * o = Ot + ((size_t) j*ct + t)*Dv;
    float       * d = dst + ((size_t)(t0 + t)*nh + h0 + j)*Dv;
    const float   w = inv_sum[(size_t) j*ct + t];
    for (int i = threadIdx.x; i < Dv; i += blockDim.x) {
        d[i] = o[i]*w;
    }
}

// one block a column (head j, token t) of S (f32, n_kv contiguous): P = exp(S + mask - max) as f16 (largest 1,
// so small weights stay normal f16 numbers) and the column's 1/sum, applied to the output
template <int nthreads>
static __global__ void fattn_gemm_softmax(
        const float * __restrict__ S, half * __restrict__ P, const half * __restrict__ mask, const size_t mask_nb1,
        float * __restrict__ inv_sum, const int n_kv, const int ct, const int t0, const int n_tok) {
    const int t = blockIdx.x;
    const int j = blockIdx.y;
    const float * s = S + ((size_t) j*ct + t)*n_kv;
    half        * p = P + ((size_t) j*ct + t)*n_kv;
    const half  * m = mask ? (const half *) ((const char *) mask + (size_t)(t0 + t)*mask_nb1) : nullptr;

    __shared__ float red[nthreads/32];

    if (t0 + t >= n_tok) {
        for (int i = threadIdx.x; i < n_kv; i += nthreads) {
            p[i] = __float2half(0.0f);
        }
        return;
    }

    // one pass for the max and the sum (online), one to write
    float mx = -INFINITY;
    float sum = 0.0f;
    for (int i = threadIdx.x; i < n_kv; i += nthreads) {
        const float x = s[i] + (m ? __half2float(m[i]) : 0.0f);
        if (x > mx) {
            sum = sum*expf(mx - x) + 1.0f;
            mx  = x;
        } else if (x != -INFINITY) {
            sum += expf(x - mx);
        }
    }
    __shared__ float red_sum[nthreads/32];
#pragma unroll
    for (int off = 16; off > 0; off >>= 1) {
        const float mo = __shfl_xor_sync(0xFFFFFFFF, mx,  off, 32);
        const float so = __shfl_xor_sync(0xFFFFFFFF, sum, off, 32);
        const float mn = fmaxf(mx, mo);
        sum = (mx == -INFINITY ? 0.0f : sum*expf(mx - mn)) + (mo == -INFINITY ? 0.0f : so*expf(mo - mn));
        mx  = mn;
    }
    if (threadIdx.x % 32 == 0) {
        red[threadIdx.x/32]     = mx;
        red_sum[threadIdx.x/32] = sum;
    }
    __syncthreads();
    mx  = -INFINITY;
#pragma unroll
    for (int w = 0; w < nthreads/32; ++w) {
        mx = fmaxf(mx, red[w]);
    }
    sum = 0.0f;
#pragma unroll
    for (int w = 0; w < nthreads/32; ++w) {
        sum += red[w] == -INFINITY ? 0.0f : red_sum[w]*expf(red[w] - mx);
    }
    const float inv = sum > 0.0f ? 1.0f/sum : 0.0f;

    for (int i = threadIdx.x; i < n_kv; i += nthreads) {
        const float x = s[i] + (m ? __half2float(m[i]) : 0.0f);
        p[i] = __float2half(mx == -INFINITY ? 0.0f : expf(x - mx));
    }
    if (threadIdx.x == 0) {
        inv_sum[(size_t) j*ct + t] = inv;
    }
}

bool ggml_cuda_flash_attn_ext_gemm_ok(const int cc, const ggml_tensor * dst) {
    static const bool enabled = [] {
        const char * e = getenv("GGML_CUDA_FATTN_GEMM");
        return !(e && e[0] == '0');
    }();
    if (!enabled) {
        return false;
    }
    const ggml_tensor * Q     = dst->src[0];
    const ggml_tensor * K     = dst->src[1];
    const ggml_tensor * V     = dst->src[2];
    const ggml_tensor * mask  = dst->src[3];
    const ggml_tensor * sinks = dst->src[4];
    const ggml_tensor * kv_rows = dst->src[5];

    // NVIDIA without fast fp16 or tensor cores (Maxwell, sm_61 Pascal)
    if (!GGML_CUDA_CC_IS_NVIDIA(cc) || cc >= GGML_CUDA_CC_VOLTA || fast_fp16_available(cc)) {
        return false;
    }
    float max_bias, logit_softcap;
    memcpy(&max_bias,      (const float *) dst->op_params + 1, sizeof(float));
    memcpy(&logit_softcap, (const float *) dst->op_params + 2, sizeof(float));
    if (max_bias != 0.0f || logit_softcap != 0.0f || sinks || kv_rows || ggml_get_op_params_i32(dst, 4) != 0) {
        return false;
    }
    // the head size where the tile kernel is held to 16 columns a block; a prompt batch, not a decode
    if (Q->ne[0] != 512 || V->ne[0] != 512 || Q->ne[1] < 64) {
        return false;
    }
    // a chunk of at least 32 tokens within the scratch budget, else K/V are read too often to pay
    if ((size_t) K->ne[1]*(Q->ne[2]/K->ne[2])*(sizeof(float) + sizeof(half))*32 > FATTN_GEMM_BUDGET) {
        return false;
    }
    if (!mask || mask->ne[2] != 1 || mask->type != GGML_TYPE_F16) {
        return false;
    }
    if (Q->type != GGML_TYPE_F32 || Q->nb[0] != sizeof(float) || dst->type != GGML_TYPE_F32 || !ggml_is_contiguous(dst)) {
        return false;
    }
    if (Q->ne[2] % K->ne[2] != 0 || K->ne[2] != V->ne[2]) {
        return false;
    }
    if ((K->type != GGML_TYPE_F16 && !ggml_get_to_fp16_nc_cuda(K->type)) || (V->type != GGML_TYPE_F16 && !ggml_get_to_fp16_nc_cuda(V->type))) {
        return false;
    }
    return true;
}

void ggml_cuda_flash_attn_ext_gemm(ggml_backend_cuda_context & ctx, ggml_tensor * dst) {
    const ggml_tensor * Q    = dst->src[0];
    const ggml_tensor * K    = dst->src[1];
    const ggml_tensor * V    = dst->src[2];
    const ggml_tensor * mask = dst->src[3];

    const bool V_is_K_view = V->view_src && (V->view_src == K || (V->view_src == K->view_src && V->view_offs == K->view_offs));

    float scale;
    memcpy(&scale, (const float *) dst->op_params + 0, sizeof(float));

    cudaStream_t stream = ctx.stream();
    cublasHandle_t handle = ctx.cublas_handle();
    CUBLAS_CHECK(cublasSetStream(handle, stream));
    ggml_cuda_pool & pool = ctx.pool();

    // K and V as f16, in the space the graph keeps for it beside dst (as the tile kernel uses it)
    const ggml_cuda_flash_attn_ext_f16_extra_data f16_extra = ggml_cuda_flash_attn_ext_get_f16_extra_data(dst, true, true);

    auto as_f16 = [&](const ggml_tensor * T, uintptr_t space, size_t nb[4]) -> const half * {
        nb[1] = T->nb[1]; nb[2] = T->nb[2]; nb[3] = T->nb[3];
        if (T->type == GGML_TYPE_F16) {
            return (const half *) T->data;
        }
        const size_t ts = ggml_type_size(T->type);
        GGML_ASSERT(space != 0 && T->nb[0] == ts);
        half * out = (half *) space;
        to_fp16_nc_cuda_t to_fp16 = ggml_get_to_fp16_nc_cuda(T->type);
        to_fp16(T->data, out, T->ne[0], T->ne[1], T->ne[2], T->ne[3], T->nb[1]/ts, T->nb[2]/ts, T->nb[3]/ts, stream);
        nb[1] = T->ne[0]*sizeof(half);
        nb[2] = T->ne[1]*nb[1];
        nb[3] = T->ne[2]*nb[2];
        return out;
    };
    size_t nbk[4], nbv[4];
    const half * K16 = as_f16(K, f16_extra.K, nbk);
    const half * V16;
    if (V_is_K_view && V->type != GGML_TYPE_F16) {
        V16 = K16; nbv[1] = nbk[1]; nbv[2] = nbk[2]; nbv[3] = nbk[3];
    } else {
        V16 = as_f16(V, f16_extra.V, nbv);
    }

    const int D     = Q->ne[0];
    const int Dv    = V->ne[0];
    const int n_tok = Q->ne[1];
    const int nh    = Q->ne[2];
    const int nhk   = K->ne[2];
    const int gqa   = nh / nhk;
    const int n_kv  = K->ne[1];

    // the token chunk: S (f32) and P (f16) of the gqa heads stay within about 128 MiB
    const size_t budget = FATTN_GEMM_BUDGET;
    int ct = (int) (budget / ((size_t) n_kv*gqa*(sizeof(float) + sizeof(half))));
    ct = std::max(1, std::min(ct, n_tok));
    const int nchunks = (n_tok + ct - 1) / ct;
    ct = (n_tok + nchunks - 1) / nchunks; // chunks of even size: the last is not mostly padding

    ggml_cuda_pool_alloc<half>  Qh(pool, (size_t) gqa*ct*D);
    ggml_cuda_pool_alloc<float> S (pool, (size_t) gqa*ct*n_kv);
    ggml_cuda_pool_alloc<half>  P (pool, (size_t) gqa*ct*n_kv);
    ggml_cuda_pool_alloc<float> Ot(pool, (size_t) gqa*ct*Dv);
    ggml_cuda_pool_alloc<float> Is(pool, (size_t) gqa*ct);

    const float one = 1.0f, zero = 0.0f;
    float * out = (float *) dst->data;

    for (int64_t i3 = 0; i3 < Q->ne[3]; ++i3) {
        const char * Q3 = (const char *) Q->data + i3*Q->nb[3];
        const half * K3 = (const half *) ((const char *) K16 + (K->ne[3] > 1 ? i3 : 0)*nbk[3]);
        const half * V3 = (const half *) ((const char *) V16 + (V->ne[3] > 1 ? i3 : 0)*nbv[3]);
        const half * M3 = (const half *) ((const char *) mask->data + (mask->ne[3] > 1 ? i3 : 0)*mask->nb[3]);
        float      * O3 = out + i3*((size_t) Dv*nh*n_tok);

        for (int hk = 0; hk < nhk; ++hk) {
            const half * Kh = (const half *) ((const char *) K3 + hk*nbk[2]);
            const half * Vh = (const half *) ((const char *) V3 + hk*nbv[2]);
            for (int t0 = 0; t0 < n_tok; t0 += ct) {
                const int cn = std::min(ct, n_tok - t0);

                // the gqa heads' chunks side by side, [D, gqa*ct] (tokens past the batch are zeros)
                fattn_gemm_q_to_f16<<<dim3(ct, gqa), 128, 0, stream>>>(Q3, Qh.get(), D, ct, t0, n_tok, hk*gqa, Q->nb[1], Q->nb[2], scale);
                CUDA_CHECK(cudaGetLastError());

                // S [n_kv, gqa*ct] = K_h^T [n_kv, D] . Qh [D, gqa*ct]: one product, K read once
                CUBLAS_CHECK(cublasGemmEx(handle, CUBLAS_OP_T, CUBLAS_OP_N,
                    n_kv, gqa*ct, D,
                    &one, Kh,       CUDA_R_16F, (int) (nbk[1]/sizeof(half)),
                          Qh.get(), CUDA_R_16F, D,
                    &zero, S.get(), CUDA_R_32F, n_kv,
                    CUBLAS_COMPUTE_32F, CUBLAS_GEMM_DEFAULT));

                fattn_gemm_softmax<256><<<dim3(cn, gqa), 256, 0, stream>>>(S.get(), P.get(), M3 + 0, mask->nb[1], Is.get(), n_kv, ct, t0, n_tok);
                CUDA_CHECK(cudaGetLastError());

                // Ot [Dv, gqa*ct] = V_h [Dv, n_kv] . P [n_kv, gqa*ct]: one product, V read once
                CUBLAS_CHECK(cublasGemmEx(handle, CUBLAS_OP_N, CUBLAS_OP_N,
                    Dv, gqa*ct, n_kv,
                    &one, Vh,      CUDA_R_16F, (int) (nbv[1]/sizeof(half)),
                          P.get(), CUDA_R_16F, n_kv,
                    &zero, Ot.get(), CUDA_R_32F, Dv,
                    CUBLAS_COMPUTE_32F, CUBLAS_GEMM_DEFAULT));

                // to dst[d, hk*gqa + j, t0 + t]
                fattn_gemm_o_scatter<<<dim3(cn, gqa), 128, 0, stream>>>(Ot.get(), Is.get(), O3, Dv, ct, nh, hk*gqa, t0);
                CUDA_CHECK(cudaGetLastError());
            }
        }
    }
}
