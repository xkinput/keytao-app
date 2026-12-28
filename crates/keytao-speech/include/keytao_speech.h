#ifndef KEYTAO_SPEECH_H
#define KEYTAO_SPEECH_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct KeytaoSpeechRecognizer KeytaoSpeechRecognizer;

typedef struct KeytaoSpeechUpdate {
    const char * fixed;
    const char * open;
    float level;
    bool heard;
    uint32_t silence_ms;
} KeytaoSpeechUpdate;

typedef void (*KeytaoSpeechUpdateCallback)(
    const KeytaoSpeechUpdate * update,
    void * user_data);

/* Free any heap string returned by keytao_speech_* functions. */
void keytao_speech_string_free(char * s);

/* Returns the active SIMD path name (static string; do not free). */
const char * keytao_speech_simd_variant(void);

/* Validates a SenseVoice GGUF header without loading tensor data.
 * Returns newly allocated structure id ("sensevoice-small-1") on success, or NULL on error. */
char * keytao_speech_check_model(
    const char * path,
    char * err_buf,
    size_t err_cap);

/* Opens a zero-copy mmap recognizer for the given model path. Returns NULL on error. */
KeytaoSpeechRecognizer * keytao_speech_open(
    const char * path,
    char * err_buf,
    size_t err_cap);

/* Transcribes 16 kHz mono PCM16 samples into UTF-8 text (caller frees string). */
char * keytao_speech_transcribe(
    KeytaoSpeechRecognizer * handle,
    const int16_t * samples,
    size_t len,
    char * err_buf,
    size_t err_cap);

/* Starts a streaming dictation session on the recognizer handle. Returns 0 on success.
 *
 * Lifetime of `user_data`:
 * - Without `release` (NULL), `user_data` must live forever (a callback blocked on a caller
 *   lock can still run after `keytao_speech_cancel` or `keytao_speech_close` returns at 200 ms).
 * - With `release` (non-NULL), `user_data` must remain valid until `release(user_data)` is
 *   called. `release` is called exactly once per successful start, after the last callback has
 *   returned and never while a callback runs, on whichever thread finishes last (close, cancel,
 *   finish, drop of the recognizer, replaced session, or worker panic). A failed start never
 *   calls `release`. */
int32_t keytao_speech_session_start(
    KeytaoSpeechRecognizer * handle,
    KeytaoSpeechUpdateCallback callback,
    void * user_data,
    void (*release)(void * user_data),
    char * err_buf,
    size_t err_cap);

/* Pushes 16 kHz mono PCM16 audio into an active streaming session (non-blocking). */
void keytao_speech_session_push(
    KeytaoSpeechRecognizer * handle,
    const int16_t * samples,
    size_t len);

/* Finishes the active streaming session and returns the final text (caller frees string). */
char * keytao_speech_session_finish(
    KeytaoSpeechRecognizer * handle,
    char * err_buf,
    size_t err_cap);

/* Cancels any active transcribe call or streaming session (stops within <100 ms).
 * Waits for a currently running update callback at most 200 ms, then returns without hanging.
 * A caller that holds a lock which its callback also takes can receive one late update and
 * must compare the session. */
void keytao_speech_cancel(KeytaoSpeechRecognizer * handle);

/* Closes and frees the recognizer handle.
 * Waits for a currently running update callback at most 200 ms, then returns without hanging.
 * A caller that holds a lock which its callback also takes can receive one late update and
 * must compare the session. */
void keytao_speech_close(KeytaoSpeechRecognizer * handle);

#ifdef __cplusplus
}
#endif

#endif /* KEYTAO_SPEECH_H */
