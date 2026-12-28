// keytao_sensevoice.cpp
// Derived from QwenAudio/SenseVoice runtime/llama.cpp/funasr-sensevoice/funasr-sensevoice.cpp (MIT).
// Changes from upstream CLI:
// - Zero-copy tensor binding into a caller-owned mmap buffer
// - Pre-resolved layer weight pointers (no per-run string/map lookup, no exit/abort)
// - Reusable ggml backend, graph allocator, and graph metadata buffer across runs
// - Cooperative cancellation checked on every ggml graph node
// - Precomputed Hamming window and Mel filterbank

#include "keytao_sensevoice.h"

#include "ggml.h"
#include "ggml-alloc.h"
#include "ggml-backend.h"
#include "ggml-cpu.h"

#include <atomic>
#include <cmath>
#include <cstdarg>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <exception>
#include <memory>
#include <mutex>
#include <new>
#include <string>
#include <unordered_map>
#include <utility>
#include <vector>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

namespace {

constexpr float LN_EPS = 1e-5f;
constexpr int FS = 16000;
constexpr int WINLEN = 400;
constexpr int SHIFT = 160;
constexpr int NFFT = 512;
constexpr int NBIN = NFFT / 2 + 1;
constexpr int NMEL = 80;
constexpr int LFR_M = 7;
constexpr int LFR_N = 6;
constexpr int FBANK_DIM = LFR_M * NMEL; // 560
constexpr float PREEMPH = 0.97f;
constexpr float LOWF = 20.0f;
constexpr float HIGHF = 8000.0f;
constexpr float ENERGY_FLOOR = 1.1920929e-07f;
constexpr int MAX_ENCODER_FRAMES = 1024;
constexpr size_t GRAPH_META_BYTES = 16 * 1024 * 1024; // ~3 MB used; 16 MB gives >5x margin
constexpr size_t GRAPH_MAX_NODES = 32768;

void silent_ggml_log(enum ggml_log_level /*level*/, const char * /*text*/, void * /*user_data*/) {
}

void install_quiet_ggml_log() {
    static std::once_flag once;
    std::call_once(once, []() {
        ggml_log_set(silent_ggml_log, nullptr);
    });
}

void set_err(char * buf, size_t cap, const char * fmt, ...) {
    if (!buf || cap == 0) {
        return;
    }
    va_list ap;
    va_start(ap, fmt);
    std::vsnprintf(buf, cap, fmt, ap);
    va_end(ap);
}

inline int num_stft_frames(size_t n_samples) {
    return n_samples < static_cast<size_t>(WINLEN)
        ? 0
        : static_cast<int>((n_samples - static_cast<size_t>(WINLEN)) / static_cast<size_t>(SHIFT)) + 1;
}

inline float melf(float f) {
    return 1127.0f * std::logf(1.0f + f / 700.0f);
}

struct FbankTables {
    float win[WINLEN];
    float fb[NMEL][NBIN];

