SHELL := /bin/bash
.SHELLFLAGS := -eu -o pipefail -c
export V_C_ERROR_BUG_REPORT_DISABLED := 1

# Verified compiler baseline is pinned in .v-version and tools/v-commit.
# If bootstrapping a local compiler archive under .toolchain/v, verify its
# SHA-256 before extraction and remove .toolchain/v/AGENTS.md after unzipping.
V ?= $(or $(wildcard .toolchain/v/v),$(shell command -v v))
VLINT ?= $(shell command -v vlint)
DRIFT ?= $(shell command -v drift)
VERSION := $(shell sed -n "s/^[[:space:]]*version: '\(.*\)'[[:space:]]*$$/\1/p" v.mod)
EPOCH := $(shell git log -1 --format=%ct 2>/dev/null || date +%s)
OUT ?= .build/dist
BIN ?=
MODULE_DIRS := board staticmem watchdog flash hal rtos drivers
FMT_TARGETS := $(wildcard *.v) $(MODULE_DIRS) examples
VMODULES_PATH := $(shell dirname '$(CURDIR)'):$(HOME)/.vmodules
VMOD_ROOT := $(CURDIR)/.build/vmodules
VMODULES_PATH := $(VMOD_ROOT):$(VMODULES_PATH)

COVERAGE_FILES := embedded.v board/board.v drivers/drivers.v drivers/median.v \
	flash/flash.v flash/log.v hal/hal.v rtos/rtos.v rtos/scheduler.v \
	staticmem/staticmem.v watchdog/watchdog.v

.PHONY: vmod-shim test coverage fmt vet lsan tsan lint check-imports check-docs ext-probe drift-check drift-sweep drift-gate bridge-provenance check package clean

vmod-shim:
	@mkdir -p '$(VMOD_ROOT)'
	@ln -sfn '$(CURDIR)' '$(VMOD_ROOT)/embedded'

test: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/test.py

coverage: vmod-shim
	rm -rf -- .build/cover
	mkdir -p .build/cover
	VMODULES='$(VMODULES_PATH)' '$(V)' -coverage .build/cover test ./*_test.v $(MODULE_DIRS)
	'$(V)' cover --json .build/cover/report.json .build/cover
	@expected=(); for file in $(COVERAGE_FILES); do \
		path=$$(realpath -e -- "$$file"); expected+=(--expect "$$path"); \
	done; python3 tools/check_v_coverage.py .build/cover/report.json --fail-under 65 "$${expected[@]}"

fmt:
	'$(V)' fmt -verify $(FMT_TARGETS)

vet: vmod-shim
	@mapfile -t v_files < <(find . -maxdepth 3 -name '*.v' ! -path './.build/*' ! -path './.vendor/*' ! -path './.toolchain/*' ! -path './tools/drift/*' | sed 's|^\./||' | sort); \
	for f in "$${v_files[@]}"; do \
		out=$$(VMODULES='$(VMODULES_PATH)' '$(V)' vet "$$f" 2>&1); \
		if [ -n "$$out" ]; then echo "$$out" >&2; exit 1; fi; \
	done

# Compile and run every module test binary AND public example directly under
# -gc none + ASan/LSan/UBSan to verify 0 leaks without instrumenting vtest.
lsan: vmod-shim
	@mkdir -p .build/lsan
	@mapfile -t test_files < <(find . -maxdepth 2 \( -name '*_test.v' \) ! -path './tools/*' ! -path './.build/*' ! -path './.vendor/*' | sed 's|^\./||' | sort); \
	if [ "$${#test_files[@]}" -eq 0 ]; then echo "no *_test.v files found" >&2; exit 1; fi; \
	for f in "$${test_files[@]}"; do \
		slug="$${f%.v}"; \
		slug="$${slug//\//_}"; \
		out=".build/lsan/$$slug"; \
		echo "[lsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -nocache -skip-running -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$out" "$$f"; \
		ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 \
		UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$out"; \
	done
	@shopt -s nullglob; examples=(examples/*/main.v); \
	if [ "$${#examples[@]}" -eq 0 ]; then echo "no examples/*/main.v files found" >&2; exit 1; fi; \
	for f in "$${examples[@]}"; do \
		dir="$${f%/main.v}"; \
		out=".build/lsan/$${dir//\//_}"; \
		echo "[lsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -nocache -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$out" "$$dir"; \
		ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 \
		UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$out" >/dev/null; \
	done

