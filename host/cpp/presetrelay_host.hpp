// SPDX-License-Identifier: Apache-2.0
// PresetRelay host core for C++ hosts (DAWs, librarians): one header, C++17, no dependencies.
// Mirrors host/swift/Sources/PresetRelayHost and implements host/guide/HOSTING.md sections 2 to 5.
//
// The host supplies one function, `Transport`: it carries one request line to one plugin instance and returns the
// reply line. This library never loads a plugin, starts a process, opens a file or touches a thread; it builds
// requests, parses and cleans replies, and keeps the rules (paging, retries, throttling, error mapping).
// Run it off the audio thread. One `Client` serves one plugin instance and one call at a time.
//
// Errors: the client API returns `Result<T>` and never throws. A `Transport` may throw `TransportError` (caught
// here); with exceptions disabled use `Client::fromTry` and return the error in the `Result`.
// JSON: objects keep the LAST value of a repeated key and are sorted by key.
#ifndef PRESETRELAY_HOST_HPP
#define PRESETRELAY_HOST_HPP

#include <algorithm>
#include <array>
#include <cctype>
#include <chrono>
#include <cmath>
#include <cstddef>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <limits>
#include <map>
#include <memory>
#include <optional>
#include <set>
#include <stdexcept>
#include <string>
#include <string_view>
#include <thread>
#include <type_traits>
#include <utility>
#include <vector>

#if defined(__cpp_exceptions) || defined(__EXCEPTIONS) || defined(_CPPUNWIND)
#define PRESETRELAY_HOST_EXCEPTIONS 1
#else
#define PRESETRELAY_HOST_EXCEPTIONS 0
#endif

namespace presetrelay::host {

// ---------------------------------------------------------------------------------------------------------------
// Errors and results

/// A failure a host handles. For `Plugin`, `code` is a spec 6 code (unknown codes arrive as `failed`).
struct RelayError {
  enum class Kind { NotParticipating, Timeout, Transport, Protocol, Plugin };
  Kind kind = Kind::Protocol;
  std::string code;         // `Plugin` only
  std::string message;      // cleaned text from the plugin, or the host's own description
  std::int64_t retryAfterMs = 0;  // 0 = none; `rate_limited` always carries a positive value

  static RelayError plugin(std::string code, std::string message = {}, std::int64_t retryAfterMs = 0) {
    return {Kind::Plugin, std::move(code), std::move(message), retryAfterMs};
  }
  static RelayError protocol(std::string message) { return {Kind::Protocol, {}, std::move(message), 0}; }
  static RelayError transport(std::string message) { return {Kind::Transport, {}, std::move(message), 0}; }
  static RelayError timeout(std::string message = "timeout") { return {Kind::Timeout, {}, std::move(message), 0}; }
  static RelayError notParticipating() { return {Kind::NotParticipating, {}, "not participating", 0}; }

  bool isPlugin(std::string_view c) const { return kind == Kind::Plugin && code == c; }
  bool operator==(const RelayError& o) const {
    return kind == o.kind && code == o.code && message == o.message && retryAfterMs == o.retryAfterMs;
  }
  bool operator!=(const RelayError& o) const { return !(*this == o); }
};

#if PRESETRELAY_HOST_EXCEPTIONS
/// Thrown by `Result::orThrow` for hosts that prefer exceptions.
class RelayException : public std::runtime_error {
 public:
  explicit RelayException(RelayError e)
      : std::runtime_error(e.code.empty() ? e.message : e.code), error_(std::move(e)) {}
  const RelayError& error() const { return error_; }

 private:
  RelayError error_;
};
#endif

/// A value or an error. `value()` needs `ok()`; read it only after checking.
template <class T, class E = RelayError>
class Result {
 public:
  Result(T v) : value_(std::move(v)) {}  // NOLINT: implicit so `return x;` works
  Result(E e) : error_(std::move(e)) {}  // NOLINT

  bool ok() const { return value_.has_value(); }
  explicit operator bool() const { return ok(); }
  T& value() { return *value_; }
  const T& value() const { return *value_; }
  const E& error() const { return *error_; }
  T valueOr(T fallback) const { return value_ ? *value_ : std::move(fallback); }
#if PRESETRELAY_HOST_EXCEPTIONS
  T& orThrow() {
    if (!value_) throw RelayException(*error_);
    return *value_;
  }
#endif

 private:
  std::optional<T> value_;
  std::optional<E> error_;
};

struct Unit {};

/// Thrown by a `Transport` that cannot deliver a request or get a reply in time.
class TransportError : public std::runtime_error {
 public:
  explicit TransportError(const std::string& what, bool timedOut = false)
      : std::runtime_error(what), timedOut_(timedOut) {}
  bool timedOut() const { return timedOut_; }

 private:
  bool timedOut_;
};

/// Carries one request line (compact JSON, at most 64 KiB) to one plugin instance and returns its reply line.
/// The timeout is the plugin's `limits.timeoutMs` (30000 until known). May throw `TransportError`.
using Transport = std::function<std::string(const std::string& requestJson, std::chrono::milliseconds timeout)>;
/// The same without exceptions: return the reply, or a `Timeout` or `Transport` error.
using TryTransport =
    std::function<Result<std::string>(const std::string& requestJson, std::chrono::milliseconds timeout)>;

/// Sleeping and the time, replaceable so tests run instantly.
struct Clock {
  std::function<void(std::chrono::milliseconds)> sleep;
  std::function<std::chrono::steady_clock::time_point()> now;

  static Clock system();
};

// ---------------------------------------------------------------------------------------------------------------
// Caps and defaults (HOSTING.md sections 3 and 4)

/// Limits applied to everything a plugin returns. Text limits count Unicode code points.
struct HostCaps {
  std::size_t requestBytes = 64 * 1024;
  std::size_t replyBytes = 16 * 1024 * 1024;
  std::size_t idBytes = 512;
  std::size_t nameChars = 200;
  std::size_t descriptionChars = 2000;
  std::size_t tags = 32;
  std::size_t tagChars = 64;
  std::size_t categoryPaths = 8;
  std::size_t categoryDepth = 6;
  std::size_t fieldKeys = 32;
  std::size_t fieldValues = 32;
  std::size_t fieldValueChars = 200;
  std::size_t pages = 500;
  std::size_t presets = 200000;
  // reply text of one whole listing, all pages; a page that would pass it is not kept
          std::size_t listingBytes = 64 * 1024 * 1024;
  std::size_t recordBytes = 1024 * 1024;        // one record, estimated from its parsed size; a larger one is dropped
  std::size_t stateChars = 8192;
  std::size_t packs = 1000;
  std::size_t collections = 5000;
  std::size_t events = 1000;
  std::size_t listItems = 256;  // entries in short lists: uses, requires, ops, fieldDefs
  std::size_t messageChars = 500;
};

/// Values used when a plugin gives none; all times in milliseconds.
struct HostDefaults {
  std::int64_t timeoutMs = 30000;
  std::int64_t retryAfterMs = 60000;      // `rate_limited` without a usable `retryAfterMs`
  std::int64_t maxRetryWaitMs = 300000;   // longer waits are returned to the caller, not slept through
  std::int64_t pageLimit = 500;
  std::int64_t helloRetryIntervalMs = 1500;
  std::int64_t helloRetryBudgetMs = 60000;
  int listingRestarts = 3;
  int listingRateLimits = 3;              // `rate_limited` refusals tolerated inside one listing
  std::int64_t loadPollIntervalMs = 100;
  std::int64_t loadPollBudgetMs = 2000;
  std::int64_t loadWindowMs = 60000;
  std::int64_t listingDeadlineMs = 600000;  // a whole listing, retries and waits included (`timeout` error after it)
  std::int64_t loadDeadlineMs = 120000;     // a `load` including its asynchronous wait and verification
  std::int64_t startLimitMs = 60000;      // how long a helper gets to start a plugin that states no `startupMs`
};

/// Longest wait a plugin can ask for with `retryAfterMs`; larger values are clamped to it.
inline constexpr std::int64_t kMaxRetryAfterMs = 600000;

/// Longest `startupMs` a plugin may state (spec 3.3).
inline constexpr std::int64_t kMaxStartupMs = 600000;
/// A plugin whose `startupMs` is over this runs alone (HOSTING.md section 1).
inline constexpr std::int64_t kHeavyStartupMs = 5000;

/// The start limit for a plugin, in milliseconds: at least twice `startupMs`, never below the default limit.
inline std::int64_t startLimitMs(std::optional<std::int64_t> startupMs, const HostDefaults& d = {}) {
  return (std::max<std::int64_t>)(d.startLimitMs, 2 * startupMs.value_or(0));
}

/// True when the plugin takes long enough to start that a host runs it one at a time.
inline bool isHeavy(std::optional<std::int64_t> startupMs) { return startupMs.value_or(0) > kHeavyStartupMs; }

// ---------------------------------------------------------------------------------------------------------------
// JSON

/// A JSON value. Numbers without fraction or exponent that fit 64 bits are `Int`, all others `Double`.
class Value {
 public:
  enum class Type { Null, Bool, Int, Double, String, Array, Object };
  using Array = std::vector<Value>;
  using Member = std::pair<std::string, Value>;
  using Object = std::vector<Member>;  // sorted by key, keys unique

  Value() = default;
  Value(std::nullptr_t) {}  // NOLINT
  Value(bool b) : type_(Type::Bool), i_(b ? 1 : 0) {}  // NOLINT
  template <class T, std::enable_if_t<std::is_integral_v<T> && !std::is_same_v<T, bool>, int> = 0>
  Value(T v) : type_(Type::Int), i_(static_cast<std::int64_t>(v)) {}  // NOLINT
  Value(double d) : type_(Type::Double), d_(d) {}  // NOLINT
  Value(const char* s) : type_(Type::String), s_(s) {}  // NOLINT
  Value(std::string s) : type_(Type::String), s_(std::move(s)) {}  // NOLINT

  static Value array() { Value v; v.type_ = Type::Array; v.a_ = std::make_unique<Array>(); return v; }
  static Value object() { Value v; v.type_ = Type::Object; v.o_ = std::make_unique<Object>(); return v; }

  Value(const Value& o) { copyFrom(o); }
  Value(Value&&) noexcept = default;
  Value& operator=(const Value& o) {
    if (this != &o) { Value t(o); *this = std::move(t); }
    return *this;
  }
  Value& operator=(Value&&) noexcept = default;

  Type type() const { return type_; }
  bool isNull() const { return type_ == Type::Null; }
  bool isBool() const { return type_ == Type::Bool; }
  bool isInt() const { return type_ == Type::Int; }
  bool isNumber() const { return type_ == Type::Int || type_ == Type::Double; }
  bool isString() const { return type_ == Type::String; }
  bool isArray() const { return type_ == Type::Array; }
  bool isObject() const { return type_ == Type::Object; }

  /// The string, or nullptr when this is not a string.
  const std::string* asString() const { return type_ == Type::String ? &s_ : nullptr; }
  /// A boolean literal; the integers 0 and 1 count too (spec 5).
  std::optional<bool> asBool() const {
    if (type_ == Type::Bool) return i_ != 0;
    if (type_ == Type::Int && (i_ == 0 || i_ == 1)) return i_ == 1;
    if (type_ == Type::Double && (d_ == 0.0 || d_ == 1.0)) return d_ == 1.0;
    return std::nullopt;
  }
  /// An integer; a double counts when it is whole and below 1e15. Booleans are not integers.
  std::optional<std::int64_t> asInt() const {
    if (type_ == Type::Int) return i_;
    if (type_ == Type::Double && d_ == std::floor(d_) && std::fabs(d_) < 1e15) return static_cast<std::int64_t>(d_);
    return std::nullopt;
  }
  double asDouble() const { return type_ == Type::Int ? static_cast<double>(i_) : d_; }
  const Array* asArray() const { return a_.get(); }
  const Object* asObject() const { return o_.get(); }

  /// The member of an object; nullptr when absent or when this is not an object. A JSON null member is returned.
  const Value* get(std::string_view key) const {
    if (!o_) return nullptr;
    auto it = find(key);
    return (it != o_->end() && it->first == key) ? &it->second : nullptr;
  }
  bool has(std::string_view key) const { return get(key) != nullptr; }

  /// Sets an object member (this must be an object). Returns *this for chaining.
  Value& set(std::string key, Value v) {
    if (!o_) return *this;
    auto it = find(key);
    if (it != o_->end() && it->first == key) it->second = std::move(v);
    else o_->insert(it, Member(std::move(key), std::move(v)));
    return *this;
  }
  void erase(std::string_view key) {
    if (!o_) return;
    auto it = find(key);
    if (it != o_->end() && it->first == key) o_->erase(it);
  }
  /// Appends to an array (this must be an array).
  Value& push(Value v) {
    if (a_) a_->push_back(std::move(v));
    return *this;
  }

  /// Compact JSON. Non-ASCII text stays as UTF-8; non-finite doubles become null.
  std::string dump() const { std::string s; dumpTo(s); return s; }

  bool operator==(const Value& o) const {
    if (isNumber() && o.isNumber()) {
      if (type_ == Type::Int && o.type_ == Type::Int) return i_ == o.i_;
      return asDouble() == o.asDouble();
    }
    if (type_ != o.type_) return false;
    switch (type_) {
      case Type::Null: return true;
      case Type::Bool: return i_ == o.i_;
      case Type::String: return s_ == o.s_;
      case Type::Array: return *a_ == *o.a_;
      case Type::Object: return *o_ == *o.o_;
      default: return false;
    }
  }
  bool operator!=(const Value& o) const { return !(*this == o); }

 private:
  friend class JsonParser;
  Type type_ = Type::Null;
  std::int64_t i_ = 0;
  double d_ = 0;
  std::string s_;
  std::unique_ptr<Array> a_;
  std::unique_ptr<Object> o_;

  Object::iterator find(std::string_view key) const {
    auto less = [](const Member& m, std::string_view k) { return m.first < k; };
    return std::lower_bound(o_->begin(), o_->end(), key, less);
  }

  void copyFrom(const Value& o) {
    type_ = o.type_; i_ = o.i_; d_ = o.d_; s_ = o.s_;
    if (o.a_) a_ = std::make_unique<Array>(*o.a_);
    if (o.o_) o_ = std::make_unique<Object>(*o.o_);
  }

  static void quote(std::string& out, const std::string& s) {
    static const char* hex = "0123456789abcdef";
    out += '"';
    for (unsigned char c : s) {
      switch (c) {
        case '"': out += "\\\""; break;
        case '\\': out += "\\\\"; break;
        case '\n': out += "\\n"; break;
        case '\r': out += "\\r"; break;
        case '\t': out += "\\t"; break;
        case '\b': out += "\\b"; break;
        case '\f': out += "\\f"; break;
        default:
          if (c < 0x20) { out += "\\u00"; out += hex[c >> 4]; out += hex[c & 15]; }
          else out += static_cast<char>(c);
      }
    }
    out += '"';
  }

  void dumpTo(std::string& out) const {
    switch (type_) {
      case Type::Null: out += "null"; break;
      case Type::Bool: out += i_ ? "true" : "false"; break;
      case Type::Int: out += std::to_string(i_); break;
      case Type::Double: out += doubleText(d_, "null"); break;
      case Type::String: quote(out, s_); break;
      case Type::Array: {
        out += '[';
        bool first = true;
        for (const Value& v : *a_) { if (!first) out += ','; first = false; v.dumpTo(out); }
        out += ']';
        break;
      }
      case Type::Object: {
        out += '{';
        bool first = true;
        for (const Member& m : *o_) {
          if (!first) out += ',';
          first = false;
          quote(out, m.first);
          out += ':';
          m.second.dumpTo(out);
        }
        out += '}';
        break;
      }
    }
  }