    FbankTables() {
        for (int i = 0; i < WINLEN; ++i) {
            win[i] = 0.54f - 0.46f * std::cosf(2.0f * static_cast<float>(M_PI) * i / (WINLEN - 1));
        }
        const float bw = static_cast<float>(FS) / static_cast<float>(NFFT);
        const float ml = melf(LOWF);
        const float mh = melf(HIGHF);
        const float dm = (mh - ml) / static_cast<float>(NMEL + 1);
        for (int m = 0; m < NMEL; ++m) {
            const float L = ml + m * dm;
            const float C = ml + (m + 1) * dm;
            const float R = ml + (m + 2) * dm;
            for (int k = 0; k < NBIN; ++k) {
                const float mf = melf(bw * k);
                if (mf > L && mf < R) {
                    fb[m][k] = mf <= C ? (mf - L) / (C - L) : (R - mf) / (R - C);
                } else {
                    fb[m][k] = 0.0f;
                }
            }
        }
    }
};

const FbankTables & fbank_tables() {
    static const FbankTables tables;
    return tables;
}

void fftc(float * re, float * im, int n) {
    for (int i = 1, j = 0; i < n; ++i) {
        int b = n >> 1;
        for (; j & b; b >>= 1) {
            j ^= b;
        }
        j ^= b;
        if (i < j) {
            std::swap(re[i], re[j]);
            std::swap(im[i], im[j]);
        }
    }
    for (int len = 2; len <= n; len <<= 1) {
        const double a = -2.0 * M_PI / len;
        const float wr = std::cosf(static_cast<float>(a));
        const float wi = std::sinf(static_cast<float>(a));
        for (int i = 0; i < n; i += len) {
            float cr = 1.0f;
            float ci = 0.0f;
            for (int k = 0; k < len / 2; ++k) {
                const float ur = re[i + k];
                const float ui = im[i + k];
                const float vr = re[i + k + len / 2] * cr - im[i + k + len / 2] * ci;
                const float vi = re[i + k + len / 2] * ci + im[i + k + len / 2] * cr;
                re[i + k] = ur + vr;
                im[i + k] = ui + vi;
                re[i + k + len / 2] = ur - vr;
                im[i + k + len / 2] = ui - vi;
                const float nc = cr * wr - ci * wi;
                ci = cr * wi + ci * wr;
                cr = nc;
            }
        }
    }
}

void compute_fbank_into(
    const int16_t * pcm,
    size_t n_samples,
    std::vector<float> & feat_scratch,
    std::vector<float> & out,
    int & t_out) {
    const int T = num_stft_frames(n_samples);
    if (T < 1) {
        t_out = 0;
        out.clear();
        return;
    }

    const FbankTables & tbl = fbank_tables();
    feat_scratch.resize(static_cast<size_t>(T) * NMEL);

    float re[NFFT];
    float im[NFFT];
    float fr[WINLEN];

    for (int t = 0; t < T; ++t) {
        const int16_t * s = pcm + static_cast<size_t>(t) * SHIFT;
        double mn = 0.0;
        for (int i = 0; i < WINLEN; ++i) {
            mn += static_cast<double>(s[i]);
        }
        mn /= static_cast<double>(WINLEN);
        const float mn_f = static_cast<float>(mn);
        for (int i = 0; i < WINLEN; ++i) {
            fr[i] = static_cast<float>(s[i]) - mn_f;
        }
        for (int i = WINLEN - 1; i > 0; --i) {
            fr[i] -= PREEMPH * fr[i - 1];
        }
        fr[0] -= PREEMPH * fr[0];
        for (int i = 0; i < WINLEN; ++i) {
            re[i] = fr[i] * tbl.win[i];
            im[i] = 0.0f;
        }
        for (int i = WINLEN; i < NFFT; ++i) {
            re[i] = 0.0f;
            im[i] = 0.0f;
        }
        fftc(re, im, NFFT);

        float * dst = feat_scratch.data() + static_cast<size_t>(t) * NMEL;
        for (int m = 0; m < NMEL; ++m) {
            float e = 0.0f;
            const float * fb_m = tbl.fb[m];
            for (int k = 0; k < NBIN; ++k) {
                const float w = fb_m[k];
                if (w > 0.0f) {
                    e += w * (re[k] * re[k] + im[k] * im[k]);
                }
            }
            dst[m] = std::logf(e > ENERGY_FLOOR ? e : ENERGY_FLOOR);
        }
    }

    const int pad = (LFR_M - 1) / 2;
    const int Tl = (T + LFR_N - 1) / LFR_N;
    out.resize(static_cast<size_t>(Tl) * FBANK_DIM);
    for (int i = 0; i < Tl; ++i) {
        for (int j = 0; j < LFR_M; ++j) {
            int src_idx = i * LFR_N + j - pad;
            if (src_idx < 0) {
                src_idx = 0;
            } else if (src_idx >= T) {
                src_idx = T - 1;
            }
            std::memcpy(
                out.data() + static_cast<size_t>(i) * FBANK_DIM + static_cast<size_t>(j) * NMEL,
                feat_scratch.data() + static_cast<size_t>(src_idx) * NMEL,
                NMEL * sizeof(float));
        }
    }
    t_out = Tl;
}

void add_posenc(std::vector<float> & x, int T, int depth) {
    const double inc = std::log(10000.0) / (depth / 2.0 - 1.0);
    for (int t = 0; t < T; ++t) {
        const double pos = static_cast<double>(t + 1);
        for (int i = 0; i < depth / 2; ++i) {
            const double its = std::exp(i * -inc);
            const double st = pos * its;
            x[static_cast<size_t>(t) * depth + i] += static_cast<float>(std::sin(st));
            x[static_cast<size_t>(t) * depth + depth / 2 + i] += static_cast<float>(std::cos(st));
        }
    }
}

struct SanmLayerWeights {
    ggml_tensor * norm1_w = nullptr;
    ggml_tensor * norm1_b = nullptr;
    ggml_tensor * qkv_w = nullptr;
    ggml_tensor * qkv_b = nullptr;
    ggml_tensor * fsmn_w = nullptr;
    ggml_tensor * out_w = nullptr;
    ggml_tensor * out_b = nullptr;
    ggml_tensor * norm2_w = nullptr;
    ggml_tensor * norm2_b = nullptr;
    ggml_tensor * ff1_w = nullptr;
    ggml_tensor * ff1_b = nullptr;
    ggml_tensor * ff2_w = nullptr;
    ggml_tensor * ff2_b = nullptr;
};

struct alignas(64) AlignedBlock {
    uint8_t bytes[64];
};

inline bool is_cancelled(const uint8_t * flag) {
    if (!flag) {
        return false;
    }
#if defined(_MSC_VER)
    return (*reinterpret_cast<const volatile uint8_t *>(flag)) != 0;
#else
    return __atomic_load_n(flag, __ATOMIC_RELAXED) != 0;
#endif
}

bool ggml_cancel_callback(void * data) {
    return is_cancelled(static_cast<const uint8_t *>(data));
}

ggml_tensor * lin(ggml_context * c, ggml_tensor * w, ggml_tensor * b, ggml_tensor * x) {
    ggml_tensor * y = ggml_mul_mat(c, w, x);
    return b ? ggml_add(c, y, b) : y;
}

ggml_tensor * lnorm(ggml_context * c, ggml_tensor * x, ggml_tensor * g, ggml_tensor * b) {
    return ggml_add(c, ggml_mul(c, ggml_norm(c, x, LN_EPS), g), b);
}

ggml_tensor * sanm_attn(
    ggml_context * c,
    const KeytaoSvConfig & cfg,
    const SanmLayerWeights & lw,
    ggml_tensor * x,
    int T) {
    const int D = cfg.output_size;
    const int H = cfg.n_head;
    const int dk = D / H;
    const int K = cfg.kernel_size;

    ggml_tensor * qkv = lin(c, lw.qkv_w, lw.qkv_b, x);
    const size_t nb1 = qkv->nb[1];
    ggml_tensor * q = ggml_cont(c, ggml_view_2d(c, qkv, D, T, nb1, 0));
    ggml_tensor * k = ggml_cont(c, ggml_view_2d(c, qkv, D, T, nb1, static_cast<size_t>(D) * sizeof(float)));
    ggml_tensor * v = ggml_cont(c, ggml_view_2d(c, qkv, D, T, nb1, static_cast<size_t>(2 * D) * sizeof(float)));

    const int pad = (K - 1) / 2;
    ggml_tensor * fk = lw.fsmn_w;
    ggml_tensor * vp = ggml_pad_ext(c, v, 0, 0, pad, pad, 0, 0, 0, 0);
    ggml_tensor * fsmn = v;
    for (int j = 0; j < K; ++j) {
        ggml_tensor * sl = ggml_view_2d(c, vp, D, T, vp->nb[1], static_cast<size_t>(j) * vp->nb[1]);
        ggml_tensor * wj = ggml_view_1d(c, fk, D, static_cast<size_t>(j) * fk->nb[1]);
        fsmn = ggml_add(c, fsmn, ggml_mul(c, ggml_cont(c, sl), wj));
    }

    q = ggml_permute(c, ggml_reshape_3d(c, q, dk, H, T), 0, 2, 1, 3);
    k = ggml_permute(c, ggml_reshape_3d(c, k, dk, H, T), 0, 2, 1, 3);
    ggml_tensor * vh = ggml_cont(c, ggml_permute(c, ggml_reshape_3d(c, v, dk, H, T), 1, 2, 0, 3));
    ggml_tensor * kq = ggml_soft_max(c, ggml_scale(c, ggml_mul_mat(c, k, q), 1.0f / std::sqrtf(static_cast<float>(dk))));
    ggml_tensor * o = ggml_cont_2d(c, ggml_permute(c, ggml_mul_mat(c, vh, kq), 0, 2, 1, 3), D, T);
    return ggml_add(c, lin(c, lw.out_w, lw.out_b, o), fsmn);
}

ggml_tensor * sanm_layer(
    ggml_context * c,
    const KeytaoSvConfig & cfg,
    const SanmLayerWeights & lw,
    ggml_tensor * x,
    int T,
    bool res) {
    ggml_tensor * r = x;
    ggml_tensor * h = lnorm(c, x, lw.norm1_w, lw.norm1_b);
    ggml_tensor * sa = sanm_attn(c, cfg, lw, h, T);
    x = res ? ggml_add(c, r, sa) : sa;
    r = x;
    h = lnorm(c, x, lw.norm2_w, lw.norm2_b);
    h = lin(c, lw.ff1_w, lw.ff1_b, h);
    h = ggml_relu(c, h);
    h = lin(c, lw.ff2_w, lw.ff2_b, h);
    return ggml_add(c, r, h);
}

bool resolve_layer(
    const std::unordered_map<std::string, ggml_tensor *> & by_name,
    const std::string & prefix,
    SanmLayerWeights & out,
    char * err_buf,
    size_t err_cap) {
    auto get = [&](const char * suffix) -> ggml_tensor * {
        const std::string full = prefix + suffix;
        auto it = by_name.find(full);
        if (it == by_name.end()) {
            set_err(err_buf, err_cap, "missing required tensor: %s", full.c_str());
            return nullptr;
        }
        return it->second;
    };
    out.norm1_w = get("norm1.weight");
    out.norm1_b = get("norm1.bias");
    out.qkv_w = get("self_attn.linear_q_k_v.weight");
    out.qkv_b = get("self_attn.linear_q_k_v.bias");
    out.fsmn_w = get("self_attn.fsmn_block.weight");
    out.out_w = get("self_attn.linear_out.weight");
    out.out_b = get("self_attn.linear_out.bias");
    out.norm2_w = get("norm2.weight");
    out.norm2_b = get("norm2.bias");
    out.ff1_w = get("feed_forward.w_1.weight");
    out.ff1_b = get("feed_forward.w_1.bias");
    out.ff2_w = get("feed_forward.w_2.weight");
    out.ff2_b = get("feed_forward.w_2.bias");
    return out.norm1_w && out.norm1_b && out.qkv_w && out.qkv_b && out.fsmn_w &&
           out.out_w && out.out_b && out.norm2_w && out.norm2_b &&
           out.ff1_w && out.ff1_b && out.ff2_w && out.ff2_b;
}

bool check_tensor_type(int32_t raw_type, ggml_type & out) {
    switch (raw_type) {
        case GGML_TYPE_F32:
            out = GGML_TYPE_F32;
            return true;
        case GGML_TYPE_F16:
            out = GGML_TYPE_F16;
            return true;
        case GGML_TYPE_Q8_0:
            out = GGML_TYPE_Q8_0;
            return true;
        default:
            return false;
    }
}

struct GgmlContextGuard {
    ggml_context * ctx = nullptr;
    ggml_backend_t backend = nullptr;

