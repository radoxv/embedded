# API Design Guidelines — `radoxv/embedded`

Concise design rules and review checklist for public APIs in `radoxv/embedded`,
aligned with **V Design Standard 0.2**. Approved behavioural guarantees live in
`.drift/contracts/embedded-*.toml`; this document governs naming, error
contracts, policies, and evolution.

## 1. Core Principles

1. **Native and upstream first.** Prefer V's native `[]u8`, `string`, `?T`,
   `!T`, `IError`, `time.Duration`, and canonical Phase-01..03 upstream
   primitives (`base.errors`, `base.clock`, `base.context`, `base.realtime`,
   `base.resources`, `memory`, `memory.layout`, `kernels.units`,
   `collections.slots`, `collections.queue`, `collections.bitset`, `codec`,
   `tasks.byteio`, `storage.pages`) over parallel abstractions.
2. **One canonical owner per concept.** Do not duplicate `InterruptEvent`,
   `Driver`, `StaticBuffer`, or `Pin` across modules: `embedded.rtos` owns
   `InterruptEvent`, `embedded.drivers` owns `Driver`, `embedded.staticmem`
   owns `StaticBuffer`/`BorrowedBuffer`/`FixedPool`/`MemoryRegion`, and
   `embedded.hal` owns `Pin`/`Bus`/`Peripheral`/`Sample`. Root `embedded`
   provides the `Device` lifecycle, observed `PowerState`, `FixedBuffer` I/O
   facade, and deadline-checked `BoundedReadReport`.
3. **Concrete types and zero-boxing callbacks before interfaces.** Hardware
   and target provider hooks use explicit `(fn_ptr, user_data voidptr)` pairs
   so adapters compile with zero interface-boxing leaks under `-gc none`.
4. **Mechanism over policy.** Never embed hidden defaults. Callers explicitly
   specify `CapabilityState`, `RegionAccess`, `RegionKind`, `PinMode`,
   `BusKind`, `TransferMode`, `CalibrationPolicy`, `ExecutionContext`,
   `OverflowPolicy`, `WaitMode`, `WindowPolicy`, `ExpiryAction`,
   `ProgramPolicy`, `PartitionAccess`, `WearSource`, `PowerState`, capacities,
   timeouts, and clock domains. Zero values and `.unset` enums fail closed.
5. **Honest physical, real-time, and safety semantics.**
   - Unlisted hardware capabilities report `.unknown`, never `.supported`.
   - `Device.is_hard_realtime_certified()` is always `false`.
   - `watchdog.Health.is_safety_supervisor` is always `false`.
   - `flash.FlashInfo.atomic_write_guaranteed` is always `false`.
6. **Error atomicity.** A failing validation or policy check leaves observable
   state unchanged (failed pin claims, failed calibration updates, failed
   windowed early kicks, failed non-erased NOR writes, failed worn-out erases,
   failed power transitions). When an injected hardware fault tears a flash
   page mid-program, the partial write is explicitly surfaced as `err_io_failed`
   and caught by CRC32C verification on read.
7. **Minimal acyclic dependencies.** Depend solely on the Phase-07 allowed
   upstream stack and audited V 0.5.3 `vlib`, verified by
   `python3 tools/check_imports.py`.

## 2. Public Naming Dictionary

Use English identifiers: `snake_case` for functions/fields and `PascalCase` for
types. Avoid vague suffixes (`Manager`, `Helper`, `Service`, `Base`, `Impl`).

