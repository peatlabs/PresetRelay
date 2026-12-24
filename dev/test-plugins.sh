#!/usr/bin/env zsh
# SPDX-License-Identifier: Apache-2.0
# Installs or removes this project's test plugins (and optional adopter builds) on this Mac. Idempotent.
#   dev/test-plugins.sh install   build first: dev/testplugin/build.sh and dev/testplugin/v3/build.sh
#   dev/test-plugins.sh remove    removes what install put there, nothing else
#   dev/test-plugins.sh status    lists what is installed
# Optional adopter builds, each the path of a built .component: ODIN_AU, SURGE_AU, SURGEFX_AU. Unset ones are skipped.
# Only the copies this script installed are removed; plugin data folders are never touched.
set -euo pipefail

root=${0:A:h:h}
components="$HOME/Library/Audio/Plug-Ins/Components"
apps="$HOME/Applications"
v2="$root/build/testplugin/PRTestAU.component"
v3="$root/build/testplugin/PRTestAUv3.app"
v3_name="PRTestAUv3.app"
v3_ext="Contents/PlugIns/PRTestAUv3Ext.appex"

extra=()
for var in ODIN_AU SURGE_AU SURGEFX_AU; do
  if [[ -n ${(P)var:-} ]]; then extra+=("${(P)var}"); fi
done

usage() { print -u2 "usage: ${0:t} install|remove|status"; exit 2; }

install_component() {
  local src=$1
  if [[ ! -d $src ]]; then print "missing build: $src"; return 0; fi
  cp -R "$src" "$components/"
  print "installed ${src:t}"
}

# Waits up to ten seconds for the container app to be running so the system can see its extension.
wait_for_app() {
  local i
  for i in {1..100}; do
    if pgrep -x PRTestAUv3 >/dev/null; then return 0; fi
    sleep 0.1
  done
  print -u2 "warning: $v3_name did not start within 10 s; registering anyway"
}

install_all() {
  mkdir -p "$components" "$apps"
  local src
  for src in "${extra[@]}" "$v2"; do install_component "$src"; done
  if [[ ! -d $v3 ]]; then print "missing build: $v3"; return 0; fi
  rm -rf "$apps/$v3_name"
  cp -R "$v3" "$apps/"
  open "$apps/$v3_name"
  wait_for_app
  pluginkit -a "$apps/$v3_name/$v3_ext"
  print "installed $v3_name"
}

remove_all() {
  if [[ -d $apps/$v3_name ]]; then
    pluginkit -r "$apps/$v3_name/$v3_ext" 2>/dev/null || true
    rm -rf "$apps/$v3_name"
    print "removed $v3_name"
  fi
  local name
  for name in "${(@)extra:t}" "PRTestAU.component"; do
    if [[ -e $components/$name ]]; then
      rm -rf "$components/$name"
      print "removed $name"
    fi
  done
}

status_all() {
  ls "$components" 2>/dev/null | grep -iE "odin|surge|PRTest" || true
  ls "$apps" 2>/dev/null | grep -i PRTest || true
  pluginkit -m -p com.apple.AudioUnit 2>/dev/null | grep -i presetrelay || true
  print "(nothing listed above means nothing installed)"
}

case "${1:-status}" in
  install) install_all ;;
  remove) remove_all ;;
  status) status_all ;;
  *) usage ;;
esac