 public:
  /// A double as text with a '.' whatever the C locale says; `nonFinite` is returned for NaN and infinity.
  static std::string doubleText(double d, const char* nonFinite) {
    if (!std::isfinite(d)) return nonFinite;
    char buf[40];
    std::snprintf(buf, sizeof buf, "%.15g", d);
    std::string s = buf;
    std::replace(s.begin(), s.end(), ',', '.');
    return s;
  }
};

inline Clock Clock::system() {
  return {[](std::chrono::milliseconds ms) {
            if (ms.count() > 0) std::this_thread::sleep_for(ms);
          },
          [] { return std::chrono::steady_clock::now(); }};
}

namespace detail {

constexpr std::uint32_t kBadCodePoint = 0xFFFFFFFFu;

/// Decodes one code point of UTF-8 at `i` and advances. Overlong forms, surrogates and values above U+10FFFF are
/// invalid; an invalid byte returns `kBadCodePoint` and advances by one.
inline std::uint32_t decodeUtf8(std::string_view s, std::size_t& i) {
  const unsigned char c = static_cast<unsigned char>(s[i]);
  if (c < 0x80) { ++i; return c; }
  int n;
  std::uint32_t cp, min;
  if (c >= 0xC2 && c <= 0xDF) { n = 1; cp = c & 0x1Fu; min = 0x80; }
  else if ((c & 0xF0) == 0xE0) { n = 2; cp = c & 0x0Fu; min = 0x800; }
  else if (c >= 0xF0 && c <= 0xF4) { n = 3; cp = c & 0x07u; min = 0x10000; }
  else { ++i; return kBadCodePoint; }
  if (i + static_cast<std::size_t>(n) >= s.size()) { ++i; return kBadCodePoint; }
  for (int k = 1; k <= n; ++k) {
    const unsigned char b = static_cast<unsigned char>(s[i + static_cast<std::size_t>(k)]);
    if ((b & 0xC0) != 0x80) { ++i; return kBadCodePoint; }
    cp = (cp << 6) | (b & 0x3Fu);
  }
  if (cp < min || cp > 0x10FFFF || (cp >= 0xD800 && cp <= 0xDFFF)) { ++i; return kBadCodePoint; }
  i += static_cast<std::size_t>(n) + 1;
  return cp;
}

inline void appendUtf8(std::string& out, std::uint32_t cp) {
  if (cp < 0x80) out += static_cast<char>(cp);
  else if (cp < 0x800) { out += static_cast<char>(0xC0 | (cp >> 6)); out += static_cast<char>(0x80 | (cp & 0x3F)); }
  else if (cp < 0x10000) {
    out += static_cast<char>(0xE0 | (cp >> 12));
    out += static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
    out += static_cast<char>(0x80 | (cp & 0x3F));
  } else {
    out += static_cast<char>(0xF0 | (cp >> 18));
    out += static_cast<char>(0x80 | ((cp >> 12) & 0x3F));
    out += static_cast<char>(0x80 | ((cp >> 6) & 0x3F));
    out += static_cast<char>(0x80 | (cp & 0x3F));
  }
}

/// The first `n` code points of `s` (bytes that are not valid UTF-8 are dropped).
inline std::string takeCodePoints(std::string_view s, std::size_t n) {
  std::string out;
  std::size_t i = 0, count = 0;
  while (i < s.size() && count < n) {
    const std::uint32_t cp = decodeUtf8(s, i);
    if (cp == kBadCodePoint) continue;
    appendUtf8(out, cp);
    ++count;
  }
  return out;
}

/// Bytes a parsed value takes on the wire, roughly: strings and keys plus a few bytes for every value.
inline std::size_t approxBytes(const Value& v) {
  std::size_t n = 8;
  if (const std::string* s = v.asString()) n += s->size();
  if (const Value::Array* a = v.asArray())
    for (const Value& e : *a) n += approxBytes(e);
  if (const Value::Object* o = v.asObject())
    for (const Value::Member& m : *o) n += m.first.size() + approxBytes(m.second);
  return n;
}

inline std::size_t countCodePoints(std::string_view s) {
  std::size_t i = 0, n = 0;
  while (i < s.size()) { if (decodeUtf8(s, i) != kBadCodePoint) ++n; }
  return n;
}


// Generated by tools/unicode-tables.py from Unicode 14.0.0 (plus U+13439..U+1343F).
// Category Cf.
inline constexpr std::uint32_t kFormatChars[][2] = {
    {0xAD, 0xAD}, {0x600, 0x605}, {0x61C, 0x61C}, {0x6DD, 0x6DD}, {0x70F, 0x70F}, {0x890, 0x891}, {0x8E2, 0x8E2},
    {0x180E, 0x180E}, {0x200B, 0x200F}, {0x202A, 0x202E}, {0x2060, 0x2064}, {0x2066, 0x206F}, {0xFEFF, 0xFEFF},
    {0xFFF9, 0xFFFB}, {0x110BD, 0x110BD}, {0x110CD, 0x110CD}, {0x13430, 0x1343F}, {0x1BCA0, 0x1BCA3},
    {0x1D173, 0x1D17A}, {0xE0001, 0xE0001}, {0xE0020, 0xE007F},
};
// Categories Mn and Me.
inline constexpr std::uint32_t kNonspacingMarks[][2] = {
    {0x300, 0x36F}, {0x483, 0x489}, {0x591, 0x5BD}, {0x5BF, 0x5BF}, {0x5C1, 0x5C2}, {0x5C4, 0x5C5}, {0x5C7, 0x5C7},
    {0x610, 0x61A}, {0x64B, 0x65F}, {0x670, 0x670}, {0x6D6, 0x6DC}, {0x6DF, 0x6E4}, {0x6E7, 0x6E8}, {0x6EA, 0x6ED},
    {0x711, 0x711}, {0x730, 0x74A}, {0x7A6, 0x7B0}, {0x7EB, 0x7F3}, {0x7FD, 0x7FD}, {0x816, 0x819}, {0x81B, 0x823},
    {0x825, 0x827}, {0x829, 0x82D}, {0x859, 0x85B}, {0x898, 0x89F}, {0x8CA, 0x8E1}, {0x8E3, 0x902}, {0x93A, 0x93A},
    {0x93C, 0x93C}, {0x941, 0x948}, {0x94D, 0x94D}, {0x951, 0x957}, {0x962, 0x963}, {0x981, 0x981}, {0x9BC, 0x9BC},
    {0x9C1, 0x9C4}, {0x9CD, 0x9CD}, {0x9E2, 0x9E3}, {0x9FE, 0x9FE}, {0xA01, 0xA02}, {0xA3C, 0xA3C}, {0xA41, 0xA42},
    {0xA47, 0xA48}, {0xA4B, 0xA4D}, {0xA51, 0xA51}, {0xA70, 0xA71}, {0xA75, 0xA75}, {0xA81, 0xA82}, {0xABC, 0xABC},
    {0xAC1, 0xAC5}, {0xAC7, 0xAC8}, {0xACD, 0xACD}, {0xAE2, 0xAE3}, {0xAFA, 0xAFF}, {0xB01, 0xB01}, {0xB3C, 0xB3C},
    {0xB3F, 0xB3F}, {0xB41, 0xB44}, {0xB4D, 0xB4D}, {0xB55, 0xB56}, {0xB62, 0xB63}, {0xB82, 0xB82}, {0xBC0, 0xBC0},
    {0xBCD, 0xBCD}, {0xC00, 0xC00}, {0xC04, 0xC04}, {0xC3C, 0xC3C}, {0xC3E, 0xC40}, {0xC46, 0xC48}, {0xC4A, 0xC4D},
    {0xC55, 0xC56}, {0xC62, 0xC63}, {0xC81, 0xC81}, {0xCBC, 0xCBC}, {0xCBF, 0xCBF}, {0xCC6, 0xCC6}, {0xCCC, 0xCCD},
    {0xCE2, 0xCE3}, {0xD00, 0xD01}, {0xD3B, 0xD3C}, {0xD41, 0xD44}, {0xD4D, 0xD4D}, {0xD62, 0xD63}, {0xD81, 0xD81},
    {0xDCA, 0xDCA}, {0xDD2, 0xDD4}, {0xDD6, 0xDD6}, {0xE31, 0xE31}, {0xE34, 0xE3A}, {0xE47, 0xE4E}, {0xEB1, 0xEB1},
    {0xEB4, 0xEBC}, {0xEC8, 0xECD}, {0xF18, 0xF19}, {0xF35, 0xF35}, {0xF37, 0xF37}, {0xF39, 0xF39}, {0xF71, 0xF7E},
    {0xF80, 0xF84}, {0xF86, 0xF87}, {0xF8D, 0xF97}, {0xF99, 0xFBC}, {0xFC6, 0xFC6}, {0x102D, 0x1030},
    {0x1032, 0x1037}, {0x1039, 0x103A}, {0x103D, 0x103E}, {0x1058, 0x1059}, {0x105E, 0x1060}, {0x1071, 0x1074},
    {0x1082, 0x1082}, {0x1085, 0x1086}, {0x108D, 0x108D}, {0x109D, 0x109D}, {0x135D, 0x135F}, {0x1712, 0x1714},
    {0x1732, 0x1733}, {0x1752, 0x1753}, {0x1772, 0x1773}, {0x17B4, 0x17B5}, {0x17B7, 0x17BD}, {0x17C6, 0x17C6},
    {0x17C9, 0x17D3}, {0x17DD, 0x17DD}, {0x180B, 0x180D}, {0x180F, 0x180F}, {0x1885, 0x1886}, {0x18A9, 0x18A9},
    {0x1920, 0x1922}, {0x1927, 0x1928}, {0x1932, 0x1932}, {0x1939, 0x193B}, {0x1A17, 0x1A18}, {0x1A1B, 0x1A1B},
    {0x1A56, 0x1A56}, {0x1A58, 0x1A5E}, {0x1A60, 0x1A60}, {0x1A62, 0x1A62}, {0x1A65, 0x1A6C}, {0x1A73, 0x1A7C},
    {0x1A7F, 0x1A7F}, {0x1AB0, 0x1ACE}, {0x1B00, 0x1B03}, {0x1B34, 0x1B34}, {0x1B36, 0x1B3A}, {0x1B3C, 0x1B3C},
    {0x1B42, 0x1B42}, {0x1B6B, 0x1B73}, {0x1B80, 0x1B81}, {0x1BA2, 0x1BA5}, {0x1BA8, 0x1BA9}, {0x1BAB, 0x1BAD},
    {0x1BE6, 0x1BE6}, {0x1BE8, 0x1BE9}, {0x1BED, 0x1BED}, {0x1BEF, 0x1BF1}, {0x1C2C, 0x1C33}, {0x1C36, 0x1C37},
    {0x1CD0, 0x1CD2}, {0x1CD4, 0x1CE0}, {0x1CE2, 0x1CE8}, {0x1CED, 0x1CED}, {0x1CF4, 0x1CF4}, {0x1CF8, 0x1CF9},
    {0x1DC0, 0x1DFF}, {0x20D0, 0x20F0}, {0x2CEF, 0x2CF1}, {0x2D7F, 0x2D7F}, {0x2DE0, 0x2DFF}, {0x302A, 0x302D},
    {0x3099, 0x309A}, {0xA66F, 0xA672}, {0xA674, 0xA67D}, {0xA69E, 0xA69F}, {0xA6F0, 0xA6F1}, {0xA802, 0xA802},
    {0xA806, 0xA806}, {0xA80B, 0xA80B}, {0xA825, 0xA826}, {0xA82C, 0xA82C}, {0xA8C4, 0xA8C5}, {0xA8E0, 0xA8F1},
    {0xA8FF, 0xA8FF}, {0xA926, 0xA92D}, {0xA947, 0xA951}, {0xA980, 0xA982}, {0xA9B3, 0xA9B3}, {0xA9B6, 0xA9B9},
    {0xA9BC, 0xA9BD}, {0xA9E5, 0xA9E5}, {0xAA29, 0xAA2E}, {0xAA31, 0xAA32}, {0xAA35, 0xAA36}, {0xAA43, 0xAA43},
    {0xAA4C, 0xAA4C}, {0xAA7C, 0xAA7C}, {0xAAB0, 0xAAB0}, {0xAAB2, 0xAAB4}, {0xAAB7, 0xAAB8}, {0xAABE, 0xAABF},
    {0xAAC1, 0xAAC1}, {0xAAEC, 0xAAED}, {0xAAF6, 0xAAF6}, {0xABE5, 0xABE5}, {0xABE8, 0xABE8}, {0xABED, 0xABED},
    {0xFB1E, 0xFB1E}, {0xFE00, 0xFE0F}, {0xFE20, 0xFE2F}, {0x101FD, 0x101FD}, {0x102E0, 0x102E0}, {0x10376, 0x1037A},
    {0x10A01, 0x10A03}, {0x10A05, 0x10A06}, {0x10A0C, 0x10A0F}, {0x10A38, 0x10A3A}, {0x10A3F, 0x10A3F},
    {0x10AE5, 0x10AE6}, {0x10D24, 0x10D27}, {0x10EAB, 0x10EAC}, {0x10F46, 0x10F50}, {0x10F82, 0x10F85},
    {0x11001, 0x11001}, {0x11038, 0x11046}, {0x11070, 0x11070}, {0x11073, 0x11074}, {0x1107F, 0x11081},
    {0x110B3, 0x110B6}, {0x110B9, 0x110BA}, {0x110C2, 0x110C2}, {0x11100, 0x11102}, {0x11127, 0x1112B},
    {0x1112D, 0x11134}, {0x11173, 0x11173}, {0x11180, 0x11181}, {0x111B6, 0x111BE}, {0x111C9, 0x111CC},
    {0x111CF, 0x111CF}, {0x1122F, 0x11231}, {0x11234, 0x11234}, {0x11236, 0x11237}, {0x1123E, 0x1123E},
    {0x112DF, 0x112DF}, {0x112E3, 0x112EA}, {0x11300, 0x11301}, {0x1133B, 0x1133C}, {0x11340, 0x11340},
    {0x11366, 0x1136C}, {0x11370, 0x11374}, {0x11438, 0x1143F}, {0x11442, 0x11444}, {0x11446, 0x11446},
    {0x1145E, 0x1145E}, {0x114B3, 0x114B8}, {0x114BA, 0x114BA}, {0x114BF, 0x114C0}, {0x114C2, 0x114C3},
    {0x115B2, 0x115B5}, {0x115BC, 0x115BD}, {0x115BF, 0x115C0}, {0x115DC, 0x115DD}, {0x11633, 0x1163A},
    {0x1163D, 0x1163D}, {0x1163F, 0x11640}, {0x116AB, 0x116AB}, {0x116AD, 0x116AD}, {0x116B0, 0x116B5},
    {0x116B7, 0x116B7}, {0x1171D, 0x1171F}, {0x11722, 0x11725}, {0x11727, 0x1172B}, {0x1182F, 0x11837},
    {0x11839, 0x1183A}, {0x1193B, 0x1193C}, {0x1193E, 0x1193E}, {0x11943, 0x11943}, {0x119D4, 0x119D7},
    {0x119DA, 0x119DB}, {0x119E0, 0x119E0}, {0x11A01, 0x11A0A}, {0x11A33, 0x11A38}, {0x11A3B, 0x11A3E},
    {0x11A47, 0x11A47}, {0x11A51, 0x11A56}, {0x11A59, 0x11A5B}, {0x11A8A, 0x11A96}, {0x11A98, 0x11A99},
    {0x11C30, 0x11C36}, {0x11C38, 0x11C3D}, {0x11C3F, 0x11C3F}, {0x11C92, 0x11CA7}, {0x11CAA, 0x11CB0},
    {0x11CB2, 0x11CB3}, {0x11CB5, 0x11CB6}, {0x11D31, 0x11D36}, {0x11D3A, 0x11D3A}, {0x11D3C, 0x11D3D},
    {0x11D3F, 0x11D45}, {0x11D47, 0x11D47}, {0x11D90, 0x11D91}, {0x11D95, 0x11D95}, {0x11D97, 0x11D97},
    {0x11EF3, 0x11EF4}, {0x16AF0, 0x16AF4}, {0x16B30, 0x16B36}, {0x16F4F, 0x16F4F}, {0x16F8F, 0x16F92},
    {0x16FE4, 0x16FE4}, {0x1BC9D, 0x1BC9E}, {0x1CF00, 0x1CF2D}, {0x1CF30, 0x1CF46}, {0x1D167, 0x1D169},
    {0x1D17B, 0x1D182}, {0x1D185, 0x1D18B}, {0x1D1AA, 0x1D1AD}, {0x1D242, 0x1D244}, {0x1DA00, 0x1DA36},
    {0x1DA3B, 0x1DA6C}, {0x1DA75, 0x1DA75}, {0x1DA84, 0x1DA84}, {0x1DA9B, 0x1DA9F}, {0x1DAA1, 0x1DAAF},
    {0x1E000, 0x1E006}, {0x1E008, 0x1E018}, {0x1E01B, 0x1E021}, {0x1E023, 0x1E024}, {0x1E026, 0x1E02A},
    {0x1E130, 0x1E136}, {0x1E2AE, 0x1E2AE}, {0x1E2EC, 0x1E2EF}, {0x1E8D0, 0x1E8D6}, {0x1E944, 0x1E94A},
    {0xE0100, 0xE01EF},
};
// Category Mc.
inline constexpr std::uint32_t kSpacingMarks[][2] = {
    {0x903, 0x903}, {0x93B, 0x93B}, {0x93E, 0x940}, {0x949, 0x94C}, {0x94E, 0x94F}, {0x982, 0x983}, {0x9BE, 0x9C0},
    {0x9C7, 0x9C8}, {0x9CB, 0x9CC}, {0x9D7, 0x9D7}, {0xA03, 0xA03}, {0xA3E, 0xA40}, {0xA83, 0xA83}, {0xABE, 0xAC0},
    {0xAC9, 0xAC9}, {0xACB, 0xACC}, {0xB02, 0xB03}, {0xB3E, 0xB3E}, {0xB40, 0xB40}, {0xB47, 0xB48}, {0xB4B, 0xB4C},
    {0xB57, 0xB57}, {0xBBE, 0xBBF}, {0xBC1, 0xBC2}, {0xBC6, 0xBC8}, {0xBCA, 0xBCC}, {0xBD7, 0xBD7}, {0xC01, 0xC03},
    {0xC41, 0xC44}, {0xC82, 0xC83}, {0xCBE, 0xCBE}, {0xCC0, 0xCC4}, {0xCC7, 0xCC8}, {0xCCA, 0xCCB}, {0xCD5, 0xCD6},
    {0xD02, 0xD03}, {0xD3E, 0xD40}, {0xD46, 0xD48}, {0xD4A, 0xD4C}, {0xD57, 0xD57}, {0xD82, 0xD83}, {0xDCF, 0xDD1},
    {0xDD8, 0xDDF}, {0xDF2, 0xDF3}, {0xF3E, 0xF3F}, {0xF7F, 0xF7F}, {0x102B, 0x102C}, {0x1031, 0x1031},
    {0x1038, 0x1038}, {0x103B, 0x103C}, {0x1056, 0x1057}, {0x1062, 0x1064}, {0x1067, 0x106D}, {0x1083, 0x1084},
    {0x1087, 0x108C}, {0x108F, 0x108F}, {0x109A, 0x109C}, {0x1715, 0x1715}, {0x1734, 0x1734}, {0x17B6, 0x17B6},
    {0x17BE, 0x17C5}, {0x17C7, 0x17C8}, {0x1923, 0x1926}, {0x1929, 0x192B}, {0x1930, 0x1931}, {0x1933, 0x1938},
    {0x1A19, 0x1A1A}, {0x1A55, 0x1A55}, {0x1A57, 0x1A57}, {0x1A61, 0x1A61}, {0x1A63, 0x1A64}, {0x1A6D, 0x1A72},
    {0x1B04, 0x1B04}, {0x1B35, 0x1B35}, {0x1B3B, 0x1B3B}, {0x1B3D, 0x1B41}, {0x1B43, 0x1B44}, {0x1B82, 0x1B82},
    {0x1BA1, 0x1BA1}, {0x1BA6, 0x1BA7}, {0x1BAA, 0x1BAA}, {0x1BE7, 0x1BE7}, {0x1BEA, 0x1BEC}, {0x1BEE, 0x1BEE},
    {0x1BF2, 0x1BF3}, {0x1C24, 0x1C2B}, {0x1C34, 0x1C35}, {0x1CE1, 0x1CE1}, {0x1CF7, 0x1CF7}, {0x302E, 0x302F},
    {0xA823, 0xA824}, {0xA827, 0xA827}, {0xA880, 0xA881}, {0xA8B4, 0xA8C3}, {0xA952, 0xA953}, {0xA983, 0xA983},
    {0xA9B4, 0xA9B5}, {0xA9BA, 0xA9BB}, {0xA9BE, 0xA9C0}, {0xAA2F, 0xAA30}, {0xAA33, 0xAA34}, {0xAA4D, 0xAA4D},
    {0xAA7B, 0xAA7B}, {0xAA7D, 0xAA7D}, {0xAAEB, 0xAAEB}, {0xAAEE, 0xAAEF}, {0xAAF5, 0xAAF5}, {0xABE3, 0xABE4},
    {0xABE6, 0xABE7}, {0xABE9, 0xABEA}, {0xABEC, 0xABEC}, {0x11000, 0x11000}, {0x11002, 0x11002}, {0x11082, 0x11082},
    {0x110B0, 0x110B2}, {0x110B7, 0x110B8}, {0x1112C, 0x1112C}, {0x11145, 0x11146}, {0x11182, 0x11182},
    {0x111B3, 0x111B5}, {0x111BF, 0x111C0}, {0x111CE, 0x111CE}, {0x1122C, 0x1122E}, {0x11232, 0x11233},
    {0x11235, 0x11235}, {0x112E0, 0x112E2}, {0x11302, 0x11303}, {0x1133E, 0x1133F}, {0x11341, 0x11344},
    {0x11347, 0x11348}, {0x1134B, 0x1134D}, {0x11357, 0x11357}, {0x11362, 0x11363}, {0x11435, 0x11437},
    {0x11440, 0x11441}, {0x11445, 0x11445}, {0x114B0, 0x114B2}, {0x114B9, 0x114B9}, {0x114BB, 0x114BE},
    {0x114C1, 0x114C1}, {0x115AF, 0x115B1}, {0x115B8, 0x115BB}, {0x115BE, 0x115BE}, {0x11630, 0x11632},
    {0x1163B, 0x1163C}, {0x1163E, 0x1163E}, {0x116AC, 0x116AC}, {0x116AE, 0x116AF}, {0x116B6, 0x116B6},
    {0x11720, 0x11721}, {0x11726, 0x11726}, {0x1182C, 0x1182E}, {0x11838, 0x11838}, {0x11930, 0x11935},
    {0x11937, 0x11938}, {0x1193D, 0x1193D}, {0x11940, 0x11940}, {0x11942, 0x11942}, {0x119D1, 0x119D3},
    {0x119DC, 0x119DF}, {0x119E4, 0x119E4}, {0x11A39, 0x11A39}, {0x11A57, 0x11A58}, {0x11A97, 0x11A97},
    {0x11C2F, 0x11C2F}, {0x11C3E, 0x11C3E}, {0x11CA9, 0x11CA9}, {0x11CB1, 0x11CB1}, {0x11CB4, 0x11CB4},
    {0x11D8A, 0x11D8E}, {0x11D93, 0x11D94}, {0x11D96, 0x11D96}, {0x11EF5, 0x11EF6}, {0x16F51, 0x16F87},
    {0x16FF0, 0x16FF1}, {0x1D165, 0x1D166}, {0x1D16D, 0x1D172},
};

/// True when `cp` lies in one of the sorted, non-overlapping [first, last] ranges of `table`.
template <std::size_t N>
inline bool inRanges(const std::uint32_t (&table)[N][2], std::uint32_t cp) {
  std::size_t lo = 0, hi = N;
  while (lo < hi) {
    const std::size_t mid = (lo + hi) / 2;
    if (cp < table[mid][0]) hi = mid;
    else if (cp > table[mid][1]) lo = mid + 1;
    else return true;
  }
  return false;
}

}  // namespace detail

// ---------------------------------------------------------------------------------------------------------------
// JSON parser

/// Limits for `parse`. A reply over `maxBytes` is refused before parsing.
struct ParseLimits {
  std::size_t maxBytes = 16 * 1024 * 1024;
  int maxDepth = 64;  // nested arrays and objects
  std::size_t maxNodes = 3000000;  // values of any kind; bounds memory for a reply made of tiny items
};

/// Parses strict JSON (RFC 8259): no comments, no trailing commas, no BOM, no raw control characters in strings,
/// UTF-8 checked (overlong forms, surrogates and values above U+10FFFF are errors), `\u` escapes with surrogate pairs
/// (a lone surrogate is an error), numbers out of double range are errors. A repeated object key keeps the last value.
/// Never throws and never reads past `text`. Failure is a `Protocol` error that names the byte offset.
class JsonParser {
 public:
  JsonParser(std::string_view text, const ParseLimits& limits) : s_(text), lim_(limits) {}

