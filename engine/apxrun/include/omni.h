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
// Optional affine 8-bit storage for immutable media prefixes of at least 256 tokens.
void apx_omni_compact_prefix(ApxOmni *session, bool enabled);
void apx_omni_free(ApxOmni *session);
int32_t apx_omni_prepare(ApxOmni *session, const char *weights);
// Short speech preview. One non-null callback carries an in-memory PCM16 WAV.
int32_t apx_omni_voice(ApxOmni *session, const char *weights, const char *projector,
                       const char *text, ApxOmniPiece callback, void *context);
// The streaming variant sends consecutive mono 24 kHz Float32 PCM buffers.
// Copy the bytes during the callback. A null pointer polls cancellation.
int32_t apx_omni_voice_stream(ApxOmni *session, const char *weights, const char *projector,
                              const char *text, ApxOmniPiece callback, void *context);
// After prepare, stage a single RGBA photo or the growing Float32 PCM prefix.
// The callback only polls cancellation. A failed stage needs no retry before ask.
int32_t apx_omni_stage(ApxOmni *session, const char *projector, const uint8_t *data,
                       size_t size, bool image, ApxOmniPiece callback, void *context);
// One engine thread and one checkpoint per session. Each question resets the decoder.
// RGBA is a 384x384, 256x256 or 192x192 still, or two consecutive 256x256 frames
// (previous first). PCM is mono Float32 LE at 16 kHz. Lengths are bytes.
// Pass a zero length for an omitted attachment. The nonnull callback is synchronous.
// Result codes: 0 success, 1 stopped, 2 model load, 3 attachment, 4 context, 5 decode, 6 history too long.
int32_t apx_omni_ask(ApxOmni *session, const char *weights, const char *projector,
                     const char *prompt, const uint8_t *rgba, size_t rgba_size,
                     const uint8_t *pcm, size_t pcm_size, int32_t limit,
                     ApxOmniPiece callback, void *context);
// Pass a JSON array of at most six [question, answer] pairs, or NULL.
// History is explicit for this call only and never included in the media cache.
int32_t apx_omni_ask_with_history(ApxOmni *session, const char *weights, const char *projector,
                     const char *prompt, const char *history, const uint8_t *rgba, size_t rgba_size,
                     const uint8_t *pcm, size_t pcm_size, int32_t limit,
                     ApxOmniPiece callback, void *context);
// ASR mode 0 asks normally. Use 1 for English or 2 for Chinese with
// only an audio clip, empty prompt and empty history.
int32_t apx_omni_request(ApxOmni *session, const char *weights, const char *projector,
                     const char *prompt, const char *history, const uint8_t *rgba, size_t rgba_size,
                     const uint8_t *pcm, size_t pcm_size, int32_t limit, int32_t asr,
                     ApxOmniPiece callback, void *context);
#ifdef __cplusplus
}
#endif