    ~GgmlContextGuard() {
        if (backend) {
            ggml_backend_cpu_set_abort_callback(backend, nullptr, nullptr);
        }
        if (ctx) {
            ggml_free(ctx);
        }
    }
};

} // namespace

struct KeytaoSvHandle {
    KeytaoSvConfig cfg {};
    ggml_context * ctx_w = nullptr;
    ggml_backend_t backend = nullptr;
    ggml_gallocr_t gallocr = nullptr;

    std::vector<int32_t> query_tokens;
    std::vector<float> embed_f32;
    SanmLayerWeights enc0 {};
    std::vector<SanmLayerWeights> encoders;
    std::vector<SanmLayerWeights> tp_encoders;
    ggml_tensor * after_norm_w = nullptr;
    ggml_tensor * after_norm_b = nullptr;
    ggml_tensor * tp_norm_w = nullptr;
    ggml_tensor * tp_norm_b = nullptr;
    ggml_tensor * ctc_w = nullptr;
    ggml_tensor * ctc_b = nullptr;

    // Reusable per-run buffers (kept alive across runs and freed on close).
    std::vector<AlignedBlock> graph_meta_buf;
    std::vector<float> feat_scratch;
    std::vector<float> fbank_buf;
    std::vector<float> input_buf;

    ~KeytaoSvHandle() {
        if (gallocr) {
            ggml_gallocr_free(gallocr);
        }
        if (backend) {
            ggml_backend_free(backend);
        }
        if (ctx_w) {
            ggml_free(ctx_w);
        }
    }
};

