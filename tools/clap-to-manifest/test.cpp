// SPDX-License-Identifier: Apache-2.0
// Unit tests for the text cleaning and the folder check in clap-to-manifest.cpp. Build and run with: make clap-to-manifest-test
// (needs CLAP_INCLUDE because the tool includes the CLAP headers).
#define main tool_main
#include "clap-to-manifest.cpp"
#undef main

static int failed = 0;
static void expect(bool ok, const char* what) {
  std::printf("  %s %s\n", ok ? "PASS" : "FAIL", what);
  if (!ok) ++failed;
}

int main() {
  // Byte sequences that are not well formed UTF-8 must not reach the manifest.
  const char* bad[] = {"a\xC0\x80z", "a\xED\xA0\x80z", "a\xF5\x80\x80\x80z", "a\xF7\xBF\xBF\xBFz", "a\xE0\x80\x80z",
                       "a\xF4\x90\x80\x80z", "a\xC3z", "a\x80z", "a\xFFz"};
  bool allClean = true;
  for (const char* b : bad) allClean = allClean && validUtf8(clean(b, 200)) && !validUtf8(b);
  expect(allClean, "ill-formed UTF-8 is replaced and the result is valid");
  expect(clean("a\xC0\x80z", 200) == "a\xEF\xBF\xBD\xEF\xBF\xBDz", "an overlong form becomes two U+FFFD");
  expect(clean("caf\xC3\xA9 \xE3\x82\xB7\xF0\x9F\x8E\xB9", 200) == "caf\xC3\xA9 \xE3\x82\xB7\xF0\x9F\x8E\xB9",
         "well-formed text passes through");
  expect(clean("a\x7F" "b\xC2\x85" "c\x01" "d", 200) == "a b c d", "DEL, C1 and C0 controls become spaces");
  expect(clean("\xE3\x82\xB7\xE3\x82\xB7", 4) == "\xE3\x82\xB7", "the cut falls on a character boundary");
  expect(validUtf8("") && validUtf8("\xF0\x9F\x8E\xB9") && !validUtf8("\xED\xA0\x80"), "validUtf8 on whole strings");

  char tmpl[] = "/tmp/c2m-test-XXXXXX";
  std::string root = mkdtemp(tmpl);
  std::string inside = root + "/in", outside = root + "/out";
  mkdir(inside.c_str(), 0700); mkdir(outside.c_str(), 0700);
  std::string link = inside + "/escape";
  symlink(outside.c_str(), link.c_str());
  char buf[PATH_MAX];
  std::vector<std::string> roots = {realpath(inside.c_str(), buf) ? std::string(buf) : inside};
  expect(underRoot(inside, roots), "a folder equal to the root is allowed");
  expect(underRoot(inside + "/.", roots), "a path that resolves to the root is allowed");
  expect(!underRoot(outside, roots), "a sibling folder is refused");
  expect(!underRoot(link, roots), "a symbolic link out of the root is refused");
  expect(!underRoot(inside + "/../out", roots), "a path with .. out of the root is refused");
  expect(!underRoot("/", roots), "the file system root is refused");
  unlink(link.c_str()); rmdir(inside.c_str()); rmdir(outside.c_str()); rmdir(root.c_str());

  std::printf(failed ? "%d FAILED\n" : "ALL PASSED\n", failed);
  return failed ? 1 : 0;
}
