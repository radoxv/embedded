# embedded

[![CI](https://img.shields.io/github/actions/workflow/status/radoxv/embedded/ci.yml?branch=main&label=CI&style=flat-square)](https://github.com/radoxv/embedded/actions/workflows/ci.yml)
![V 0.5.3](https://img.shields.io/badge/V-0.5.3-5D87BF?style=flat-square)
[![License: MIT](https://img.shields.io/badge/license-MIT-455A64?style=flat-square)](LICENSE)
[![Sponsor](https://img.shields.io/badge/sponsor-rad--ox-EA4AAA?style=flat-square&logo=githubsponsors)](https://github.com/sponsors/rad-ox)

Embedded systems and HAL/RTOS interoperability primitives for V: target board
inventories, static/fixed-pool buffers, capability-checked HAL, calibrated
sensor drivers, SPSC IRQ rings and RTOS queues, software heartbeat watchdogs,
and NOR flash geometry/wear tracking.

- **Explicit ownership:** devices, boards, pools, HAL handles, queues, watchdogs, and flash instances clean up idempotently via `close()`/`destroy()`; borrowed views never free memory.
- **No silent hardware assumptions:** capabilities distinguish `.unknown` from `.unsupported`, ISR vs task contexts are checked explicitly, and `.unset` policies fail closed.
- **GC and `-gc none`:** built over `base`, `memory`, `kernels`, `collections`, `codec`, `tasks`, and `storage`; Linux CI checks 0 leaks under ASan/LSan/UBSan.

## Installation

Add `embedded` and its direct dependencies to your `v.mod` (exact tested refs live in [`.github/workflows/ci.yml`](.github/workflows/ci.yml)):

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

For verified multi-module installation from pinned release tarballs, see the
[organization distribution guide](https://github.com/radoxv/.github/blob/main/README.md#ecosystem-bill-of-materials-bom-and-clean-room-smoke-test)
([`ecosystem/versions.json`](https://github.com/radoxv/.github/blob/main/ecosystem/versions.json)
and [`tools/bootstrap_vmodules.py`](https://github.com/radoxv/.github/blob/main/tools/bootstrap_vmodules.py)).

## Quick Start

Start a windowed monotonic `Watchdog` on a `ManualClock`, kick it within the
allowed interval, and check its health status:

```v
module main

import base.clock
import base.errors
import embedded.watchdog
import time

fn run() ! {
	wall := clock.parse('2026-01-01T00:00:00Z')!
	mut clk := clock.new_manual_clock(wall, 1_000_000)!
	defer {
		clk.destroy()
	}
	t0 := clk.monotonic_now()!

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
	clk.advance(1 * time.millisecond)!
	t1 := clk.monotonic_now()!
	_ = wdg.kick(t1, 1)!
	health := wdg.health(t1)!
	assert health.status == .healthy && !health.is_safety_supervisor
}

fn main() {
	run() or {
		errors.destroy_error(err)
		eprintln('embedded quick start failed')
		exit(1)
	}
}
```

See [`examples/basic/main.v`](examples/basic/main.v) for all 8 modules (board
profiles, HAL pin claiming, calibrated sensor drivers, RTOS queues, and NOR
flash fault injection, verified leak-free with `make lsan`).

## Modules

`embedded.staticmem` avoids shadowing `radoxv/memory` in V's module resolver.

| Module | Import | Summary |
| :--- | :--- | :--- |
| [Embedded](docs/modules/embedded.md) | `import embedded` | `Device`, `PowerState` transitions, `FixedBuffer`, deadline-checked `BoundedReadReport` |
| [Board](docs/modules/board.md) | `import embedded.board` | `Board`, `PinSpec`, `PeripheralSpec`, tri-state `Capability`, `BoardProvider` |
| [StaticMem](docs/modules/staticmem.md) | `import embedded.staticmem` | Fixed-capacity `StaticBuffer`, zero-alloc `BorrowedBuffer`, `FixedPool[T]`, `MemoryRegion` |
| [HAL](docs/modules/hal.md) | `import embedded.hal` | Exclusive `Pin` claims, serialized `Bus`, `Peripheral`, timestamped `Sample` |
| [Drivers](docs/modules/drivers.md) | `import embedded.drivers` | Temporally bounded `Calibration` (`kernels.units`), `DeviceInfo`, `Reading`, `Driver`, and zero-alloc fixed comparison-network median filters (`N = 3, 5, 7, 9`) |
| [RTOS](docs/modules/rtos.md) | `import embedded.rtos` | ISR-context guards, `SpscIrqRing[T]`, `StaticQueue[T]`, atomic `EventFlag`, `TaskTable`, O(1) priority-bitmap `ReadyQueue`, deterministic `Scheduler` |
| [Watchdog](docs/modules/watchdog.md) | `import embedded.watchdog` | Monotonic `Heartbeat`, windowed/timeout `Watchdog`, `Health`, `ResetReason` history |
| [Flash](docs/modules/flash.md) | `import embedded.flash` | NOR `FlashGeometry`, erase-before-program `FlashDevice`, `WearStats`/`partition_wear_stats`, `PartitionSpec`/`PartitionView`, wear-leveled circular `FlashLog`, fault injection |

## Scope & Limits

- **Not hard real-time or WCET-certified:** deadline checks compare monotonic timestamps without proving worst-case execution time (`Device.is_hard_realtime_certified()` is always `false`).
- **Software watchdog, not a hardware safety supervisor:** `watchdog.Health.is_safety_supervisor` is always `false`.
- **No atomic raw NOR flash writes:** `FlashDevice` tracks wear and models torn power-loss writes (`atomic_write_guaranteed == false`); `FlashLog` layers in-band per-record CRC32C, torn-write tail recovery, and circular sector wear leveling over `>= 2` sectors without claiming hardware power-loss atomicity on individual page programs.
- **Target MCU zero-heap claims:** `StaticBuffer` allocates once at construction and `BorrowedBuffer` uses caller storage; strict zero-heap guarantees on MCU hardware require binary/FFI verification. `SpscIrqRing[T]` is lock-free only for 1 producer / 1 consumer on 64-bit-atomic targets; `StaticQueue[T]` is mutex-backed for task threads.

## Documentation

- [Architecture & Import DAG](docs/architecture.md) · [API Design](docs/api-design.md)
- [Ownership, Lifetime & Concurrency](docs/ownership-lifetime.md) · [Mathematical Laws](docs/laws.md)
- [Behaviour Contracts (DRIFT)](docs/contract.md) · [Testing](docs/testing.md) · [Governance](docs/governance.md) · [Evidence](docs/evidence.md) · [Release Checklist](docs/release.md)

## Verification & Development

Pins live in [`.v-version`](.v-version), [`tools/v-commit`](tools/v-commit),
[`vlint.toml`](vlint.toml), [`tools/drift/cli-version`](tools/drift/cli-version),
and [`.github/workflows/ci.yml`](.github/workflows/ci.yml) (8 contracts / 76
cases, owner-governed under DRIFT). Install dependencies in `~/.vmodules` or as sibling
checkouts.

```sh
V_C_ERROR_BUG_REPORT_DISABLED=1 make check   # full local verification gate (includes lsan + local tsan)
make package                                  # reproducible source archive and SHA256SUMS in .build/dist
```

<details>
<summary>Individual verification targets</summary>

`make check-imports`, `make check-docs`, `make ext-probe`, `make fmt`, `make vet`, `make test`, `make lsan`, `make tsan`, `make lint`, `make bridge-provenance`, `make drift-check`, `make drift-sweep`, and `make drift-gate`.

</details>

Shared CI in [`radoxv/.github`](https://github.com/radoxv/.github) runs docs
checks, native Linux/Windows tests, Linux ASan/LSan/UBSan checks, `vlint`, and
DRIFT schema validation (TSan runs locally via `make tsan`). The mutation-backed
DRIFT gate runs locally and on protected releases.

## Community & Support

- [Contributing](https://github.com/radoxv/.github/blob/main/CONTRIBUTING.md) · [Code of Conduct](https://github.com/radoxv/.github/blob/main/CODE_OF_CONDUCT.md)
- [Support](https://github.com/radoxv/.github/blob/main/SUPPORT.md) · [Security reporting](.github/SECURITY.md) · [Changelog](CHANGELOG.md)
- Sponsor development on GitHub Sponsors: [rad-ox](https://github.com/sponsors/rad-ox)

## License

MIT — see [`LICENSE`](LICENSE).
