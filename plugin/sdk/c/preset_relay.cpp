// SPDX-License-Identifier: Apache-2.0
// The plain C API (preset_relay.h) on top of presetrelay::Catalog. Compile once, C++17. No exception leaves a function
// here.
#include "preset_relay.h"

#include <cstdlib>
#include <cstring>
#include <map>
#include <memory>
#include <mutex>
#include <string>
#include <vector>

#include "PresetRelayCatalog.h"

using namespace presetrelay;

struct pr_catalog {
    std::mutex m;   // guards the callbacks and data below
    std::vector<std::string> records, collections;
    std::string revision;
    bool ready = true;
    pr_load_fn loadFn = nullptr;
    void* loadUser = nullptr;
    pr_load_reveal_fn revealFn = nullptr;
    void* revealUser = nullptr;
    pr_entitled_fn entitledFn = nullptr;
    void* entitledUser = nullptr;
    pr_reference_state_fn refFn = nullptr;
    void* refUser = nullptr;
    pr_current_fn currentFn = nullptr;
    void* currentUser = nullptr;
    std::string currentRights;
    std::string authorization;
    // Declared last so it is destroyed first: its worker thread stops before the state above goes away.
    std::unique_ptr<Catalog> catalog;
};

// Splits a JSON array into its top-level objects.
static std::vector<std::string> splitArray(const char* json) {
    std::vector<std::string> out;
    if (!json) return out;
    const std::string s = json;
    std::size_t i = mini::skipWs(s, 0);
    if (i >= s.size() || s[i] != '[') return out;
    for (++i; i < s.size();) {
        i = mini::skipWs(s, i);
        if (i >= s.size() || s[i] == ']') break;
        if (s[i] == ',') { ++i; continue; }
        const std::size_t e = mini::valueEnd(s, i);
        if (e == std::string::npos || e <= i) break;
        if (s[i] == '{') out.push_back(s.substr(i, e - i));
        i = e;
    }
    return out;
}

static LoadOutcome outcomeFromCode(int code, const char* message) {
    switch (code) {
        case PR_LOAD_OK: return LoadOutcome::ok();
        case PR_LOAD_NOT_FOUND: return LoadOutcome::notFound();
        case PR_LOAD_NOT_AVAILABLE: return LoadOutcome::notAvailable();
        case PR_LOAD_NOT_ENTITLED: return LoadOutcome::notEntitled();
        case PR_LOAD_BUSY: return LoadOutcome::busy();
        case PR_LOAD_NEEDS_AUTHORIZATION: return LoadOutcome::needsAuthorization(message);
        case PR_LOAD_DENIED: return LoadOutcome::denied(message);
        default: return LoadOutcome::failed(message);
    }
}

static std::function<LoadOutcome(const std::string&)> makeLoad(pr_catalog* c) {
    return [c](const std::string& id) -> LoadOutcome {
        pr_load_fn fn;
        void* user;
        {
            std::lock_guard<std::mutex> g(c->m);
            fn = c->loadFn;
            user = c->loadUser;
        }
        if (!fn) return LoadOutcome::failed("not implemented");
        char msg[256] = {0};
        const int code = fn(user, id.c_str(), msg, sizeof msg);
        msg[sizeof msg - 1] = 0;
        return outcomeFromCode(code, msg);
    };
}

static std::function<LoadOutcome(const std::string&, bool)> makeLoadReveal(pr_catalog* c) {
    return [c](const std::string& id, bool reveal) -> LoadOutcome {
        pr_load_reveal_fn fn;
        void* user;
        {
            std::lock_guard<std::mutex> g(c->m);
            fn = c->revealFn;
            user = c->revealUser;
        }
        if (!fn) return LoadOutcome::failed("not implemented");
        char msg[256] = {0};
        const int code = fn(user, id.c_str(), reveal ? 1 : 0, msg, sizeof msg);
        msg[sizeof msg - 1] = 0;
        return outcomeFromCode(code, msg);
    };
}

static std::function<std::map<std::string, std::string>(const std::vector<std::string>&)> makeEntitled(pr_catalog* c) {
    return [c](const std::vector<std::string>& items) {
        pr_entitled_fn fn;
        void* user;
        {
            std::lock_guard<std::mutex> g(c->m);
            fn = c->entitledFn;
            user = c->entitledUser;
        }
        std::map<std::string, std::string> out;
        if (!fn) return out;
        for (const auto& item : items) {
            const int code = fn(user, item.c_str());
            out[item] = code == PR_ENTITLED_OWNED ? "owned" : code == PR_ENTITLED_NOT_OWNED ? "not_owned" : "unknown";
        }
        return out;
    };
}

