# Architecture and Acyclic Import DAG — `radoxv/embedded`

`radoxv/embedded` sits in **Phase 07 (Specialist / Vertical)** of the V6
industrial ecosystem DAG. It provides eight composable, explicit-lifetime
embedded systems and HAL/RTOS interoperability surfaces built over the
published upstream stack — `radoxv/base`, `radoxv/memory`, `radoxv/kernels`,
`radoxv/collections`, `radoxv/codec`, `radoxv/tasks`, and `radoxv/storage` —
plus pinned V 0.5.3 `vlib`, with zero external C SDK dependencies and a
strictly acyclic import DAG.

## 1. Repository Layout & Surface Mapping

Root-level V module layout (`v.mod` with `name: 'embedded'` at repository root
alongside `embedded.v` and seven submodule directories) guarantees identical
import paths (`import embedded`, `import embedded.board`,
`import embedded.staticmem`, `import embedded.hal`, `import embedded.drivers`,
`import embedded.rtos`, `import embedded.watchdog`, `import embedded.flash`)
inside the repository and from external `VMODULES` consumers (verified by
`make ext-probe`).

```text
embedded.v                      # Layer 3: root module `embedded` (Device, PowerState, FixedBuffer, BoundedReadReport, version)
board/                          # Layer 0: `embedded.board` (Board, PinSpec, PeripheralSpec, Capability, BoardProvider)
staticmem/                      # Layer 0: `embedded.staticmem` (V6 `embedded.memory`: StaticBuffer, BorrowedBuffer, FixedPool, MemoryRegion)
watchdog/                       # Layer 0: `embedded.watchdog` (Watchdog, Heartbeat, Health, ResetReason, WatchdogEvent)
flash/                          # Layer 0: `embedded.flash` (FlashDevice, FlashGeometry, FlashPage, WearStats, Partition, FlashLog)
hal/                            # Layer 1: `embedded.hal` (Hal, Pin, Bus, Peripheral, Sample)
rtos/                           # Layer 1: `embedded.rtos` (SpscIrqRing, StaticQueue, EventFlag, InterruptEvent, TaskRef, TaskTable, ReadyQueue, Scheduler)
drivers/                        # Layer 2: `embedded.drivers` (Driver, Calibration, DeviceInfo, Reading, MedianFilter3/5/7/9)
docs/
  architecture.md               # This document
  api-design.md                 # Design Standard 0.2 rules and API review checklist
  ownership-lifetime.md         # GC default & -gc none ownership, zero-boxing callbacks, ISR/task concurrency, error atomicity
  laws.md                       # Mathematical laws and independent oracles per module
  contract.md                   # DRIFT 0.3 assurance boundary and 76-case scenario registry
  testing.md                    # Verification gates (unit, laws, fault/corruption, LSan, TSan, vlint, Windows check, DRIFT)
  governance.md                 # Owner-controlled DRIFT governance activation
  evidence.md                   # Evidence capture and reproducibility
  release.md                    # Release and packaging checklist
  modules/                      # Per-module public API & invariant specs (8 files)
.drift/
  config.toml                   # Area configuration (owner approval required)
  profiles/embedded-api@1.toml  # Typed domain profile
  contracts/embedded-*.toml     # 8 behavioural contracts (76 cases total)
vlint.toml                      # Fail-closed schema v2 policy (gc_none = true, v_version = "0.5.3")
examples/basic/                 # Compilable runnable tour across all 8 surfaces
tools/                          # Dev-only scripts, tools/v-commit, and tools/drift/ (bridge, tests, runners)
```

## 2. Strictly Acyclic DAG (External & Internal)

Production runtime imports flow strictly downward across four internal layers
and are enforced by an explicit per-module allow-list, bare-submodule
rejection, and forbidden-prefix list (`drift_v`, `flow`, `query`, `check`,
`bench`, `observe`, `tensor`, `wire`, `security`, `syncdata`, `search`, `ai`,
`energy`, `iot`, `robotics`, `science`, `geometry`) in
`python3 tools/check_imports.py`:

```text
radoxv/embedded (Phase 07 — Specialist / Vertical):
  Layer 3:  embedded            ──► embedded.{board,drivers,staticmem},
                                    base.{errors,clock,context,realtime,resources},
                                    tasks.byteio, vlib:{time}
  Layer 2:  embedded.drivers    ──► embedded.{board,hal},
                                    base.{errors,clock,context}, kernels.units, vlib:{math}
  Layer 1:  embedded.hal        ──► embedded.board,
                                    base.{errors,clock,context}, collections.slots, tasks.byteio,
                                    vlib:{sync}
            embedded.rtos       ──► base.{errors,clock,context,realtime},
                                    collections.{queue,slots}, memory, vlib:{math.bits,sync,sync.stdatomic,time}
  Layer 0:  embedded.board      ──► base.{errors,realtime}
            embedded.staticmem  ──► base.{errors,resources}, memory, memory.layout,
                                    collections.slots
            embedded.watchdog   ──► base.{errors,clock,realtime}, collections.queue
            embedded.flash      ──► base.errors, codec, collections.bitset, memory, storage.pages, vlib:{sync.stdatomic}

External runtime dependencies (zero cycles; exact tested refs in `.github/workflows/ci.yml`):
  radoxv/storage     ──► radoxv/{tasks,codec,collections,kernels,memory,base}
  radoxv/tasks       ──► radoxv/{collections,memory,base}
  radoxv/codec       ──► radoxv/{kernels,memory,base}
  radoxv/collections ──► radoxv/{memory,base}
  radoxv/kernels     ──► radoxv/{memory,base}
  radoxv/memory      ──► radoxv/base
  radoxv/base        ──► vlib only
```

