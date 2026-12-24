// SPDX-License-Identifier: Apache-2.0
// Lists the presets of one plugin with presetrelay_host.hpp.
//   scan_json_stdin           asks a small in-process mock plugin
//   scan_json_stdin --pipe    speaks the worker line format of HOSTING.md section 1 on stdout and stdin, so a
//                             helper process can sit on the other end; results go to stderr
#include "../presetrelay_host.hpp"

#include <iostream>

using namespace presetrelay::host;

/// A plugin with three presets and a text of its own; replies are JSON text like any plugin's.
static std::string mockPlugin(const std::string& requestJson) {
  const Value req = parse(requestJson).value();
  const std::string op = *req.get("op")->asString();
  if (op == "hello")
    return R"({"ok":true,"relay":1,"plugin":{"name":"Mock","id":"com.example.mock"},"access":"catalog",
               "ops":["hello","list","get"],"revision":"1","counts":{"presets":3}})";
  if (op == "list")
    return R"({"ok":true,"revision":"1","presets":[{"id":"a","name":"Warm Pad","tags":["pad"]},
               {"id":"b","name":"Sub‮ Bass"},{"id":"c","name":"Glass Bell","rights":{"acquire":"http://x"}}]})";
  return R"({"ok":false,"error":{"code":"unsupported"}})";
}

/// One request per line out, one reply per line in: {"id":n,"request":{...}} then {"id":n,"reply":{...}}.
static std::string pipeTransport(const std::string& requestJson, std::chrono::milliseconds) {
  static int id = 0;
  std::cout << "{\"id\":" << ++id << ",\"request\":" << requestJson << "}" << std::endl;
  std::string line;
  while (std::getline(std::cin, line)) {
    auto v = parse(line);
    if (!v || !v.value().isObject()) continue;
    if (const Value* reply = v.value().get("reply")) return reply->dump();
    if (const Value* err = v.value().get("error")) throw TransportError(err->asString() ? *err->asString() : "error");
  }
  throw TransportError("helper closed the pipe");
}

int main(int argc, char** argv) {
  const bool pipe = argc > 1 && std::string(argv[1]) == "--pipe";
  Client client(pipe ? Transport(pipeTransport) : Transport([](const std::string& r, std::chrono::milliseconds) {
                  return mockPlugin(r);
                }));
  std::ostream& out = pipe ? std::cerr : std::cout;
  auto hello = client.hello();
  if (!hello) {
    out << "not asked: " << hello.error().code << " " << hello.error().message << "\n";
    return 1;
  }
  auto listing = client.listAll();
  if (!listing) {
    out << "listing failed: " << listing.error().code << " " << listing.error().message << "\n";
    return 1;
  }
  out << hello.value().plugin.name << ": " << listing.value().presets.size() << " presets, "
      << listing.value().drops.total() << " dropped\n";
  for (const Preset& p : listing.value().presets)
    out << "  " << p.id << "  " << p.name << (p.rights && p.rights->acquire ? "  (acquire link)" : "") << "\n";
  return 0;
}
