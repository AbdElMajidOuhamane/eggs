.PHONY: build build-standalone build-standalone-local install install-standalone uninstall fmt test ci fuzz fuzz-one fuzz-canary cov bench doctor

ZIGFLAGS ?=
FUZZ ?= http
SEED ?= 123
EVENTS ?= 1000000

# macOS toolchain guard: use Xcode Developer dir when xcode-select points at CLT.
ifeq ($(shell uname -s),Darwin)
  ifeq ($(shell xcode-select -p 2>/dev/null),/Library/Developer/CommandLineTools)
    DEVELOPER_DIR ?= /Applications/Xcode.app/Contents/Developer
    ifneq ($(wildcard $(DEVELOPER_DIR)/Platforms/MacOSX.platform),)
      export DEVELOPER_DIR
    endif
  endif
endif

build:
	zig build -Doptimize=ReleaseFast $(ZIGFLAGS)

build-standalone:
	@ff_bin="$$(sh scripts/fetch-ff.sh)"; \
	zig build -Doptimize=ReleaseFast -Dembed-ff="$$ff_bin" $(ZIGFLAGS)

build-standalone-local:
	zig build -Doptimize=ReleaseFast -Dembed-ff=auto $(ZIGFLAGS)

install: build
	mkdir -p $(HOME)/.local/bin
	cp zig-out/bin/eggs $(HOME)/.local/bin/eggs
	@echo "Installed to ~/.local/bin/eggs"

install-standalone: build-standalone
	mkdir -p $(HOME)/.local/bin
	cp zig-out/bin/eggs $(HOME)/.local/bin/eggs
	@echo "Installed standalone eggs to ~/.local/bin/eggs"

uninstall:
	rm -f $(HOME)/.local/bin/eggs

fmt:
	zig fmt --check build.zig src/

test: build
	zig build test $(ZIGFLAGS)
	sh test/run.sh

# CI entrypoint: formatting, ReleaseFast build, unit + integration tests, and smoke fuzzers.
ci: fmt build
	zig build test $(ZIGFLAGS)
	sh test/run.sh
	zig build fuzz -Doptimize=ReleaseSafe $(ZIGFLAGS) -- smoke
	zig build fuzz -Doptimize=ReleaseFast $(ZIGFLAGS) -- smoke

# Deterministic parser & state-machine fuzzers (always ReleaseSafe so OOB/overflow checks fire).
fuzz:
	zig build fuzz -Doptimize=ReleaseSafe $(ZIGFLAGS) -- smoke

# Single target: make fuzz-one FUZZ=http SEED=123 EVENTS=1000000
fuzz-one:
	zig build fuzz -Doptimize=ReleaseSafe $(ZIGFLAGS) -- $(FUZZ) $(SEED) --events-max=$(EVENTS)

# Canary must FAIL (proves fuzzer failures propagate); `!` inverts the exit code.
fuzz-canary:
	! zig build fuzz -Doptimize=ReleaseSafe $(ZIGFLAGS) -- canary 1

bench:
	zig build bench -Doptimize=ReleaseFast $(ZIGFLAGS)

# DWARF machine-code line coverage via kcov.
KCOV ?= kcov

cov:
	rm -rf kcov-output
	zig build test:build -Doptimize=ReleaseSafe $(ZIGFLAGS)
	$(KCOV) --include-path=./src kcov-output ./zig-out/bin/eggs-test
	zig build fuzz:build -Doptimize=ReleaseSafe $(ZIGFLAGS)
	$(KCOV) --include-path=./src kcov-output ./zig-out/bin/fuzz smoke
	@for s in 123 124 125 126 127; do \
		for t in http ws_sse migration config pool alarm egg_table zygote worker_pool s3 wal; do \
			$(KCOV) --include-path=./src kcov-output ./zig-out/bin/fuzz $$t $$s --events-max=50000 || exit 1; \
		done; \
	done
	$(KCOV) --include-path=./src kcov-output ./zig-out/bin/fuzz http 0123456789abcdef0123456789abcdef01234567 --events-max=1000 || exit 1
	$(KCOV) --include-path=./src kcov-output ./zig-out/bin/fuzz || true
	$(KCOV) --include-path=./src kcov-output ./zig-out/bin/fuzz bogus || true
	$(KCOV) --include-path=./src kcov-output ./zig-out/bin/fuzz canary 1 || true
	@echo "coverage: open kcov-output/index.html"

doctor:
	@echo "os:            $$(uname -sm)"
	@echo "xcode-select:  $$(xcode-select -p 2>/dev/null || echo none)"
	@echo "sdk:           $$(xcrun --show-sdk-path 2>/dev/null || echo none)"
	@echo "DEVELOPER_DIR: $${DEVELOPER_DIR:-<unset>}"
	@echo "zig:           $$(zig version)"
	@echo "kcov:          $$(command -v $(KCOV) || echo missing)"
	@echo "ff:            $$(command -v ff || echo missing)"
