# Ownership, Lifetime, Concurrency, and Hardware Boundaries — `radoxv/embedded`

This document specifies exact memory ownership under both default GC and
`-gc none`, borrowed view invalidation, callback lifetime rules, ISR vs task
concurrency semantics, and error atomicity across `radoxv/embedded`.

## 1. Ownership & Idempotent Teardown (`-gc none`)

Every owning type follows **single ownership** and implements an **idempotent**
`destroy()` (and `close()` where lifecycle teardown precedes destruction):
calling `destroy()` multiple times on the same variable is a safe no-op and
leaves the struct in its zero (uninitialized, fail-closed) state. Do not call
`destroy()` on shallow value copies of an owning struct.

| Type | Module | Owned resources | Teardown |
| --- | --- | --- | --- |
| `Device` | `embedded` | Cloned `board.Board` | `close()`, `destroy()` |
| `FixedBuffer` | `embedded` | `staticmem.StaticBuffer` | `destroy()` |
| `Board` | `embedded.board` | Cloned strings, `PinSpec`/`PeripheralSpec`/`Capability` slices, cloned `ExecutionProfile` | `destroy()` |
| `StaticBuffer` | `embedded.staticmem` | `memory.AlignedBuffer[u8]` (fixed once at init; zeroizes on `clear()`/`destroy()` when `zero_on_clear`) | `destroy()` |
| `FixedPool[T]` | `embedded.staticmem` | `collections.slots.SlotMap[T]` | `destroy()` |
| `Hal` | `embedded.hal` | Cloned `board.Board`, `slots.SlotMap[PinRecord]`, pin claim/level arrays, `&sync.Mutex` | `destroy()` |
| `Bus` | `embedded.hal` | `&sync.Mutex` | `close()`, `destroy()` |
| `Peripheral` | `embedded.hal` | Lifecycle state + optional `close_fn` invoked at most once | `close()`, `destroy()` |
| `DeviceInfo` | `embedded.drivers` | Cloned `serial` string and `capabilities` slice | `destroy()` |
| `Driver` | `embedded.drivers` | Cloned `DeviceInfo` + optional `close_fn` invoked at most once | `close()`, `destroy()` |
| `StaticQueue[T]` | `embedded.rtos` | `collections.queue.Ring[T]`, `&sync.Mutex` | `close()`, `destroy()` |
| `EventFlag` | `embedded.rtos` | Heap-allocated atomic state (`&EventFlagState`) | `close()`, `destroy()` |
| `TaskTable` | `embedded.rtos` | `collections.slots.SlotMap[TaskRecord]` + owned task names | `destroy()` |
| `ReadyQueue` | `embedded.rtos` | Fixed-capacity priority class and intrusive node slices (0 alloc post-init) | `destroy()` |
| `Scheduler` | `embedded.rtos` | Owned `TaskTable` + `ReadyQueue` (0 alloc on hot dispatch/transition paths) | `destroy()` |
| `Watchdog` | `embedded.watchdog` | `collections.queue.Ring[WatchdogEvent]` | `destroy()` |
| `FlashDevice` | `embedded.flash` | Backing byte buffer, partition table, erase counters, `bitset.BitSet`, page CRC table | `close()`, `destroy()` |
| `FlashPage` | `embedded.flash` | Cloned `data []u8` page buffer | `destroy()` |
| `FlashLog` | `embedded.flash` | Pre-allocated page scratch, live-record ring index, and recovery counters (0 alloc post-init) | `destroy()` |

### Non-Owning Views & Value Types (Zero Heap Ownership)

The following types carry **no `destroy()` method**, hold zero heap ownership,
and perform zero heap allocations on valid operations (fallible methods still
box standard `base.errors` literals on rejection):
- Pure value structs: `Capability`, `MemoryRegion`, `Pin`, `Sample`,
  `Calibration`, `Reading`, `ScalarMedianFilter`, `IntMedianFilter`,
  `MedianFilter3`, `MedianFilter5`, `MedianFilter7`, `MedianFilter9`,
  `InterruptEvent`, `TaskRef`, `SchedulerStats`, `Heartbeat`, `Health`,
  `WatchdogEvent`, `FlashGeometry`, `WearStats`, `FlashInfo`, `LogRecordInfo`,
  `RecoveryReport`, `BoundedReadReport`.
- Non-owning views (valid strictly while the parent owning object remains
  alive and unmutated): `board.PinView`, `board.PeripheralView`,
  `flash.PartitionView`, `staticmem.BorrowedBuffer` (borrows caller-owned
  `[]u8`), `memory.View[u8]` / `memory.MutView[u8]`, and `FlashPage.data_view()`.

### Error Teardown Under `-gc none`

All `embedded` errors are constructed with `base.errors.new_literal(...)`
(zero heap message/field allocation; only the `IError` box). Callers catching
any `IError` under `-gc none` must release it via `errors.destroy_error(err)`
(never ignore errors or call `err.free()` blindly on structured wrapped causes).

## 2. Callback Lifetime Contract (Zero Boxing)

Provider callbacks (`BoardProviderFn`, `BusProviderFn`, `PeripheralReadFn`,
`PeripheralCloseFn`, `DriverReadFn`, `DriverCloseFn`, `PowerProviderFn`,
`ResetCallbackFn`) take an opaque borrowed `user_data voidptr`. The caller
retains ownership of the object referenced by `user_data` and **must ensure it
outlives** the `BoardProvider`, `Bus`, `Peripheral`, `Driver`, `Device`, or
`Watchdog` referencing it (or destroy the referencing object before freeing
`user_data`). Passing `nil` for mandatory function pointers fails closed at
construction.

