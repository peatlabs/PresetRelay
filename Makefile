# SPDX-License-Identifier: Apache-2.0
# Needs macOS or Linux with python3, clang++ and zsh. Windows is not supported by these scripts (no build or test has been run there).
# make test    schema self-test, tool tests, helper safety lint, header and helper unit tests, vector replays (no plugin needed)
# make single  regenerates plugin/single/PresetRelay.hpp; single-test builds and runs the C++ tests against it
# make build   relaycheck and the standalone test binaries, all under build/
# make host-build / host-test   the Swift host library in host/swift (macOS); host-test is part of make test
# make host-cpp-test   the C++ host header in host/cpp: tests with warnings as errors, again under ASan and UBSan, and the
#                      example; part of make test. make host-cpp-fuzz   the parser fuzz loop under the sanitizers, 60 s
# make clap-test   builds the CLAP test plugin and runs relaycheck on it, clean and with PRTEST_LEAK=1 (which must fail); needs
#                  CLAP_INCLUDE (and VST3_SDK for the VST3 half of relaycheck), otherwise skipped locally and an error when CI is set;
#                  part of make test
# make marker-test   opt-in, not part of make test: builds and runs dev/testhost/markertest.swift against an installed Audio Unit
#                  (MARKER_ARGS="aumu ODIN WAWA" by default; add --allow-no-marker for a plugin that writes none, --expect-name to require the preset name, E.5)
# make clap-to-manifest   builds tools/clap-to-manifest (needs CLAP_INCLUDE); clap-to-manifest-test builds and runs its unit tests (run by clap-test)
# make windows-macros-test   compiles every C++ header with min and max defined as macros, as <windows.h> does; part of make test
# make clean   removes build/
# Tests that need an installed plugin are built with dev/testhost/build.sh all; see dev/README.md.
SHELL := /bin/bash
BUILD := build
TESTS := $(BUILD)/testhost
FUZZ_ITERATIONS ?= 20000

HOSTCPP_CXX ?= clang++
HOSTCPP_DIR := $(BUILD)/hostcpp
HOSTCPP_FLAGS := -std=c++17 -Wall -Wextra -Wpedantic -Werror
HOSTCPP_SAN := -fsanitize=address,undefined -fno-sanitize-recover=undefined -g -O1
HOSTCPP_SRC := host/cpp/presetrelay_host.hpp host/cpp/test/host_test.cpp host/cpp/example/scan_json_stdin.cpp
HOSTCPP_FUZZ_SECONDS ?= 60

.PHONY: test build clean schema-selftest tools-test check-helpers unit-tests replay host-build host-test single single-test
.PHONY: host-cpp-test host-cpp-fuzz clap-test marker-test clap-to-manifest clap-to-manifest-test windows-macros-test

test: schema-selftest tools-test check-helpers unit-tests single-test windows-macros-test replay host-test host-cpp-test clap-test

build: $(BUILD)/relaycheck tests-build host-build

.PHONY: tests-build
tests-build:
	dev/testhost/build.sh

$(BUILD)/relaycheck: plugin/relaycheck/relaycheck.mm plugin/relaycheck/checks.h plugin/relaycheck/build.sh
	plugin/relaycheck/build.sh

schema-selftest:
	python3 tools/vectors.py schema-selftest

tools-test:
	python3 host/tools/placeholders.py --test
	python3 tools/test_manifest.py

check-helpers:
	tools/check-helpers.sh
	tools/test-check-helpers.sh

unit-tests: tests-build
	$(TESTS)/header_test
	$(TESTS)/catalogtest
	$(TESTS)/markercheck
	$(TESTS)/ctest
	$(TESTS)/prcatalogtest
	$(TESTS)/hostagree
	$(TESTS)/fuzztest $(FUZZ_ITERATIONS)

replay: tests-build
	python3 tools/vectors.py replay $(TESTS)/vectors_cpp test-vectors/catalog.fixture.json
	python3 tools/vectors.py replay $(TESTS)/vectors_c test-vectors/catalog.fixture.json
	python3 tools/vectors.py replay $(TESTS)/vectors_swift test-vectors/catalog.fixture.json

host-build:
	cd host/swift && swift build

