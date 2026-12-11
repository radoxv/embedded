# embedded

[![CI](https://github.com/radoxv/embedded/actions/workflows/ci.yml/badge.svg)](https://github.com/radoxv/embedded/actions/workflows/ci.yml)
[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
![V 0.5.3](https://img.shields.io/badge/V-0.5.3-5d87bf.svg)
[![GitHub Sponsors](https://img.shields.io/badge/Sponsor-rad--ox-ea4aaa?logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Explicit-lifetime, fail-closed embedded systems and HAL/RTOS interoperability
library for **V**: explicit target `Board` capability inventory without
unverified hardware inference, static/fixed-pool memory policies
(`StaticBuffer`, `BorrowedBuffer`, `FixedPool`, `MemoryRegion`), capability-
and ownership-enforced HAL (`Hal`, `Pin`, `PeripheralClaim`, `Bus`,
`Peripheral`, `Sample`), versioned civil-time temporally bounded sensor
`Driver` & `Calibration` with `kernels.units` dimensional quantities,
lock-free SPSC IRQ ring (`SpscIrqRing`), task-level `StaticQueue`, single-word
atomic `EventFlag`, generational `TaskRef`/`TaskTable`, monotonic `Watchdog`
health monitoring, and NOR `FlashDevice` geometry, erase-before-program,
wear tracking, and fault injection.

- **Explicit lifecycle:** owning types (`Device`, `FixedBuffer`, `Board`,
  `StaticBuffer`, `FixedPool`, `Hal`, `Bus`, `Peripheral`, `DeviceInfo`,
  `Driver`, `SpscIrqRing`, `StaticQueue`, `EventFlag`, `TaskTable`, `Watchdog`,
  `FlashDevice`, `FlashPage`) release heap memory and synchronization handles
  idempotently via `close()` / `destroy()` (terminal `close()` on devices,
  buses, peripherals, drivers, and flash). Non-owning views (`PinView`,
  `PeripheralView`, `PartitionView`, `BorrowedBuffer`) never own or free memory.
- **Mechanism separated from policy:** capability states (`.unknown` distinct
  from `.unsupported`), memory region permissions, calibration expiry policies,
  queue overflow policies, caller-declared ISR vs task execution contexts,
  deadline overrun policies, watchdog window/history/expiry policies, and NOR
  flash erase/program/wear-limit policies are always supplied explicitly. Zero
  values and `.unset` enums fail closed.
- **Honest real-time, safety, concurrency, and flash boundaries:**
  - `Device.is_hard_realtime_certified()` is always `false`; `read_sensor_bounded`
    samples `ctx.clock_source()` before and after the driver read, never
    certifying WCET.
  - `Watchdog` `Health.is_safety_supervisor` is always `false`; software
    heartbeat monitoring never replaces an external hardware safety supervisor.
  - `FlashDevice` `atomic_write_guaranteed` is always `false`; partial torn
    writes under power loss are explicitly modeled via `storage.pages.FaultSpec`,
    and simulated per-page CRC32C lives in an out-of-band side table
    (representing spare/ECC metadata; raw NOR without spare area must embed
    CRC in-band).
  - `SpscIrqRing[T]` is lock-free and allocation-free strictly for 1 producer /
    1 consumer on targets supporting 64-bit atomic load/store; `StaticQueue[T]`
    is mutex-synchronized for task threads (not bare-metal IRQ-reentrant).
  - `StaticBuffer` allocates once at construction and never reallocates;
    zero-heap guarantees on a target MCU require binary/FFI verification (or
    caller-backed `BorrowedBuffer`).
- **Minimal acyclic DAG & ecosystem harmony:** supports default GC and
  `-gc none`. Reuses the published upstream V6 stack —
  [`radoxv/base`](https://github.com/radoxv/base) (`errors`, `clock`,
  `context`, `realtime`, `resources`),
  [`radoxv/memory`](https://github.com/radoxv/memory) (`memory`, `memory.layout`),
  [`radoxv/kernels`](https://github.com/radoxv/kernels) (`kernels.units`),
  [`radoxv/collections`](https://github.com/radoxv/collections) (`slots`,
  `queue`, `bitset`),
  [`radoxv/codec`](https://github.com/radoxv/codec) (`ChecksumPolicy`),
  [`radoxv/tasks`](https://github.com/radoxv/tasks) (`byteio`), and
  [`radoxv/storage`](https://github.com/radoxv/storage) (`storage.pages`
  `crc32c`, `DurabilityMode`, `FaultSpec`) — with exact pinned tags in
  [`.github/workflows/ci.yml`](.github/workflows/ci.yml).

## Installation

Add `embedded` and its runtime dependencies to your `v.mod`:

```v
Module {
	name: 'my_app'
	version: '0.1.0'
	dependencies: [
		'https://github.com/radoxv/embedded',
		'https://github.com/radoxv/base',
		'https://github.com/radoxv/memory',
		'https://github.com/radoxv/kernels',
		'https://github.com/radoxv/collections',
		'https://github.com/radoxv/codec',
		'https://github.com/radoxv/tasks',
		'https://github.com/radoxv/storage',
	]
}
```

## Quick Start

Describe an explicit target `Board`, open a capability-checked `Device`, claim
a `Pin` exclusively through `Hal`, take a calibrated bounded sensor `Reading`,
and kick a monotonic windowed `Watchdog` under `-gc none`.

```v
module main

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import base.resources
import embedded
import embedded.board
import embedded.drivers
import embedded.hal
import embedded.watchdog
import kernels.units
import time

fn mock_temp_read(user_data voidptr, ctx &bctx.Context) !hal.Sample {
	ctx.check()!
	clk := unsafe { &clock.ManualClock(user_data) }
	now := clk.monotonic_now()!
	return hal.Sample{
		channel:   0
		raw_value: 2500
		timestamp: now
		quality:   .valid
		valid:     true
	}
}

fn run() ! {
	mut prof := realtime.new_profile('cortex-m4-sim', 'freertos-sim', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}

	pin_fns := [board.PinFunction.gpio_out, board.PinFunction.adc_in]
	defer {
		unsafe { pin_fns.free() }
	}
	pins := [
		board.PinSpec{
			id:        1
			label:     'PA0'
			functions: pin_fns
		},
	]
	defer {
		unsafe { pins.free() }
	}
	periph_pins := [u32(1)]
	defer {
		unsafe { periph_pins.free() }
	}
	periphs := [
		board.PeripheralSpec{
			id:           1
			name:         'adc0'
			kind:         .adc_unit
			base_addr:    0x40012000
			pin_ids:      periph_pins
			max_clock_hz: 16_000_000
			dma_capable:  false
		},
	]
	defer {
		unsafe { periphs.free() }
	}
	caps := [
		board.Capability{
			kind:  .gpio
			state: .supported
		},
		board.Capability{
			kind:  .adc
			state: .supported
		},
		board.Capability{
			kind:  .low_power_sleep
			state: .supported
		},
	]
	defer {
		unsafe { caps.free() }
	}

	mut b := board.new_board(board.BoardConfig{
		id:           'eval-m4'
		revision:     'rev-a'
		arch:         'armv7e-m'
		profile:      &prof
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})!
	defer {
		b.destroy()
	}

	limit := resources.finite_limit(256)
	mut dev := embedded.new_device(embedded.DeviceConfig{
		board_ref:     &b
		initial_power: .active
		max_io_bytes:  limit
	})!
	defer {
		dev.destroy()
	}

	mut h := hal.new_hal(&b, hal.HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  16
	})!
	defer {
		h.destroy()
	}
	pin := h.claim_pin(1, .gpio_out, .output_push_pull)!
	h.write_pin(pin, .high)!
	assert h.read_pin(pin)! == .high
	h.release_pin(pin)!

	wall_start := clock.parse('2026-01-01T00:00:00Z')!
	wall_valid_until := clock.parse('2027-01-01T00:00:00Z')!
	mut clk := clock.new_manual_clock(wall_start, 1_000_000)!
	defer {
		clk.destroy()
	}
	t0 := clk.monotonic_now()!

	adc_claim := h.claim_peripheral(1, .adc_unit)!
	drv_caps := [board.CapabilityKind.adc]
	defer {
		unsafe { drv_caps.free() }
	}
	mut info := drivers.new_device_info(drivers.DeviceInfoConfig{
		vendor_id:     0x1234
		product_id:    0x0001
		revision:      1
		serial:        'SN-001'
		peripheral_id: 1
		unit:          units.unit_celsius()
		capabilities:  drv_caps
	})!
	defer {
		info.destroy()
	}

	mut drv := drivers.new_driver(mut h, adc_claim, drivers.DriverConfig{
		info:                &info
		expected_kind:       .adc_unit
		required_capability: .adc
		policy:              .require_valid_calibration
		read_fn:             mock_temp_read
		user_data:           voidptr(&clk)
	})!
	defer {
		drv.destroy()
	}
	cal := drivers.new_calibration(drivers.CalibrationConfig{
		version:     1
		unit:        units.unit_celsius()
		scale:       0.01
		offset:      0.0
		min_valid:   -40.0
		max_valid:   125.0
		issued_at:   wall_start
		valid_until: wall_valid_until
	})!
	drv.set_calibration(cal)!
	drv.open()!

	ctx_src := clk.monotonic_source()!
	ctx := bctx.background_with_clock(ctx_src)!
	now_wall := clk.now()!
	report := dev.read_sensor_bounded(&ctx, mut drv, now_wall, 5 * time.millisecond, .monotonic_manual,
		.fail_on_miss)!
	assert report.deadline_met
	assert !report.is_hard_realtime_certified
	assert report.reading.quality == .good

	mut wdg := watchdog.new_watchdog(watchdog.WatchdogConfig{
		clock_domain:          .monotonic_manual
		timeout_ns:            5_000_000
		degraded_threshold_ns: 4_000_000
		min_interval_ns:       500_000
		window_policy:         .windowed
		expiry_action:         .mark_expired
		history_overflow:      .drop_oldest
		max_history:           8
	})!
	defer {
		wdg.destroy()
	}
	wdg.start(t0, .power_on)!
	hb := wdg.kick(t0, 1)!
	assert hb.sequence == 1
}

fn main() {
	run() or {
		errors.destroy_error(err)
		eprintln('embedded quick start failed')
		exit(1)
	}
}
```

See the [example entrypoint](examples/basic/main.v) covering all 8 embedded
surfaces (`Device`/`FixedBuffer`, `Board`, `StaticBuffer`/`FixedPool`/`MemoryRegion`,
`Hal`/`Bus`/`Peripheral`, `Driver`/`Calibration`, `StaticQueue`/`EventFlag`/`TaskTable`,
`Watchdog`, and `FlashDevice`).

## Modules

| Module | Import | V6 Surface | Use it for |
|---|---|---|---|
| [Embedded](docs/modules/embedded.md) | `import embedded` | `embedded` | `Device` handle, observed `PowerState` transitions, `FixedBuffer` bounded I/O, deadline-checked `BoundedReadReport` |
| [Board](docs/modules/board.md) | `import embedded.board` | `embedded.board` | Explicit target `Board`, `PinSpec`, `PeripheralSpec`, tri-state `Capability` (`.unknown` distinct from `.unsupported`), `BoardProvider` |
| [StaticMem](docs/modules/staticmem.md) | `import embedded.staticmem` | `embedded.memory` | Fixed-capacity aligned `StaticBuffer`, zero-alloc `BorrowedBuffer`, generational `FixedPool[T]`, permission/alignment-checked `MemoryRegion` |
| [HAL](docs/modules/hal.md) | `import embedded.hal` | `embedded.hal` | Exclusive `Pin` claiming, serialized context-checked `Bus`, explicit-lifecycle `Peripheral`, timestamped `Sample` |
| [Drivers](docs/modules/drivers.md) | `import embedded.drivers` | `embedded.drivers` | Versioned temporally bounded `Calibration` (`kernels.units`), verifiable `DeviceInfo`, quality-tagged `Reading`, `Driver` adapter |
| [RTOS](docs/modules/rtos.md) | `import embedded.rtos` | `embedded.rtos` | ISR-context enforcement, bounded `InterruptEvent`, fixed-capacity `StaticQueue[T]`, atomic `EventFlag`, generational `TaskRef`/`TaskTable` |
| [Watchdog](docs/modules/watchdog.md) | `import embedded.watchdog` | `embedded.watchdog` | Monotonic `Heartbeat`, windowed/timeout `Watchdog`, explicit `.unknown` vs `.healthy`/`.degraded`/`.expired` `Health`, `ResetReason` history |
| [Flash](docs/modules/flash.md) | `import embedded.flash` | `embedded.flash` | NOR `FlashGeometry`, erase-before-program `FlashDevice`, `FlashPage`, measured/estimated `WearStats`, non-overlapping `Partition`, CRC32C & fault injection |

> **Why `embedded.staticmem` instead of `embedded.memory`?** Naming the
> static-memory submodule `staticmem/` avoids shadowing the upstream
> `radoxv/memory` module in V's module resolver (where a top-level `memory/`
> directory causes `import memory` inside `embedded` to resolve locally and
> fail). See [docs/architecture.md](docs/architecture.md).

## Honest Boundaries & Limits

- **No implicit hard real-time / WCET certification:** timing checks compare
  monotonic `clock.Instant` against `base.realtime.Deadline` on an explicit
  clock domain. Observed timing never proves worst-case execution time, and
  `Device.is_hard_realtime_certified()` always returns `false`.
- **No safety supervisor claim:** `Watchdog` monitors software heartbeats on a
  monotonic clock and records provider-reported `ResetReason` values;
  `Health.is_safety_supervisor` always returns `false`.
- **No implicit flash atomicity:** NOR flash programming can tear mid-page on
  power loss (`FlashInfo.atomic_write_guaranteed` is always `false`). Callers
  requiring power-loss atomicity must build explicit A/B dual-slot or journaled
  commits with CRC32C verification.
- **No unverified MCU zero-allocation claims:** `StaticBuffer` allocates its
  backing buffer once at construction and performs zero reallocations during
  read/write/append/clear; `BorrowedBuffer` operates over caller-owned storage
  with zero heap allocations. Any hard zero-heap guarantee on target hardware
  must be verified against the compiled binary/FFI boundary.

## Documentation

- [Architecture and import DAG](docs/architecture.md) · [API design](docs/api-design.md)
- [Ownership, lifetime, and concurrency](docs/ownership-lifetime.md) · [Mathematical laws](docs/laws.md)
- [DRIFT contracts](docs/contract.md) · [Testing](docs/testing.md) · [Governance](docs/governance.md) · [Evidence](docs/evidence.md)
- [Release checklist](docs/release.md)

## Verification & Development

Pinned toolchain baselines live in machine-readable files: compiler version in
[`.v-version`](.v-version) (`V 0.5.3`) and [`tools/v-commit`](tools/v-commit),
static policy schema in [`vlint.toml`](vlint.toml), and DRIFT CLI/source pins
in [`tools/drift/cli-version`](tools/drift/cli-version) and
[`tools/drift/revision`](tools/drift/revision) (8 contracts / 64 cases).

Install the pinned runtime dependencies declared in
[`.github/workflows/ci.yml`](.github/workflows/ci.yml) into `~/.vmodules/` or
check them out as sibling directories (`base`, `collections`, `memory`,
`kernels`, `codec`, `tasks`, `storage`).

```sh
make check   # imports, docs and Quick Start, external probe, fmt, vet, tests,
             # ASan/LSan/UBSan, TSan, lint, bridge provenance, DRIFT check/sweep/gate
make package # reproducible source archive and SHA256SUMS in .build/dist
```

[Organization CI](https://github.com/radoxv/.github) runs documentation checks,
native Linux and Windows tests, and Linux sanitizer, external-probe, and
`vlint` checks. The local DRIFT gate is separate from ordinary CI; see
[docs/governance.md](docs/governance.md) and [docs/evidence.md](docs/evidence.md).

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

Released under the [MIT License](LICENSE).