static std::function<CurrentPreset()> makeCurrent(pr_catalog* c) {
    return [c]() -> CurrentPreset {
        pr_current_fn fn;
        void* user;
        {
            std::lock_guard<std::mutex> g(c->m);
            fn = c->currentFn;
            user = c->currentUser;
        }
        CurrentPreset preset;
        if (!fn) return preset;
        char id[600] = {0};
        int modified = 0;
        fn(user, id, sizeof id, &modified);
        id[sizeof id - 1] = 0;
        preset.id = id;
        preset.modified = modified != 0;
        std::lock_guard<std::mutex> g(c->m);
        preset.rightsJson = c->currentRights;
        return preset;
    };
}

static std::function<ReferenceState(const std::string&)> makeReferenceState(pr_catalog* c) {
    return [c](const std::string& id) -> ReferenceState {
        pr_reference_state_fn fn;
        void* user;
        {
            std::lock_guard<std::mutex> g(c->m);
            fn = c->refFn;
            user = c->refUser;
        }
        ReferenceState r;
        if (!fn) {
            r.outcome = LoadOutcome::failed("not implemented");
            return r;
        }
        char state[8193] = {0}, kind[128] = {0}, requires_[2048] = {0};
        const int code = fn(user, id.c_str(), state, sizeof state, kind, sizeof kind, requires_, sizeof requires_);
        state[sizeof state - 1] = kind[sizeof kind - 1] = requires_[sizeof requires_ - 1] = 0;
        if (code == PR_LOAD_OK) {
            r.stateBase64 = state;
            r.stateKind = kind;
            r.requiresJson = requires_;
        } else if (code == PR_LOAD_NEEDS_AUTHORIZATION || code == PR_LOAD_NOT_FOUND || code == PR_LOAD_NOT_AVAILABLE ||
                   code == PR_LOAD_NOT_ENTITLED || code == PR_LOAD_BUSY || code == PR_LOAD_DENIED) {
            r.outcome = outcomeFromCode(code, "");
        } else {
            r.outcome = LoadOutcome::failed("could not make a reference state");
        }
        return r;
    };
}

