/*
 * zinc.h: run Zinc's model inside your own program. See docs/46-embedding.md.
 *
 * ABI version 0: names, fields and behaviour may change until version 1.
 *
 * Status codes. Every function that can fail returns a zinc_status. The sentence that says
 * why is in zinc_last_error(), per calling thread.
 *
 * Memory. The library never gives you memory to free. You pass buffers in; strings it hands
 * to a callback are its own and end when the callback returns. Strings are UTF-8.
 *
 * One engine. A process holds at most one open engine. It may be closed and opened again.
 *
 * Panics. A bug or a broken invariant inside the engine cannot be turned into an error code:
 * the message goes to your log callback and the process is aborted. The same is true of a
 * model file that is truncated or rewritten while the engine has it mapped (SIGBUS), and of a
 * crash inside a graphics driver. What you pass in is checked and refused with an error.
 *
 * The library installs no signal handler, writes nothing to stdout or stderr, and does not
 * change the locale, the working directory, the environment or the process priority.
 */
#ifndef ZINC_H
#define ZINC_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/* The version of this interface; zinc_abi_version() says what the library was built with. */
#define ZINC_ABI_VERSION 0

/* How a call ended. */
typedef enum zinc_status {
    ZINC_OK = 0,              /* it worked */
    ZINC_ERR_ARGUMENT = 1,    /* a pointer, size, JSON or UTF-8 you passed is wrong */
    ZINC_ERR_STATE = 2,       /* not allowed now: already open, closed, or called from a callback */
    ZINC_ERR_MODEL = 3,       /* the model or one of its files cannot be loaded */
    ZINC_ERR_DEVICE = 4,      /* the graphics card asked for cannot be used */
    ZINC_ERR_MEMORY = 5,      /* not enough memory for it */
    ZINC_ERR_CONTEXT = 6,     /* the prompt does not fit the context length */
    ZINC_ERR_CANCELLED = 7,   /* stopped by zinc_cancel, zinc_close or the progress callback */
    ZINC_ERR_UNSUPPORTED = 8, /* this build, computer or version cannot do that */
    ZINC_ERR_BUFFER = 9,      /* your buffer is too small; the needed size was written */
    ZINC_ERR_BUSY = 10,       /* calls are running and this needs the engine idle */
    ZINC_ERR_INTERNAL = 11    /* the engine failed */
} zinc_status;

/* An open engine. An opaque handle, never dereferenced; a closed one is refused. */
typedef struct zinc_engine zinc_engine;

/* A line of the engine's log, without the newline. `line` is valid during the call only.
 * Called from any thread, one call at a time. Do not call zinc_* from it. */
typedef void (*zinc_log_fn)(void *user, const char *line);

/* Loading has reached `stage` (a short English word, static), `done` of `total` steps.
 * Return nonzero to stop: zinc_open then returns ZINC_ERR_CANCELLED. Called on the thread
 * that called zinc_open. A single step (copying weights to the card) can take a while. */
typedef int (*zinc_progress_fn)(void *user, const char *stage, int done, int total);

/* Device choices for zinc_options.device; 0 and up name a card by its number. */
#define ZINC_DEVICE_AUTO (-1) /* the best card, else the processor */
#define ZINC_DEVICE_CPU (-2)  /* the processor only */

/* How to open an engine. Fill it with zinc_options_init, then change what you need.
 * The strings are copied by zinc_open. */
typedef struct zinc_options {
    size_t size;              /* sizeof(zinc_options) as your program was built */
    const char *model_dir;    /* a package or checkpoint folder; NULL: where `zn pull` puts it */
    const char *experts_file; /* NULL: the model's own or the usual one; "none": the BF16 experts */
    uint64_t context_length;  /* longest conversation in tokens; 0: the default */
    int32_t device;           /* ZINC_DEVICE_AUTO, ZINC_DEVICE_CPU or a card's number */
    uint32_t threads;         /* processor threads; 0: one per core */
    uint32_t parallel;        /* conversations that generate at once; more calls wait */
    int32_t drafting;         /* nonzero: speculative drafting (faster, same greedy output) */
    uint64_t ram_limit_bytes; /* RAM the engine plans within; 0: no limit */
    uint64_t vram_keep_bytes;  /* video memory to leave free for others; 0: the engine's margin */
    uint64_t expert_cache_max_bytes; /* most video memory for the experts; 0: no cap */
    zinc_log_fn log;          /* NULL: the log is dropped */
    void *log_user;           /* passed to log */
    zinc_progress_fn progress; /* NULL: no progress reports */
    void *progress_user;      /* passed to progress */
} zinc_options;

/* Sampling and limits of one call. Fill it with zinc_params_init, then change what you need.
 * An unset field leaves what messages_json says, else the default. */
typedef struct zinc_params {
    size_t size;         /* sizeof(zinc_params) as your program was built */
    uint32_t max_tokens; /* 0: unset */
    float temperature;   /* negative: unset; 0: always the likeliest token */
    float top_p;         /* negative: unset */
    int32_t top_k;       /* negative: unset; 0: off */
    int32_t has_seed;    /* nonzero: use seed; else a fresh one each call */
    uint64_t seed;       /* same seed, prompt and settings give the same reply */
} zinc_params;

/* What an event carries. */
typedef enum zinc_event_type {
    ZINC_EVENT_THINKING = 1,  /* a piece of the model's thinking, in text */
    ZINC_EVENT_TEXT = 2,      /* a piece of the answer, in text */
    ZINC_EVENT_TOOL_CALL = 3, /* a whole tool call: tool_name and tool_arguments */
    ZINC_EVENT_DONE = 4       /* the reply is complete; the last event */
} zinc_event_type;