  Result<Value> run() {
    if (s_.size() > lim_.maxBytes)
      return RelayError::protocol("invalid JSON: input over " + std::to_string(lim_.maxBytes) + " bytes");
    skipWs();
    Value v;
    if (!value(v, 0)) return err_;
    skipWs();
    if (p_ != s_.size()) { fail("unexpected characters after the value"); return err_; }
    return v;
  }

 private:
  std::string_view s_;
  ParseLimits lim_;
  std::size_t p_ = 0;
  std::size_t nodes_ = 0;
  RelayError err_;

  bool fail(const char* why) {
    err_ = RelayError::protocol(std::string("invalid JSON: ") + why + " at byte " + std::to_string(p_));
    return false;
  }
  void skipWs() {
    while (p_ < s_.size() && (s_[p_] == ' ' || s_[p_] == '\t' || s_[p_] == '\n' || s_[p_] == '\r')) ++p_;
  }
  bool lit(const char* word, std::size_t n) {
    if (s_.size() - p_ >= n && s_.compare(p_, n, word) == 0) { p_ += n; return true; }
    return fail("bad literal");
  }

  bool value(Value& out, int depth) {
    if (++nodes_ > lim_.maxNodes) return fail("too many values");
    if (p_ >= s_.size()) return fail("unexpected end");
    const char c = s_[p_];
    switch (c) {
      case '{': return object(out, depth);
      case '[': return array(out, depth);
      case '"': { std::string s; if (!string(s)) return false; out = Value(std::move(s)); return true; }
      case 't': if (!lit("true", 4)) return false; out = Value(true); return true;
      case 'f': if (!lit("false", 5)) return false; out = Value(false); return true;
      case 'n': if (!lit("null", 4)) return false; out = Value(); return true;
      default:
        if (c == '-' || (c >= '0' && c <= '9')) return number(out);
        return fail("unexpected character");
    }
  }

  bool array(Value& out, int depth) {
    if (depth >= lim_.maxDepth) return fail("nesting too deep");
    ++p_;
    out = Value::array();
    skipWs();
    if (p_ < s_.size() && s_[p_] == ']') { ++p_; return true; }
    for (;;) {
      skipWs();
      Value v;
      if (!value(v, depth + 1)) return false;
      out.a_->push_back(std::move(v));
      skipWs();
      if (p_ >= s_.size()) return fail("unterminated array");
      if (s_[p_] == ',') { ++p_; continue; }
      if (s_[p_] == ']') { ++p_; return true; }
      return fail("expected , or ]");
    }
  }

  bool object(Value& out, int depth) {
    if (depth >= lim_.maxDepth) return fail("nesting too deep");
    ++p_;
    out = Value::object();
    skipWs();
    if (p_ < s_.size() && s_[p_] == '}') { ++p_; return true; }
    Value::Object members;
    for (;;) {
      skipWs();
      if (p_ >= s_.size() || s_[p_] != '"') return fail("expected a key");
      std::string key;
      if (!string(key)) return false;
      skipWs();
      if (p_ >= s_.size() || s_[p_] != ':') return fail("expected :");
      ++p_;
      skipWs();
      Value v;
      if (!value(v, depth + 1)) return false;
      members.emplace_back(std::move(key), std::move(v));
      skipWs();
      if (p_ >= s_.size()) return fail("unterminated object");
      if (s_[p_] == ',') { ++p_; continue; }
      if (s_[p_] == '}') { ++p_; break; }
      return fail("expected , or }");
    }
    // Why: one rule for a repeated key (the last wins) so a host and its log never read different values.
    std::stable_sort(members.begin(), members.end(),
                     [](const Value::Member& a, const Value::Member& b) { return a.first < b.first; });
    Value::Object& dst = *out.o_;
    for (std::size_t i = 0; i < members.size(); ++i) {
      if (i + 1 < members.size() && members[i].first == members[i + 1].first) continue;
      dst.push_back(std::move(members[i]));
    }
    return true;
  }

  static int hexValue(char c) {
    if (c >= '0' && c <= '9') return c - '0';
    if (c >= 'a' && c <= 'f') return c - 'a' + 10;
    if (c >= 'A' && c <= 'F') return c - 'A' + 10;
    return -1;
  }

  bool hex4(std::uint32_t& v) {
    if (s_.size() - p_ < 4) return fail("short \\u escape");
    v = 0;
    for (int k = 0; k < 4; ++k) {
      const int h = hexValue(s_[p_ + static_cast<std::size_t>(k)]);
      if (h < 0) return fail("bad \\u escape");
      v = (v << 4) | static_cast<std::uint32_t>(h);
    }
    p_ += 4;
    return true;
  }

  bool string(std::string& out) {
    ++p_;  // opening quote
    for (;;) {
      if (p_ >= s_.size()) return fail("unterminated string");
      const unsigned char c = static_cast<unsigned char>(s_[p_]);
      if (c == '"') { ++p_; return true; }
      if (c < 0x20) return fail("control character in string");
      if (c == '\\') {
        ++p_;
        if (p_ >= s_.size()) return fail("unterminated string");
        const char e = s_[p_++];
        switch (e) {
          case '"': out += '"'; break;
          case '\\': out += '\\'; break;
          case '/': out += '/'; break;
          case 'b': out += '\b'; break;
          case 'f': out += '\f'; break;
          case 'n': out += '\n'; break;
          case 'r': out += '\r'; break;
          case 't': out += '\t'; break;
          case 'u': {
            std::uint32_t u;
            if (!hex4(u)) return false;
            if (u >= 0xD800 && u <= 0xDBFF) {
              if (s_.size() - p_ < 2 || s_[p_] != '\\' || s_[p_ + 1] != 'u') return fail("lone surrogate");
              p_ += 2;
              std::uint32_t lo;
              if (!hex4(lo)) return false;
              if (lo < 0xDC00 || lo > 0xDFFF) return fail("lone surrogate");
              u = 0x10000 + ((u - 0xD800) << 10) + (lo - 0xDC00);
            } else if (u >= 0xDC00 && u <= 0xDFFF) {
              return fail("lone surrogate");
            }
            detail::appendUtf8(out, u);
            break;
          }
          default: --p_; return fail("bad escape");
        }
        continue;
      }
      if (c < 0x80) { out += static_cast<char>(c); ++p_; continue; }
      std::size_t j = p_;
      if (detail::decodeUtf8(s_, j) == detail::kBadCodePoint) return fail("invalid UTF-8");
      out.append(s_.data() + p_, j - p_);
      p_ = j;
    }
  }