extern "C" int32_t keytao_sv_compute_fbank(
    const int16_t * pcm,
    size_t n_samples,
    float * out,
    size_t out_cap,
    int32_t * out_frames) {
    try {
        if (!out_frames) {
            return KEYTAO_SV_ERR_INVALID;
        }
        if (n_samples > static_cast<size_t>(SHIFT) * 1000000u) {
            return KEYTAO_SV_ERR_INVALID;
        }
        const int T = num_stft_frames(n_samples);
        if (T < 1) {
            *out_frames = 0;
            return KEYTAO_SV_OK;
        }
        const int Tl = (T + LFR_N - 1) / LFR_N;
        *out_frames = Tl;
        if (!out) {
            return KEYTAO_SV_OK;
        }
        if (!pcm || out_cap < static_cast<size_t>(Tl) * FBANK_DIM) {
            return KEYTAO_SV_ERR_INVALID;
        }
        std::vector<float> scratch;
        std::vector<float> fb;
        int t_actual = 0;
        compute_fbank_into(pcm, n_samples, scratch, fb, t_actual);
        *out_frames = t_actual;
        if (!fb.empty()) {
            std::memcpy(out, fb.data(), fb.size() * sizeof(float));
        }
        return KEYTAO_SV_OK;
    } catch (const std::bad_alloc &) {
        return KEYTAO_SV_ERR_ALLOC;
    } catch (...) {
        return KEYTAO_SV_ERR_COMPUTE;
    }
}