/* Why a reply ended. */
typedef enum zinc_finish {
    ZINC_FINISH_NONE = 0,       /* it did not finish: the call failed */
    ZINC_FINISH_STOP = 1,       /* the model ended it, or a stop string did */
    ZINC_FINISH_LENGTH = 2,     /* max_tokens, the context, or a reply that looped */
    ZINC_FINISH_TOOL_CALLS = 3, /* the model wants its tools run */
    ZINC_FINISH_CALLBACK = 4,   /* your callback returned nonzero */
    ZINC_FINISH_CANCELLED = 5   /* zinc_cancel or zinc_close */
} zinc_finish;

/* One event. It and its strings are the library's and valid during the callback only.
 * Strings are NUL-terminated; the lengths do not count the NUL. */
typedef struct zinc_event {
    zinc_event_type type;       /* which of the fields below are set */
    zinc_finish finish;         /* DONE: why it ended */
    const char *text;           /* THINKING, TEXT: whole UTF-8 characters; else "" */
    size_t text_len;            /* bytes of text */
    const char *tool_name;      /* TOOL_CALL: the function's name; else "" */
    const char *tool_arguments; /* TOOL_CALL: a JSON object; else "" */
} zinc_event;

/* Receives a reply as it is written, on the thread that made the call. Return nonzero to stop.
 * It may call zinc_tokenize, zinc_detokenize, zinc_cancel and zinc_last_error, but not
 * zinc_chat, zinc_complete, zinc_trim or zinc_close. */
typedef int (*zinc_event_fn)(void *user, const zinc_event *event);

/* What a call did. Set size before the call; only that much is written. */
typedef struct zinc_result {
    size_t size;                /* sizeof(zinc_result) as your program was built */
    zinc_finish finish;         /* why the reply ended */
    uint32_t prompt_tokens;     /* tokens of the prompt */
    uint32_t completion_tokens; /* tokens written, thinking included */
    uint32_t reasoning_tokens;  /* of those, thinking */
    uint32_t cached_tokens;     /* prompt tokens reused from an earlier call */
} zinc_result;

/* The ZINC_ABI_VERSION the library was built with. */
uint32_t zinc_abi_version(void);

/* The library's release, such as "1.2.0"; static. */
const char *zinc_version(void);

/* The sentence for the last failed zinc_* call on this thread, "" if none. Pass the engine,
 * or NULL (after a failed zinc_open). Valid until this thread's next zinc_* call. */
const char *zinc_last_error(const zinc_engine *engine);

/* Fill `options` with the defaults. `size` is sizeof(zinc_options): only that much is
 * written, so a program built against an older header stays safe. */
zinc_status zinc_options_init(zinc_options *options, size_t size);

/* Fill `params` with "everything unset"; `size` as in zinc_options_init. */
zinc_status zinc_params_init(zinc_params *params, size_t size);

/* Load a model. `options` may be NULL for the defaults. On success *engine is set and must be
 * given to zinc_close; on failure it is NULL. */
zinc_status zinc_open(const zinc_options *options, zinc_engine **engine);

/* Cancel what runs, wait for it, and free the engine's memory, threads, files and video
 * memory. NULL is fine. The graphics driver may keep threads of its own. */
zinc_status zinc_close(zinc_engine *engine);

/* A chat reply. messages_json is NUL-terminated JSON: either the "messages" array of
 * /v1/chat/completions, or an object with "messages" and optionally "tools", "tool_choice",
 * "response_format", "stop", "reasoning_effort" and the sampling fields. `params` may be
 * NULL. `on_event` may be NULL. `result` may be NULL. Safe to call from several threads. */
zinc_status zinc_chat(zinc_engine *engine, const char *messages_json, const zinc_params *params,
                      zinc_event_fn on_event, void *user, zinc_result *result);

/* Continue raw text, with no chat template. Events are TEXT and DONE. With params unset it is
 * greedy (temperature 0). */
zinc_status zinc_complete(zinc_engine *engine, const char *prompt, size_t prompt_len,
                          const zinc_params *params, zinc_event_fn on_event, void *user,
                          zinc_result *result);

/* Text to token ids. Writes at most `capacity` ids to `tokens` and the count to *count.
 * ZINC_ERR_BUFFER if there are more than `capacity` (tokens may be NULL to ask). Control
 * tokens written out in the text, such as <|im_end|>, become their ids. */
zinc_status zinc_tokenize(zinc_engine *engine, const char *text, size_t text_len,
                          uint32_t *tokens, size_t capacity, size_t *count);

/* Token ids to text, NUL-terminated. *length is the bytes without the NUL; ZINC_ERR_BUFFER if
 * capacity is not larger (buffer may be NULL to ask). The bytes of a character cut off by the
 * last token are given as they are. */
zinc_status zinc_detokenize(zinc_engine *engine, const uint32_t *tokens, size_t count,
                            char *buffer, size_t capacity, size_t *length);

/* Stop every zinc_chat and zinc_complete running or waiting now. From any thread. */
zinc_status zinc_cancel(zinc_engine *engine);

/* Give memory back while idle: saved conversation state and caches. The next call brings back
 * what it needs, more slowly. ZINC_ERR_BUSY while calls run. Video memory stays until close. */
zinc_status zinc_trim(zinc_engine *engine);

/* The engine's figures as JSON (the shape of GET /zinc/stats), NUL-terminated; buffer and
 * length as in zinc_detokenize. */
zinc_status zinc_stats_json(zinc_engine *engine, char *buffer, size_t capacity, size_t *length);

#ifdef __cplusplus
}
#endif
#endif
