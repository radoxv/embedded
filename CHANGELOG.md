# Changelog

All notable changes to `radoxv/embedded` are documented in this file.

## [Unreleased]

## 0.1.1

- **`embedded.flash`:** make `FlashDevice.read_into` genuinely zero-allocation
  on the `FaultKind.corrupt_byte` fault-injection path (eliminating both the
  `v0.1.0` `-gc none` `new_array_from_c_array` leak and the temporary 1-byte
  heap buffer) and add LSan regression tests covering offsets `0`, `page_sz/2`,
  `page_sz-1`, `.one_shot`/`.sticky` lifetimes, `err_corrupt_page`, and
  `dst` atomicity.
- **CI:** enable ThreadSanitizer (`run_tsan: true`) in `.github/workflows/ci.yml`
  and pin `v-library-ci` `v1.0.3` / `v-library-release` `v1.0.2` to their current
  reachable tag commits.
- **DRIFT (`embedded-core`):** decouple `version-parity-and-non-hard-rt-flag`
  from the literal `"0.1.0"` so it verifies parity between `embedded.version`
  and `v.mod`.
- Adopt `vlint` `0.3.4` (`72/72` rules + `--fail-on-warn --check-suppressions`) and align CI dependency pin to `radoxv/storage` `v0.1.4`.

## 0.1.0

- Initial release across all 8 V6 embedded surfaces with explicit lifetimes,
  `-gc none` leak-free verification, and owner-approved DRIFT 0.3 contracts
  (8 contracts / 64 cases):
  - `embedded`: `Device`, observed/simulated `PowerState` transitions with
    `PowerObservation` provenance, `FixedBuffer` bounded I/O (`tasks.byteio` +
    `base.resources.Limit`), and `BoundedReadReport` sampling real monotonic
    read latency via `ctx.clock_source()` under explicit `DeadlinePolicy`.
  - `embedded.board`: explicit target `Board`, `PinSpec`, `PeripheralSpec`,
    tri-state `Capability` (`.unknown` distinct from `.unsupported`), canonical
    peripheral-to-capability mapping, and zero-boxing `BoardProvider`.
  - `embedded.staticmem` (V6 surface `embedded.memory`): aligned `StaticBuffer`,
    zero-alloc `BorrowedBuffer`, generational `FixedPool[T]` with exact
    `free_count()`/`retired()`, and permission/alignment-checked `MemoryRegion`.
  - `embedded.hal`: exclusive controller-wide `Pin` and live single-use
    `PeripheralClaim` binding, protocol-validated mutex-serialized `Bus` with
    short-write-safe `copy_to_bus`, terminal-close `Peripheral`, and `Sample`.
  - `embedded.drivers`: versioned civil-time `Calibration` (`base.clock.Timestamp`
    + `kernels.units`), verifiable `DeviceInfo`, `Reading`, and `Driver`
    composing directly over `hal.Peripheral`.
  - `embedded.rtos`: lock-free allocation-free `SpscIrqRing[T]` (`IrqStatus`),
    mutex-linearized task-level `StaticQueue[T]` with split `rejected_count`/
    `evicted_count`, single-word 64-bit atomic `EventFlag`, and generational
    `TaskRef`/`TaskTable` with permanent retirement.
  - `embedded.watchdog`: monotonic `Heartbeat`, timeout/windowed `Watchdog` with
    `HistoryOverflowPolicy`, read-only `health()`, `ResetReason` tracking, and
    honest `is_safety_supervisor == false`.
  - `embedded.flash`: NOR `FlashGeometry`, erase-before-program `FlashDevice`,
    `program_aligned`, zero-alloc `read_into`, `raw_page_bytes_into`,
    `WearLimitPolicy`/`WearStats`, non-overlapping `Partition`, CRC32C
    integrity, and `storage.pages.FaultSpec` fault injection.