extern "C" int32_t keytao_sv_open(
    const uint8_t * mmap_base,
    size_t mmap_len,
    const KeytaoSvConfig * cfg,
    const int32_t * query_tokens,
    size_t n_query_tokens,
    const KeytaoSvTensorDesc * tensors,
    size_t n_tensors,
    KeytaoSvHandle ** out_handle,
    char * err_buf,
    size_t err_cap) {
    try {
        if (out_handle) {
            *out_handle = nullptr;
        }
        if (!mmap_base || mmap_len == 0 || !cfg || !tensors || n_tensors == 0 || !out_handle) {
            set_err(err_buf, err_cap, "null or empty argument to keytao_sv_open");
            return KEYTAO_SV_ERR_INVALID;
        }
        if (n_tensors > 4096) {
            set_err(err_buf, err_cap, "tensor count %zu exceeds limit", n_tensors);
            return KEYTAO_SV_ERR_INVALID;
        }
        if (cfg->input_size != FBANK_DIM || cfg->output_size != 512 || cfg->n_head != 4 ||
            cfg->num_blocks != 50 || cfg->tp_blocks != 20 || cfg->kernel_size != 11 ||
            cfg->vocab_size != 25055 || cfg->blank_id != 0 || cfg->n_threads < 1) {
            set_err(err_buf, err_cap, "invalid SenseVoice model configuration");
            return KEYTAO_SV_ERR_INVALID;
        }
        if (n_query_tokens > 0 && !query_tokens) {
            set_err(err_buf, err_cap, "query_tokens pointer is null");
            return KEYTAO_SV_ERR_INVALID;
        }

        std::unique_ptr<KeytaoSvHandle> h(new (std::nothrow) KeytaoSvHandle());
        if (!h) {
            set_err(err_buf, err_cap, "failed to allocate recognizer handle");
            return KEYTAO_SV_ERR_ALLOC;
        }
        h->cfg = *cfg;
        h->query_tokens.assign(query_tokens, query_tokens + n_query_tokens);

        const size_t ctx_size = n_tensors * ggml_tensor_overhead() + 4096;
        ggml_init_params wp { ctx_size, nullptr, true };
        h->ctx_w = ggml_init(wp);
        if (!h->ctx_w) {
            set_err(err_buf, err_cap, "failed to initialize weight metadata context");
            return KEYTAO_SV_ERR_ALLOC;
        }

        std::unordered_map<std::string, ggml_tensor *> by_name;
        by_name.reserve(n_tensors * 2);

        for (size_t i = 0; i < n_tensors; ++i) {
            const KeytaoSvTensorDesc & td = tensors[i];
            if (!td.name || td.n_dims < 1 || td.n_dims > 4) {
                set_err(err_buf, err_cap, "invalid tensor descriptor at index %zu", i);
                return KEYTAO_SV_ERR_INVALID;
            }
            ggml_type gtype {};
            if (!check_tensor_type(td.ggml_type, gtype)) {
                set_err(err_buf, err_cap, "unsupported tensor type %d for %s", td.ggml_type, td.name);
                return KEYTAO_SV_ERR_INVALID;
            }
            for (int d = 0; d < td.n_dims; ++d) {
                if (td.ne[d] <= 0) {
                    set_err(err_buf, err_cap, "non-positive dimension for tensor %s", td.name);
                    return KEYTAO_SV_ERR_INVALID;
                }
            }
            ggml_tensor * t = ggml_new_tensor(h->ctx_w, gtype, td.n_dims, td.ne);
            if (!t) {
                set_err(err_buf, err_cap, "failed to create tensor %s", td.name);
                return KEYTAO_SV_ERR_ALLOC;
            }
            const size_t nbytes = ggml_nbytes(t);
            if (td.data_offset > mmap_len || nbytes > mmap_len - td.data_offset) {
                set_err(err_buf, err_cap, "tensor %s exceeds mapped model bounds", td.name);
                return KEYTAO_SV_ERR_INVALID;
            }
            // Zero-copy pointer into the caller's read-only mmap region.
            t->data = const_cast<uint8_t *>(mmap_base + td.data_offset);
            by_name[td.name] = t;
        }

        auto check_layer_f32_non_weights = [&](const SanmLayerWeights & lw, const char * label) -> bool {
            if (lw.norm1_w->type != GGML_TYPE_F32 || lw.norm1_b->type != GGML_TYPE_F32 ||
                lw.qkv_b->type != GGML_TYPE_F32 || lw.fsmn_w->type != GGML_TYPE_F32 ||
                lw.out_b->type != GGML_TYPE_F32 || lw.norm2_w->type != GGML_TYPE_F32 ||
                lw.norm2_b->type != GGML_TYPE_F32 || lw.ff1_b->type != GGML_TYPE_F32 ||
                lw.ff2_b->type != GGML_TYPE_F32) {
                set_err(err_buf, err_cap, "non-F32 norm/bias/fsmn tensor in %s", label);
                return false;
            }
            return true;
        };

        if (!resolve_layer(by_name, "encoder.encoders0.0.", h->enc0, err_buf, err_cap) ||
            !check_layer_f32_non_weights(h->enc0, "encoder.encoders0.0")) {
            return KEYTAO_SV_ERR_INVALID;
        }
        h->encoders.resize(static_cast<size_t>(cfg->num_blocks - 1));
        for (int i = 0; i < cfg->num_blocks - 1; ++i) {
            const std::string pfx = "encoder.encoders." + std::to_string(i) + ".";
            if (!resolve_layer(by_name, pfx, h->encoders[static_cast<size_t>(i)], err_buf, err_cap) ||
                !check_layer_f32_non_weights(h->encoders[static_cast<size_t>(i)], pfx.c_str())) {
                return KEYTAO_SV_ERR_INVALID;
            }
        }
        h->tp_encoders.resize(static_cast<size_t>(cfg->tp_blocks));
        for (int i = 0; i < cfg->tp_blocks; ++i) {
            const std::string pfx = "encoder.tp_encoders." + std::to_string(i) + ".";
            if (!resolve_layer(by_name, pfx, h->tp_encoders[static_cast<size_t>(i)], err_buf, err_cap) ||
                !check_layer_f32_non_weights(h->tp_encoders[static_cast<size_t>(i)], pfx.c_str())) {
                return KEYTAO_SV_ERR_INVALID;
            }
        }

        auto require_tensor = [&](const char * name) -> ggml_tensor * {
            auto it = by_name.find(name);
            if (it == by_name.end()) {
                set_err(err_buf, err_cap, "missing required tensor: %s", name);
                return nullptr;
            }
            return it->second;
        };

        h->after_norm_w = require_tensor("encoder.after_norm.weight");
        h->after_norm_b = require_tensor("encoder.after_norm.bias");
        h->tp_norm_w = require_tensor("encoder.tp_norm.weight");
        h->tp_norm_b = require_tensor("encoder.tp_norm.bias");
        h->ctc_w = require_tensor("ctc.ctc_lo.weight");
        h->ctc_b = require_tensor("ctc.ctc_lo.bias");
        ggml_tensor * embed = require_tensor("embed.weight");
        if (!h->after_norm_w || !h->after_norm_b || !h->tp_norm_w || !h->tp_norm_b ||
            !h->ctc_w || !h->ctc_b || !embed) {
            return KEYTAO_SV_ERR_INVALID;
        }
        if (h->after_norm_w->type != GGML_TYPE_F32 || h->after_norm_b->type != GGML_TYPE_F32 ||
            h->tp_norm_w->type != GGML_TYPE_F32 || h->tp_norm_b->type != GGML_TYPE_F32 ||
            h->ctc_b->type != GGML_TYPE_F32 || embed->type != GGML_TYPE_F32) {
            set_err(err_buf, err_cap, "non-F32 norm/bias/embed tensor");
            return KEYTAO_SV_ERR_INVALID;
        }

        if (embed->ne[0] != FBANK_DIM || embed->ne[1] != 16) {
            set_err(err_buf, err_cap, "unexpected embed.weight shape");
            return KEYTAO_SV_ERR_INVALID;
        }
        for (int32_t qid : h->query_tokens) {
            if (qid < 0 || qid >= embed->ne[1]) {
                set_err(err_buf, err_cap, "query token id %d out of embed range", qid);
                return KEYTAO_SV_ERR_INVALID;
            }
        }
        const size_t n_embed = static_cast<size_t>(ggml_nelements(embed));
        h->embed_f32.resize(n_embed);
        std::memcpy(h->embed_f32.data(), embed->data, n_embed * sizeof(float));

        h->backend = ggml_backend_cpu_init();
        if (!h->backend) {
            set_err(err_buf, err_cap, "failed to initialize ggml CPU backend");
            return KEYTAO_SV_ERR_ALLOC;
        }
        ggml_backend_cpu_set_n_threads(h->backend, cfg->n_threads);

        h->gallocr = ggml_gallocr_new(ggml_backend_cpu_buffer_type());
        if (!h->gallocr) {
            set_err(err_buf, err_cap, "failed to allocate ggml graph allocator");
            return KEYTAO_SV_ERR_ALLOC;
        }

        h->graph_meta_buf.resize(GRAPH_META_BYTES / sizeof(AlignedBlock));

        install_quiet_ggml_log();

        // Warm up fbank lookup tables once on open.
        (void)fbank_tables();

        *out_handle = h.release();
        return KEYTAO_SV_OK;
    } catch (const std::bad_alloc &) {
        set_err(err_buf, err_cap, "out of memory in keytao_sv_open");
        return KEYTAO_SV_ERR_ALLOC;
    } catch (const std::exception & e) {
        set_err(err_buf, err_cap, "C++ exception in keytao_sv_open: %s", e.what());
        return KEYTAO_SV_ERR_COMPUTE;
    } catch (...) {
        set_err(err_buf, err_cap, "unknown C++ exception in keytao_sv_open");
        return KEYTAO_SV_ERR_COMPUTE;
    }
}

