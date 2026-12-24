/* SPDX-License-Identifier: Apache-2.0
 * PresetRelay plain C API (spec v0.2 draft).
 *
 * For frameworks and languages that cannot use the C++ or Swift helpers (Rust, Zig, plain C, a hand-rolled engine):
 * link preset_relay.cpp once
 * (it needs a C++17 compiler but exposes only this C interface) and talk to it with these functions. It is the same
 * catalog as presetrelay::Catalog:
 * you hand it your presets as JSON and a few callbacks and it answers every request, including paging, limits,
 * throttling and events.
 *
 *     pr_catalog* c = pr_create("My Synth", "com.me.mysynth", PR_ACCESS_AUDITION, 10);   // ONE per process
 *     pr_set_records_json(c, "[{\"id\":\"factory/1\",\"name\":\"Init\"}, ...]");           // a JSON array of preset objects (each has "id" and "name")
 *     pr_set_revision(c, "build-42");
 *     pr_set_load(c, my_load, my_state);  pr_set_current(c, my_current, my_state);
 *     // in the doorway for your format (AU property, VST3, CLAP, ...):
 *     char* reply; size_t n; pr_handle(c, request, request_len, &reply, &n);  ...send reply...;  pr_free(reply);
 *
 * Thread safety: pr_handle may be called from any thread, concurrently. The setters may be called from any thread at
 * any time. Callbacks run on
 * the thread that called pr_handle (never the audio thread), one load, current or reference-state callback at a time;
 * if a preset change must happen
 * on your UI thread, do the hop inside your callback and return PR_LOAD_BUSY if it does not answer in time. Call
 * pr_destroy (or pr_shutdown) from your
 * plugin's destructor before the state your callbacks use goes away: it rejects new requests and waits up to two
 * seconds for a running async load.
 * Nothing in this API throws or aborts; pr_handle always produces a reply, and a request over 64 KiB gets bad_request.
 */
