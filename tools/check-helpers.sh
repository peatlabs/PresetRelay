#!/usr/bin/env zsh
# SPDX-License-Identifier: Apache-2.0
# Safety gate for the code makers copy into their plugins (plugin/sdk/swift, cpp, c, vst3, clap, plugin/single).
# The helpers must not touch the network, start processes, read or write files, read preferences or the environment, or load code
# at run time. Prints the offending lines and exits 1 if any such call appears in code (comment lines are ignored).
# This is a name lint, not a sandbox: it catches the calls listed below by name, case-insensitively. Code that reaches the
# same effect through a name not listed here, a function pointer, a macro or an alias passes. Review the diff of any copy you take.
#   tools/check-helpers.sh            checks plugin/sdk/
#   tools/check-helpers.sh <path...>  checks other files or directories (for example your vendored copy); relative paths
#                                     resolve against the current directory
# Exit codes: 0 clean, 1 findings, 2 a path does not exist.
set -euo pipefail

root=${0:A:h:h}
case "${1:-}" in
  -h|--help) print -u2 "usage: ${0:t} [path...]"; exit 2 ;;
esac
DIRS=("$@")
label="${DIRS[*]}"
default=0
if (( ${#DIRS[@]} == 0 )); then
  default=1
  label="plugin/sdk/"
  DIRS=("$root/plugin/sdk/swift" "$root/plugin/sdk/cpp" "$root/plugin/sdk/c" "$root/plugin/sdk/vst3" "$root/plugin/sdk/clap" "$root/plugin/single")
fi
for d in "${DIRS[@]}"; do
  if [ ! -e "$d" ]; then
    print -u2 "error: no such file or directory: $d"
    exit 2
  fi
done

# category | extended regex (matched against code lines only)
PATTERNS=(
 "network|\\b(socket|connect|bind|listen|accept|getaddrinfo|gethostbyname|CFSocket|CFStream|NWConnection|NWListener|NWEndpoint|URLSession|NSURLSession|NSURLConnection|URLRequest|NSInputStream|NSOutputStream|CFReadStream[A-Za-z]*|CFWriteStream[A-Za-z]*|CFURLConnection[A-Za-z]*|send|sendto|sendmsg|recvfrom|recvmsg|socketpair|syscall|curl_[a-z_]+|WSAStartup)\\b|https?://[A-Za-z0-9]"
 "process|\\b(system|NSWorkspace|LSOpen[A-Za-z]*|openURL|popen|posix_spawn|posix_spawnp|execv|execvp|execve|execvpe|execl|execlp|execle|fork|vfork|NSTask|launchPath|executableURL)\\b|\\bProcess\\("
 "file write|\\b(fopen|freopen|fwrite|fputs|fprintf|ofstream|fstream|remove|unlink|rename|mkdir|createDirectory|FileHandle|NSFileHandle|createFile|removeItem|copyItem|moveItem|pwrite|writev|pwritev|NSOutputStream|CFWriteStream[A-Za-z]*|truncate|ftruncate|symlink|link|chmod|chown|mkstemp|tmpfile|tmpnam|ofstream|basic_ofstream)\\b|(^|[^[:alnum:]_.>])(open|openat|creat|write)\\(|\\.write\\(to|writeToFile|forWritingAtPath|forWritingTo|std::filesystem::(remove|rename|create|copy)"
 "file or URL read|\\b(Data|String)\\(contentsOf|contentsOfFile|contentsOfURL|WithContentsOf(File|URL)|initWithContentsOf|\\b(ifstream|basic_ifstream|fread|NSHomeDirectory|NSSearchPathForDirectories[A-Za-z]*|NSTemporaryDirectory|homeDirectory[A-Za-z]*|FileManager|NSFileManager|opendir|readdir|scandir|stat|lstat)\\b"
 "preferences|\\b(UserDefaults|CFPreferences[A-Za-z]*|NSUserDefaults)\\b"
 "environment|\\b(getenv|setenv|putenv|environ)\\b|ProcessInfo\\.processInfo\\.environment"
 "run-time code loading|\\b(dlopen|dlsym|NSBundle|CFBundleLoad|LoadLibrary)\\b|\\bBundle\\("
)

INCLUDES=(--include='*.swift' --include='*.h' --include='*.hpp' --include='*.c' --include='*.cc' --include='*.cpp' --include='*.cxx' --include='*.m' --include='*.mm')
# Only lines that start a comment or are an #include are exempt.
COMMENT_LINE='^[^:]+:[0-9]+:[[:space:]]*(//|\*|/\*|#[[:space:]]*include)'

rc=0
for spec in "${PATTERNS[@]}"; do
  cat=${spec%%|*}
  re=${spec#*|}
  hits=$(grep -rniE "${INCLUDES[@]}" -e "$re" "${DIRS[@]}" 2>/dev/null | grep -vE "$COMMENT_LINE" || true)
  if [ -n "$hits" ]; then
    echo "FAIL ($cat):"
    echo "$hits" | sed 's/^/   /'
    rc=1
  fi
done
if (( rc == 0 )); then
  echo "OK: no network, process, file, preference, environment or run-time code-loading calls in: $label"
fi
# The single-file header must be a fresh build of plugin/sdk/cpp (default run only).
if (( default )); then
  python3 "$root/tools/amalgamate.py" --check || rc=1
fi
exit $rc
