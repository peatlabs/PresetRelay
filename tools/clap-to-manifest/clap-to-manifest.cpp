// SPDX-License-Identifier: Apache-2.0
// Turns a CLAP plugin's preset-discovery output into a PresetRelay manifest.json (spec 4.1), so a plugin that already
// implements preset-discovery can offer its preset list to Audio Unit and VST3 hosts as a plain file.
//
//   clap-to-manifest <plugin.clap> --id <plugin id> [--name <name>] [--provider <id>] [--out manifest.json] [--max <n>]
//                    [--allow-root <folder>]...
//
// WARNING: this tool LOADS the plugin binary and runs plugin code (static initialisers, the CLAP entry point and the plugin's own
// preset-discovery provider) with your user's rights. Run it only on a plugin you would install and run anyway.
// macOS. It calls only the entry point and the discovery factory (no plugin instance is made).
// The plugin does not choose which folders are read: a file location is walked only when it lies under a folder you gave with
// --allow-root (symbolic links are resolved first). Other locations are listed on stderr and skipped.
// A plugin bundle can hold several providers (one per plugin inside it); name one with --provider when there are
// several. Ids are "<location name>/<path relative to the location>[#<load key>]"; no absolute path is written.
#include <clap/clap.h>
#include <clap/factory/preset-discovery.h>

#include <dlfcn.h>
#include <limits.h>
#include <stdlib.h>
#include <unistd.h>
#include <dirent.h>
#include <sys/stat.h>

#include <algorithm>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <ctime>
#include <fstream>
#include <map>
#include <set>
#include <string>
#include <vector>

namespace {

constexpr size_t kNameMax = 200, kDescMax = 2000, kIdMax = 512, kTagMax = 64, kTagsMax = 32;

// Length of the well-formed UTF-8 sequence at s, or 0 when it is not (overlong forms, surrogates and values above U+10FFFF
// are not well formed).
size_t utf8Length(const unsigned char* s) {
  if (s[0] < 0x80) return 1;
  if (s[0] >= 0xC2 && s[0] <= 0xDF) return (s[1] & 0xC0) == 0x80 ? 2 : 0;
  if (s[0] >= 0xE0 && s[0] <= 0xEF) {
    if ((s[1] & 0xC0) != 0x80 || (s[2] & 0xC0) != 0x80) return 0;
    if (s[0] == 0xE0 && s[1] < 0xA0) return 0;
    if (s[0] == 0xED && s[1] > 0x9F) return 0;
    return 3;
  }
  if (s[0] >= 0xF0 && s[0] <= 0xF4) {
    if ((s[1] & 0xC0) != 0x80 || (s[2] & 0xC0) != 0x80 || (s[3] & 0xC0) != 0x80) return 0;
    if (s[0] == 0xF0 && s[1] < 0x90) return 0;
    if (s[0] == 0xF4 && s[1] > 0x8F) return 0;
    return 4;
  }
  return 0;
}

// True when every byte of text belongs to a well-formed UTF-8 sequence.
bool validUtf8(const std::string& text) {
  const auto* p = reinterpret_cast<const unsigned char*>(text.c_str());
  const auto* end = p + text.size();
  while (p < end) {
    size_t n = utf8Length(p);
    if (n == 0 || p + n > end) return false;
    p += n;
  }
  return true;
}

// Invalid UTF-8 becomes U+FFFD; C0 and C1 control characters, DEL and NUL become a space; the result is cut at max bytes on a
// boundary.
std::string clean(const char* in, size_t max) {
  std::string out;
  if (!in) return out;
  const auto* s = reinterpret_cast<const unsigned char*>(in);
  while (*s && out.size() < max) {
    size_t n = utf8Length(s);
    if (out.size() + (n ? n : 3) > max) break;
    if (n == 0) { out += "\xEF\xBF\xBD"; ++s; continue; }
    bool control = (n == 1 && (*s < 0x20 || *s == 0x7F)) || (n == 2 && s[0] == 0xC2 && s[1] >= 0x80 && s[1] <= 0x9F);
    if (control) out += ' ';
    else out.append(reinterpret_cast<const char*>(s), n);
    s += n;
  }
  return out;
}

std::string quote(const std::string& s) {
  std::string o = "\"";
  for (unsigned char c : s) {
    if (c == '"' || c == '\\') { o += '\\'; o += static_cast<char>(c); }
    else if (c < 0x20) { char b[8]; std::snprintf(b, sizeof b, "\\u%04x", c); o += b; }
    else o += static_cast<char>(c);
  }
  return o + "\"";
}

std::string iso(clap_timestamp t) {
  if (t == CLAP_TIMESTAMP_UNKNOWN || t == 0) return {};
  std::time_t tt = static_cast<std::time_t>(t);
  std::tm tm{};
  gmtime_r(&tt, &tm);
  char b[32];
  std::strftime(b, sizeof b, "%Y-%m-%dT%H:%M:%SZ", &tm);
  return b;
}

std::string slug(const std::string& s) {
  std::string o;
  for (char c : s) {
    if (std::isalnum(static_cast<unsigned char>(c))) o += static_cast<char>(std::tolower(static_cast<unsigned char>(c)));
    else if (!o.empty() && o.back() != '-') o += '-';
  }
  while (!o.empty() && o.back() == '-') o.pop_back();
  return o.empty() ? "x" : o;
}

struct Record {
  std::string id, name, description, soundpack, created, modified;
  std::vector<std::string> creators, tags;
  uint32_t flags = 0;
  std::string uri;
};

struct Collector {
  std::vector<Record> records;
  std::string idPrefix, uri;
  Record* current = nullptr;
  size_t max = 50000;
  std::set<std::string> seen;

