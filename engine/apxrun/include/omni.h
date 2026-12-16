#pragma once
#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct ApxOmni ApxOmni;
// The callback runs synchronously. Return false to stop. A null piece polls cancellation.
typedef bool (*ApxOmniPiece)(const char *piece, size_t size, void *context);
ApxOmni *apx_omni_create(void);
void apx_omni_free(ApxOmni *session);
int32_t apx_omni_prepare(ApxOmni *session, const char *weights);
// One engine thread and one checkpoint per session. Each question resets the decoder.
// RGBA is 384x384, PCM is mono Float32 LE at 16 kHz. Both lengths are bytes.
// Pass a zero length for an omitted attachment. The nonnull callback is synchronous.
// Result codes: 0 success, 1 stopped, 2 model load, 3 attachment, 4 context, 5 decode.
int32_t apx_omni_ask(ApxOmni *session, const char *weights, const char *projector,
                     const char *prompt, const uint8_t *rgba, size_t rgba_size,
                     const uint8_t *pcm, size_t pcm_size, int32_t limit,
                     ApxOmniPiece callback, void *context);
// Pass a JSON array of at most two [question, answer] pairs, or NULL.
// History is explicit for this call only and never included in the media cache.
int32_t apx_omni_ask_with_history(ApxOmni *session, const char *weights, const char *projector,
                     const char *prompt, const char *history, const uint8_t *rgba, size_t rgba_size,
                     const uint8_t *pcm, size_t pcm_size, int32_t limit,
                     ApxOmniPiece callback, void *context);
#ifdef __cplusplus
}
#endif
