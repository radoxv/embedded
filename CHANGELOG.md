# Changelog

All notable changes to `radoxv/embedded` are documented in this file.

## 0.3.1
- **`embedded.hal`:** tighten fail-closed capability and transfer validation:
  enforce canonical board capability gating in `Hal.claim_pin`
  (`err_unsupported_capability` when the board capability for the requested
  `PinFunction` is `.unknown` or `.unsupported`), cap `max_transfer_bytes` at
  `max_int - 64` in `new_bus`, widen `res.tx_bytes`/`res.rx_bytes` to `u64`
  before addition and saturate `tx_count`/`bytes_moved` at `max_u64` in
  `Bus.transfer`, validate closed bus / non-zero UART address / context state /
  `TransferProgress` headroom in `Bus.copy_to_bus` before consuming bytes from
  `reader` (including on empty/EOF readers), clarify `release_peripheral`
  adapter teardown order, and harden concurrent HAL worker tests with exact
  attempt conservation (`wins + busy == 100`, `unexpected == 0`) and guaranteed
  worker joins.
- **`embedded.watchdog`:** guard `Watchdog.kick` against `u64` heartbeat sequence
  wraparound at `max_u64` (atomic `err_overflow` without mutating deadline or
  history) and tighten negative test assertions.
- **`embedded.flash`:** guard `FlashDevice.erase_sector` against `u64` wear-counter
  wraparound under `WearLimitPolicy.warn_only` (atomic `err_overflow`), saturate
  `total_erases` aggregation at `max_u64` in `wear_stats()` / `partition_wear_stats()`,
  preserve `pending_rotate_sync` when a dirty final-page tear advances across a
  sector boundary under `.sync_on_sector_rotate`, select the least-worn partial
  sector during empty-log `FlashLog.recover()`, explicitly destroy any caught
  `BitSet.test` errors under `-gc none`, and add `max_u64` sequence saturation,
  dirty boundary sync, and wear-skew recovery tests.
- **`embedded.rtos`:** fix `SpscIrqRing.len()` to use modular `u64` subtraction
  across `2^64` counter rollover, add non-zero base priority bitmap word-boundary /
  single-class `ReadyQueue`/`Scheduler` boundary tests, and add concurrent TSan
  tests for `StaticQueue` `.drop_oldest` uniqueness/conservation and `EventFlag`
  `.all_bits` CAS.

## 0.3.0

- **`embedded.rtos` (`AD-68`):** add zero-allocation-after-init O(1)
  priority-bitmap `ReadyQueue` and deterministic fixed-priority `Scheduler`:
  - Fixed-capacity `ReadyQueue` supporting `1..256` priority classes via `1..4`
    `u64` bitmap words + summary word (`math.bits.trailing_zeros_64` /
    `leading_zeros_64` invoked strictly on non-zero words) and intrusive
    array-indexed doubly-linked per-class FIFO queues keyed by
    `TaskRef.handle.index()`, with explicit `PriorityOrder`
    (`.lowest_value_first` / `.highest_value_first`, `.unset` fail-closed),
    unique membership (`err_already_queued` `80513`), priority bounds
    (`err_priority_out_of_range` `80514`), and O(1) exact generational-handle
    `remove(ref)`.
  - Deterministic `Scheduler` coupling `TaskTable` and `ReadyQueue` under
    explicit `PreemptionPolicy` (`.cooperative` / `.preemptive`) with
    `dispatch_next()`, `yield_current()`, `should_preempt()`, `transition()`,
    `terminate()`, and `stats()` — preserving `SCHED_FIFO` head order on
    preemption, FIFO tail rotation on yield, and O(1) removal on state
    transitions/termination so stale `TaskRef` handles never linger.
  - Verified with 10,000-op randomized differential oracles across 64 and 256
    priority levels, white-box bitmap/list invariants, `-gc none` ASan/LSan/UBSan
    (0 leaks), ThreadSanitizer (`make tsan`, 0 races), and 4 new DRIFT cases in
    `embedded-rtos.toml`.
- **`embedded.flash` (`AD-69`):** add wear-leveled circular append-only
  `FlashLog` and per-partition `FlashDevice.partition_wear_stats(part_id)`:
  - Self-framed 1-record-per-page layout (28-byte overhead: magic, version,
    monotonic `seq >= 1`, `payload_len`, zero padding, RFC 3720 CRC32C via
    `storage.pages.crc32c` / `kernels.bits.crc32c` bound to `partition_id`, and
    trailing `commit_magic` ending in `0x43 != 0xff`), ensuring torn writes on
    page `k` never invalidate previously committed records on pages `0..k - 1`.
  - Zero-allocation-after-init on successful `append()`, `recover()`,
    `read_at_into()`, `read_latest_into()`, and `read_by_seq_into()` over
    `raw_page_bytes_into`, error-atomic shadow-buffer `recover()`, per-device
    instance-ID binding (`err_device_mismatch` `80717`), pre-erase latest-record
    integrity check, pre-program clean-page verification, explicit
    `LogSyncPolicy` (`.no_sync`, `.sync_on_append`, `.sync_on_sector_rotate`
    with persistent pending-sync tracking across sector completions and
    rotations) and `is_sync_uncertain()` cleared only by a successful `sync()`,
    and local error codes `err_record_too_large` (`80714`),
    `err_record_not_found` (`80715`), `err_log_empty` (`80716`), and
    `err_device_mismatch` (`80717`).
  - Verified with 500-rotation wear-leveling oracles (`max - min <= 1` sector
    skew across `S = 4, 16, 32`), prefix-tear torn-write recovery across
    `0..=page_size` byte offsets under both `.strict_erased_only` and
    `.nor_bit_clear_only` (burning `next_seq` / reconciling full-page faults
    without duplicate sequences), exhaustive raw bit-flip and legal NOR `1->0`
    bit-clear corruption oracles, persistent operation-prefix crash oracles
    (`S = 2, P = 1`), `-gc none` ASan/LSan/UBSan (0 leaks), and 4 new DRIFT
    cases in `embedded-flash.toml` (8 contracts / 76 cases total).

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

## [Unreleased]

- Require 65% line coverage per executable library source file in Linux CI.


- **Tooling (`vlint.toml`):** enable `vlint 0.3.6` rules `mem-spawn-stack-addr-leak = "error"` (`vlang/v#35004`) and `mem-uninit-voidptr-hazard = "warn"` (76/76 rules).
- **CI (`v_deps`):** sync pinned dependency refs to v0.2.2 (storage).
