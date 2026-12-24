#!/usr/bin/env zsh
# SPDX-License-Identifier: Apache-2.0
# Plants one bad call at a time in a temporary file and checks that tools/check-helpers.sh fails on it, and that a clean file passes.
# It tests the lint's patterns only. It does not show that the lint finds every possible call.
set -uo pipefail
here=${0:A:h}
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
bad=0

expect() {  # expect <exit code> <label> <file>
  "$here/check-helpers.sh" "$3" >/dev/null 2>&1
  local rc=$?
  if (( rc != $1 )); then print -u2 "FAIL: $2 (exit $rc, wanted $1)"; bad=1; else print "  ok  $2"; fi
}

print -l '// sendto and write( in a comment line are ignored' 'int add(int a, int b) { return a + b; }' > "$tmp/clean.cpp"
expect 0 "clean file passes" "$tmp/clean.cpp"

planted=(
  'void f(){ [NSData dataWithContentsOfURL:u]; }|dataWithContentsOfURL'
  'void f(){ [NSString stringWithContentsOfFile:p encoding:4 error:0]; }|stringWithContentsOfFile'
  'void f(){ write(3, buf, 1); }|raw write'
  'void f(){ sendto(s, b, 1, 0, 0, 0); }|sendto'
  'void f(){ long r = syscall(4, 1); }|syscall'
  'void f(){ NSString* h = NSHomeDirectory(); }|NSHomeDirectory'
  'void f(){ [[NSWorkspace sharedWorkspace] openURL:u]; }|NSWorkspace openURL'
  'void f(){ std::ofstream o("x"); }|ofstream'
  'void f(){ FILE* p = popen("ls", "r"); }|popen'
  'void f(){ auto s = ::socket(2, 1, 0); }|socket'
  'void f(){ auto v = getenv("HOME"); }|getenv'
  'void f(){ void* h = dlopen("x", 0); }|dlopen'
  'let d = try Data(contentsOf: url)|Swift Data(contentsOf:)'
)
i=0
for entry in "${planted[@]}"; do
  i=$((i + 1))
  src=${entry%%|*}; label=${entry##*|}
  ext=cpp; [[ $src == let* ]] && ext=swift
  print -r -- "$src" > "$tmp/bad$i.$ext"
  expect 1 "planted: $label" "$tmp/bad$i.$ext"
done
print 'void f(){ reply->write(p, n, &w); }' > "$tmp/method.cpp"
expect 0 "a method named write is not a raw write" "$tmp/method.cpp"
exit $bad