| Verb / Name | Meaning in `radoxv/embedded` | Avoid using for |
| --- | --- | --- |
| `new_*` | Construct an explicit-lifetime local resource or validated descriptor (`new_board`, `new_static_buffer`, `new_fixed_pool`, `new_hal`, `new_driver`, `new_static_queue`, `new_watchdog`, `new_flash_memory`) | Opening external hardware sessions implicitly |
| `new_device` / `open` | Construct a capability-checked `Device` or transition a never-closed `Peripheral`/`Driver` to active (`close()` is terminal) | Reopening after terminal close |
| `describe` | Query an explicit `BoardProvider` to obtain a validated `Board` inventory | Guessing host hardware silently |
| `claim_pin` / `claim_peripheral` / `release_*` | Acquire or release exclusive controller ownership of a board pin or peripheral + its pins | Unchecked direct register writes |
| `acquire` / `release` | Check out or return a fixed slot in `FixedPool[T]` via a generational `slots.Handle` | Unbounded heap allocation |
| `transfer` / `read_sample` / `read` | Execute a context-checked bus transfer (`BusTransferResult`), raw HAL sample read, or calibrated sensor reading | Silent retries or uncalibrated fallback |
| `try_push_irq` / `try_pop_irq` | Lock-free, allocation-free SPSC IRQ ring operations returning `IrqStatus` (no mutex, no `IError` box) | Multi-producer concurrent calls |
| `try_push` / `try_pop` / `try_wait` | Non-blocking task-level mutex queue or atomic `EventFlag` attempts | Bare-metal IRQ without masking (`StaticQueue`) |
| `push` / `pop` / `wait` | Task-context-only blocking operations failing closed with `err_isr_not_allowed` on caller-declared `.isr` | ISR handlers |
| `register` / `terminate` | Register or permanently terminate task metadata in `TaskTable` | Spawning OS threads |
| `start` / `stop` / `kick` / `evaluate` | Watchdog lifecycle, heartbeat refresh, and state-advancing deadline evaluation | Read-only status queries |
| `health` | Pure read-only watchdog health inspection without mutating state or firing callbacks | Advancing expiry callbacks |
| `program_page` / `program_aligned` / `erase_sector` | Explicit NOR flash page/aligned programming (requiring erased state) and sector erase (updating wear stats) | Implicit read-modify-write overwrite |
| `request_power_state` | Request a legal power transition via provider callback (or host simulation) with explicit `PowerObservation` provenance | Implicit unverified sleep side effects |
| `append` / `read_into` / `copy_into` | Atomic bounded append or copy into caller-provided destination without allocating output | Partial silent overwrite |
| `close` / `destroy` | Monotonic idempotent teardown (terminal `close()` on hardware/device handles; quiescence required before concurrent `destroy()`) | Implicitly flushing or syncing hardware |

## 3. Absence, Errors, and Cross-Layer Translation

- Use `?T` ONLY for pure total local lookup absence (`Board.find_pin`,
  `Board.find_peripheral`, `Board.pin_at`, `Board.peripheral_at`,
  `Board.capability_at`, `FlashDevice.find_partition`,
  `FlashDevice.partition_at`). Total lookups return `none` on absent ID or
  invalid owner; mutating/validation operations return `err_uninitialized` /
  `err_closed`.
- Use `IrqStatus` (allocation-free enum) for lock-free `SpscIrqRing[T]` so full,
  empty, or closed paths allocate zero bytes under `-gc none`.
- Use `!(T, bool)` for non-blocking task attempts distinguishing empty from
  closed/error (`StaticQueue.try_pop`, `EventFlag.try_wait`).
- Use `!T` with disjoint local codes (`80000..80799`) paired with canonical
  `base.errors.Code` categories via `errors.new_literal(...)` for every
  fallible validation, capability, policy, concurrency, timing, or hardware
  fault operation.
- **Cross-layer translation policy:**
  - Each module translates `base.context` cancellation/deadline into its own
    local codes (`hal`: `80309`/`80310`; `drivers`: `80408`/`80409`; `rtos`:
    `80506`/`80507`; root `embedded`: `80006` canceled / `80012` context
    deadline exceeded, kept strictly distinct from `80005` `err_deadline_missed`).
  - Root `embedded.read_sensor_bounded` propagates driver domain errors
    (`804xx`) unchanged so callers can distinguish calibration/sample faults
    from device-level deadline overruns (`80005`).
- Control flow and tests must discriminate on `errors.code_of(err)` and
  `errors.category_of(err)`, never by parsing diagnostic strings.

## 4. API Review Checklist

- [ ] Native V/`vlib` and Phase-01..03 ecosystem primitives reused before adding new types.
- [ ] Every policy enum has `.unset` as zero value and fails closed; zero-value structs fail closed.
- [ ] ISR-safe `try_*` operations are strictly separated from task-only blocking operations.
- [ ] Non-hard-RT, non-safety-supervisor, and non-atomic-flash limits are explicit in API and docs.
- [ ] Ownership, non-owning views, zero-boxing callbacks, concurrency, and idempotent `close()`/`destroy()` pass `make lsan` (0 leaks), `make tsan` (0 races), and `make lint` (0 diagnostics).
- [ ] Import DAG stays strictly acyclic (`make check-imports`) with zero `vlib` or `radoxv/memory` shadowing.
- [ ] Unit, negative, boundary, fault/corruption, law/oracle tests, module docs, and DRIFT contracts agree.