#ifndef PRESET_RELAY_C_H
#define PRESET_RELAY_C_H
#include <stddef.h>
#ifdef __cplusplus
extern "C" {
#endif

typedef struct pr_catalog pr_catalog;

enum { PR_ACCESS_CATALOG = 1, PR_ACCESS_AUDITION = 2, PR_ACCESS_INSIGHT = 3, PR_ACCESS_OPEN = 4 };

/* Results of the load callback. */
enum {
    PR_LOAD_OK = 0,
    PR_LOAD_NOT_FOUND = 1,
    PR_LOAD_NOT_AVAILABLE = 2,
    PR_LOAD_NOT_ENTITLED = 3,
    PR_LOAD_BUSY = 4,
    PR_LOAD_FAILED = 5,
    /* The user owns it but the plugin must be authorized in its own window. Write a reason ("expired", "not_activated",
     * "offline", "revoked") to message, or leave it empty. */
    PR_LOAD_NEEDS_AUTHORIZATION = 6,
    /* The plugin's own policy refuses this request. Write a short message, or leave it empty. */
    PR_LOAD_DENIED = 7
};

/* Results of the entitled callback, for one item (a pack id or a preset id). */
enum { PR_ENTITLED_UNKNOWN = 0, PR_ENTITLED_OWNED = 1, PR_ENTITLED_NOT_OWNED = 2 };

/* Returns NULL when memory runs out. loads_per_minute <= 0 means no limit. */
pr_catalog* pr_create(const char* plugin_name, const char* plugin_id, int access, int loads_per_minute);
/* Stops the catalog (see pr_shutdown) and frees it. No pr_ call may use it afterwards. NULL is ignored. */
void pr_destroy(pr_catalog*);
/* Rejects new requests (they answer `unsupported`), drops queued async loads and waits up to two seconds for a running
 * one. Idempotent. */
void pr_shutdown(pr_catalog*);

/* Your presets: a JSON array of objects, each with a string "id" (1 to 512 bytes, no NUL, stable) and a string "name".
 * Objects that are not valid
 * UTF-8 JSON, repeat an id or exceed 1 MiB are dropped. Replaces the previous list. */
void pr_set_records_json(pr_catalog*, const char* json_array);
/* Optional collections: a JSON array of {"id","name","kind","presetIds":[...]} */
void pr_set_collections_json(pr_catalog*, const char* json_array);
/* A string that changes whenever any record, collection or the packs change. Default (NULL or empty): a hash of the
 * content of all of them. */
void pr_set_revision(pr_catalog*, const char* revision);
/* 0 while you are still building the catalog (every request but hello and events answers "busy"); default 1. */
void pr_set_ready(pr_catalog*, int ready);
/* Optional description. kind: "instrument" | "effect" | "midi-effect" | "other". id_stability: "permanent" |
 * "per-install" | "session". */
void pr_set_kind(pr_catalog*, const char* kind);
void pr_set_id_stability(pr_catalog*, const char* id_stability);

/* Apply a preset; return only after it has taken effect. On PR_LOAD_FAILED write a short reason to message (capacity
 * message_cap, NUL included).
 * Passing NULL removes the callback and `load` is no longer offered. */
typedef int (*pr_load_fn)(void* user, const char* id, char* message, size_t message_cap);
void pr_set_load(pr_catalog*, pr_load_fn, void* user);
/* Like pr_set_load, and used instead of it when both are set: `reveal` is 1 when the host asked to show the preset in
 * your own window
 * (ignore it if you cannot). Passing NULL removes the callback. */
typedef int (*pr_load_reveal_fn)(void* user, const char* id, int reveal, char* message, size_t message_cap);
void pr_set_load_reveal(pr_catalog*, pr_load_reveal_fn, void* user);
/* Optional (level 2, spec 6): whether the user owns a pack or a preset. Called once per distinct item asked (each 1 to
 * 512 bytes).
 * It answers `entitled` only; a load that the user may not make is refused by your load callback
 * (PR_LOAD_NOT_ENTITLED).
 * Return a PR_ENTITLED_* code; anything else counts as unknown. Passing NULL removes the callback and `entitled` is no
 * longer offered. */
typedef int (*pr_entitled_fn)(void* user, const char* item);
void pr_set_entitled(pr_catalog*, pr_entitled_fn, void* user);
/* Optional (level 2, spec 6): write a SMALL state that points at preset `id` inside your plugin, as base64, plus its
 * kind (a short
 * string) and optionally a JSON array of {"kind","name"} the preset needs (or empty). Restored through your own state
 * API it must
 * load that preset from your own library; it must never carry the program, samples or anything decrypted.
 * Return a PR_LOAD_* code. The buffers hold 8193, 128 and 2048 bytes including the NUL, so the base64 text is at most
 * 8192 characters.
 * Passing NULL removes the callback. */
typedef int (*pr_reference_state_fn)(void* user, const char* id, char* state_base64, size_t state_cap, char* state_kind,
                                     size_t kind_cap, char* requires_json, size_t requires_cap);
void pr_set_reference_state(pr_catalog*, pr_reference_state_fn, void* user);
/* Report the current preset: write its id (empty string if unknown; at most 512 bytes) and set *modified to 1 if
 * loading another would discard
 * unsaved edits. Passing NULL removes the callback. */
typedef void (*pr_current_fn)(void* user, char* id, size_t id_cap, int* modified);
void pr_set_current(pr_catalog*, pr_current_fn, void* user);

/* Rights of the preset loaded right now (spec 7.1): a JSON object such as
 * {"level":"restricted","pack":"vintage-brass"}, or NULL when
 * unspecified or free. Call it whenever the loaded preset changes (including a preset the user picks in your own
 * browser). */
void pr_set_current_rights_json(pr_catalog*, const char* json_object_or_null);

/* Optional (spec 3.4, 7): plugin-wide policy, a JSON object such as {"ai":"ask","training":"deny"}, and per-pack
 * rights/policy, a JSON array of
 * {"id","name","rights":{...},"policy":{...}}. Either may be NULL. */
void pr_set_policy_json(pr_catalog*, const char* json_object_or_null);
void pr_set_packs_json(pr_catalog*, const char* json_array_or_null);

/* Plugin-wide authorization state (spec 6), a JSON object such as {"state":"needed","reason":"expired"} or
 * {"state":"ok"}, or NULL to say nothing.
 * Call it whenever the state changes. Reported in `hello` and `current`; post the change to your host with an
 * `authorizationChanged` event if you use `events`. */
void pr_set_authorization_json(pr_catalog*, const char* json_object_or_null);

/* Queue an event for hosts that poll `events`: a JSON object such as {"type":"presetChanged","id":"factory/1"} (at most
 * 64 KiB; anything else is
 * dropped). Types and their required keys are in the spec. */
void pr_post_event(pr_catalog*, const char* json_object);

/* Kill switch: 0 makes every request answer `unsupported` with no `relay` key (hosts then treat the plugin as not
 * taking part). Default 1. */
void pr_set_enabled(pr_catalog*, int enabled);

/* Answer one request. The reply (a NUL-terminated JSON string, *reply_len bytes without the NUL) is allocated by the
 * library: release it with pr_free.
 * If memory runs out *reply is NULL and *reply_len is 0. */
void pr_handle(pr_catalog*, const char* request, size_t request_len, char** reply, size_t* reply_len);
void pr_free(char*);

#ifdef __cplusplus
}
#endif
#endif
