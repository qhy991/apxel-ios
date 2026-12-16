// C ABI of the apxinf staticlib (engine/apxrun).
#pragma once
#include <stdint.h>
typedef struct {
    const char * model_path;
    const char * tokenizer_path;
    const char * report_path;
    const char * prompt_ids;     // comma-separated token ids, chat-formatted
    int32_t max_tokens;
    int32_t runs;
    double (*resident_gib)(void);
} ApxRunOptions;
// Serialized with inference on the engine thread. Live arrays remain owned.
void apx_trim_model_cache(void);
// Opt-in one-entry ASR or classification cache on the calling thread.
// Pass 0 on that same thread to release it. Disabled by default.
void apx_set_aux_reuse(int32_t enabled);
int32_t apx_aux_is_warm(const char *model_path);
int32_t apxrun_report(const ApxRunOptions * options);

// Streaming chat: one handle holds the model and the conversation across turns,
// and is owned by one thread. `text_so_far` is the whole reply decoded so far,
// not a delta, so a caller assigns it rather than appending it.
// apx_chat_send, apx_chat_reroll and their cancellable forms return 0 on
// success, 1 when the turn failed and apx_chat_error(chat) says why, and 2 on a
// null handle, null text, or a reroll with no turn to redraw.
typedef struct ApxChat ApxChat;
typedef void (*ApxChatPieceFn)(const char * text_so_far, int32_t done, void * ctx);

typedef struct {
    int32_t tokens;              // generated, the end-of-turn id included
    double  seconds;             // wall clock for the turn
    double  first_token_seconds; // -1 when nothing was produced
} ApxChatStats;

ApxChat *    apx_chat_open(const char * model_path, const char * tokenizer_path);
int32_t      apx_chat_send(ApxChat * chat, const char * user_text, int32_t max_tokens,
                           ApxChatPieceFn on_piece, void * ctx);
// Draws the last user turn again, against the context it was first asked in, and
// replaces the reply it produced. A non-null user_text replaces that turn's words.
// Decoding is greedy, so different words are what make it a different drawing.
int32_t      apx_chat_reroll(ApxChat * chat, const char * user_text, int32_t max_tokens,
                             ApxChatPieceFn on_piece, void * ctx);
void         apx_chat_set_thinking(ApxChat * chat, int32_t on);
// Optional. Zero (default) publishes every token. With 1..250 ms, skipped
// snapshots call on_piece(NULL, 0, ctx) to count tokens. First and final
// snapshots always carry the full text. Applies to send and reroll only.
void         apx_chat_set_stream_interval(ApxChat * chat, uint32_t milliseconds);
void         apx_chat_reset(ApxChat * chat);
void         apx_chat_stats(const ApxChat * chat, ApxChatStats * out);
int32_t      apx_chat_turns(const ApxChat * chat);
// The last turn's generated ids and the prompt ids it was given. Each copies
// up to `capacity` ids into `out` and returns how many were copied; `out` may
// be NULL with capacity 0 to ask for the count. 0 before any turn, -1 on bad
// arguments.
int32_t      apx_chat_last_token_ids(const ApxChat * chat, uint32_t * out, int32_t capacity);
int32_t      apx_chat_last_prompt_ids(const ApxChat * chat, uint32_t * out, int32_t capacity);
// The last error. A chat's own error when it has one. Otherwise, and for NULL,
// the last error recorded on this thread: why the last open failed, or a call
// made with a null handle. Null when this thread has recorded none. Owned by
// the library.
const char * apx_chat_error(const ApxChat * chat);
void         apx_chat_free(ApxChat * chat);

// What the open spent and placed. Seconds and bytes.
typedef struct {
    double tokenizer_seconds;
    double load_seconds;
    double file_bytes;
    // The engine loader's counters, in bytes. Both are -1 when the loader
    // printed no mapping line, which is every checkpoint but the MoE GGUF.
    double mapped_bytes;
    double copied_bytes;
} ApxOpenInfo;

// apx_chat_open that also fills `info`, which may be NULL. On failure `info`
// is zeroed, NULL is returned, and apx_chat_error(NULL) says why.
// Call off the main thread.
ApxChat * apx_chat_open_timed(const char * model_path, const char * tokenizer_path,
                              ApxOpenInfo * info);