# Concurrent suites spawning threads (RTOS StaticQueue/EventFlag, HAL serialized Bus).
# Disable ASLR for GCC TSan's shadow memory.
TSAN_TESTS := rtos/rtos_test.v rtos/scheduler_test.v hal/hal_test.v

tsan: vmod-shim
	@mkdir -p .build/tsan
	@for f in $(TSAN_TESTS); do \
		slug="$${f%.v}"; \
		out=".build/tsan/$${slug//\//_}"; \
		echo "[tsan] $$f"; \
		VMODULES='$(VMODULES_PATH)' '$(V)' -nocache -skip-running -gc none -cc gcc -cflags '-O0 -fsanitize=thread' -o "$$out" "$$f"; \
		TSAN_OPTIONS=halt_on_error=1 setarch "$$(uname -m)" -R "$$out"; \
	done

# Verify external VMODULES consumer can import embedded + all 7 submodules,
# coexist cleanly with upstream radoxv/memory and vlib/log (zero shadowing),
# AND execute cleanly under both default GC and -gc none + ASan/LSan/UBSan.
ext-probe: vmod-shim
	@tmp='$(CURDIR)/.build/ext-probe.'$$$$; mkdir "$$tmp"; \
	trap 'rm -rf "$$tmp"' EXIT; \
	printf 'module main\nimport log\nimport memory\nimport embedded\nimport embedded.staticmem\nfn main() {\n\t_ = log.Level.info\n\t_ = memory.AliasPolicy.unset\n\t_ = embedded.version\n\t_ = staticmem.RegionKind.unset\n}\n' > "$$tmp/shadow_probe.v"; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -check "$$tmp/shadow_probe.v"; \
	printf 'module main\nimport base.clock\nimport base.context as bctx\nimport base.errors\nimport base.realtime\nimport codec\nimport embedded\nimport embedded.board\nimport embedded.drivers\nimport embedded.flash\nimport embedded.hal\nimport embedded.rtos\nimport embedded.staticmem\nimport embedded.watchdog\nimport kernels.units\nimport memory\nimport storage.pages\nfn push_queue_item(mut q rtos.StaticQueue[u32], v u32) ! {\n\tok := q.try_push(v)!\n\tassert ok\n}\nfn probe() ! {\n\tassert embedded.version == "$(VERSION)"\n\tmut prof := realtime.new_profile("cortex-m4-sim", "freertos-sim", .gc_none, .soft_deadline)!\n\tdefer { prof.destroy() }\n\tpfns := [board.PinFunction.gpio_out, board.PinFunction.adc_in]\n\tdefer { unsafe { pfns.free() } }\n\tpins := [board.PinSpec{id: 1, label: "PA0", functions: pfns}]\n\tdefer { unsafe { pins.free() } }\n\tppins := [u32(1)]\n\tdefer { unsafe { ppins.free() } }\n\tperiphs := [board.PeripheralSpec{id: 1, name: "adc0", kind: .adc_unit, base_addr: 0x40012000, pin_ids: ppins, max_clock_hz: 16_000_000, dma_capable: false}]\n\tdefer { unsafe { periphs.free() } }\n\tcaps := [board.Capability{kind: .gpio, state: .supported}, board.Capability{kind: .adc, state: .supported}]\n\tdefer { unsafe { caps.free() } }\n\tmut b := board.new_board(board.BoardConfig{id: "eval-m4", revision: "rev-a", arch: "armv7e-m", profile: &prof, pins: pins, peripherals: periphs, capabilities: caps})!\n\tdefer { b.destroy() }\n\tassert b.supports(.adc)\n\tassert b.capability(.can) == .unknown\n\tmut sbuf := staticmem.new_static_buffer(staticmem.StaticBufferConfig{capacity: 64, align: 8, zero_on_clear: true})!\n\tdefer { sbuf.destroy() }\n\t_ = memory.is_power_of_two(8)\n\tmut h := hal.new_hal(&b, hal.HalConfig{max_pins: 8, max_peripherals: 4, max_generation: 16})!\n\tdefer { h.destroy() }\n\tmut q := rtos.new_static_queue[u32](rtos.StaticQueueConfig{capacity: 4, overflow_policy: .reject_new, poll_interval_ns: 100_000})!\n\tdefer { q.destroy() }\n\tpush_queue_item(mut q, u32(7))!\n\tmut ring := rtos.new_spsc_irq_ring[u32](rtos.SpscIrqRingConfig{capacity: 4})!\n\tdefer { ring.destroy() }\n\tassert ring.try_push_irq(u32(9)) == .ok\n\tmut wdg := watchdog.new_watchdog(watchdog.WatchdogConfig{clock_domain: .monotonic_manual, timeout_ns: 1_000_000, degraded_threshold_ns: 800_000, min_interval_ns: 100_000, window_policy: .windowed, expiry_action: .mark_expired, history_overflow: .drop_oldest, max_history: 8})!\n\tdefer { wdg.destroy() }\n\tparts := [flash.PartitionSpec{id: 1, name: "cfg", start_sector: 0, sector_count: 2, access: .read_write, checksum: codec.ChecksumPolicy.crc32c}]\n\tdefer { unsafe { parts.free() } }\n\tmut fl := flash.new_flash_memory(flash.FlashConfig{geometry: flash.FlashGeometry{page_size: 64, sector_size: 256, sector_count: 4, write_align: 4, erased_byte: 0xff, max_erase_cycles: 100}, program_policy: .strict_erased_only, durability: pages.DurabilityMode.memory_only, wear_source: .measured_exact, wear_limit_policy: .fail_on_worn_out}, parts)!\n\tdefer { fl.destroy() }\n\t_ = units.unit_celsius()\n\t_ = clock.monotonic_now()\n\t_ = bctx.background()\n\t_ = drivers.CalibrationPolicy.require_valid_calibration\n\t_ = rtos.PriorityOrder.lowest_value_first\n\t_ = flash.LogSyncPolicy.no_sync\n}\nfn main() {\n\tprobe() or {\n\t\terrors.destroy_error(err)\n\t\texit(1)\n\t}\n}\n' > "$$tmp/ext_probe.v"; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -o "$$tmp/ext_gc" "$$tmp/ext_probe.v"; \
	"$$tmp/ext_gc"; \
	VMODULES='$(VMODULES_PATH)' '$(V)' -W -nocache -gc none -cc gcc -cflags '-O0 -fsanitize=address,leak,undefined' -o "$$tmp/ext_lsan" "$$tmp/ext_probe.v"; \
	ASAN_OPTIONS=detect_leaks=1:halt_on_error=1 LSAN_OPTIONS=exitcode=23 UBSAN_OPTIONS=halt_on_error=1:print_stacktrace=1 "$$tmp/ext_lsan"