  static Collector* self(const clap_preset_discovery_metadata_receiver* r) {
    return static_cast<Collector*>(r->receiver_data);
  }
};

bool beginPreset(const clap_preset_discovery_metadata_receiver* r, const char* name, const char* loadKey) {
  Collector* c = Collector::self(r);
  if (c->records.size() >= c->max) { c->current = nullptr; return false; }
  Record rec;
  rec.name = clean(name, kNameMax);
  if (rec.name.empty()) rec.name = loadKey ? clean(loadKey, kNameMax) : std::string();
  if (rec.name.empty()) { c->current = nullptr; return false; }
  std::string id = c->idPrefix;
  if (loadKey && *loadKey) id += "#" + clean(loadKey, 128);
  std::string base = id;
  for (int n = 2; c->seen.count(id); ++n) id = base + "-" + std::to_string(n);
  c->seen.insert(id);
  if (id.size() > kIdMax) { c->current = nullptr; return false; }
  rec.id = id;
  rec.uri = c->uri;
  c->records.push_back(std::move(rec));
  c->current = &c->records.back();
  return true;
}

const clap_preset_discovery_metadata_receiver kReceiver = {
    nullptr,
    [](const clap_preset_discovery_metadata_receiver*, int32_t, const char*) {},
    beginPreset,
    [](const clap_preset_discovery_metadata_receiver*, const clap_universal_plugin_id_t*) {},
    [](const clap_preset_discovery_metadata_receiver* r, const char* id) {
      if (auto* p = Collector::self(r)->current) p->soundpack = clean(id, kIdMax);
    },
    [](const clap_preset_discovery_metadata_receiver* r, uint32_t f) {
      if (auto* p = Collector::self(r)->current) p->flags = f;
    },
    [](const clap_preset_discovery_metadata_receiver* r, const char* who) {
      if (auto* p = Collector::self(r)->current) p->creators.push_back(clean(who, kNameMax));
    },
    [](const clap_preset_discovery_metadata_receiver* r, const char* d) {
      if (auto* p = Collector::self(r)->current) p->description = clean(d, kDescMax);
    },
    [](const clap_preset_discovery_metadata_receiver* r, clap_timestamp c, clap_timestamp m) {
      if (auto* p = Collector::self(r)->current) { p->created = iso(c); p->modified = iso(m); }
    },
    [](const clap_preset_discovery_metadata_receiver* r, const char* f) {
      auto* p = Collector::self(r)->current;
      std::string t = clean(f, kTagMax);
      if (p && !t.empty() && p->tags.size() < kTagsMax && std::find(p->tags.begin(), p->tags.end(), t) == p->tags.end())
        p->tags.push_back(t);
    },
    [](const clap_preset_discovery_metadata_receiver*, const char*, const char*) {}};

struct Declared {
  std::vector<std::string> extensions;
  struct Loc { std::string name, path; uint32_t flags, kind; };
  std::vector<Loc> locations;
  std::map<std::string, std::string> packs;
};

Declared* declared(const clap_preset_discovery_indexer* i) { return static_cast<Declared*>(i->indexer_data); }

constexpr int kWalkDepthMax = 16;
constexpr size_t kWalkFilesMax = 200000;

void walk(const std::string& dir, const std::string& rel, const std::set<std::string>& ext, std::vector<std::string>& out,
          int depth = 0) {
  if (depth > kWalkDepthMax || out.size() >= kWalkFilesMax) return;
  DIR* d = opendir(dir.c_str());
  if (!d) return;
  std::vector<std::string> names;
  while (dirent* e = readdir(d))
    if (e->d_name[0] != '.') names.push_back(e->d_name);
  closedir(d);
  std::sort(names.begin(), names.end());
  for (const auto& n : names) {
    std::string full = dir + "/" + n, r = rel.empty() ? n : rel + "/" + n;
    struct stat st{};
    if (lstat(full.c_str(), &st) != 0 || S_ISLNK(st.st_mode)) continue;
    if (S_ISDIR(st.st_mode)) { walk(full, r, ext, out, depth + 1); continue; }
    size_t dot = n.rfind('.');
    if (dot != std::string::npos && ext.count(n.substr(dot + 1)) && out.size() < kWalkFilesMax) out.push_back(r);
  }
}

// True when path (after resolving links and "..") is one of the roots or lies inside one.
bool underRoot(const std::string& path, const std::vector<std::string>& roots) {
  char buf[PATH_MAX];
  if (!realpath(path.c_str(), buf)) return false;
  std::string p = buf;
  for (const auto& r : roots)
    if (p == r || (p.size() > r.size() && p.compare(0, r.size(), r) == 0 && (r.back() == '/' || p[r.size()] == '/'))) return true;
  return false;
}

std::string executable(const std::string& bundle) {
  std::string name = bundle.substr(bundle.rfind('/') + 1);
  name = name.substr(0, name.rfind('.'));
  return bundle + "/Contents/MacOS/" + name;
}

const char* const kUsage =
    "usage: clap-to-manifest <plugin.clap> --id <plugin id> [--name <name>] [--provider <id>] [--out file] [--max n]\n"
    "                        [--allow-root <folder>]...\n"
    "\n"
    "WARNING: this tool LOADS the plugin and runs plugin code with your rights. Run it only on a plugin you would install.\n"
    "The plugin does not choose which folders are read: a file location is walked only when it lies under a folder you pass\n"
    "with --allow-root (repeat the option for several). Other locations are listed on stderr and skipped.\n";

}  // namespace