extern "C" int32_t keytao_sv_transcribe_ids_frames(
    KeytaoSvHandle * handle,
    const int16_t * pcm,
    size_t n_samples,
    const uint8_t * cancel_flag,
    int32_t * out_ids,
    size_t out_ids_cap,
    size_t * out_len,
    KeytaoSvDecodeStats * out_stats,
    KeytaoSvFrameToken * out_frames,
    size_t out_frames_cap,
    size_t * out_frames_len,
    char * err_buf,
    size_t err_cap) {
    try {
        if (out_stats) {
            std::memset(out_stats, 0, sizeof(*out_stats));
            out_stats->lang_id = -1;
            out_stats->emo_id = -1;
            out_stats->event_id = -1;
        }
        if (out_frames_len) {
            *out_frames_len = 0;
        }
        if (!handle || !out_len) {
            set_err(err_buf, err_cap, "invalid arguments to keytao_sv_transcribe_ids");
            return KEYTAO_SV_ERR_INVALID;
        }
        *out_len = 0;

        if (is_cancelled(cancel_flag)) {
            return KEYTAO_SV_CANCELLED;
        }
        if (!pcm || n_samples == 0) {
            return KEYTAO_SV_OK;
        }

        int T = 0;
        compute_fbank_into(pcm, n_samples, handle->feat_scratch, handle->fbank_buf, T);
        if (T < 1) {
            return KEYTAO_SV_OK;
        }
        if (is_cancelled(cancel_flag)) {
            return KEYTAO_SV_CANCELLED;
        }

        const int nq = static_cast<int>(handle->query_tokens.size());
        const int N = nq + T;
        if (N > MAX_ENCODER_FRAMES) {
            set_err(err_buf, err_cap, "chunk exceeds maximum encoder frames (%d > %d)", N, MAX_ENCODER_FRAMES);
            return KEYTAO_SV_ERR_INVALID;
        }

        const int F = FBANK_DIM;
        const int D = handle->cfg.output_size;
        const int V = handle->cfg.vocab_size;

        handle->input_buf.resize(static_cast<size_t>(N) * F);
        for (int i = 0; i < nq; ++i) {
            std::memcpy(
                handle->input_buf.data() + static_cast<size_t>(i) * F,
                handle->embed_f32.data() + static_cast<size_t>(handle->query_tokens[static_cast<size_t>(i)]) * F,
                static_cast<size_t>(F) * sizeof(float));
        }
        std::memcpy(
            handle->input_buf.data() + static_cast<size_t>(nq) * F,
            handle->fbank_buf.data(),
            static_cast<size_t>(T) * F * sizeof(float));

        const float sc = std::sqrtf(static_cast<float>(D));
        for (float & v : handle->input_buf) {
            v *= sc;
        }
        add_posenc(handle->input_buf, N, F);

        if (is_cancelled(cancel_flag)) {
            return KEYTAO_SV_CANCELLED;
        }

        ggml_init_params cp {
            handle->graph_meta_buf.size() * sizeof(AlignedBlock),
            handle->graph_meta_buf.data(),
            true,
        };
        GgmlContextGuard ctx_guard;
        ctx_guard.ctx = ggml_init(cp);
        if (!ctx_guard.ctx) {
            set_err(err_buf, err_cap, "failed to initialize per-run graph context");
            return KEYTAO_SV_ERR_ALLOC;
        }
        ggml_context * c = ctx_guard.ctx;

        ggml_tensor * x = ggml_new_tensor_2d(c, GGML_TYPE_F32, F, N);
        ggml_set_input(x);
        ggml_tensor * h = sanm_layer(c, handle->cfg, handle->enc0, x, N, false);
        for (const SanmLayerWeights & lw : handle->encoders) {
            h = sanm_layer(c, handle->cfg, lw, h, N, true);
        }
        h = lnorm(c, h, handle->after_norm_w, handle->after_norm_b);
        for (const SanmLayerWeights & lw : handle->tp_encoders) {
            h = sanm_layer(c, handle->cfg, lw, h, N, true);
        }
        h = lnorm(c, h, handle->tp_norm_w, handle->tp_norm_b);
        ggml_tensor * logits = lin(c, handle->ctc_w, handle->ctc_b, h);
        ggml_set_output(logits);

        ggml_cgraph * gf = ggml_new_graph_custom(c, GRAPH_MAX_NODES, false);
        ggml_build_forward_expand(gf, logits);

        if (!ggml_gallocr_alloc_graph(handle->gallocr, gf)) {
            set_err(err_buf, err_cap, "failed to allocate compute graph buffers");
            return KEYTAO_SV_ERR_ALLOC;
        }

        ggml_backend_tensor_set(x, handle->input_buf.data(), 0, ggml_nbytes(x));
        ctx_guard.backend = handle->backend;
        ggml_backend_cpu_set_abort_callback(
            handle->backend,
            cancel_flag ? ggml_cancel_callback : nullptr,
            const_cast<uint8_t *>(cancel_flag));

        const enum ggml_status status = ggml_backend_graph_compute(handle->backend, gf);

        if (status == GGML_STATUS_ABORTED || is_cancelled(cancel_flag)) {
            return KEYTAO_SV_CANCELLED;
        }
        if (status != GGML_STATUS_SUCCESS) {
            set_err(err_buf, err_cap, "ggml graph compute failed (status=%d)", static_cast<int>(status));
            return KEYTAO_SV_ERR_COMPUTE;
        }

        auto softmax_prob = [V](const float * col, float best, int target) -> float {
            double sum_exp = 0.0;
            for (int v = 0; v < V; ++v) {
                sum_exp += std::exp(static_cast<double>(col[v] - best));
            }
            if (sum_exp <= 0.0) {
                return 0.0f;
            }
            return static_cast<float>(std::exp(static_cast<double>(col[target] - best)) / sum_exp);
        };

        // SenseVoiceSmall pinned special tag token IDs in sv.vocab.
        constexpr int TOKEN_NOSPEECH = 24992;
        constexpr int TOKEN_SPEECH_EVENT = 24993;
        constexpr int TOKEN_SPECIAL_START = 24884;

        const float * lg = static_cast<const float *>(logits->data);
        size_t count = 0;
        size_t frame_tok_count = 0;
        int prev = -1;
        int blank_frames = 0;
        int written_tokens = 0;
        double prob_sum = 0.0;

        for (int n = 0; n < N; ++n) {
            const float * col = lg + static_cast<size_t>(n) * V;
            int am = 0;
            float best = col[0];
            for (int v = 1; v < V; ++v) {
                if (col[v] > best) {
                    best = col[v];
                    am = v;
                }
            }
            if (out_stats) {
                if (n == 0) {
                    out_stats->lang_id = am;
                    out_stats->nospeech_prob = softmax_prob(col, best, TOKEN_NOSPEECH);
                } else if (n == 1) {
                    out_stats->emo_id = am;
                } else if (n == 2) {
                    out_stats->event_id = am;
                    out_stats->speech_event_prob = softmax_prob(col, best, TOKEN_SPEECH_EVENT);
                } else if (n >= nq) {
                    if (am == handle->cfg.blank_id) {
                        ++blank_frames;
                    }
                }
            }
            const bool is_new = (am != prev && am != handle->cfg.blank_id);
            float tok_prob = -1.0f;
            if (is_new) {
                if (out_ids && count < out_ids_cap) {
                    out_ids[count] = am;
                }
                ++count;
                if (n >= nq && am < TOKEN_SPECIAL_START && am > 2) {
                    tok_prob = softmax_prob(col, best, am);
                    if (out_stats) {
                        prob_sum += static_cast<double>(tok_prob);
                        ++written_tokens;
                    }
                }
            }
            if (out_frames && n >= nq && am != handle->cfg.blank_id) {
                if (frame_tok_count < out_frames_cap) {
                    out_frames[frame_tok_count].frame = n - nq;
                    out_frames[frame_tok_count].token_id = am;
                    out_frames[frame_tok_count].prob = tok_prob;
                }
                ++frame_tok_count;
            }
            prev = am;
        }

        if (out_stats) {
            out_stats->total_audio_frames = T;
            out_stats->blank_frames = blank_frames;
            out_stats->written_tokens = written_tokens;
            out_stats->mean_token_prob = written_tokens > 0
                ? static_cast<float>(prob_sum / static_cast<double>(written_tokens))
                : 0.0f;
        }
        if (out_frames_len) {
            *out_frames_len = frame_tok_count < out_frames_cap ? frame_tok_count : out_frames_cap;
        }

        *out_len = count;
        if (out_ids && count > out_ids_cap) {
            set_err(err_buf, err_cap, "output token buffer too small (%zu > %zu)", count, out_ids_cap);
            return KEYTAO_SV_ERR_INVALID;
        }
        return KEYTAO_SV_OK;
    } catch (const std::bad_alloc &) {
        set_err(err_buf, err_cap, "out of memory in keytao_sv_transcribe_ids");
        return KEYTAO_SV_ERR_ALLOC;
    } catch (const std::exception & e) {
        set_err(err_buf, err_cap, "C++ exception in keytao_sv_transcribe_ids: %s", e.what());
        return KEYTAO_SV_ERR_COMPUTE;
    } catch (...) {
        set_err(err_buf, err_cap, "unknown C++ exception in keytao_sv_transcribe_ids");
        return KEYTAO_SV_ERR_COMPUTE;
    }
}

