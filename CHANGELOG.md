# Changelog

All notable changes to `radoxv/embedded` are documented in this file.

## [Unreleased]

## 0.2.0

- **`embedded.drivers` (`AD-70`):** add pure-value, zero-heap fixed comparison-network
  median primitives for odd window sizes `N = 3, 5, 7, 9` (optimal oblivious median
  selection networks with exact comparator counts `3, 7, 13, 19`):
  - Stateless O(1) comparison-network functions `median3/5/7/9_{f64,f32,i64,i32}`
    and bounded-slice helpers `median_{f64,f32,i64,i32}` with fail-closed `NaN`/`Inf`
    and unsupported-window rejection, `-0.0` canonicalization to `+0.0`, and
    overflow-free signed integer comparisons across `min_i32..max_i32` and
    `min_i64..max_i64`.
  - Pure-value bounded sliding-window filters `ScalarMedianFilter` (`f64`),
    `IntMedianFilter` (`i64`), and calibrated `Reading` filters `MedianFilter3`,
    `MedianFilter5`, `MedianFilter7`, and `MedianFilter9` (zero heap allocations,
    no `destroy()`), enforcing exact unit, `source_peripheral_id`, and
    `calibration_version` coherence, explicit `MedianQualityPolicy`
    (`.require_all_good` / `.propagate_worst_quality`), and non-enum-order
    `combine_reading_quality` worst-quality propagation.
  - Add local error codes `err_unsupported_window` (`80414`),
    `err_provenance_mismatch` (`80415`), and `err_window_not_ready` (`80416`).
  - Verify with exhaustive 0-1 principle (`2^3, 2^5, 2^7, 2^9`), exhaustive
    permutations (`3!, 5!, 7!`), randomized reference-sort oracles, `-gc none`
    ASan/LSan/UBSan (0 leaks), and 4 new DRIFT cases in `embedded-drivers.toml`
    (8 contracts / 68 cases).
- **CI & Release:** align upstream `v_deps` pins (`base@v0.2.4`,
  `collections@v0.2.0`, `kernels@v0.3.0`, `codec@v0.2.0`, `tasks@v0.2.0`,
  `storage@v0.1.5`; keeping `memory@v0.2.0`) and enable
  `attach_drift_evidence: true` in `.github/workflows/release.yml`.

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