int main(int argc, char** argv) {
  std::string plugin, id, name, provider, out = "manifest.json";
  size_t max = 50000;
  std::vector<std::string> roots;
  for (int i = 1; i < argc; ++i) {
    std::string a = argv[i];
    auto next = [&]() -> std::string { return i + 1 < argc ? argv[++i] : std::string(); };
    if (a == "--id") id = next();
    else if (a == "--name") name = next();
    else if (a == "--provider") provider = next();
    else if (a == "--out") out = next();
    else if (a == "--max") max = std::strtoull(next().c_str(), nullptr, 10);
    else if (a == "--allow-root") {
      char buf[PATH_MAX];
      std::string r = next();
      if (!realpath(r.c_str(), buf)) { std::fprintf(stderr, "--allow-root: no such folder: %s\n", r.c_str()); return 2; }
      roots.push_back(buf);
    }
    else if (a == "--help" || a == "-h") { std::printf("%s", kUsage); return 0; }
    else if (plugin.empty() && a[0] != '-') plugin = a;
    else { plugin.clear(); break; }
  }
  if (plugin.empty() || id.empty()) {
    std::fprintf(stderr, "%s", kUsage);
    return 2;
  }
  if (name.empty()) { name = plugin.substr(plugin.rfind('/') + 1); name = name.substr(0, name.rfind('.')); }

  struct stat st{};
  std::string bin = stat(plugin.c_str(), &st) == 0 && S_ISDIR(st.st_mode) ? executable(plugin) : plugin;
  // Plugins print to stdout; keep the real one for the final line.
  int realOut = dup(1);
  dup2(2, 1);
  void* lib = dlopen(bin.c_str(), RTLD_NOW | RTLD_LOCAL);
  if (!lib) { std::fprintf(stderr, "cannot load %s: %s\n", plugin.c_str(), dlerror()); return 1; }
  auto* entry = static_cast<const clap_plugin_entry*>(dlsym(lib, "clap_entry"));
  if (!entry || !entry->init(plugin.c_str())) { std::fprintf(stderr, "not a CLAP plugin: %s\n", plugin.c_str()); return 1; }
  auto* factory = static_cast<const clap_preset_discovery_factory*>(entry->get_factory(CLAP_PRESET_DISCOVERY_FACTORY_ID));
  if (!factory) factory = static_cast<const clap_preset_discovery_factory*>(entry->get_factory(CLAP_PRESET_DISCOVERY_FACTORY_ID_COMPAT));
  if (!factory) {
    std::fprintf(stderr, "%s does not implement preset-discovery, so there is nothing to convert\n", plugin.c_str());
    entry->deinit();
    return 1;
  }

  Declared decl;
  clap_preset_discovery_indexer indexer{};
  indexer.clap_version = CLAP_VERSION;
  indexer.name = "clap-to-manifest";
  indexer.version = "1";
  indexer.indexer_data = &decl;
  indexer.declare_filetype = [](const clap_preset_discovery_indexer* i, const clap_preset_discovery_filetype* f) {
    if (f && f->file_extension) {
      std::string e = f->file_extension;
      if (!e.empty() && e[0] == '.') e.erase(0, 1);
      declared(i)->extensions.push_back(e);
    }
    return true;
  };
  indexer.declare_location = [](const clap_preset_discovery_indexer* i, const clap_preset_discovery_location* l) {
    if (l) declared(i)->locations.push_back({clean(l->name, kNameMax), l->location ? l->location : "", l->flags, l->kind});
    return true;
  };
  indexer.declare_soundpack = [](const clap_preset_discovery_indexer* i, const clap_preset_discovery_soundpack* s) {
    if (s && s->id) declared(i)->packs[clean(s->id, kIdMax)] = clean(s->name ? s->name : s->id, kNameMax);
    return true;
  };
  indexer.get_extension = [](const clap_preset_discovery_indexer*, const char*) -> const void* { return nullptr; };

  if (provider.empty() && factory->count(factory) > 1) {
    std::fprintf(stderr, "%s holds several providers; pick one with --provider:\n", plugin.c_str());
    for (uint32_t p = 0; p < factory->count(factory); ++p) {
      const auto* d = factory->get_descriptor(factory, p);
      if (d && d->id) std::fprintf(stderr, "  %s  (%s)\n", d->id, d->name ? d->name : "");
    }
    entry->deinit();
    return 2;
  }
  Collector col;
  col.max = max;
  for (uint32_t p = 0; p < factory->count(factory); ++p) {
    const auto* desc = factory->get_descriptor(factory, p);
    if (!desc || !desc->id || (!provider.empty() && provider != desc->id)) continue;
    decl = Declared();
    const auto* prov = factory->create(factory, &indexer, desc->id);
    if (!prov) continue;
    if (prov->init(prov)) {
      for (const auto& loc : decl.locations) {
        clap_preset_discovery_metadata_receiver rx = kReceiver;
        rx.receiver_data = &col;
        std::string prefix = slug(loc.name);
        size_t before = col.records.size();
        if (loc.kind == CLAP_PRESET_DISCOVERY_LOCATION_PLUGIN) {
          col.idPrefix = prefix;
          col.uri.clear();
          prov->get_metadata(prov, loc.kind, nullptr, &rx);
        } else {
          std::vector<std::string> files;
          struct stat ls{};
          if (stat(loc.path.c_str(), &ls) != 0) continue;
          if (!underRoot(loc.path, roots)) {
            std::fprintf(stderr, "skipped location \"%s\" (%s): not under an --allow-root folder\n", loc.name.c_str(),
                         clean(loc.path.c_str(), 200).c_str());
            continue;
          }
          if (S_ISDIR(ls.st_mode)) walk(loc.path, "", {decl.extensions.begin(), decl.extensions.end()}, files);
          else files.push_back("");
          for (const auto& f : files) {
            col.idPrefix = prefix + (f.empty() ? "" : "/" + clean(f.c_str(), 400));
            col.uri = clean((f.empty() ? loc.path.substr(loc.path.rfind('/') + 1) : f).c_str(), 400);
            std::string full = f.empty() ? loc.path : loc.path + "/" + f;
            prov->get_metadata(prov, loc.kind, full.c_str(), &rx);
            col.current = nullptr;
          }
        }
        for (size_t k = before; k < col.records.size(); ++k) col.records[k].flags |= loc.flags;
      }
    }
    prov->destroy(prov);
  }

  std::string body;
  uint64_t h = 1469598103934665603ULL;
  for (size_t i = 0; i < col.records.size(); ++i) {
    const Record& r = col.records[i];
    std::string o = "    {\"id\": " + quote(r.id) + ", \"name\": " + quote(r.name);
    const char* origin = (r.flags & CLAP_PRESET_DISCOVERY_IS_USER_CONTENT) ? "user"
                         : !r.soundpack.empty() ? "pack" : "factory";
    o += std::string(", \"origin\": \"") + origin + "\"";
    if (!r.creators.empty()) {
      std::string c;
      for (size_t k = 0; k < r.creators.size(); ++k) c += (k ? ", " : "") + r.creators[k];
      o += ", \"creator\": " + quote(c);
    }
    if (!r.description.empty()) o += ", \"description\": " + quote(r.description);
    if (!r.soundpack.empty()) {
      auto it = decl.packs.find(r.soundpack);
      o += ", \"pack\": {\"id\": " + quote(r.soundpack) + ", \"name\": " + quote(it != decl.packs.end() ? it->second : r.soundpack) + "}";
    }
    if (!r.tags.empty()) {
      o += ", \"tags\": [";
      for (size_t k = 0; k < r.tags.size(); ++k) o += (k ? ", " : "") + quote(r.tags[k]);
      o += "]";
    }
    if (!r.created.empty()) o += ", \"created\": " + quote(r.created);
    if (!r.modified.empty()) o += ", \"modified\": " + quote(r.modified);
    if (r.flags & CLAP_PRESET_DISCOVERY_IS_FAVORITE) o += ", \"favorite\": true";
    if (!r.uri.empty()) o += ", \"location\": {\"kind\": \"file\", \"uri\": " + quote(r.uri) + "}";
    o += "}";
    for (unsigned char ch : o) { h ^= ch; h *= 1099511628211ULL; }
    body += (i ? ",\n" : "") + o;
  }
  entry->deinit();
  if (col.records.empty()) { std::fprintf(stderr, "preset-discovery listed no presets\n"); return 1; }

  char rev[20];
  std::snprintf(rev, sizeof rev, "%016llx", static_cast<unsigned long long>(h));
  std::string doc = std::string("{\n  \"relay\": 1,\n  \"plugin\": {\"name\": ") + quote(clean(name.c_str(), kNameMax)) + ", \"id\": " +
                    quote(clean(id.c_str(), kIdMax)) + "},\n  \"revision\": \"" + rev + "\",\n  \"presets\": [\n" + body + "\n  ]\n}\n";
  if (!validUtf8(doc)) { std::fprintf(stderr, "internal error: the manifest is not valid UTF-8, nothing written\n"); return 1; }
  std::ofstream f(out, std::ios::binary);
  f << doc;
  f.close();
  if (!f) { std::fprintf(stderr, "cannot write %s\n", out.c_str()); return 1; }
  dprintf(realOut, "wrote %s: %zu presets\n", out.c_str(), col.records.size());
  return 0;
}