  bool number(Value& out) {
    const std::size_t start = p_;
    bool neg = false;
    if (s_[p_] == '-') { neg = true; ++p_; }
    if (p_ >= s_.size() || s_[p_] < '0' || s_[p_] > '9') return fail("bad number");
    std::uint64_t mant = 0;
    int sig = 0, exp10 = 0;
    bool overflow = false, isInt = true;
    auto digit = [&](char d, bool fraction) {
      if (sig == 0 && d == '0') { if (fraction) --exp10; return; }
      if (sig < 19) { mant = mant * 10 + static_cast<std::uint64_t>(d - '0'); ++sig; if (fraction) --exp10; }
      else { overflow = true; if (!fraction) ++exp10; }
    };
    if (s_[p_] == '0') { ++p_; }
    else while (p_ < s_.size() && s_[p_] >= '0' && s_[p_] <= '9') digit(s_[p_++], false);
    if (p_ < s_.size() && s_[p_] == '.') {
      isInt = false;
      ++p_;
      if (p_ >= s_.size() || s_[p_] < '0' || s_[p_] > '9') return fail("bad number");
      while (p_ < s_.size() && s_[p_] >= '0' && s_[p_] <= '9') digit(s_[p_++], true);
    }
    if (p_ < s_.size() && (s_[p_] == 'e' || s_[p_] == 'E')) {
      isInt = false;
      ++p_;
      bool eneg = false;
      if (p_ < s_.size() && (s_[p_] == '+' || s_[p_] == '-')) { eneg = s_[p_] == '-'; ++p_; }
      if (p_ >= s_.size() || s_[p_] < '0' || s_[p_] > '9') return fail("bad number");
      long e = 0;
      while (p_ < s_.size() && s_[p_] >= '0' && s_[p_] <= '9') { if (e < 100000) e = e * 10 + (s_[p_] - '0'); ++p_; }
      exp10 += static_cast<int>(eneg ? -e : e);
    }
    if (isInt && !overflow) {
      const std::uint64_t limit = neg ? 9223372036854775808ull : 9223372036854775807ull;
      if (mant <= limit) {
        out = Value(neg ? static_cast<std::int64_t>(0 - mant) : static_cast<std::int64_t>(mant));
        return true;
      }
    }
    if (mant == 0) { out = Value(neg ? -0.0 : 0.0); return true; }
    // Why: strtod follows the process locale (a host may run under de_DE); this is exact for what a plugin sends
    // as an integer and within a few ulps for other numbers, which the host reads only for integrality.
    long double v = static_cast<long double>(mant);
    if (exp10 > 400) return p_ = start, fail("number out of range");
    if (exp10 < -800) v = 0;
    else v *= std::pow(10.0L, static_cast<long double>(exp10));
    if (v > (std::numeric_limits<double>::max)()) return p_ = start, fail("number out of range");
    out = Value(neg ? -static_cast<double>(v) : static_cast<double>(v));
    return true;
  }
};

/// Parses `text` as one JSON value (see `JsonParser`). Never throws.
inline Result<Value> parse(std::string_view text, const ParseLimits& limits = {}) {
  return JsonParser(text, limits).run();
}

// ---------------------------------------------------------------------------------------------------------------
// Data types (what a host sees after cleaning)

enum class Access { Catalog, Audition, Insight, Open };
enum class PluginKind { Instrument, Effect, MidiEffect, Other, Unspecified };
enum class IdStability { Permanent, PerInstall, Session };
enum class Origin { Factory, Pack, User, Cloud, Unspecified };
enum class RecordKind { Single, Composite, Unspecified };
enum class RightsLevel { Free, Restricted, Private, Unspecified };
enum class Permission { Allow, Ask, Deny, Unspecified };
enum class Portability { SelfContained, Reference, RequiresContent, Unspecified };
enum class Entitlement { Owned, NotOwned, Unknown };
enum class AuthState { Ok, Needed, Limited };
enum class AuthReason { Expired, NotActivated, Offline, Revoked, Other, Trial, Demo };
enum class CollectionKind { Factory, User, Smart, Unspecified };

namespace detail {
/// Wire names in enum order; `parseWord` maps an unknown or non-string value to the fallback.
template <class E> struct Names;
template <> struct Names<Access> {
  static constexpr std::array<std::string_view, 4> list{{"catalog", "audition", "insight", "open"}};
};
template <> struct Names<PluginKind> {
  static constexpr std::array<std::string_view, 5> list{
      {"instrument", "effect", "midi-effect", "other", "unspecified"}};
};
template <> struct Names<IdStability> {
  static constexpr std::array<std::string_view, 3> list{{"permanent", "per-install", "session"}};
};
template <> struct Names<Origin> {
  static constexpr std::array<std::string_view, 5> list{{"factory", "pack", "user", "cloud", "unspecified"}};
};
template <> struct Names<RecordKind> {
  static constexpr std::array<std::string_view, 3> list{{"single", "composite", "unspecified"}};
};
template <> struct Names<RightsLevel> {
  static constexpr std::array<std::string_view, 4> list{{"free", "restricted", "private", "unspecified"}};
};
template <> struct Names<Permission> {
  static constexpr std::array<std::string_view, 4> list{{"allow", "ask", "deny", "unspecified"}};
};
template <> struct Names<Portability> {
  static constexpr std::array<std::string_view, 4> list{
      {"self-contained", "reference", "requires-content", "unspecified"}};
};
template <> struct Names<Entitlement> {
  static constexpr std::array<std::string_view, 3> list{{"owned", "not_owned", "unknown"}};
};
template <> struct Names<AuthState> {
  static constexpr std::array<std::string_view, 3> list{{"ok", "needed", "limited"}};
};
template <> struct Names<AuthReason> {
  static constexpr std::array<std::string_view, 7> list{
      {"expired", "not_activated", "offline", "revoked", "other", "trial", "demo"}};
};
template <> struct Names<CollectionKind> {
  static constexpr std::array<std::string_view, 4> list{{"factory", "user", "smart", "unspecified"}};
};

inline const std::string* str(const Value* v) { return v ? v->asString() : nullptr; }
inline std::optional<bool> boolean(const Value* v) { return v ? v->asBool() : std::nullopt; }
inline std::optional<std::int64_t> integer(const Value* v) { return v ? v->asInt() : std::nullopt; }
inline const Value::Array* arr(const Value* v) { return v ? v->asArray() : nullptr; }
inline const Value* dict(const Value* v) { return (v && v->isObject()) ? v : nullptr; }
inline const Value* member(const Value* v, std::string_view key) { return v ? v->get(key) : nullptr; }

template <class E> E parseWord(const std::string* s, E fallback) {
  if (!s) return fallback;
  const auto& l = Names<E>::list;
  for (std::size_t i = 0; i < l.size(); ++i)
    if (l[i] == *s) return static_cast<E>(i);
  return fallback;
}
inline bool knownAuthState(AuthState s) {
  return s == AuthState::Ok || s == AuthState::Needed || s == AuthState::Limited;
}

/// An integer from 0 to 600000; anything else is absent.
inline std::optional<std::int64_t> startupMs(const Value* v) {
  auto n = integer(v);
  if (!n || *n < 0 || *n > 600000) return std::nullopt;
  return n;
}
}  // namespace detail

/// The wire name of an enumeration value.
template <class E> std::string_view name(E e) { return detail::Names<E>::list[static_cast<std::size_t>(e)]; }

struct Authorization {
  AuthState state = AuthState::Ok;
  std::optional<AuthReason> reason;
  bool operator==(const Authorization& o) const { return state == o.state && reason == o.reason; }
};

/// Rights block (spec 7). `terms` and `acquire` are https links to show, never to fetch.
struct Rights {
  RightsLevel level = RightsLevel::Unspecified;
  std::optional<std::string> license, pack, terms, acquire;
  bool operator==(const Rights& o) const {
    return level == o.level && license == o.license && pack == o.pack && terms == o.terms && acquire == o.acquire;
  }
};

/// Policy (spec 3.4). An absent key is `Unspecified`.
struct Policy {
  Permission analysis = Permission::Unspecified, ai = Permission::Unspecified, training = Permission::Unspecified,
             capture = Permission::Unspecified, share = Permission::Unspecified, render = Permission::Unspecified;

  /// The keys this policy states win; the others come from `outer`.
  Policy over(const Policy& outer) const {
    auto pick = [](Permission a, Permission b) { return a == Permission::Unspecified ? b : a; };
    Policy p;
    p.analysis = pick(analysis, outer.analysis);
    p.ai = pick(ai, outer.ai);
    p.training = pick(training, outer.training);
    p.capture = pick(capture, outer.capture);
    p.share = pick(share, outer.share);
    p.render = pick(render, outer.render);
    return p;
  }
};

struct PluginInfo {
  std::string name, id;
  std::optional<std::string> version;
  PluginKind kind = PluginKind::Unspecified;
  std::map<std::string, std::map<std::string, std::string>> identity;  // format ("au", "vst3", "clap") to its fields
  std::optional<std::int64_t> accessibilityProfile;
  std::optional<std::int64_t> startupMs;  // 0 to 600000, typical time to instantiate; absent when missing or invalid
};

struct Pack {
  std::string id;
  std::optional<std::string> name;
  std::optional<Rights> rights;
  std::optional<Policy> policy;
};

struct FieldDef {
  std::string key;
  std::optional<std::string> label, type;
  std::vector<std::string> values;
  bool wellKnown = false;
};

struct Limits {
  std::int64_t timeoutMs = 30000;
  std::optional<std::int64_t> pageMax;          // absent when the plugin sets none
  std::optional<std::int64_t> loadsPerMinute;   // absent when absent or 0
  bool asyncLoads = false;                      // `loadMode` is "async"
};

struct PackRef {
  std::optional<std::string> id, name, version;
};
struct Location {
  std::optional<std::string> kind;
  std::optional<std::string> uri;  // a path relative to the plugin's content folder, never resolved by the host
};
struct Program {
  std::optional<int> msb, lsb, pc;  // 0 to 127
};
struct Requirement {
  std::optional<std::string> kind;  // file, pack, plugin, hardware
  std::string name;
  std::optional<std::string> hash;
  bool operator==(const Requirement& o) const { return kind == o.kind && name == o.name && hash == o.hash; }
};

/// A preset record after cleaning. `raw` is the record as received (untrusted: never show or follow it); it is
/// empty when the `Sanitizer` was built with `keepRaw` false.
struct Preset {
  std::string id, name;
  std::optional<std::string> description, creator, bank;
  std::optional<PackRef> pack;
  Origin origin = Origin::Unspecified;
  RecordKind kind = RecordKind::Unspecified;
  std::vector<std::string> uses;
  bool available = true;
  std::optional<std::string> unavailableReason;  // only with available == false; cleaned, at most 200 characters
  std::vector<std::string> tags;
  std::vector<std::vector<std::string>> categories;
  std::map<std::string, std::vector<std::string>> fields;
  std::optional<Rights> rights;
  std::optional<Policy> policy;
  Portability portability = Portability::Unspecified;
  std::vector<Requirement> requires_;
  std::optional<Location> location;
  std::optional<std::string> previewAudio;  // https link
  std::optional<Program> program;
  Value raw;
};

/// A `hello` reply, cleaned. The `authorization` snapshot is returned to the caller and never cached (spec 8).
struct Hello {
  std::int64_t relay = 1;
  PluginInfo plugin;
  Access access = Access::Catalog;
  std::set<std::string> ops;  // the authority for what may be called; `access` is only a summary
  std::string revision;
  bool building = false;
  std::optional<std::int64_t> presetCount;
  IdStability idStability = IdStability::Permanent;
  Limits limits;
  std::optional<Policy> policy;
  std::vector<Pack> packs;
  std::vector<FieldDef> fieldDefs;
  std::optional<Authorization> authorization;

  bool has(const std::string& op) const { return ops.count(op) != 0; }

  /// Rights of a preset: its own, else its pack's (`rights.pack` before `pack.id`); stated keys only.
  std::optional<Rights> rightsFor(const Preset& p) const {
    const std::optional<std::string>* id = nullptr;
    if (p.rights && p.rights->pack) id = &p.rights->pack;
    else if (p.pack && p.pack->id) id = &p.pack->id;
    const Pack* pk = nullptr;
    if (id) for (const Pack& k : packs) if (k.id == **id) { pk = &k; break; }
    if (!pk || !pk->rights) return p.rights;
    if (!p.rights) return pk->rights;
    Rights own = *p.rights;
    const Rights& pr = *pk->rights;
    if (own.level == RightsLevel::Unspecified) own.level = pr.level;
    if (!own.license) own.license = pr.license;
    if (!own.pack) own.pack = pr.pack;
    if (!own.terms) own.terms = pr.terms;
    if (!own.acquire) own.acquire = pr.acquire;
    return own;
  }

  /// Policy per key: the narrowest scope that states the key wins (preset, pack, plugin).
  Policy policyFor(const Preset& p) const {
    const std::optional<std::string>* id = nullptr;
    if (p.rights && p.rights->pack) id = &p.rights->pack;
    else if (p.pack && p.pack->id) id = &p.pack->id;
    Policy pack;
    if (id) for (const Pack& k : packs) if (k.id == **id) { if (k.policy) pack = *k.policy; break; }
    return p.policy.value_or(Policy()).over(pack).over(policy.value_or(Policy()));
  }
};

/// Why a record was dropped from a listing.
struct DropCounts {
  std::size_t invalidId = 0, missingName = 0, malformed = 0, duplicate = 0, overLimit = 0;
  std::size_t total() const { return invalidId + missingName + malformed + duplicate + overLimit; }
};

/// A complete listing. A listing that fails part-way is an error, never a partial catalog.
struct Listing {
  std::vector<Preset> presets;
  std::string revision;
  DropCounts drops;
  bool truncated = false;  // a cap (pages, presets, or the caller's maximum) ended it before the last page
  int pages = 0;
  int restarts = 0;
};

struct PresetCollection {
  std::string id, name;
  CollectionKind kind = CollectionKind::Unspecified;
  std::optional<std::string> description, modified;
  std::vector<std::string> presetIds;  // empty in a `collections` reply; filled by `collection(id)`
};

struct Current {
  std::optional<std::string> id;
  bool modified = true;  // absent means true: loading another preset may discard the user's edits
  std::optional<Rights> rights;
  std::optional<Authorization> authorization;
};

struct Event {
  enum class Type { PresetChanged, Loaded, LoadFailed, CatalogChanged, AuthorizationChanged };
  Type type = Type::PresetChanged;
  std::string id;        // PresetChanged, Loaded, LoadFailed
  std::string revision;  // CatalogChanged
  AuthState state = AuthState::Ok;  // AuthorizationChanged
  RelayError error;      // LoadFailed
  bool operator==(const Event& o) const {
    return type == o.type && id == o.id && revision == o.revision && state == o.state && error == o.error;
  }
};

struct EventBatch {
  std::vector<Event> events;
  std::string next;
};

enum class Verification {
  Verified,    // `current.id` equals the loaded id
  Unverified,  // the plugin offers no `current`, or it kept answering without an id
  Mismatch,    // `current` named another id for the whole polling window
  Pending      // an async load whose `loaded` event has not arrived
};

struct LoadResult {
  Verification verification = Verification::Unverified;
  std::optional<Current> current;
};

struct StatePart {
  std::string id;
  std::vector<std::uint8_t> state;
  std::string stateKind;
};

/// Reply of `referenceState` and `exportState`; `state` is decoded from base64.
struct StateBlob {
  std::vector<std::uint8_t> state;
  std::string stateKind;
  Portability portability = Portability::Unspecified;
  std::vector<Requirement> requires_;
  std::vector<StatePart> parts;  // `exportState` of a composite
};

// ---------------------------------------------------------------------------------------------------------------
// Sanitizer

/// Cleans everything a plugin returns before the host stores or shows it (spec 8, HOSTING.md section 4).
/// Wrong types and unknown enumeration values read as absent or `Unspecified`; nothing here rejects a whole reply.
class Sanitizer {
 public:
  explicit Sanitizer(HostCaps caps = {}, bool keepRaw = false) : caps_(caps), keepRaw_(keepRaw) {}
  const HostCaps& caps() const { return caps_; }

  /// Removes control characters, bidirectional controls and invisible characters, turns tabs, line breaks and the
  /// Unicode line and paragraph separators into spaces, keeps at most 4 combining marks (Mn, Me) in a row, trims, and
  /// keeps at most `limit` code points. Why code points: a cut inside a joined emoji sequence is harmless.
  std::string text(std::string_view s, std::size_t limit) const {
    std::string out;
    std::size_t i = 0, seen = 0, marks = 0;
    const std::size_t scan = limit * 8 + 64;  // bounds the work on a huge string
    while (i < s.size() && seen < scan) {
      const std::uint32_t cp = detail::decodeUtf8(s, i);
      ++seen;
      if (cp == detail::kBadCodePoint || isBidi(cp)) continue;
      if (detail::inRanges(detail::kNonspacingMarks, cp)) {
        if (++marks > kMaxMarkRun) continue;
      } else {
        marks = 0;
      }
      if (cp < 0x20 || (cp >= 0x7F && cp <= 0x9F)) {
        if (cp == '\t' || cp == '\n' || cp == '\r' || cp == 0x85) out += ' ';
        continue;
      }
      if (cp == 0x2028 || cp == 0x2029) { out += ' '; continue; }
      detail::appendUtf8(out, cp);
    }
    return detail::takeCodePoints(trim(out), limit);
  }

  /// True when the text has a character a person can read: not a control, space, format character, combining mark or
  /// private-use code point. A name without one is dropped.
  static bool hasVisible(std::string_view s) {
    for (std::size_t i = 0; i < s.size();) {
      const std::uint32_t cp = detail::decodeUtf8(s, i);
      if (cp != detail::kBadCodePoint && !isUnreadable(cp)) return true;
    }
    return false;
  }

  /// An id is 1 to 512 UTF-8 bytes (spec 5.2). Ids are never altered, so one with a control character (C0, DEL, C1,
  /// NUL included), a line or paragraph separator, a bidirectional control or an invisible character is refused
  /// rather than cleaned.
  bool isValidID(std::string_view s) const {
    if (s.empty() || s.size() > caps_.idBytes || s.find('\0') != std::string_view::npos) return false;
    for (std::size_t i = 0; i < s.size();) {
      const std::uint32_t cp = detail::decodeUtf8(s, i);
      if (cp == detail::kBadCodePoint) return false;
      if (cp < 0x20 || (cp >= 0x7F && cp <= 0x9F) || cp == 0x2028 || cp == 0x2029 || isBidi(cp)) return false;
    }
    return true;
  }

  /// The link as cleaned text if it is an `https` URL a host can safely show; otherwise nullopt. A host shows it, never
  /// fetches it. Refused: other schemes, user information, spaces, controls, bidirectional or invisible characters
  /// (also
  /// when percent-encoded), and a host that names this machine or a private network: `localhost`, `*.localhost`,
  /// `*.local`, `*.internal`, a name with a single label, an IP address in any spelling (dotted, decimal, hex, IPv6 in
  /// brackets) and any non-ASCII name. A port must be 1 to 65535.
  std::optional<std::string> httpsLink(const Value* v) const {
    const std::string* s = detail::str(v);
    if (!s || s->size() > 2048) return std::nullopt;
    if (text(*s, 2048) != *s) return std::nullopt;
    static const char prefix[] = "https://";
    if (s->size() <= 8) return std::nullopt;
    for (std::size_t i = 0; i < 8; ++i)
      if (std::tolower(static_cast<unsigned char>((*s)[i])) != prefix[i]) return std::nullopt;
    for (unsigned char c : *s)
      if (c == ' ' || c == '"' || c == '<' || c == '>' || c == '\\' || c == '^' || c == '`' || c == '{' || c == '|' ||
          c == '}')
        return std::nullopt;
    std::string_view rest = std::string_view(*s).substr(8);
    std::string_view authority = rest.substr(0, rest.find_first_of("/?#"));
    // user information: reads as the wrong site
            if (authority.find('@') != std::string_view::npos) return std::nullopt;
    if (!publicHost(authority)) return std::nullopt;
    if (const std::string decoded = percentDecoded(*s); text(decoded, 2048) != decoded) return std::nullopt;
    return *s;
  }

  /// A record's `location.uri`: a path relative to the plugin's content folder (spec 5.2): no scheme, no leading
  /// slash, no `..`, no backslash, no tilde.
  std::optional<std::string> locationURI(const Value* v) const {
    const std::string* s = detail::str(v);
    if (!s) return std::nullopt;
    const std::string t = text(*s, 1024);
    if (t.empty() || t != *s || t[0] == '/' || t[0] == '~' || t.find('\\') != std::string::npos ||
        t.find(':') != std::string::npos)
      return std::nullopt;
    if (hasDotDotSegment(t)) return std::nullopt;
    return t;
  }

  // -- blocks -------------------------------------------------------------------------------------------------