lint:
	'$(VLINT)' check-config --config vlint.toml .
	'$(VLINT)' --config vlint.toml --fail-on-warn --check-suppressions .

check-imports:
	python3 tools/check_imports.py

check-docs: vmod-shim
	V='$(V)' VMODULES='$(VMODULES_PATH)' python3 tools/check_docs.py --check-snippets

drift-check:
	@test -n '$(DRIFT)' || { echo 'drift not found in PATH' >&2; exit 2; }
	'$(DRIFT)' check .drift

drift-sweep:
	@test -n '$(DRIFT)' || { echo 'drift not found in PATH' >&2; exit 2; }
	'$(DRIFT)' sweep .drift/contracts --root . --json >/dev/null

drift-gate: bridge-provenance vmod-shim
	@test -n '$(DRIFT)' || { echo 'drift not found in PATH' >&2; exit 2; }
	@rm -rf .build/events .build/mut-events .build/resolved
	@mkdir -p .build/resolved .build/events .build/mut-events
	'$(DRIFT)' show .drift/contracts --as json --out .build/resolved >/dev/null
	'$(DRIFT)' mutants .drift/contracts --out .build/mutants.json >/dev/null
	VJOBS=1 VMODULES='$(VMODULES_PATH):$(CURDIR)/tools/drift/bridges' DRIFT_CLI='$(DRIFT)' \
		DRIFT_RESOLVED=.build/resolved DRIFT_EVENTS=.build/events \
		DRIFT_MUTANTS=.build/mutants.json DRIFT_MUTATION_EVENTS=.build/mut-events \
		'$(V)' -W -gc none test tools/drift/tests
	'$(DRIFT)' gate .drift/contracts --events .build/events \
		--mutants .build/mutants.json --mutation-events .build/mut-events --explain

bridge-provenance:
	sha256sum -c --quiet tools/drift/bridges/drift_v/PROVENANCE.sha256

check: check-imports check-docs ext-probe fmt vet test lsan tsan lint bridge-provenance drift-check drift-sweep drift-gate

package:
	tools/package.sh embedded '$(VERSION)' '$(EPOCH)' '$(OUT)' $(if $(BIN),'$(BIN)')

clean:
	rm -rf .build dist