extern "C" int32_t keytao_sv_transcribe_ids_ex(
    KeytaoSvHandle * handle,
    const int16_t * pcm,
    size_t n_samples,
    const uint8_t * cancel_flag,
    int32_t * out_ids,
    size_t out_ids_cap,
    size_t * out_len,
    KeytaoSvDecodeStats * out_stats,
    char * err_buf,
    size_t err_cap) {
    return keytao_sv_transcribe_ids_frames(
        handle, pcm, n_samples, cancel_flag, out_ids, out_ids_cap, out_len, out_stats,
        nullptr, 0, nullptr, err_buf, err_cap);
}

extern "C" int32_t keytao_sv_transcribe_ids(
    KeytaoSvHandle * handle,
    const int16_t * pcm,
    size_t n_samples,
    const uint8_t * cancel_flag,
    int32_t * out_ids,
    size_t out_ids_cap,
    size_t * out_len,
    char * err_buf,
    size_t err_cap) {
    return keytao_sv_transcribe_ids_ex(
        handle, pcm, n_samples, cancel_flag, out_ids, out_ids_cap, out_len, nullptr, err_buf, err_cap);
}

extern "C" void keytao_sv_close(KeytaoSvHandle * handle) {
    try {
        delete handle;
    } catch (...) {
    }
}