  std::optional<Rights> rights(const Value* v) const {
    if (!detail::dict(v)) return std::nullopt;
    Rights r;
    r.level = detail::parseWord(detail::str(v->get("level")), RightsLevel::Unspecified);
    if (const std::string* l = detail::str(v->get("license"))) {
      std::string t = text(*l, caps_.nameChars);
      if (!t.empty()) r.license = std::move(t);
    }
    if (const std::string* p = detail::str(v->get("pack")); p && isValidID(*p)) r.pack = *p;
    r.terms = httpsLink(v->get("terms"));
    r.acquire = httpsLink(v->get("acquire"));
    return r;
  }

  std::optional<Policy> policy(const Value* v) const {
    if (!detail::dict(v)) return std::nullopt;
    auto w = [&](const char* k) { return detail::parseWord(detail::str(v->get(k)), Permission::Unspecified); };
    Policy p;
    p.analysis = w("analysis"); p.ai = w("ai"); p.training = w("training");
    p.capture = w("capture"); p.share = w("share"); p.render = w("render");
    return p;
  }

  std::optional<Authorization> authorization(const Value* v) const {
    if (!detail::dict(v)) return std::nullopt;
    const std::string* s = detail::str(v->get("state"));
    if (!s) return std::nullopt;
    const AuthState st = detail::parseWord(s, static_cast<AuthState>(-1));
    if (!detail::knownAuthState(st)) return std::nullopt;
    Authorization a;
    a.state = st;
    if (const std::string* r = detail::str(v->get("reason"))) a.reason = detail::parseWord(r, AuthReason::Other);
    return a;
  }

  std::vector<Requirement> requirements(const Value* v) const {
    std::vector<Requirement> out;
    const Value::Array* a = detail::arr(v);
    if (!a) return out;
    for (std::size_t i = 0; i < a->size() && i < caps_.listItems; ++i) {
      const Value& item = (*a)[i];
      const std::string* n = detail::str(item.get("name"));
      if (!detail::dict(&item) || !n) continue;
      Requirement r;
      if (const std::string* k = detail::str(item.get("kind"));
          k && (*k == "file" || *k == "pack" || *k == "plugin" || *k == "hardware"))
        r.kind = *k;
      r.name = text(*n, caps_.nameChars);
      if (const std::string* h = detail::str(item.get("hash"))) r.hash = text(*h, 128);
      out.push_back(std::move(r));
    }
    return out;
  }

  /// `portability` and `requires` of a record's `state` block or of a state reply.
  void stateInfo(const Value& d, Portability& portability, std::vector<Requirement>& req) const {
    portability = detail::parseWord(detail::str(d.get("portability")), Portability::Unspecified);
    req = requirements(d.get("requires"));
  }

  // -- records ------------------------------------------------------------------------------------------------

  enum class Drop { InvalidId, MissingName, Malformed };
  struct RecordResult {
    bool ok = false;
    Preset preset;
    Drop drop = Drop::Malformed;
  };

  /// Validates one record: an object with a valid id and a name. The drop reason is returned otherwise.
  RecordResult record(const Value& d) const {
    RecordResult out;
    if (!d.isObject()) { out.drop = Drop::Malformed; return out; }
    const std::string* id = detail::str(d.get("id"));
    if (!id || !isValidID(*id)) { out.drop = Drop::InvalidId; return out; }
    const std::string* rawName = detail::str(d.get("name"));
    if (!rawName) { out.drop = Drop::MissingName; return out; }
    std::string name = text(*rawName, caps_.nameChars);
    if (!hasVisible(name)) { out.drop = Drop::MissingName; return out; }

    Preset& p = out.preset;
    p.id = *id;
    p.name = std::move(name);
    if (keepRaw_) p.raw = d;
    auto line = [&](const char* key, std::size_t limit) -> std::optional<std::string> {
      const std::string* s = detail::str(d.get(key));
      if (!s) return std::nullopt;
      std::string t = text(*s, limit);
      if (t.empty()) return std::nullopt;
      return t;
    };
    p.description = line("description", caps_.descriptionChars);
    p.creator = line("creator", caps_.nameChars);
    p.bank = line("bank", caps_.nameChars);
    if (const Value* pk = detail::dict(d.get("pack"))) {
      PackRef r;
      if (const std::string* s = detail::str(pk->get("id")); s && isValidID(*s)) r.id = *s;
      if (const std::string* s = detail::str(pk->get("name"))) r.name = text(*s, caps_.nameChars);
      if (const std::string* s = detail::str(pk->get("version"))) r.version = text(*s, 64);
      p.pack = std::move(r);
    }
    p.origin = detail::parseWord(detail::str(d.get("origin")), Origin::Unspecified);
    p.kind = detail::parseWord(detail::str(d.get("kind")), RecordKind::Unspecified);
    if (const Value::Array* a = detail::arr(d.get("uses")))
      for (std::size_t i = 0; i < a->size() && i < caps_.listItems; ++i)
        if (const std::string* s = (*a)[i].asString(); s && isValidID(*s)) p.uses.push_back(*s);
    p.available = detail::boolean(d.get("available")).value_or(true);
    if (!p.available) p.unavailableReason = line("unavailableReason", 200);
    if (const Value::Array* a = detail::arr(d.get("tags")))
      for (const Value& t : *a) {
        if (p.tags.size() >= caps_.tags) break;
        if (const std::string* s = t.asString()) {
          std::string c = text(*s, caps_.tagChars);
          if (!c.empty()) p.tags.push_back(std::move(c));
        }
      }
    if (const Value::Array* a = detail::arr(d.get("categories")))
      for (const Value& path : *a) {
        if (p.categories.size() >= caps_.categoryPaths) break;
        const Value::Array* items = path.asArray();
        if (!items) continue;
        std::vector<std::string> levels;
        for (std::size_t i = 0; i < items->size() && i < caps_.categoryDepth; ++i)
          if (const std::string* s = (*items)[i].asString()) {
            std::string c = text(*s, caps_.tagChars);
            if (!c.empty()) levels.push_back(std::move(c));
          }
        if (!levels.empty()) p.categories.push_back(std::move(levels));
      }
    p.fields = fields(d.get("fields"));
    p.rights = rights(d.get("rights"));
    p.policy = policy(d.get("policy"));
    if (const Value* st = detail::dict(d.get("state"))) stateInfo(*st, p.portability, p.requires_);
    if (const Value* loc = detail::dict(d.get("location"))) {
      Location l;
      if (const std::string* k = detail::str(loc->get("kind")); k && (*k == "file" || *k == "db" || *k == "internal"))
        l.kind = *k;
      l.uri = locationURI(loc->get("uri"));
      p.location = std::move(l);
    }
    p.previewAudio = httpsLink(detail::member(detail::dict(d.get("preview")), "audio"));
    if (const Value* pr = detail::dict(d.get("program"))) {
      auto midi = [&](const char* k) -> std::optional<int> {
        auto n = detail::integer(pr->get(k));
        if (n && *n >= 0 && *n <= 127) return static_cast<int>(*n);
        return std::nullopt;
      };
      p.program = Program{midi("msb"), midi("lsb"), midi("pc")};
    }
    out.ok = true;
    return out;
  }

  /// Values are strings or arrays of strings; scalars become text, nested objects are ignored (spec 5.4).
  std::map<std::string, std::vector<std::string>> fields(const Value* v) const {
    std::map<std::string, std::vector<std::string>> out;
    const Value::Object* o = v ? v->asObject() : nullptr;
    if (!o) return out;
    for (const Value::Member& m : *o) {
      if (out.size() >= caps_.fieldKeys) break;
      std::string k = text(m.first, caps_.tagChars);
      if (k.empty()) continue;
      std::vector<std::string> values;
      auto add = [&](const Value& item) {
        if (values.size() >= caps_.fieldValues) return;
        if (auto s = scalarText(item)) {
          std::string c = text(*s, caps_.fieldValueChars);
          if (!c.empty()) values.push_back(std::move(c));
        }
      };
      if (const Value::Array* a = m.second.asArray()) {
        for (std::size_t i = 0; i < a->size() && i < caps_.fieldValues; ++i) add((*a)[i]);
      } else {
        add(m.second);
      }
      if (!values.empty()) out[std::move(k)] = std::move(values);
    }
    return out;
  }

  // -- hello, collections, current, events, state -------------------------------------------------------------

  /// Needs an integer `relay`; whether the host implements that major version is the client's decision.
  std::optional<Hello> hello(const Value& r) const {
    auto relay = detail::integer(r.get("relay"));
    if (!relay) return std::nullopt;
    Hello h;
    h.relay = *relay;
    const Value* pl = detail::dict(r.get("plugin"));
    if (const std::string* s = detail::str(detail::member(pl, "name"))) h.plugin.name = text(*s, caps_.nameChars);
    if (const std::string* s = detail::str(detail::member(pl, "id"))) h.plugin.id = text(*s, caps_.nameChars);
    if (const std::string* s = detail::str(detail::member(pl, "version"))) h.plugin.version = text(*s, 64);
    h.plugin.kind = detail::parseWord(detail::str(detail::member(pl, "kind")), PluginKind::Unspecified);
    if (auto n = detail::integer(detail::member(pl, "accessibilityProfile")); n && *n >= 1)
      h.plugin.accessibilityProfile = n;
    h.plugin.startupMs = detail::startupMs(detail::member(pl, "startupMs"));
    if (const Value* idn = detail::dict(detail::member(pl, "identity")))
      for (const Value::Member& f : *idn->asObject()) {
        if (!detail::dict(&f.second)) continue;
        std::map<std::string, std::string> strings;
        for (const Value::Member& kv : *f.second.asObject())
          if (const std::string* s = kv.second.asString()) strings[kv.first] = text(*s, 128);
        if (!strings.empty()) h.plugin.identity[text(f.first, 16)] = std::move(strings);
      }
    const Value* lim = detail::dict(r.get("limits"));
    if (auto t = detail::integer(detail::member(lim, "timeoutMs")); t && *t >= 1)
      h.limits.timeoutMs = (std::min<std::int64_t>)(*t, 60000);
    if (auto n = detail::integer(detail::member(lim, "pageMax")); n && *n >= 1) h.limits.pageMax = n;
    if (auto n = detail::integer(detail::member(lim, "loadsPerMinute")); n && *n >= 1) h.limits.loadsPerMinute = n;
    if (const std::string* m = detail::str(detail::member(lim, "loadMode"))) h.limits.asyncLoads = *m == "async";
    if (const Value::Array* a = detail::arr(r.get("ops")))
      for (std::size_t i = 0; i < a->size() && i < caps_.listItems; ++i)
        if (const std::string* s = (*a)[i].asString()) h.ops.insert(text(*s, 128));
    if (const Value::Array* a = detail::arr(r.get("packs")))
      for (std::size_t i = 0; i < a->size() && h.packs.size() < caps_.packs; ++i) {
        const Value& item = (*a)[i];
        const std::string* id = detail::str(item.get("id"));
        if (!detail::dict(&item) || !id || !isValidID(*id)) continue;
        Pack pk;
        pk.id = *id;
        if (const std::string* s = detail::str(item.get("name"))) pk.name = text(*s, caps_.nameChars);
        pk.rights = rights(item.get("rights"));
        pk.policy = policy(item.get("policy"));
        h.packs.push_back(std::move(pk));
      }
    if (const Value::Array* a = detail::arr(r.get("fieldDefs")))
      for (std::size_t i = 0; i < a->size() && i < caps_.listItems; ++i) {
        const Value& item = (*a)[i];
        const std::string* k = detail::str(item.get("key"));
        if (!detail::dict(&item) || !k) continue;
        FieldDef fd;
        fd.key = text(*k, caps_.tagChars);
        if (const std::string* s = detail::str(item.get("label"))) fd.label = text(*s, caps_.nameChars);
        if (const std::string* s = detail::str(item.get("type"));
            s && (*s == "string" || *s == "string[]" || *s == "number" || *s == "bool" || *s == "enum"))
          fd.type = *s;
        if (const Value::Array* vals = detail::arr(item.get("values")))
          for (std::size_t j = 0; j < vals->size() && j < caps_.listItems; ++j)
            if (const std::string* s = (*vals)[j].asString()) fd.values.push_back(text(*s, caps_.fieldValueChars));
        fd.wellKnown = detail::boolean(item.get("wellKnown")).value_or(false);
        h.fieldDefs.push_back(std::move(fd));
      }
    h.access = detail::parseWord(detail::str(r.get("access")), Access::Catalog);
    if (const std::string* s = detail::str(r.get("revision"))) h.revision = detail::takeCodePoints(*s, 512);
    h.building = detail::boolean(r.get("building")).value_or(false);
    if (auto n = detail::integer(detail::member(detail::dict(r.get("counts")), "presets")); n && *n >= 0)
      h.presetCount = n;
    h.idStability = detail::parseWord(detail::str(r.get("idStability")), IdStability::Permanent);
    h.policy = policy(r.get("policy"));
    h.authorization = authorization(r.get("authorization"));
    return h;
  }

  std::optional<PresetCollection> collection(const Value* v) const {
    if (!detail::dict(v)) return std::nullopt;
    const std::string* id = detail::str(v->get("id"));
    const std::string* name = detail::str(v->get("name"));
    if (!id || !isValidID(*id) || !name) return std::nullopt;
    PresetCollection c;
    c.name = text(*name, caps_.nameChars);
    if (!hasVisible(c.name)) return std::nullopt;
    c.id = *id;
    c.kind = detail::parseWord(detail::str(v->get("kind")), CollectionKind::Unspecified);
    if (const std::string* s = detail::str(v->get("description"))) c.description = text(*s, caps_.descriptionChars);
    if (const std::string* s = detail::str(v->get("modified"))) c.modified = text(*s, 64);
    return c;
  }

  Current current(const Value& r) const {
    Current c;
    if (const std::string* s = detail::str(r.get("id")); s && isValidID(*s)) c.id = *s;
    c.modified = detail::boolean(r.get("modified")).value_or(true);
    c.rights = rights(r.get("rights"));
    c.authorization = authorization(r.get("authorization"));
    return c;
  }

  /// An error object as a plugin `RelayError`: unknown codes become `failed`, `rate_limited` always carries a
  /// positive wait (`defaultRetryMs` when the plugin gave none), text is cleaned, `reason` and other keys are dropped.
  RelayError error(const Value* e, std::int64_t defaultRetryMs) const {
    static const char* const known[] = {"unsupported", "not_found", "busy", "rate_limited", "denied", "bad_request",
                                        "not_available", "not_entitled", "needs_authorization", "unsaved", "failed"};
    std::string code = "failed";
    if (const std::string* c = detail::str(detail::member(e, "code")))
      for (const char* k : known)
        if (*c == k) code = *c;
    std::string msg;
    if (const std::string* m = detail::str(detail::member(e, "message"))) msg = text(*m, caps_.messageChars);
    std::int64_t retry = 0;
    if (auto n = detail::integer(detail::member(e, "retryAfterMs")); n && *n > 0) retry = (std::min)(*n,
            kMaxRetryAfterMs);
    if (code == "rate_limited" && retry == 0) retry = (std::max<std::int64_t>)(0, (std::min)(defaultRetryMs,
            kMaxRetryAfterMs));
    return RelayError::plugin(std::move(code), std::move(msg), retry);
  }

  /// One `events` item; nullopt for an unknown type or a missing required key.
  std::optional<Event> event(const Value& d, std::int64_t defaultRetryMs) const {
    const std::string* type = detail::str(d.get("type"));
    if (!detail::dict(&d) || !type) return std::nullopt;
    std::optional<std::string> id;
    if (const std::string* s = detail::str(d.get("id")); s && isValidID(*s)) id = *s;
    Event e;
    if (*type == "presetChanged" || *type == "loaded") {
      if (!id) return std::nullopt;
      e.type = *type == "loaded" ? Event::Type::Loaded : Event::Type::PresetChanged;
      e.id = *id;
    } else if (*type == "loadFailed") {
      const Value* err = detail::dict(d.get("error"));
      if (!id || !err) return std::nullopt;
      e.type = Event::Type::LoadFailed;
      e.id = *id;
      e.error = error(err, defaultRetryMs);
    } else if (*type == "catalogChanged") {
      const std::string* r = detail::str(d.get("revision"));
      if (!r) return std::nullopt;
      e.type = Event::Type::CatalogChanged;
      e.revision = text(*r, 512);
    } else if (*type == "authorizationChanged") {
      const std::string* s = detail::str(d.get("state"));
      if (!s) return std::nullopt;
      const AuthState st = detail::parseWord(s, static_cast<AuthState>(-1));
      if (!detail::knownAuthState(st)) return std::nullopt;
      e.type = Event::Type::AuthorizationChanged;
      e.state = st;
    } else {
      return std::nullopt;
    }
    return e;
  }

