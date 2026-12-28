#ifndef KEYTAO_SENSEVOICE_H
#define KEYTAO_SENSEVOICE_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct KeytaoSvHandle KeytaoSvHandle;

typedef enum KeytaoSvStatus {
    KEYTAO_SV_OK = 0,
    KEYTAO_SV_ERR_INVALID = 1,
    KEYTAO_SV_ERR_ALLOC = 2,
    KEYTAO_SV_ERR_COMPUTE = 3,
    KEYTAO_SV_CANCELLED = 4,
} KeytaoSvStatus;

typedef struct KeytaoSvConfig {
    int32_t input_size;
    int32_t output_size;
    int32_t n_head;
    int32_t num_blocks;
    int32_t tp_blocks;
    int32_t kernel_size;
    int32_t vocab_size;
    int32_t blank_id;
    int32_t n_threads;
} KeytaoSvConfig;

typedef struct KeytaoSvTensorDesc {
    const char * name;
    int32_t ggml_type;
    int32_t n_dims;
    int64_t ne[4];
    size_t data_offset;
} KeytaoSvTensorDesc;

/* Computes 80-mel log-fbank + LFR (m=7, n=6 -> 560 dims) from 16 kHz mono PCM.
 * Pass out == NULL to query the required float count via out_frames * 560. */
int32_t keytao_sv_compute_fbank(
    const int16_t * pcm,
    size_t n_samples,
    float * out,
    size_t out_cap,
    int32_t * out_frames);

int32_t keytao_sv_open(
    const uint8_t * mmap_base,
    size_t mmap_len,
    const KeytaoSvConfig * cfg,
    const int32_t * query_tokens,
    size_t n_query_tokens,
    const KeytaoSvTensorDesc * tensors,
    size_t n_tensors,
    KeytaoSvHandle ** out_handle,
    char * err_buf,
    size_t err_cap);

typedef struct KeytaoSvDecodeStats {
    int32_t total_audio_frames;
    int32_t blank_frames;
    int32_t written_tokens;
    float mean_token_prob;
    int32_t lang_id;
    int32_t emo_id;
    int32_t event_id;
    float nospeech_prob;
    float speech_event_prob;
} KeytaoSvDecodeStats;

typedef struct KeytaoSvFrameToken {
    int32_t frame;
    int32_t token_id;
    float prob;
} KeytaoSvFrameToken;

int32_t keytao_sv_transcribe_ids(
    KeytaoSvHandle * handle,
    const int16_t * pcm,
    size_t n_samples,
    const uint8_t * cancel_flag,
    int32_t * out_ids,
    size_t out_ids_cap,
    size_t * out_len,
    char * err_buf,
    size_t err_cap);

int32_t keytao_sv_transcribe_ids_ex(
    KeytaoSvHandle * handle,
    const int16_t * pcm,
    size_t n_samples,
    const uint8_t * cancel_flag,
    int32_t * out_ids,
    size_t out_ids_cap,
    size_t * out_len,
    KeytaoSvDecodeStats * out_stats,
    char * err_buf,
    size_t err_cap);

int32_t keytao_sv_transcribe_ids_frames(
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
    size_t err_cap);

void keytao_sv_close(KeytaoSvHandle * handle);

/* Returns the active SIMD dispatch path name (e.g. "arm64-dotprod", "x86_64-avx2", "base"). */
const char * keytao_sv_simd_variant(void);

#ifdef __cplusplus
}
#endif

#endif /* KEYTAO_SENSEVOICE_H */