extern "C" {

pr_catalog* pr_create(const char* name, const char* id, int access, int loadsPerMinute) {
    try {
        auto c = std::make_unique<pr_catalog>();
        pr_catalog* raw = c.get();
        const int level = access < 1 ? 1 : access > 4 ? 4 : access;
        c->catalog = std::make_unique<Catalog>(name ? name : "", id ? id : "", static_cast<Access>(level),
                loadsPerMinute);
        c->catalog->reconfigure([raw](CatalogConfig& cfg) {
            cfg.records = [raw] {
                std::lock_guard<std::mutex> g(raw->m);
                return raw->records;
            };
            cfg.collections = [raw] {
                std::lock_guard<std::mutex> g(raw->m);
                return raw->collections;
            };
            cfg.authorizationJson = [raw]() -> std::string {
                std::lock_guard<std::mutex> g(raw->m);
                return raw->authorization;
            };
            cfg.isReady = [raw] {
                std::lock_guard<std::mutex> g(raw->m);
                return raw->ready;
            };
        });
        return c.release();
    } catch (...) {
        return nullptr;
    }
}

void pr_shutdown(pr_catalog* c) {
    if (!c) return;
    try { c->catalog->shutdown(); } catch (...) {}
}

void pr_destroy(pr_catalog* c) {
    if (!c) return;
    pr_shutdown(c);
    try { delete c; } catch (...) {}
}

void pr_set_records_json(pr_catalog* c, const char* json) {
    if (!c) return;
    try {
        auto v = splitArray(json);
        std::lock_guard<std::mutex> g(c->m);
        c->records = std::move(v);
    } catch (...) {}
}

void pr_set_collections_json(pr_catalog* c, const char* json) {
    if (!c) return;
    try {
        auto v = splitArray(json);
        std::lock_guard<std::mutex> g(c->m);
        c->collections = std::move(v);
    } catch (...) {}
}

void pr_set_revision(pr_catalog* c, const char* revision) {
    if (!c) return;
    try {
        const std::string rev = revision ? revision : "";
        {
            std::lock_guard<std::mutex> g(c->m);
            c->revision = rev;
        }
        // Without a revision of its own the catalog hashes the content of every record, which is what a changed list
        // needs.
        c->catalog->reconfigure([c, &rev](CatalogConfig& cfg) {
            if (rev.empty()) {
                cfg.revision = nullptr;
            } else {
                cfg.revision = [c]() -> std::string {
                    std::lock_guard<std::mutex> g(c->m);
                    return c->revision;
                };
            }
        });
    } catch (...) {}
}

void pr_set_ready(pr_catalog* c, int ready) {
    if (!c) return;
    try {
        std::lock_guard<std::mutex> g(c->m);
        c->ready = ready != 0;
    } catch (...) {}
}

void pr_set_kind(pr_catalog* c, const char* kind) {
    if (!c) return;
    try {
        const std::string v = kind ? kind : "instrument";
        c->catalog->reconfigure([&v](CatalogConfig& cfg) { cfg.kind = v; });
    } catch (...) {}
}

void pr_set_id_stability(pr_catalog* c, const char* stability) {
    if (!c) return;
    try {
        const std::string v = stability ? stability : "permanent";
        c->catalog->reconfigure([&v](CatalogConfig& cfg) { cfg.idStability = v; });
    } catch (...) {}
}

void pr_set_enabled(pr_catalog* c, int enabled) {
    if (c) c->catalog->setEnabled(enabled != 0);
}

void pr_set_load(pr_catalog* c, pr_load_fn fn, void* user) {
    if (!c) return;
    try {
        {
            std::lock_guard<std::mutex> g(c->m);
            c->loadFn = fn;
            c->loadUser = user;
        }
        c->catalog->reconfigure([c, fn](CatalogConfig& cfg) {
            if (fn) cfg.load = makeLoad(c);
            else cfg.load = nullptr;
        });
    } catch (...) {}
}

void pr_set_load_reveal(pr_catalog* c, pr_load_reveal_fn fn, void* user) {
    if (!c) return;
    try {
        {
            std::lock_guard<std::mutex> g(c->m);
            c->revealFn = fn;
            c->revealUser = user;
        }
        c->catalog->reconfigure([c, fn](CatalogConfig& cfg) {
            if (fn) cfg.loadReveal = makeLoadReveal(c);
            else cfg.loadReveal = nullptr;
        });
    } catch (...) {}
}

void pr_set_entitled(pr_catalog* c, pr_entitled_fn fn, void* user) {
    if (!c) return;
    try {
        {
            std::lock_guard<std::mutex> g(c->m);
            c->entitledFn = fn;
            c->entitledUser = user;
        }
        c->catalog->reconfigure([c, fn](CatalogConfig& cfg) {
            if (fn) cfg.entitled = makeEntitled(c);
            else cfg.entitled = nullptr;
        });
    } catch (...) {}
}

void pr_set_reference_state(pr_catalog* c, pr_reference_state_fn fn, void* user) {
    if (!c) return;
    try {
        {
            std::lock_guard<std::mutex> g(c->m);
            c->refFn = fn;
            c->refUser = user;
        }
        // The operation is offered (and listed in hello) only while a callback is set.
        c->catalog->reconfigure([c, fn](CatalogConfig& cfg) {
            if (fn) cfg.referenceState = makeReferenceState(c);
            else cfg.referenceState = nullptr;
        });
    } catch (...) {}
}

void pr_set_current(pr_catalog* c, pr_current_fn fn, void* user) {
    if (!c) return;
    try {
        {
            std::lock_guard<std::mutex> g(c->m);
            c->currentFn = fn;
            c->currentUser = user;
        }
        c->catalog->reconfigure([c, fn](CatalogConfig& cfg) {
            if (fn) cfg.current = makeCurrent(c);
            else cfg.current = nullptr;
        });
    } catch (...) {}
}

void pr_set_policy_json(pr_catalog* c, const char* json) {
    if (!c) return;
    try {
        const std::string v = json ? json : "";
        c->catalog->reconfigure([&v](CatalogConfig& cfg) { cfg.policyJson = v; });
    } catch (...) {}
}

void pr_set_packs_json(pr_catalog* c, const char* json) {
    if (!c) return;
    try {
        const std::string v = json ? json : "";
        c->catalog->reconfigure([&v](CatalogConfig& cfg) { cfg.packsJson = v; });
    } catch (...) {}
}

void pr_set_authorization_json(pr_catalog* c, const char* json) {
    if (!c) return;
    try {
        std::lock_guard<std::mutex> g(c->m);
        c->authorization = json ? json : "";
    } catch (...) {}
}

void pr_set_current_rights_json(pr_catalog* c, const char* json) {
    if (!c) return;
    try {
        std::lock_guard<std::mutex> g(c->m);
        c->currentRights = json ? json : "";
    } catch (...) {}
}

void pr_post_event(pr_catalog* c, const char* json) {
    if (!c || !json) return;
    try { c->catalog->events.post(json); } catch (...) {}
}

void pr_handle(pr_catalog* c, const char* request, size_t len, char** reply, size_t* replyLen) {
    if (replyLen) *replyLen = 0;
    if (!reply) return;
    *reply = nullptr;
    if (!c) return;
    std::string out;
    try {
        const bool usable = request && len <= kMaxRequestBytes;
        out = usable ? c->catalog->handleRequest(std::string(request, len)) : errorReply("bad_request",
                "request missing or too large");
    } catch (...) {
        out = "{\"ok\":false,\"error\":{\"code\":\"failed\",\"message\":\"internal error\"}}";
    }
    char* p = static_cast<char*>(std::malloc(out.size() + 1));
    if (!p) return;
    std::memcpy(p, out.c_str(), out.size() + 1);
    *reply = p;
    if (replyLen) *replyLen = out.size();
}

void pr_free(char* p) { std::free(p); }

}  // extern "C"