// The loader's mapping line from the last open on this thread, verbatim, or
// NULL. The byte counts above are parsed from this line, which prints GiB with
// two decimals, so they carry that rounding. Owned by the library.
const char * apx_last_open_mapping_line(void);

// A stop request for one turn. Create it, hand it to a cancellable call, and
// free it after that call returns.
typedef struct ApxStop ApxStop;
// One isolated planning turn. The callback receives only a complete final answer.
int32_t apx_chat_plan(ApxChat *, ApxStop *, const char *user, const char *tools_json,
                      int32_t max_tokens, ApxChatPieceFn callback, void *ctx);

ApxStop * apx_stop_new(void);
void      apx_stop_signal(ApxStop * stop);   // any thread, at any time
void      apx_stop_free(ApxStop * stop);

// Like apx_chat_send and apx_chat_reroll, and end at the next token boundary
// once `stop` has been signalled. The reply is what was published, and the
// turn counts. One handle stays signalled, so use a new one per turn.
int32_t apx_chat_send_cancellable(ApxChat * chat, ApxStop * stop, const char * user_text,
                                  int32_t max_tokens, ApxChatPieceFn on_piece, void * ctx);
int32_t apx_chat_reroll_cancellable(ApxChat * chat, ApxStop * stop, const char * user_text,
                                    int32_t max_tokens, ApxChatPieceFn on_piece, void * ctx);

// One decode arm's greedy continuation of a prompt, on an open chat, with a
// timestamp per token. Call on the thread that opened the chat.
enum {
    APX_ARM_FORWARD = 0,   // forward, then a host readback and argmax
    APX_ARM_SYNC    = 1,   // the shared driver with synchronous decode
    APX_ARM_DEVICE  = 2    // the shared driver with overlapping decode
};
typedef struct {
    const char * prompt_ids;   // comma-separated token ids, as apxrun_report takes
    int32_t arm;               // APX_ARM_*
    int32_t tokens;            // tokens to generate, at least 2
    int32_t engine_timing;     // 1 also fills encode_ms and eval_ms
} ApxBenchSpec;
typedef struct {
    int32_t   tokens;          // tokens produced
    double    first_token_ms;  // call start to token 0, prefill included
    double    kv_ms;           // reset and KV allocation
    double    total_ms;
    uint32_t * ids;            // [tokens]
    double    * stamp_ms;      // [tokens]  call start to each token
    double    * encode_ms;     // [tokens]  0 is the prefill; i > 0 is the decode after token i - 1, or -1
    double    * eval_ms;       // [tokens]  The overlapping arm does not wait inside a decode step, so only its prefill is filled.
} ApxBenchResult;
// Returns 0 on success, 1 on a failure apx_chat_error names, 2 on bad arguments.
// The caller owns the five buffers and sizes each for spec.tokens. A failed
// call leaves tokens 0 and the three times -1.
int32_t apx_chat_bench_arms(ApxChat * chat, const ApxBenchSpec * spec, ApxBenchResult * result);

// key=value lines: bridge version, target, profile, rustc, build time, MLX
// version, and the engine state fingerprint. Static storage; do not free.
const char * apx_build_info(void);

// Decision (d3, clef): one request of JSON, the report gets the selected code and
// its probabilities. 0 on success, 1 on a failure the report names, 2 on bad arguments.
int32_t apx_decide_run(const char * model_path, const char * request_json,
                       const char * report_path, double (*resident_gib)(void));

// A single choice question. Provide a writable buffer of count (2 to 8) floats.
int32_t apx_decide_scores(const char *model_path, const char *request_json, float *output, int32_t count);

// Speech (qwen3_tts): one sentence to a WAV file at 24 kHz mono. Same return codes.
int32_t apx_tts_run(const char * model_path, const char * text, const char * voice,
                    const char * language, const char * instruction, uint64_t seed,
                    const char * wav_path, const char * report_path,
                    double (*resident_gib)(void));

// Speech to text (whisper-large-v3-turbo): one 16 kHz mono WAV to a transcript
// file. Same return codes. An empty `language` asks the family to detect it. The
// WAV must be uncompressed 16-bit PCM at the rate the family reports, and the
// call fails by name rather than resampling audio it was handed.
int32_t apx_asr_run(const char * model_path, const char * wav_path, const char * language,
                    const char * text_path, const char * report_path,
                    double (*resident_gib)(void));