### Runtime vs Dev Import Separation

| Relation kind | Modules / artifacts | Enters runtime DAG? |
|---|---|---|
| `runtime_import` | Edges shown above (`embedded.*`, `base.*`, `memory*`, `kernels.units`, `collections.*`, `codec`, `tasks.byteio`, `storage.pages`, `math`, `math.bits`, `sync`, `sync.stdatomic`, `time`) | Yes |
| `test_import` | `*_test.v` and `*_laws_test.v` files across root and all 7 submodules | No (test build only) |
| `tool` | `tools/*.py`, `vlint`, `drift`, `tools/drift/bridges/drift_v` | No |
| `concept` | Upstream/downstream ecosystem links (`embedded.power` in `radoxv/energy`, `net.ble`/`net.can` in IoT/Net, `ai.tiny` in AI) | No |

## 3. Disjoint Local Error Code Ranges

To keep numeric error discrimination unambiguous across the V6 stack
(`base` `1000..8999`, `memory` `10000..10999`, `collections`/`kernels`
`20000..21199`, `codec`/`tasks` `30000..30999`, `storage`/`check`/`observe`
`40000..40599`, `flow`/`bench` `50000..50399`, `tensor` `66000..66199`,
`query`/`state` `70000..70199`), `radoxv/embedded` allocates `80000..80799`
(100 codes per module), always paired with canonical `base.errors.Code`
categories via `errors.new_literal(...)`:

| Module | Range | Spec |
| --- | --- | --- |
| `embedded` | `80000..80099` | [docs/modules/embedded.md](modules/embedded.md) |
| `embedded.board` | `80100..80199` | [docs/modules/board.md](modules/board.md) |
| `embedded.staticmem` | `80200..80299` | [docs/modules/staticmem.md](modules/staticmem.md) |
| `embedded.hal` | `80300..80399` | [docs/modules/hal.md](modules/hal.md) |
| `embedded.drivers` | `80400..80499` | [docs/modules/drivers.md](modules/drivers.md) |
| `embedded.rtos` | `80500..80599` | [docs/modules/rtos.md](modules/rtos.md) |
| `embedded.watchdog` | `80600..80699` | [docs/modules/watchdog.md](modules/watchdog.md) |
| `embedded.flash` | `80700..80799` | [docs/modules/flash.md](modules/flash.md) |

## 4. Key Architectural Decisions

### A. Why `embedded.staticmem` Instead of `embedded.memory` (Zero Upstream Shadowing)
The V6 Atlas names the embedded static-memory surface `embedded.memory`. In V
0.5.3, placing a top-level `memory/` directory inside `radoxv/embedded` shadows
the upstream `radoxv/memory` VMODULES dependency: any internal file executing
`import memory` resolves locally and fails with `cannot import 'memory' into a
module with the same name` or missing upstream symbols. Naming the submodule
directory `staticmem/` (`import embedded.staticmem`, `module staticmem`)
eliminates module-resolver shadowing (verified by `make ext-probe`, which
imports both `memory` and `embedded.staticmem` side by side) while accurately
describing its domain (`StaticBuffer`, `BorrowedBuffer`, `FixedPool`,
`MemoryRegion`). This mirrors `storage.wal` (avoiding `vlib/log`) and
`tasks.byteio` (avoiding `vlib/io`).

### B. Progressive Ecosystem Dogfooding (Zero Duplication)
Every cross-cutting concern reuses its canonical upstream owner:
1. **Errors & categories:** `base.errors` (`errors.Code`, `errors.new_literal`,
   `errors.destroy_error`).
2. **Clocks, contexts, deadlines, and budgets:** `base.clock.Instant` /
   `ManualClock`, `base.context.Context`, `base.realtime.ExecutionProfile` /
   `ClockDomain` / `Deadline`, and `base.resources.Limit` / `Budget`.
3. **Alignment, views, and layouts:** `memory.AlignedBuffer[u8]`,
   `memory.View[u8]` / `MutView[u8]`, `memory.AliasPolicy`,
   `memory.is_power_of_two` / `checked_add_u64` / `checked_mul_u64`, and
   `memory.layout.Layout` / `FieldSpec`.
4. **Physical units:** `kernels.units.Unit`, `Dimension`, and `Quantity` for
   calibrated sensor readings in `embedded.drivers`.
5. **Bounded rings, bitsets, and generational handles:** `collections.queue.Ring`,
   `collections.bitset.BitSet`, and `collections.slots.SlotMap` / `Handle`.
6. **CRC32C, durability modes, and fault injection:** `codec.ChecksumPolicy`
   and `storage.pages` (`crc32c`, `DurabilityMode`, `FaultSpec`).
7. **Zero-boxing byte I/O streams:** `tasks.byteio.ReaderRef` / `WriterRef`.

### C. Zero-Boxing Provider Callbacks Under `-gc none`
Hardware and RTOS adapters (`BoardProvider`, `BusProviderFn`,
`PeripheralReadFn`, `DriverReadFn`, `PowerProviderFn`, `ResetCallbackFn`) use
explicit `(fn_ptr, user_data voidptr)` pairs instead of V interfaces or
heap-captured closures, eliminating interface-boxing `memdup` leaks under
`-gc none` (`vlint` `mem-interface-box-leak`).

### D. Separation From `radoxv/energy` (`embedded.power`)
`embedded` owns observed `PowerState` and legal device power transitions
(`active`, `idle`, `low_power`, `sleep`, `off`, `unknown`). Energy metering,
sleep wake-source attribution, and battery state-of-charge estimation
(`embedded.power`) belong to `radoxv/energy` and are explicitly out of scope.