  /// Standard base64 with padding and no line breaks (spec 6.4); nullopt when malformed, empty or over `maxChars`.
  std::optional<std::vector<std::uint8_t>> base64(const Value* v, std::size_t maxChars) const {
    const std::string* s = detail::str(v);
    if (!s || s->empty() || s->size() > maxChars || s->size() % 4 != 0) return std::nullopt;
    std::size_t pad = 0;
    while (pad < s->size() && (*s)[s->size() - 1 - pad] == '=') ++pad;
    if (pad > 2) return std::nullopt;
    std::vector<std::uint8_t> out;
    out.reserve(s->size() / 4 * 3);
    std::uint32_t acc = 0;
    int bits = 0;
    for (std::size_t i = 0; i < s->size() - pad; ++i) {
      const char c = (*s)[i];
      int d;
      if (c >= 'A' && c <= 'Z') d = c - 'A';
      else if (c >= 'a' && c <= 'z') d = c - 'a' + 26;
      else if (c >= '0' && c <= '9') d = c - '0' + 52;
      else if (c == '+') d = 62;
      else if (c == '/') d = 63;
      else return std::nullopt;
      acc = (acc << 6) | static_cast<std::uint32_t>(d);
      bits += 6;
      if (bits >= 8) { bits -= 8; out.push_back(static_cast<std::uint8_t>((acc >> bits) & 0xFF)); }
    }
    return out;
  }

 private:
  HostCaps caps_;
  bool keepRaw_;

  static constexpr std::size_t kMaxMarkRun = 4;  // more combining marks in a row only stack up unreadably
  /// Bidirectional controls and invisible characters: they hide or reorder text.
  static bool isBidi(std::uint32_t cp) { return isInvisible(cp); }
  /// No visible form: every format character (category Cf: zero-width space, word joiner, soft hyphen, invisible
  /// operators, annotation anchors, byte order mark, tags, bidirectional controls and the rest) except U+200C and
  /// U+200D, which scripts and emoji need; the Hangul fillers; the braille blank; the combining grapheme joiner;
  /// the Mongolian variation selectors; the object replacement character.
  static bool isInvisible(std::uint32_t cp) {
    if (cp == 0x200C || cp == 0x200D) return false;
    return cp == 0x115F || cp == 0x1160 || cp == 0x3164 || cp == 0xFFA0 || cp == 0x2800 || cp == 0x034F ||
           (cp >= 0x180B && cp <= 0x180F) || cp == 0xFFFC || detail::inRanges(detail::kFormatChars, cp);
  }
  /// Spaces, line and paragraph separators, format characters, combining marks, private use and surrogates: a name
  /// made only of these has nothing to read. Code points the tables do not know count as readable.
  static bool isUnreadable(std::uint32_t cp) {
    return cp < 0x21 || (cp >= 0x7F && cp <= 0xA0) || isSpaceSeparator(cp) || cp == 0x2028 || cp == 0x2029 ||
           detail::inRanges(detail::kFormatChars, cp) || detail::inRanges(detail::kNonspacingMarks, cp) ||
           detail::inRanges(detail::kSpacingMarks, cp) || (cp >= 0xD800 && cp <= 0xDFFF) ||
           (cp >= 0xE000 && cp <= 0xF8FF) || (cp >= 0xF0000 && cp <= 0x10FFFD);
  }
  /// `%XX` sequences replaced by their bytes; a `%` not followed by two hex digits stays as written.
  static std::string percentDecoded(const std::string& s) {
    auto hex = [](char c) { return c >= '0' && c <= '9' ? c - '0' : c >= 'a' && c <= 'f' ? c - 'a' + 10 : c >= 'A' &&
            c <= 'F' ? c - 'A' + 10 : -1; };
    std::string out;
    for (std::size_t i = 0; i < s.size(); ++i) {
      if (s[i] == '%' && i + 2 < s.size() && hex(s[i + 1]) >= 0 && hex(s[i + 2]) >= 0) {
        out += static_cast<char>(hex(s[i + 1]) * 16 + hex(s[i + 2]));
        i += 2;
      } else {
        out += s[i];
      }
    }
    return out;
  }
  /// The authority part of a link names a public host: ASCII labels, at least two, not a local name, not an IP address.
  static bool publicHost(std::string_view authority) {
    if (authority.find('[') != std::string_view::npos) return false;  // IPv6 literal
    std::string_view host = authority;
    if (const std::size_t colon = host.find(':'); colon != std::string_view::npos) {
      const std::string_view port = host.substr(colon + 1);
      if (port.empty() || port.size() > 5) return false;
      int number = 0;
      for (char c : port) {
        if (c < '0' || c > '9') return false;
        number = number * 10 + (c - '0');
      }
      if (number < 1 || number > 65535) return false;
      host = host.substr(0, colon);
    }
    if (!host.empty() && host.back() == '.') host.remove_suffix(1);
    if (host.empty() || host.size() > 253) return false;
    std::string lower;
    for (unsigned char c : host) lower += static_cast<char>(std::tolower(c));
    std::size_t labels = 0, start = 0;
    std::string last;
    while (start <= lower.size()) {
      std::size_t end = lower.find('.', start);
      if (end == std::string::npos) end = lower.size();
      const std::string label = lower.substr(start, end - start);
      if (label.empty() || label.size() > 63 || label.front() == '-' || label.back() == '-') return false;
      for (unsigned char c : label)
        if (!((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == '-')) return false;
      ++labels;
      last = label;
      start = end + 1;
    }
    if (labels < 2) return false;
    if (last == "localhost" || last == "local" || last == "internal") return false;
    // The last label of an IPv4 address in any spelling is a number: digits, or 0x and hex digits.
    const bool numeric = last.find_first_not_of("0123456789") == std::string::npos;
    const bool hexed = last.size() > 2 && last.compare(0, 2, "0x") == 0 &&
                       last.find_first_not_of("0123456789abcdef", 2) == std::string::npos;
    return !numeric && !hexed;
  }
  static bool isSpaceSeparator(std::uint32_t cp) {
    return cp == 0x20 || cp == 0xA0 || cp == 0x1680 || (cp >= 0x2000 && cp <= 0x200A) || cp == 0x202F || cp == 0x205F ||
           cp == 0x3000;
  }
  /// Trims space separators at both ends.
  static std::string trim(const std::string& s) {
    std::size_t b = 0;
    while (b < s.size()) {
      std::size_t j = b;
      if (!isSpaceSeparator(detail::decodeUtf8(s, j))) break;
      b = j;
    }
    std::size_t e = s.size();
    while (e > b) {
      std::size_t st = e - 1;
      while (st > b && (static_cast<unsigned char>(s[st]) & 0xC0) == 0x80) --st;
      std::size_t j = st;
      if (!isSpaceSeparator(detail::decodeUtf8(s, j))) break;
      e = st;
    }
    return s.substr(b, e - b);
  }
  static bool hasDotDotSegment(const std::string& t) {
    std::size_t start = 0;
    while (start <= t.size()) {
      std::size_t end = t.find('/', start);
      if (end == std::string::npos) end = t.size();
      if (t.compare(start, end - start, "..") == 0) return true;
      start = end + 1;
    }
    return false;
  }
  static std::optional<std::string> scalarText(const Value& v) {
    if (const std::string* s = v.asString()) return *s;
    if (v.isBool()) return std::string(*v.asBool() ? "true" : "false");
    if (v.isInt()) return std::to_string(*v.asInt());
    if (v.type() == Value::Type::Double) return Value::doubleText(v.asDouble(), "");
    return std::nullopt;
  }
};

/// Marks plugin text as third-party data before it goes to a language model (spec 8). Angle brackets inside the
/// text are escaped so it cannot close the block. Pass text already cleaned by `Sanitizer::text`.
inline std::string wrapForLLM(std::string_view text) {
  std::string out = "<third_party_data>\n";
  for (char c : text) {
    if (c == '<') out += "&lt;";
    else if (c == '>') out += "&gt;";
    else out += c;
  }
  out += "\n</third_party_data>";
  return out;
}

// ---------------------------------------------------------------------------------------------------------------
// Placeholder filter (spec 6.3, host/guide/HOSTING.md, "Placeholder preset lists")

/// Tells a real preset list from MIDI program slots. A port of host/tools/placeholders.py: same words, same
/// whitespace folding, same thresholds. Case folding covers ASCII, Latin-1, Latin Extended-A, Greek and Cyrillic;
/// digits cover ASCII and the common decimal digit blocks.
namespace PlaceholderFilter {

namespace detail_ph {

inline bool isSpace(std::uint32_t c) {
  return (c >= 9 && c <= 13) || (c >= 0x1C && c <= 0x20) || c == 0x85 || c == 0xA0 || c == 0x1680 ||
         (c >= 0x2000 && c <= 0x200A) || c == 0x2028 || c == 0x2029 || c == 0x202F || c == 0x205F || c == 0x3000;
}

inline std::uint32_t lower(std::uint32_t c) {
  if (c < 0x80) return (c >= 'A' && c <= 'Z') ? c + 32 : c;
  if ((c >= 0xC0 && c <= 0xDE && c != 0xD7)) return c + 32;
  if (c >= 0x100 && c <= 0x137 && (c & 1) == 0) return c + 1;
  if (c >= 0x139 && c <= 0x148 && (c & 1) == 1) return c + 1;
  if (c >= 0x14A && c <= 0x177 && (c & 1) == 0) return c + 1;
  if (c >= 0x391 && c <= 0x3A9 && c != 0x3A2) return c + 32;
  if (c >= 0x410 && c <= 0x42F) return c + 32;
  if (c >= 0x400 && c <= 0x40F) return c + 80;
  return c;
}

/// Decimal digits (Unicode Nd) of the common blocks, plus the superscript and subscript digits `isdigit` accepts.
inline bool isDigit(std::uint32_t c) {
  return (c >= '0' && c <= '9') || (c >= 0x660 && c <= 0x669) || (c >= 0x6F0 && c <= 0x6F9) ||
         (c >= 0x966 && c <= 0x96F) || (c >= 0xFF10 && c <= 0xFF19) || c == 0xB2 || c == 0xB3 || c == 0xB9 ||
         c == 0x2070 || (c >= 0x2074 && c <= 0x2079) || (c >= 0x2080 && c <= 0x2089);
}

/// Lower case, runs of whitespace collapsed to one space, trimmed (Python: " ".join(name.strip().lower().split())).
inline std::string folded(std::string_view name) {
  std::string out;
  bool pendingSpace = false;
  std::size_t i = 0;
  while (i < name.size()) {
    std::uint32_t cp = presetrelay::host::detail::decodeUtf8(name, i);
    if (cp == presetrelay::host::detail::kBadCodePoint) cp = 0xFFFD;
    if (isSpace(cp)) { pendingSpace = !out.empty(); continue; }
    if (pendingSpace) { out += ' '; pendingSpace = false; }
    presetrelay::host::detail::appendUtf8(out, lower(cp));
  }
  return out;
}

inline bool starts(std::string_view s, std::string_view p) { return s.substr(0, p.size()) == p; }

/// One or more digits to the end of `s`.
inline bool allDigits(std::string_view s, bool needOne = true) {
  std::size_t i = 0, n = 0;
  while (i < s.size()) {
    const std::uint32_t cp = presetrelay::host::detail::decodeUtf8(s, i);
    if (!isDigit(cp)) return false;
    ++n;
  }
  return needOne ? n > 0 : true;
}

/// Leading digits of `s`; removes them and says how many.
inline std::size_t eatDigits(std::string_view& s) {
  std::size_t i = 0, n = 0;
  for (;;) {
    std::size_t j = i;
    if (j >= s.size()) break;
    const std::uint32_t cp = presetrelay::host::detail::decodeUtf8(s, j);
    if (!isDigit(cp)) break;
    i = j;
    ++n;
  }
  s.remove_prefix(i);
  return n;
}

/// `\s*[-_#]?\s*\d+$` on a folded string (whitespace is at most one space here).
inline bool numberTail(std::string_view r) {
  if (!r.empty() && r[0] == ' ') r.remove_prefix(1);
  if (!r.empty() && (r[0] == '-' || r[0] == '_' || r[0] == '#')) r.remove_prefix(1);
  if (!r.empty() && r[0] == ' ') r.remove_prefix(1);
  return allDigits(r);
}

}  // namespace detail_ph

/// Empty, digits only, a stock word, `<...>`, a word with a number, a MIDI description, or `programchan...`.
inline bool isGeneric(std::string_view name) {
  using namespace detail_ph;
  static const char* const exact[] = {"untitled", "default", "init", "initial", "empty", "none", "no preset",
                                      "new", "new patch", "new program", "new performance", "basic", "program",
                                      "preset", "patch"};
  static const char* const words[] = {"prog", "program", "preset", "patch", "slot", "user", "bank", "set list slot",
                                      "programchange", "program change", "midi program"};
  const std::string n = folded(name);
  if (n.empty() || starts(n, "programchan") || allDigits(n)) return true;
  for (const char* e : exact)
    if (n == e) return true;
  if (n.size() >= 2 && n.front() == '<' && n.back() == '>' && n.find('>') == n.size() - 1) return true;
  for (const char* w : words) {
    const std::size_t len = std::strlen(w);
    if (starts(n, w) && numberTail(std::string_view(n).substr(len))) return true;
  }
  std::string_view m = n;
  if (starts(m, "program change ")) m.remove_prefix(15);
  if (starts(m, "midi channel ")) {
    m.remove_prefix(13);
    if (eatDigits(m) > 0 && starts(m, " program ")) {
      m.remove_prefix(9);
      if (eatDigits(m) > 0 && m.empty()) return true;
    }
  }
  return false;
}

/// True when the first 32 names are fewer than 2, at least 90% generic, or at least 90% one string.
inline bool isPlaceholderList(const std::vector<std::string>& names) {
  const std::size_t count = (std::min<std::size_t>)(names.size(), 32);
  if (count < 2) return true;
  std::size_t generic = 0;
  std::map<std::string, std::size_t> counts;
  std::size_t top = 0;
  for (std::size_t i = 0; i < count; ++i) {
    if (isGeneric(names[i])) ++generic;
    std::string key;
    {
      // Python: n.strip().lower(): whitespace is trimmed but not collapsed inside the name.
      std::size_t b = 0, e = names[i].size();
      auto at = [&](std::size_t pos, std::size_t& next) {
        next = pos;
        return presetrelay::host::detail::decodeUtf8(names[i], next);
      };
      std::size_t nx;
      while (b < e && detail_ph::isSpace(at(b, nx))) b = nx;
      while (e > b) {
        std::size_t st = e - 1;
        while (st > b && (static_cast<unsigned char>(names[i][st]) & 0xC0) == 0x80) --st;
        if (!detail_ph::isSpace(at(st, nx))) break;
        e = st;
      }
      std::size_t j = b;
      while (j < e) {
        std::uint32_t cp = presetrelay::host::detail::decodeUtf8(names[i], j);
        if (cp == presetrelay::host::detail::kBadCodePoint) cp = 0xFFFD;
        presetrelay::host::detail::appendUtf8(key, detail_ph::lower(cp));
      }
    }
    top = (std::max)(top, ++counts[key]);
  }
  const double limit = 0.9 * static_cast<double>(count);
  return static_cast<double>(generic) >= limit || static_cast<double>(top) >= limit;
}

}  // namespace PlaceholderFilter

// ---------------------------------------------------------------------------------------------------------------
// Client

/// Settings of a `Client`.
struct ClientOptions {
  HostCaps caps;
  HostDefaults defaults;
  Clock clock = Clock::system();
  std::string hostName = "PresetRelayHost";
  std::string hostVersion = "1";
  bool keepRaw = false;  // keep each record as received in `Preset::raw`; costs several times the wire size, so opt in
};

struct LoadOptions {
  bool discardEdits = false;  // only after the user said yes to `unsaved`
  bool reveal = false;
  bool async = false;         // honoured only when the plugin says `limits.loadMode` is "async" and offers `events`
};

/// Talks to one plugin instance over a `Transport` and returns cleaned data (HOSTING.md sections 2 to 4).
/// One call at a time: the client keeps unsynchronised state (cached hello, load history). Never throws.
class Client {
 public:
  explicit Client(Transport transport, ClientOptions options = {})
      : Client(wrap(std::move(transport)), std::move(options), 0) {}

  /// For hosts without exceptions: the transport returns a `Result`.
  static Client fromTry(TryTransport transport, ClientOptions options = {}) {
    return Client(std::move(transport), std::move(options), 0);
  }

  /// The last accepted `hello`, with `authorization` removed; null before the first.
  std::shared_ptr<const Hello> cachedHello() const { return cached_; }

  /// Hands over a `hello` reply (JSON text) that the host already has, for example from a helper's ready line.
  /// It is used once, by the next `hello()` when nothing is cached, and saves one round trip. False when unreadable.
  bool offerHello(std::string_view replyJson) {
    ParseLimits pl;
    pl.maxBytes = caps().replyBytes;
    auto v = parse(replyJson, pl);
    if (!v || !v.value().isObject()) return false;
    prefetched_ = std::move(v.value());
    return true;
  }

  // -- hello ------------------------------------------------------------------------------------------------

