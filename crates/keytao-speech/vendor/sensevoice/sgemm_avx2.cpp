// Compiled with -mavx2 -mfma -mf16c (or /arch:AVX2 on MSVC) for runtime x86_64 dispatch.
#define llamafile_sgemm keytao_llamafile_sgemm_avx2
#include "../ggml/src/ggml-cpu/llamafile/sgemm.cpp"