## 3. Concurrency, ISR Boundaries & Quiescence Teardown Rules

- **Single-owner (not thread-safe, externally synchronize if shared):**
  `Board`, `StaticBuffer`, `BorrowedBuffer`, `FixedPool[T]`, `Peripheral`,
  `Driver`, `TaskTable`, `ReadyQueue`, `Scheduler`, `Watchdog`, `FlashDevice`,
  `FlashLog`, `Device`, `FixedBuffer`.
- **Non-owning payload restriction on generic containers:** `FixedPool[T]`,
  `StaticQueue[T]`, and `SpscIrqRing[T]` treat `T` as a trivially copyable,
  non-owning value type (just like `memory.Pool[T]` and
  `collections.queue.Ring[T]`). They do not invoke inner destructors on
  eviction, overwrite, or `destroy()`.
- **Thread-safe & lock-free concurrency:**
  - `hal.Hal`: serializes pin and peripheral claims, releases, and host-simulated
    GPIO access via an internal mutex within one `Hal` controller instance
    (one `Hal` controller per physical board; cross-process hardware arbitration
    is external).
  - `hal.Bus`: serializes `transfer` calls, `close()`, and counters via an
    internal mutex on one `Bus` constructed from an exclusive `PeripheralClaim`.
  - `rtos.SpscIrqRing[T]`: genuinely lock-free and allocation-free (post-init)
    returning `IrqStatus` (no mutexes, no `IError` box allocations); requires
    strictly **1 producer / 1 consumer** topology and target 64-bit atomic
    load/store support.
  - `rtos.StaticQueue[T]`: mutex-synchronized, task-level thread-safe bounded
    queue with a single mutex linearization point for `try_push`, `try_pop`,
    `push`, `pop`, `close()`, and all getters. **Not** bare-metal IRQ-reentrant
    without target IRQ masking.
  - `rtos.EventFlag`: lock-free single-word 64-bit atomic CAS loops packing
    user bits `0..62` and `event_flag_closed_bit` (bit 63) into one word
    (requires target 64-bit atomic CAS); atomic check-and-clear guarantees at
    most one concurrent waiter consumes a cleared bitmask.
  - `rtos.ExecutionContext` is a caller-declared cooperative guard (host OS
    cannot read hardware IPSR registers).
- **Quiescence teardown rule (mandatory for all concurrent types):**
  For `Hal`, `Bus`, `SpscIrqRing[T]`, `StaticQueue[T]`, and `EventFlag`, callers
  **must** follow: **stop producers/ISRs → `close()` → drain/join all concurrent
  threads → exclusive `destroy()`**. Never call `destroy()` while another thread
  or ISR may still access the owner.
- **No hidden background threads:** no module in `radoxv/embedded` spawns
  background timers or polling threads. Blocking waits in `rtos` poll
  cooperatively at the caller-supplied `poll_interval_ns` while checking
  `base.context.Context` cancellation and deadlines.

## 4. V 0.5.3 `-gc none` Implementation Rules

To guarantee 0 leaks under `make lsan`:
- Isolate narrow-scalar Result unwraps (`!bool`, `!u8`, `!u16`, `!u32`) —
  including generic `FixedPool[u32].get()`/`.release()` returning `!u32` —
  from functions owning stack structs (`vlang/v#33658`). Prefer 64-bit value
  payloads (`u64`/structs) or isolated non-Result helpers under `-gc none`.
- Provider callbacks should return static-literal `base.errors.new_literal(...)`
  or `base.errors.StructuredError` values so boundary error teardown via
  `errors.destroy_error(err)` frees every allocation cleanly under `-gc none`
  (avoid returning dynamically formatted V `error('...')` strings from C/callback
  providers).
- Config structs accept explicit borrowed pointers (`&realtime.ExecutionProfile`,
  `&drivers.DeviceInfo`, `&board.Board`) and deep-clone all owned strings and
  nested slices with rollback `mut ok := false; defer { if !ok { ... } }` so
  callers can destroy inputs immediately after construction.
- Verify every view/clone method (`StaticBuffer.as_view`, `Board.clone`,
  `DeviceInfo.clone`) directly under `make lsan` (0 leaks); never assume
  escape analysis from a compile check alone.
- Pre-size all dynamic slices (`cap: n`) and avoid `<<` growth past `cap`.

## 5. Error Atomicity & Honest Non-Atomic Boundaries

- Every validation failure, capability denial, pin/peripheral conflict, expired
  calibration rejection, worn-out sector erase rejection, or illegal power
  transition leaves observable primary state unchanged.
- **Watchdog diagnostic refinement:** on `err_early_kick`, deadline, health
  status, and accepted heartbeat sequence remain unchanged; diagnostic counters
  (`early_kick_count`) and bounded event history record the rejected event.
- **Power provider uncertainty:** if `PowerProviderFn` returns an error after
  an attempted hardware transition, `Device` transitions observed state to
  `.unknown` (honest uncertain hardware completion) and returns
  `err_provider_failed`.
- **Non-atomic flash disclosure:** when `FlashDevice.program_page` encounters
  an injected `pages.FaultKind.torn_write` fault, it intentionally writes the
  configured prefix `torn_bytes`, invalidates the page checksum in its
  out-of-band CRC side table, and returns `err_io_failed` so crash/corruption
  tests observe real non-atomic partial writes (`raw_page_bytes_into` vs
  `read_page`).