  /// Asks `hello`. While the plugin reports `building` it asks again on the same instance, every
  /// `helloRetryIntervalMs`, for up to `helloRetryBudgetMs`; then the result is a `busy` error.
  /// A reply that is not an object with integer `relay` 1 is `NotParticipating`.
  Result<Hello> hello() {
    const int tries = static_cast<int>(rounds(d_.helloRetryBudgetMs, d_.helloRetryIntervalMs));
    int n = 0;
    std::optional<Value> early;
    if (!cached_ && prefetched_) { early = std::move(prefetched_); prefetched_.reset(); }
    for (;;) {
      Value reply;
      if (early) {
        reply = std::move(*early);
        early.reset();
      } else {
        Value args = Value::object();
        args.set("host", Value::object().set("name", hostName_).set("version", hostVersion_));
        auto r = send("hello", std::move(args));
        if (!r) return r.error();
        reply = std::move(r.value());
      }
      if (detail::boolean(reply.get("ok")) == std::optional<bool>(false))
        return san_.error(reply.get("error"), d_.retryAfterMs);
      std::optional<Hello> h;
      if (detail::integer(reply.get("relay")) == std::optional<std::int64_t>(1)) h = san_.hello(reply);
      if (!h) return RelayError::notParticipating();
      if (h->building) {
        if (n >= tries) return RelayError::plugin("busy", "still building");
        ++n;
        sleepMs(d_.helloRetryIntervalMs);
        continue;
      }
      Hello stored = *h;
      stored.authorization.reset();
      cached_ = std::make_shared<const Hello>(std::move(stored));
      unsupported_.clear();
      return std::move(*h);
    }
  }

  // -- catalog ----------------------------------------------------------------------------------------------

  /// The whole catalog. A revision change between pages or a stale cursor restarts it, at most
  /// `listingRestarts` times; any other failure is returned and keeps nothing. `maxPresets` 0 means no limit.
  Result<Listing> listAll(std::size_t maxPresets = 0) {
    auto h = ready("list");
    if (!h) return h.error();
    Deadline limit(*this, d_.listingDeadlineMs);
    int restarts = 0;
    for (;;) {
      std::string why;
      Result<Listing> r = listOnce(*h.value(), maxPresets, restarts, why);
      if (why.empty()) return r;
      if (++restarts > d_.listingRestarts)
        return RelayError::protocol("listing restarted " + std::to_string(restarts) + " times: " + why);
    }
  }

  Result<Preset> get(const std::string& id) {
    if (auto h = ready("get"); !h) return h.error();
    if (auto c = checkID(id); !c) return c.error();
    auto r = call("get", Value::object().set("id", id));
    if (!r) return r.error();
    const Value* rec = r.value().get("preset");
    if (rec) {
      auto out = san_.record(*rec);
      if (out.ok) return std::move(out.preset);
    }
    return RelayError::protocol("get reply without a valid preset");
  }

  Result<std::vector<PresetCollection>> collections() {
    if (auto h = ready("collections"); !h) return h.error();
    std::vector<PresetCollection> out;
    std::set<std::string> seen;
    auto step = [&](const Value& r, RelayError& err) {
      const Value::Array* items = detail::arr(r.get("collections"));
      if (!items) { err = RelayError::protocol("collections reply without collections"); return PageStep::Fail; }
      for (const Value& item : *items) {
        if (out.size() >= caps().collections) break;
        if (auto c = san_.collection(&item); c && seen.insert(c->id).second) out.push_back(std::move(*c));
      }
      return out.size() < caps().collections ? PageStep::Continue : PageStep::Stop;
    };
    PageOutcome end = paged("collections", Value::object(), false, step);
    if (end.kind == PageOutcome::Kind::Fail || end.kind == PageOutcome::Kind::Restart) return end.error;
    return out;
  }

  /// One collection with all its member ids (paged under the listing rules).
  Result<PresetCollection> collection(const std::string& id) {
    if (auto h = ready("collection"); !h) return h.error();
    if (auto c = checkID(id); !c) return c.error();
    std::optional<PresetCollection> result;
    std::vector<std::string> members;
    auto step = [&](const Value& r, RelayError& err) {
      const Value* c = r.get("collection");
      auto col = san_.collection(c);
      const Value::Array* list = detail::arr(detail::member(detail::dict(c), "presetIds"));
      if (!col || !list) { err = RelayError::protocol("collection reply without a collection"); return PageStep::Fail; }
      for (const Value& m : *list)
        if (const std::string* s = m.asString(); s && san_.isValidID(*s)) members.push_back(*s);
      col->presetIds.clear();
      if (!result) result = std::move(col);
      return members.size() < caps().presets ? PageStep::Continue : PageStep::Stop;
    };
    PageOutcome end = paged("collection", Value::object().set("id", id), false, step);
    if (end.kind == PageOutcome::Kind::Fail || end.kind == PageOutcome::Kind::Restart) return end.error;
    if (!result) return RelayError::protocol("collection reply without a collection");
    if (members.size() > caps().presets) members.resize(caps().presets);
    result->presetIds = std::move(members);
    return std::move(*result);
  }

  // -- audition ---------------------------------------------------------------------------------------------

  Result<Current> current() {
    if (auto h = ready("current"); !h) return h.error();
    auto r = call("current", Value::object());
    if (!r) return r.error();
    return san_.current(r.value());
  }

  /// Ownership per asked item. Without the op every item is `unknown` and nothing is sent (spec 8).
  Result<std::map<std::string, Entitlement>> entitled(const std::vector<std::string>& packs = {},
                                                      const std::vector<std::string>& ids = {}) {
    std::set<std::string> asked(packs.begin(), packs.end());
    asked.insert(ids.begin(), ids.end());
    std::map<std::string, Entitlement> out;
    if (asked.empty()) return out;
    auto h = known();
    if (!h) return h.error();
    if (unsupported_.count("entitled") || !h.value()->has("entitled")) {
      for (const std::string& a : asked) out[a] = Entitlement::Unknown;
      return out;
    }
    for (const std::string& a : asked)
      if (auto c = checkID(a); !c) return c.error();
    Value args = Value::object();
    auto list = [](const std::vector<std::string>& v) {
      std::set<std::string> u(v.begin(), v.end());
      Value a = Value::array();
      for (const std::string& s : u) a.push(s);
      return a;
    };
    if (!packs.empty()) args.set("packs", list(packs));
    if (!ids.empty()) args.set("ids", list(ids));
    auto r = call("entitled", std::move(args));
    if (!r) return r.error();
    const Value* map = detail::dict(r.value().get("entitled"));
    for (const std::string& a : asked)
      out[a] = detail::parseWord(detail::str(detail::member(map, a)), Entitlement::Unknown);
    return out;
  }

  /// Pull events. Start without `since`, then pass back each batch's `next`.
  Result<EventBatch> events(const std::optional<std::string>& since = std::nullopt) {
    if (auto h = ready("events"); !h) return h.error();
    Value args = Value::object();
    if (since) args.set("since", *since);
    auto r = call("events", std::move(args));
    if (!r) return r.error();
    const std::string* next = detail::str(r.value().get("next"));
    if (!next || next->empty()) return RelayError::protocol("events reply without next");
    EventBatch b;
    b.next = *next;
    if (const Value::Array* a = detail::arr(r.value().get("events")))
      for (std::size_t i = 0; i < a->size() && i < caps().events; ++i)
        if (auto e = san_.event((*a)[i], d_.retryAfterMs)) b.events.push_back(std::move(*e));
    return b;
  }

  /// Loads a preset into the plugin's instance and checks that it took effect: polls `current` every
  /// `loadPollIntervalMs` for up to `loadPollBudgetMs`. Keeps to `limits.loadsPerMinute` (sleeping through the
  /// wait) and to an earlier `rate_limited` wait (returned as an error, not slept).
  Result<LoadResult> load(const std::string& id, const LoadOptions& opt = {}) {
    auto hr = ready("load");
    if (!hr) return hr.error();
    const Hello& h = *hr.value();
    if (auto c = checkID(id); !c) return c.error();
    Deadline limit(*this, d_.loadDeadlineMs);
    if (rateLimitedUntil_ && clock_.now() < *rateLimitedUntil_) {
      const auto left = std::chrono::duration_cast<std::chrono::milliseconds>(*rateLimitedUntil_ - clock_.now());
      return RelayError::plugin("rate_limited", "waiting", (std::max<std::int64_t>)(1, left.count() + 1));
    }
    const bool useAsync = opt.async && h.limits.asyncLoads && h.has("events") && !unsupported_.count("events");
    std::string cursor;
    if (useAsync) {
      auto b = events();
      if (!b) return b.error();
      cursor = b.value().next;
    }
    if (h.limits.loadsPerMinute) throttle(*h.limits.loadsPerMinute);
    Value args = Value::object().set("id", id);
    if (opt.discardEdits) args.set("discardEdits", true);
    if (opt.reveal) args.set("reveal", true);
    if (useAsync) args.set("async", true);
    auto r = call("load", std::move(args));
    if (!r) {
      if (r.error().isPlugin("rate_limited") && r.error().retryAfterMs > 0)
        rateLimitedUntil_ = clock_.now() + std::chrono::milliseconds((std::min)(r.error().retryAfterMs,
                kMaxRetryAfterMs));
      return r.error();
    }
    if (useAsync && detail::boolean(r.value().get("pending")) == std::optional<bool>(true))
      return awaitLoaded(id, cursor, h);
    return verify(id, h);
  }

  // -- state ------------------------------------------------------------------------------------------------

  /// A small pointer state (at most `stateChars` of base64) that makes the plugin load that preset itself.
  Result<StateBlob> referenceState(const std::string& id) {
    if (auto h = ready("referenceState"); !h) return h.error();
    if (auto c = checkID(id); !c) return c.error();
    auto r = call("referenceState", Value::object().set("id", id));
    if (!r) return r.error();
    return stateBlob(r.value(), caps().stateChars);
  }

  /// The preset's saved state without loading it (level 4). Do not use it for a preset `current` reports as
  /// restricted or private, or for `capture: deny` (spec 7.1).
  Result<StateBlob> exportState(const std::string& id) {
    if (auto h = ready("exportState"); !h) return h.error();
    if (auto c = checkID(id); !c) return c.error();
    auto r = call("exportState", Value::object().set("id", id));
    if (!r) return r.error();
    return stateBlob(r.value(), caps().replyBytes);
  }

 private:
  enum class PageStep { Continue, Stop, Restart, Fail };
  struct PageOutcome {
    enum class Kind { Done, Capped, Restart, Fail } kind = Kind::Done;
    RelayError error;  // Fail; for Restart `message` holds the reason
  };

  TryTransport transport_;
  Sanitizer san_;
  HostDefaults d_;
  Clock clock_;
  std::string hostName_, hostVersion_;
  std::shared_ptr<const Hello> cached_;
  std::optional<Value> prefetched_;
  std::set<std::string> unsupported_;
  std::vector<std::chrono::steady_clock::time_point> loadTimes_;
  std::optional<std::chrono::steady_clock::time_point> rateLimitedUntil_;
  std::optional<std::chrono::steady_clock::time_point> deadline_;  // end of the operation in progress
  std::size_t lastReplyBytes_ = 0;                                  // size of the reply `send` parsed last

  /// Gives the operation in progress a deadline unless an outer one is already running.
  class Deadline {
   public:
    Deadline(Client& c, std::int64_t ms) : c_(c), owns_(!c.deadline_) {
      if (owns_) c_.deadline_ = c_.clock_.now() + std::chrono::milliseconds((std::max<std::int64_t>)(0, ms));
    }
    ~Deadline() { if (owns_) c_.deadline_.reset(); }
    Deadline(const Deadline&) = delete;
    Deadline& operator=(const Deadline&) = delete;
   private:
    Client& c_;
    bool owns_;
  };
  bool pastDeadline() const { return deadline_ && clock_.now() >= *deadline_; }

  Client(TryTransport t, ClientOptions o, int)
      : transport_(std::move(t)), san_(o.caps, o.keepRaw), d_(o.defaults), clock_(std::move(o.clock)),
        hostName_(std::move(o.hostName)), hostVersion_(std::move(o.hostVersion)) {}

  const HostCaps& caps() const { return san_.caps(); }
  void sleepMs(std::int64_t ms) {
    if (ms > 0) clock_.sleep(std::chrono::milliseconds(ms));
  }
  /// `budget / step`, rounded; 0 when `step` is not positive (no waiting, no retries).
  static std::int64_t rounds(std::int64_t budget, std::int64_t step) {
    if (step <= 0) return 0;
    return static_cast<std::int64_t>(std::llround(static_cast<double>(budget) / static_cast<double>(step)));
  }

  static TryTransport wrap(Transport t) {
    return [t = std::move(t)](const std::string& req, std::chrono::milliseconds timeout) -> Result<std::string> {
#if PRESETRELAY_HOST_EXCEPTIONS
      try {
        return t(req, timeout);
      } catch (const TransportError& e) {
        return e.timedOut() ? RelayError::timeout(e.what()) : RelayError::transport(e.what());
      } catch (const std::exception& e) {
        return RelayError::transport(e.what());
      } catch (...) {
        return RelayError::transport("unknown transport failure");
      }
#else
      return t(req, timeout);
#endif
    };
  }

  Result<std::shared_ptr<const Hello>> known() {
    if (cached_) return cached_;
    auto h = hello();
    if (!h) return h.error();
    return cached_;
  }

  Result<std::shared_ptr<const Hello>> ready(const std::string& op) {
    auto h = known();
    if (!h) return h;
    if (unsupported_.count(op) || !h.value()->has(op)) return RelayError::plugin("unsupported", "op not offered");
    return h;
  }

  Result<Unit> checkID(const std::string& id) const {
    if (!san_.isValidID(id)) return RelayError::protocol("invalid id");
    return Unit{};
  }

  /// Sends one request; returns the reply object as is.
  Result<Value> send(const std::string& op, Value args) {
    args.set("op", op).set("v", 1);
    const std::string line = args.dump();
    if (line.size() > caps().requestBytes)
      return RelayError::protocol("request is not JSON or over " + std::to_string(caps().requestBytes) + " bytes");
    const std::int64_t timeoutMs = cached_ ? cached_->limits.timeoutMs : d_.timeoutMs;
    Result<std::string> raw = transport_(line, std::chrono::milliseconds(timeoutMs));
    if (!raw) return raw.error();
    if (raw.value().size() > caps().replyBytes)
      return RelayError::protocol("reply over " + std::to_string(caps().replyBytes) + " bytes");
    lastReplyBytes_ = raw.value().size();
    ParseLimits pl;
    pl.maxBytes = caps().replyBytes;
    Result<Value> v = parse(raw.value(), pl);
    if (!v) return v.error();
    if (!v.value().isObject()) return RelayError::protocol("reply is not an object");
    return std::move(v.value());
  }

  /// Sends a request and returns the `ok:true` reply; an `ok:false` reply is the mapped error.
  Result<Value> call(const std::string& op, Value args) {
    auto r = send(op, std::move(args));
    if (!r) return r;
    const std::optional<bool> ok = detail::boolean(r.value().get("ok"));
    if (!ok) return RelayError::protocol("reply without ok");
    if (*ok) return r;
    RelayError e = san_.error(r.value().get("error"), d_.retryAfterMs);
    if (e.isPlugin("unsupported")) unsupported_.insert(op);
    return e;
  }

  /// `busy` is waited out, up to the hello budget; `rate_limited` a few times, then it stops (HOSTING.md section 3).
  Result<Value> waiting(const std::string& op, const Value& args) {
    const std::int64_t busyTries = rounds(d_.helloRetryBudgetMs, d_.helloRetryIntervalMs);
    std::int64_t busy = 0;
    int limited = 0;
    for (;;) {
      if (pastDeadline()) return RelayError::timeout("deadline passed");
      auto r = call(op, args);
      if (r) return r;
      const RelayError& e = r.error();
      if (e.isPlugin("busy") && busy < busyTries) { ++busy; sleepMs(d_.helloRetryIntervalMs); continue; }
      if (e.isPlugin("rate_limited") && e.retryAfterMs > 0 && limited < d_.listingRateLimits &&
          e.retryAfterMs <= d_.maxRetryWaitMs) {
        ++limited;
        sleepMs(e.retryAfterMs);
        continue;
      }
      return r;
    }
  }

  /// Pages through `list`, `collections` or `collection`. `handle` says how to go on. A repeated cursor fails.
  PageOutcome paged(const std::string& op, const Value& args, bool restartOnBadCursor,
                    const std::function<PageStep(const Value&, RelayError&)>& handle) {
    PageOutcome out;
    std::string cursor;
    bool haveCursor = false;
    std::set<std::string> seen;
    std::size_t pages = 0;
    Deadline limit(*this, d_.listingDeadlineMs);
    for (;;) {
      if (pages >= caps().pages) { out.kind = PageOutcome::Kind::Capped; return out; }
      Value request = args;
      if (haveCursor) request.set("cursor", cursor);
      Result<Value> r = waiting(op, request);
      if (!r) {
        if (r.error().isPlugin("bad_request") && haveCursor && restartOnBadCursor) {
          out.kind = PageOutcome::Kind::Restart;
          out.error = RelayError::protocol("cursor refused");
        } else {
          out.kind = PageOutcome::Kind::Fail;
          out.error = r.error();
        }
        return out;
      }
      ++pages;
      RelayError err;
      switch (handle(r.value(), err)) {
        case PageStep::Stop: return out;
        case PageStep::Restart: out.kind = PageOutcome::Kind::Restart; out.error = err; return out;
        case PageStep::Fail: out.kind = PageOutcome::Kind::Fail; out.error = err; return out;
        case PageStep::Continue: break;
      }
      const Value* next = r.value().get("next");
      if (!next) return out;
      const std::string* s = next->asString();
      if (!s || s->empty()) {
        out.kind = PageOutcome::Kind::Fail;
        out.error = RelayError::protocol("invalid next cursor");
        return out;
      }
      if (!seen.insert(*s).second || (haveCursor && *s == cursor)) {
        out.kind = PageOutcome::Kind::Fail;
        out.error = RelayError::protocol("repeated cursor");
        return out;
      }
      cursor = *s;
      haveCursor = true;
    }
  }