MARKER_ARGS ?= aumu ODIN WAWA
marker-test:
	dev/testhost/build.sh markertest
	$(TESTS)/markertest $(MARKER_ARGS)

clap-test: $(BUILD)/relaycheck
	@if [ -n "$$CI" ] && [ ! -f "$$CLAP_INCLUDE/clap/clap.h" ]; then echo 'error: CI is set but CLAP_INCLUDE has no clap/clap.h' >&2; exit 1; fi
	dev/testplugin/clap/relaycheck.sh
	@if [ -f "$$CLAP_INCLUDE/clap/clap.h" ]; then $(MAKE) --no-print-directory clap-to-manifest-test; fi

clap-to-manifest-test:
	mkdir -p $(BUILD)
	clang++ -std=c++17 -Wall -Wextra -Werror -O1 -I"$(CLAP_INCLUDE)" -Itools/clap-to-manifest tools/clap-to-manifest/test.cpp -o $(BUILD)/clap-to-manifest-test
	$(BUILD)/clap-to-manifest-test

host-test:
	cd host/swift && swift test

clap-to-manifest:
	@test -n "$(CLAP_INCLUDE)" || { echo 'set CLAP_INCLUDE to the folder that holds clap/clap.h' >&2; exit 2; }
	mkdir -p $(BUILD)
	clang++ -std=c++17 -Wall -Wextra -O1 -I"$(CLAP_INCLUDE)" tools/clap-to-manifest/clap-to-manifest.cpp -o $(BUILD)/clap-to-manifest

single:
	python3 tools/amalgamate.py

SINGLE_CXX := clang++ -std=c++17 -O1 -Iplugin/single/shim
single-test:
	python3 tools/amalgamate.py --check
	mkdir -p $(TESTS)/single
	$(SINGLE_CXX) dev/testhost/header_test.cpp -o $(TESTS)/single/header_test
	$(SINGLE_CXX) dev/testhost/catalogtest.cpp -o $(TESTS)/single/catalogtest
	$(SINGLE_CXX) dev/testhost/vectors_cpp.cpp -o $(TESTS)/single/vectors_cpp
	$(SINGLE_CXX) -g -fsanitize=address,undefined dev/testhost/fuzztest.cpp -o $(TESTS)/single/fuzztest
	$(TESTS)/single/header_test
	$(TESTS)/single/catalogtest
	$(TESTS)/single/fuzztest $(FUZZ_ITERATIONS)
	python3 tools/vectors.py replay $(TESTS)/single/vectors_cpp test-vectors/catalog.fixture.json
	dev/testhost/single-routes-test.sh

$(HOSTCPP_DIR)/host_test: $(HOSTCPP_SRC)
	mkdir -p $(HOSTCPP_DIR)
	$(HOSTCPP_CXX) $(HOSTCPP_FLAGS) -O1 host/cpp/test/host_test.cpp -o $@

$(HOSTCPP_DIR)/host_test_san: $(HOSTCPP_SRC)
	mkdir -p $(HOSTCPP_DIR)
	$(HOSTCPP_CXX) $(HOSTCPP_FLAGS) $(HOSTCPP_SAN) host/cpp/test/host_test.cpp -o $@

$(HOSTCPP_DIR)/scan_json_stdin: $(HOSTCPP_SRC)
	mkdir -p $(HOSTCPP_DIR)
	$(HOSTCPP_CXX) $(HOSTCPP_FLAGS) -O1 host/cpp/example/scan_json_stdin.cpp -o $@

host-cpp-test: $(HOSTCPP_DIR)/host_test $(HOSTCPP_DIR)/host_test_san $(HOSTCPP_DIR)/scan_json_stdin
	$(HOSTCPP_DIR)/host_test "$(CURDIR)" --fuzz $(FUZZ_ITERATIONS)
	$(HOSTCPP_DIR)/host_test_san "$(CURDIR)" --fuzz $(FUZZ_ITERATIONS)
	$(HOSTCPP_DIR)/scan_json_stdin

windows-macros-test:
	dev/testhost/windows-macros-test.sh

host-cpp-fuzz: $(HOSTCPP_DIR)/host_test_san
	$(HOSTCPP_DIR)/host_test_san "$(CURDIR)" --fuzz-seconds $(HOSTCPP_FUZZ_SECONDS)

clean:
	rm -rf $(BUILD)