  /// One pass over the catalog. `restartWhy` is set when the pass must start again.
  Result<Listing> listOnce(const Hello& h, std::size_t maxPresets, int restarts, std::string& restartWhy) {
    Listing out;
    std::set<std::string> ids;
    std::optional<std::string> revision;
    bool truncated = false;
    int pages = 0;
    std::size_t bytes = 0;
    const std::int64_t limit =
        (std::max<std::int64_t>)(1, (std::min)(d_.pageLimit, h.limits.pageMax.value_or(d_.pageLimit)));
    auto step = [&](const Value& r, RelayError& err) {
      ++pages;
      bytes += lastReplyBytes_;
      if (bytes > caps().listingBytes) { truncated = true; return PageStep::Stop; }   // this page is not kept
      const std::string* rev = detail::str(r.get("revision"));
      if (!rev || rev->empty()) { err = RelayError::protocol("list reply without revision"); return PageStep::Fail; }
      if (revision && *revision != *rev) { err = RelayError::protocol("revision changed"); return PageStep::Restart; }
      revision = *rev;
      const Value::Array* items = detail::arr(r.get("presets"));
      if (!items) { err = RelayError::protocol("list reply without presets"); return PageStep::Fail; }
      for (const Value& item : *items) {
        if (out.presets.size() >= caps().presets) { ++out.drops.overLimit; truncated = true; continue; }
        if (detail::approxBytes(item) > caps().recordBytes) { ++out.drops.malformed; continue; }
        Sanitizer::RecordResult rec = san_.record(item);
        if (!rec.ok) {
          switch (rec.drop) {
            case Sanitizer::Drop::InvalidId: ++out.drops.invalidId; break;
            case Sanitizer::Drop::MissingName: ++out.drops.missingName; break;
            case Sanitizer::Drop::Malformed: ++out.drops.malformed; break;
          }
          continue;
        }
        if (ids.insert(rec.preset.id).second) out.presets.push_back(std::move(rec.preset));
        else ++out.drops.duplicate;
      }
      if (maxPresets > 0 && out.presets.size() >= maxPresets) {
        truncated = truncated || out.presets.size() > maxPresets || r.has("next");
        out.presets.resize(maxPresets);
        return PageStep::Stop;
      }
      return truncated ? PageStep::Stop : PageStep::Continue;
    };
    PageOutcome end = paged("list", Value::object().set("limit", limit), true, step);
    if (end.kind == PageOutcome::Kind::Restart) { restartWhy = end.error.message; return end.error; }
    if (end.kind == PageOutcome::Kind::Fail) return end.error;
    if (!revision) return RelayError::protocol("empty listing");
    out.revision = *revision;
    out.truncated = truncated || end.kind == PageOutcome::Kind::Capped;
    out.pages = pages;
    out.restarts = restarts;
    return out;
  }

  void throttle(std::int64_t perMinute) {
    auto prune = [&] {
      const auto now = clock_.now();
      auto old = [&](auto t) {
        return std::chrono::duration_cast<std::chrono::milliseconds>(now - t).count() >= d_.loadWindowMs;
      };
      loadTimes_.erase(std::remove_if(loadTimes_.begin(), loadTimes_.end(), old), loadTimes_.end());
    };
    prune();
    if (static_cast<std::int64_t>(loadTimes_.size()) >= perMinute) {
      const auto oldest = loadTimes_[loadTimes_.size() - static_cast<std::size_t>(perMinute)];
      sleepMs(d_.loadWindowMs - std::chrono::duration_cast<std::chrono::milliseconds>(clock_.now() - oldest).count());
      prune();
    }
    loadTimes_.push_back(clock_.now());
  }

  LoadResult verify(const std::string& id, const Hello& h) {
    LoadResult out;
    if (!h.has("current") || unsupported_.count("current")) return out;
    const std::int64_t polls = rounds(d_.loadPollBudgetMs, d_.loadPollIntervalMs);
    std::optional<Current> last;
    for (std::int64_t n = 0; n <= polls; ++n) {
      auto r = call("current", Value::object());
      if (!r) { out.current = last; return out; }
      Current cur = san_.current(r.value());
      if (cur.id && *cur.id == id) {
        out.verification = Verification::Verified;
        out.current = std::move(cur);
        return out;
      }
      last = std::move(cur);
      if (n < polls) sleepMs(d_.loadPollIntervalMs);
    }
    out.verification = (last && last->id) ? Verification::Mismatch : Verification::Unverified;
    out.current = last;
    return out;
  }

  Result<LoadResult> awaitLoaded(const std::string& id, const std::string& since, const Hello& h) {
    const std::int64_t polls = rounds(h.limits.timeoutMs, d_.loadPollIntervalMs);
    std::string cursor = since;
    for (std::int64_t n = 0; n <= polls; ++n) {
      if (pastDeadline()) return RelayError::timeout("deadline passed");
      auto b = events(cursor);
      if (!b) return b.error();
      cursor = b.value().next;
      for (const Event& e : b.value().events) {
        if (e.type == Event::Type::Loaded && e.id == id) return verify(id, h);
        if (e.type == Event::Type::LoadFailed && e.id == id) return e.error;
      }
      sleepMs(d_.loadPollIntervalMs);
    }
    LoadResult pending;
    pending.verification = Verification::Pending;
    return pending;
  }

  Result<StateBlob> stateBlob(const Value& r, std::size_t maxChars) const {
    auto data = san_.base64(r.get("state"), maxChars);
    const std::string* kind = detail::str(r.get("stateKind"));
    if (!data || !kind || kind->empty()) return RelayError::protocol("state reply without valid state and stateKind");
    StateBlob b;
    b.state = std::move(*data);
    b.stateKind = san_.text(*kind, 128);
    if (const Value::Array* parts = detail::arr(r.get("parts")))
      for (std::size_t i = 0; i < parts->size() && i < caps().listItems; ++i) {
        const Value& item = (*parts)[i];
        const std::string* pid = detail::str(item.get("id"));
        const std::string* pk = detail::str(item.get("stateKind"));
        auto bytes = san_.base64(item.get("state"), maxChars);
        if (!detail::dict(&item) || !pid || !san_.isValidID(*pid) || !bytes || !pk) continue;
        b.parts.push_back({*pid, std::move(*bytes), san_.text(*pk, 128)});
      }
    san_.stateInfo(r, b.portability, b.requires_);
    return b;
  }
};

// ---------------------------------------------------------------------------------------------------------------
// Discovery and manifests (spec 3.3, 4.1). Text in, data out: the host reads the files itself.

/// What a plugin advertises without being loaded.
struct DiscoveryInfo {
  enum class Source { DiscoveryFile, InfoPlist, ClapFeature };
  std::int64_t relay = 1;
  Access access = Access::Catalog;
  PluginKind kind = PluginKind::Unspecified;
  std::optional<std::string> manifest;  // relative path, as given; safe to join under the bundle's resources
  std::optional<std::int64_t> startupMs;  // typical time to instantiate, in milliseconds; absent when invalid
  Source source = Source::DiscoveryFile;

  /// Only major version 1 takes part (spec 10).
  bool takesPart() const { return relay == 1; }
};

/// A relative path inside a bundle: no scheme, no leading slash, no `..`, no backslash, no NUL.
inline bool safeRelativePath(std::string_view p) {
  if (p.empty() || p[0] == '/' || p.find('\\') != std::string_view::npos || p.find(':') != std::string_view::npos ||
      p.find('\0') != std::string_view::npos)
    return false;
  std::size_t start = 0;
  while (start <= p.size()) {
    std::size_t end = p.find('/', start);
    if (end == std::string_view::npos) end = p.size();
    if (p.substr(start, end - start) == "..") return false;
    start = end + 1;
  }
  return true;
}

/// The object of `discovery.json` or of the `PresetRelay` key of `Info.plist` (the host converts a plist
/// dictionary to a `Value`); nullopt when it is not an object with an integer `relay`.
inline std::optional<DiscoveryInfo> parseDiscovery(
    const Value& v, DiscoveryInfo::Source source = DiscoveryInfo::Source::DiscoveryFile) {
  if (!v.isObject()) return std::nullopt;
  auto r = detail::integer(v.get("relay"));
  if (!r) return std::nullopt;
  DiscoveryInfo d;
  d.relay = *r;
  d.access = detail::parseWord(detail::str(v.get("access")), Access::Catalog);
  d.kind = detail::parseWord(detail::str(v.get("kind")), PluginKind::Unspecified);
  if (const std::string* m = detail::str(v.get("manifest")); m && safeRelativePath(*m)) d.manifest = *m;
  d.startupMs = detail::startupMs(v.get("startupMs"));
  d.source = source;
  return d;
}

/// `discovery.json` as text; nullopt when it is not JSON or not a discovery object.
inline std::optional<DiscoveryInfo> parseDiscoveryText(std::string_view json) {
  ParseLimits pl;
  pl.maxBytes = 1024 * 1024;
  auto v = parse(json, pl);
  if (!v) return std::nullopt;
  return parseDiscovery(v.value());
}

/// CLAP: a plain scan of the plugin binary's bytes for the feature string `presetrelay`. A hint only; `hello` decides.
inline bool clapAdvertises(std::string_view binary) { return binary.find("presetrelay") != std::string_view::npos; }

/// Manifest candidates in the spec's order (strings only, nothing is read): the bundle's own, then the system and
/// user folders named by the bundle identifier. `discovery.manifest` replaces the bundle's default file name.
inline std::vector<std::string> manifestPaths(const std::string& bundleResourcesDir, const std::string& bundleId,
                                              const std::optional<DiscoveryInfo>& discovery,
                                              const std::string& systemRoot, const std::string& userRoot) {
  std::vector<std::string> out;
  const std::string file = (discovery && discovery->manifest) ? *discovery->manifest : "manifest.json";
  out.push_back(bundleResourcesDir + "/" + file);
  if (safeRelativePath(bundleId)) {
    out.push_back(systemRoot + "/" + bundleId + "/manifest.json");
    out.push_back(userRoot + "/" + bundleId + "/manifest.json");
  }
  return out;
}

/// A level-1 manifest (spec 4.1), validated and cleaned.
struct Manifest {
  PluginInfo plugin;
  std::string revision;
  std::vector<Preset> presets;
  std::vector<PresetCollection> collections;
  std::vector<Pack> packs;
  std::optional<Policy> policy;
  std::vector<FieldDef> fieldDefs;
  DropCounts drops;
  std::size_t danglingMembers = 0;  // member ids that name no preset, removed from their collection
};

struct ManifestError {
  enum class Kind { TooLarge, NotJSON, NotParticipating, Invalid };
  Kind kind = Kind::Invalid;
  std::string message;
  bool operator==(const ManifestError& o) const { return kind == o.kind && message == o.message; }
};

/// Spec 4.1 and tools/manifest.py `check`: `relay` is 1; `plugin` has a name and an id; `presets` is a non-empty
/// list. Records that break the rules are dropped and counted; collection members that name no preset are removed.
inline Result<Manifest, ManifestError> parseManifest(const Value& doc, const HostCaps& caps = {}) {
  using Kind = ManifestError::Kind;
  Sanitizer s(caps);
  if (!doc.isObject()) return ManifestError{Kind::NotJSON, "manifest is not an object"};
  auto relay = detail::integer(doc.get("relay"));
  if (!relay || *relay != 1) return ManifestError{Kind::NotParticipating, "relay is not 1"};
  const Value* plugin = detail::dict(doc.get("plugin"));
  const std::string* pname = detail::str(detail::member(plugin, "name"));
  const std::string* pid = detail::str(detail::member(plugin, "id"));
  if (!pname || !pid || s.text(*pname, caps.nameChars).empty() || pid->empty())
    return ManifestError{Kind::Invalid, "plugin needs a name and an id"};
  const Value::Array* items = detail::arr(doc.get("presets"));
  if (!items || items->empty()) return ManifestError{Kind::Invalid, "presets must be a non-empty list"};

  // Why: reuse the hello cleaner for the plugin, packs, policy and fieldDefs without copying the preset list.
  Value shell = Value::object();
  shell.set("relay", 1).set("plugin", *plugin);
  shell.set("revision", detail::str(doc.get("revision")) ? *detail::str(doc.get("revision")) : std::string("manifest"));
  for (const char* k : {"packs", "policy", "fieldDefs"})
    if (const Value* v = doc.get(k)) shell.set(k, *v);
  auto hello = s.hello(shell);
  if (!hello) return ManifestError{Kind::Invalid, "plugin description"};

  Manifest m;
  std::set<std::string> ids;
  for (const Value& item : *items) {
    if (m.presets.size() >= caps.presets) { ++m.drops.overLimit; continue; }
    Sanitizer::RecordResult rec = s.record(item);
    if (!rec.ok) {
      switch (rec.drop) {
        case Sanitizer::Drop::InvalidId: ++m.drops.invalidId; break;
        case Sanitizer::Drop::MissingName: ++m.drops.missingName; break;
        case Sanitizer::Drop::Malformed: ++m.drops.malformed; break;
      }
      continue;
    }
    if (ids.insert(rec.preset.id).second) m.presets.push_back(std::move(rec.preset));
    else ++m.drops.duplicate;
  }
  if (const Value::Array* cols = detail::arr(doc.get("collections")))
    for (std::size_t i = 0; i < cols->size() && m.collections.size() < caps.collections; ++i) {
      auto c = s.collection(&(*cols)[i]);
      if (!c) continue;
      if (const Value::Array* members = detail::arr((*cols)[i].get("presetIds")))
        for (const Value& mem : *members)
          if (const std::string* id = mem.asString()) {
            if (ids.count(*id)) c->presetIds.push_back(*id);
            else ++m.danglingMembers;
          }
      m.collections.push_back(std::move(*c));
    }
  m.plugin = hello->plugin;
  m.revision = hello->revision;
  m.packs = hello->packs;
  m.policy = hello->policy;
  m.fieldDefs = hello->fieldDefs;
  return m;
}

/// `manifest.json` as text (at most 16 MiB).
inline Result<Manifest, ManifestError> parseManifestText(std::string_view json, const HostCaps& caps = {}) {
  if (json.size() > 16 * 1024 * 1024) return ManifestError{ManifestError::Kind::TooLarge, "manifest over 16 MiB"};
  auto v = parse(json);
  if (!v || !v.value().isObject()) return ManifestError{ManifestError::Kind::NotJSON, "manifest is not a JSON object"};
  return parseManifest(v.value(), caps);
}

/// Decides whether a plugin is loaded to be asked (spec 3.3, HOSTING.md step 1).
struct ScanPolicy {
  enum class Decision {
    Ask,               // load it and ask `hello`
    SkipListed,        // never loaded without the user; discovery files and manifests still work
    NotParticipating,  // its discovery information names a major version this host does not implement
    NotDiscovered      // no discovery information, and the user has not turned scanning on
  };
  bool askUndiscovered = false;  // true when the user enabled scanning or asked for this plugin
  std::set<std::string> skip;    // bundle identifiers, bundle names or plugin names that must not be loaded unattended

  Decision decision(const std::vector<std::string>& identifiers, const std::optional<DiscoveryInfo>& discovery) const {
    for (const std::string& i : identifiers)
      if (skip.count(i)) return Decision::SkipListed;
    if (discovery) return discovery->takesPart() ? Decision::Ask : Decision::NotParticipating;
    return askUndiscovered ? Decision::Ask : Decision::NotDiscovered;
  }

  /// One identifier per line; blank lines and lines starting with `#` are ignored.
  static std::set<std::string> parseSkipList(std::string_view text) {
    std::set<std::string> out;
    std::size_t pos = 0;
    while (pos <= text.size()) {
      std::size_t end = text.find_first_of("\r\n", pos);
      if (end == std::string_view::npos) end = text.size();
      std::string_view line = text.substr(pos, end - pos);
      while (!line.empty() && (line.front() == ' ' || line.front() == '\t')) line.remove_prefix(1);
      while (!line.empty() && (line.back() == ' ' || line.back() == '\t')) line.remove_suffix(1);
      if (!line.empty() && line.front() != '#') out.insert(std::string(line));
      pos = end + 1;
    }
    return out;
  }
};

}  // namespace presetrelay::host

#endif
