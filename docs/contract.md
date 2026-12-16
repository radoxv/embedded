# Behaviour Contracts and DRIFT Assurance — `radoxv/embedded`

DRIFT schema `0.3` is the sole authoritative behavioural contract in
`radoxv/embedded`. README, module specifications, and code comments explain the
API but never override approved contracts in `.drift/contracts/embedded-*.toml`.

## 1. Assurance Perimeter

- **Area config:** [`.drift/config.toml`](../.drift/config.toml) (`core@1`,
  `proof = "verified"`, owner approval required).
- **Typed profile:** [`.drift/profiles/embedded-api@1.toml`](../.drift/profiles/embedded-api@1.toml).
- **Vendored V bridge:** `tools/drift/bridges/drift_v/` verified by
  `make bridge-provenance` (`PROVENANCE.sha256`).
- **Scope:** 8 contracts / 76 cases (8 cases per module; 12 cases each for
  `embedded.drivers`, `embedded.rtos`, and `embedded.flash`), each bound to its
  production code via `[bind].code` (verified by `make drift-sweep`) and tested
  under `-W -gc none` with assertion-mutant verification (`make drift-gate`).

## 2. Claim Limits

- `verified` means every case in the approved contract was observed against the
  actual implementation through the V bridge and satisfied its `then` predicates
  with fresh provenance — it is **not** a universal correctness proof or formal
  verification.
- `killed` measures sensitivity of the bridge assertions to contract assertion
  mutants (`drift mutants`), not full implementation mutation score.
- Local `make drift-gate` does not replace owner-controlled protected CI or
  signed release acceptance (see [docs/governance.md](governance.md)).

## 3. Contract & Scenario Registry (8 Contracts / 76 Cases)

Every case below binds concrete setup (`when.*`) and named output slot semantics
(`then.*`) so owner contract review does not depend on interpreting opaque
integers.

### `embedded-core.toml` (`embedded`, 8 cases)
- `version-parity-and-non-hard-rt-flag`: `text_output="matches_vmod"` (verifying `embedded.version` equals `v.mod` `version`), `bool_output=dev.is_valid()`, `bool_secondary=dev.is_hard_realtime_certified()` (`false`).
- `power-transition-provider-vs-simulated-provenance`: transitions `active -> sleep -> active` with provider callback; `text_output="provider_observed:sleep->active"`, `int_output=2` (provider invocation count).
- `power-transition-illegal-rejected-atomically`: attempts illegal `off -> sleep`; returns `80004` (`conflict`), `text_output="off"` (unchanged state).
- `power-sleep-requires-board-capability-and-provider-fail-marks-unknown`: requests `.sleep` on board lacking `.low_power_sleep` (`80008` `unsupported`), then triggers failing `power_fn` on sleep-capable board (`int_output=80009`, `text_output="unknown"`).
- `bounded-read-measures-provider-latency-and-report-overrun`: provider advances `ManualClock` by `2_000_000 ns` (`budget=5_000_000 ns` -> `int_output=elapsed_ns=2_000_000`, `bool_output=deadline_met=true`, `bool_secondary=is_hard_realtime_certified=false`), then advances `7_000_000 ns` under `.report_overrun` (`int_secondary=overrun_ns=2_000_000`).
- `bounded-read-fail-on-miss-rejects-overrun`: provider advances `3_000_000 ns` against `budget=1_000_000 ns` under `.fail_on_miss` -> `80005` (`timeout`).
- `fixed-buffer-enforces-io-limit-atomically`: `max_io_bytes=8`, appends 4 bytes then attempts 12 bytes -> `80007` (`limit_exceeded`), `int_output=4` (buffer length preserved).
- `device-closed-zero-value-and-unset-fail-closed`: closed device returns `80003` (`closed`), zero-value device returns `int_output=80002`, `.unset` initial power returns `int_secondary=80001`.

### `embedded-board.toml` (`embedded.board`, 8 cases)
- `board-valid-inventory-and-lookup`: constructs `"eval-m4"` with 2 pins and 1 peripheral (`text_output="eval-m4"`, `int_output=pin_count=2`, `int_secondary=peripheral_count=1`, `bool_output=supports(.adc)=true`).
- `undeclared-capability-resolves-to-unknown`: queries undeclared `.can` -> `require_capability` returns `80108` (`unsupported`), `text_output="unknown"`, `bool_output=supports(.can)=false`.
- `duplicate-pin-id-rejected`: duplicate pin ID -> `80103` (`conflict`).
- `duplicate-peripheral-or-capability-rejected`: duplicate peripheral ID (`80104`), duplicate capability kind (`int_output=80105`).
- `dangling-peripheral-pin-ref-rejected`: peripheral references undeclared pin `99` -> `80106` (`not_found`).
- `contradictory-dma-capability-rejected`: `dma_capable: true` while `.dma` is `.unsupported` -> `80101` (`invalid_input`).
- `pin-claim-validation-rejects-unsupported-function`: `validate_pin_claim` with unsupported `PinFunction` -> `80107` (`unsupported`).
- `board-provider-and-zero-value-fail-closed`: zero-value `BoardProvider` -> `80102`, nil `BoardProviderFn` -> `int_output=80101`, valid provider returns valid board (`bool_output=true`).

### `embedded-staticmem.toml` (`embedded.staticmem`, 8 cases)
- `static-buffer-aligned-append-read-and-clear`: 32B cap / 16B align, appends `"hello"`, reads back `"hello"` (`int_output=5`), `clear()` wipes (`int_secondary=len=0`, `bool_output=aligned`).
- `static-buffer-full-rejects-atomically`: 8B cap, appends `"abcd"` then `"12345"` -> `80204` (`limit_exceeded`), `int_output=4`, `text_output="abcd"` (unchanged).
- `borrowed-buffer-bounds-enforced-zero-alloc`: 6B stack slice, appends `"xyz"` then `"1234"` -> `80204` (`limit_exceeded`), `int_output=3`, `text_output="xyz"`.
- `memory-region-permission-and-alignment-enforced`: `.read_only` region rejects `.read_write` (`80205` `unsupported`) and misaligned offset (`int_output=80206`).
- `memory-region-overlap-and-subregion-checked`: subregion size `int_output=256`, overlapping sibling `bool_output=true`, touching non-overlapping sibling `bool_secondary=false`.
- `fixed-pool-exhaustion-and-capacity-one-retirement`: capacity=1, `max_generation=1`, `.retire_slot`: acquire + release retires slot, next acquire fails `80207` (`limit_exceeded`), `int_output=len=0`, `int_secondary=available=0`, `int_tertiary=retired=1`, `bool_output=is_full=true`.
- `fixed-pool-stale-and-cross-pool-handles-rejected`: released handle -> `80208` (`conflict`), cross-pool handle -> `int_output=80209`.
- `staticmem-zero-value-and-unset-fail-closed`: zero-value `StaticBuffer` -> `80202`, `.unset` `RegionAccess` -> `int_output=80201`.

### `embedded-hal.toml` (`embedded.hal`, 8 cases)
- `pin-exclusive-claim-and-peripheral-pin-conflict-rejected`: double `claim_pin` -> `80304` (`conflict`); claiming same peripheral twice -> `int_output=80316`; claiming pin owned by claimed peripheral -> `int_secondary=80304`.
- `pin-input-write-denied-and-release-invalidates`: writing input pin -> `80306` (`unsupported`); reading released pin -> `int_output=80305`, `int_secondary=claimed_count=0`.
- `bus-protocol-mode-matrix-and-i2c-full-duplex-rejected`: I²C `.full_duplex` rejected (`80306` `unsupported`), `bool_output=is_transfer_mode_allowed(.spi, .full_duplex)=true`, `bool_secondary=is_transfer_mode_allowed(.i2c, .full_duplex)=false`.
- `bus-transfer-ok-and-max-bytes-enforced`: `max_transfer_bytes=4`, `"ping"` succeeds (`int_output=4`, `int_secondary=transfer_count=1`, `text_output="ping"`), `"toolong"` fails `80308`.
- `bus-canceled-context-rejected-before-provider`: canceled `Context` fails `80309` (`canceled`) with `int_output=provider_calls=0`.
- `peripheral-terminal-close-rejects-reopen-and-read`: open+read yields `int_output=raw_value=420`, close invokes `close_fn` once (`int_secondary=1`), read after close -> `80303`, reopen after close -> `int_tertiary=80303`.
- `bus-requires-supported-board-capability`: creating SPI bus on board without `.spi` -> `80307` (`unsupported`).
- `hal-zero-value-and-unset-fail-closed`: zero-value `Hal` -> `80302`, `.unset` `PinMode` -> `int_output=80301`.

### `embedded-drivers.toml` (`embedded.drivers`, 12 cases)
- `calibrated-reading-good-with-provenance-and-value`: `raw=2535`, `scale=0.01`, `offset=0.0` -> `int_output=raw=2535`, `int_secondary=cal_version=1`, `int_tertiary=scaled_centi=2535`, `text_output="good:25.35"`.
- `expired-calibration-rejected-under-strict-policy`: civil `now > valid_until` under `.require_valid_calibration` -> `80405` (`timeout`).
- `expired-degraded-and-raw-uncalibrated-scalar-unit`: expired under `.allow_expired_degraded` (`int_output=cal_version=1`) + uncalibrated under `.raw_uncalibrated` (`bool_output=unit_is_scalar=true`), `text_output="degraded_expired_calibration|degraded_uncalibrated"`.
- `calibration-saturation-stale-and-inexact-raw-rejected`: `raw=50000` clamps to `int_output=125` (`"saturated"`), stale HAL sample tags `"stale"`, inexact `raw=2^53+1` fails `80411` (`corrupt`), `text_output="saturated|stale"`.
- `unit-dimension-mismatch-rejected-atomically`: installing pressure calibration on temperature driver fails `80407` preserving `int_output=cal_version=1`.
- `driver-missing-board-capability-rejected`: driver requiring undeclared board capability fails `80413`.
- `calibration-invalid-timestamp-rejected`: unset `clock.Timestamp{}` fails `80406`.
- `driver-terminal-close-zero-value-and-unset-fail-closed`: read on closed driver -> `80403`, zero-value driver -> `int_output=80402`, `.unset` policy -> `int_secondary=80401`, reopen after close -> `int_tertiary=80403`.
- `median-network-fixed-sizes-and-extremes`: computes comparison-network medians across `N = 3, 5, 7, 9` (`items=[8, 7, 6, 5]`), verifies exact comparator counts `3|7|13|19` (`int_output=3`, `int_secondary=7`, `int_tertiary=19`), overflow-free `min_i64`/`max_i64`/`min_i32`/`max_i32` (`bool_output=true`), and `-0.0` canonicalization (`bool_secondary=true`).
- `median-network-rejects-nonfinite-and-unsupported-window`: rejects `NaN` (`int_output=80411`), `+Inf` (`int_secondary=80411`), zero-value filter (`int_tertiary=80402`), `.unset` window (`bool_output=true`), and unsupported length `4` (`80414` `invalid_input`).
- `median-filter-reading-sliding-window-and-quality-policy`: verifies warmup `80416` (`int_secondary`), atomic `.require_all_good` rejection `80411` (`int_tertiary`, `bool_output=true`), and `MedianFilter5` `.propagate_worst_quality` median (`int_output=2000`) propagating `"saturated|stale|degraded_expired_calibration"` (`bool_secondary=true`, never `.good`).
- `median-filter-reading-rejects-unit-and-provenance-mismatch-atomically`: rejects Kelvin offset mismatch (`int_output=80407`), peripheral mismatch (`int_secondary=80415`), calibration version mismatch (`int_tertiary=80415`), and Pascal dimension mismatch (`80407` `invalid_input`), leaving prior median intact (`bool_output=true`, `text_output="preserved:2500"`).

### `embedded-rtos.toml` (`embedded.rtos`, 12 cases)
- `spsc-irq-ring-lockfree-fifo-full-and-closed-drain`: cap=2, pushes `[10, 20]`, 3rd push returns `.full`, `close()`, drains `[10, 20]` then returns `.closed` (`text_output="full|closed"`, `items=[10, 20]`).
- `static-queue-drop-oldest-and-reject-new-split-counters`: cap=2, verifies `int_output=rejected_count=1` on `.reject_new` and `int_secondary=evicted_count=1` with `items=[20, 30]` on `.drop_oldest`.
- `static-queue-closed-drains-fifo-then-errors`: cap=2, pushes `[1, 2]`, closes (new push fails `int_output=80503`), drains `items=[1, 2]`, next pop fails `80503` (`closed`).
- `isr-context-rejects-blocking-push-pop-wait`: `.isr` on `StaticQueue.push` (`80505`), `StaticQueue.pop` (`int_output=80505`), `EventFlag.wait` (`int_secondary=80505`).
- `event-flag-single-word-atomic-match-clear-and-bit63-rejected`: sets bits `0b11` (`int_output=3`), `try_wait(all_bits, clear=true)` returns `bool_output=true` and clears to `int_secondary=0`, second wait returns `bool_secondary=false`, setting bit 63 fails `80501`.
- `event-flag-wait-deadline-exceeded`: `wait` with expired manual-clock context fails `80507` (`timeout`).
- `task-table-permanent-retire-and-stale-ref-rejected`: registers task, transitions to `"running"` (`text_output`), terminates (`int_output=active_count=0`), stale ref fails `80508` (`conflict`).
- `rtos-zero-value-and-unset-fail-closed`: zero-value queue -> `80502`, `.unset` overflow policy -> `int_output=80501`.
- `ready-queue-bitmap-priority-fifo-and-o1-remove`: verifies 4-word 256-class bitmap dispatch under `.lowest_value_first` after O(1) middle removal (`items=[1, 2, 4, 5]`) and `.highest_value_first` (`bool_output=true`), duplicate enqueue rejection (`int_output=80513`), and out-of-range priority rejection (`int_secondary=80514`).
- `scheduler-preemptive-cooperative-and-yield-fifo-rotation`: verifies `.cooperative` holds running task until `yield_current()` (`bool_output=true`) and `.preemptive` preempts with `SCHED_FIFO` head preservation while `yield_current()` rotates FIFO tail (`items=[3, 1, 2]`, `int_output=preemption_count=1`, `int_secondary=yield_count=1`, `bool_secondary=true`).
- `scheduler-o1-remove-on-transition-and-stale-handle-rejected`: rejects direct `.running` transition (`int_output=80509`), unlinks `.ready -> .blocked` in O(1), rejects stale terminated handle (`80508` `conflict`) without affecting recycled slot (`bool_output=true`, `int_secondary=active_count=0`).
- `scheduler-and-ready-queue-zero-value-and-unset-fail-closed`: zero-value `ReadyQueue` (`80502`), zero-value `Scheduler` (`int_output=80502`), `.unset` `PriorityOrder` (`int_secondary=80501`), `.unset` `PreemptionPolicy` (`int_tertiary=80501`).

### `embedded-watchdog.toml` (`embedded.watchdog`, 8 cases)
- `unknown-before-first-kick-then-healthy`: started -> `.unknown` (`bool_output=is_safety_supervisor=false`), first kick -> `.healthy` (`int_output=seq=1`, `text_output="unknown->healthy"`).
- `degraded-threshold-and-expiry-triggers-callback-once`: crosses `degraded_threshold_ns` -> `.degraded`, crosses `timeout_ns` -> `.expired` (`text_output="degraded->expired"`, `int_output=missed_count=1`, `int_secondary=callback_calls=1`), subsequent kick fails `80608`.
- `windowed-early-kick-preserves-deadline-and-sequence`: early kick fails `80607` (`conflict`), `int_output=early_kick_count=1`, `int_secondary=seq=1`, `bool_output=(deadline_after == deadline_before)=true`.
- `clock-domain-regression-and-deadline-overflow-rejected`: domain mismatch (`80605`), monotonic regression (`int_output=80606`), `max_u64` deadline addition overflow (`int_secondary=80609`).
- `record-reset-disarms-and-preserves-reason`: `record_reset(.brownout)` sets `text_output="brownout"`, `int_output=reset_count=1`, `bool_output=is_running=false`.
- `health-is-pure-readonly-and-never-safety-supervisor`: `health(after_deadline)` reports `"expired"` while `int_output=callback_calls=0` and `bool_output=is_safety_supervisor=false`.
- `history-ring-bounded-and-drainable`: cap=3, drains `int_output=3` events leaving `int_secondary=0`.
- `watchdog-zero-value-and-unset-fail-closed`: zero-value watchdog -> `80602`, `.unset` policy -> `int_output=80601`.

### `embedded-flash.toml` (`embedded.flash`, 12 cases)
- `strict-erased-only-and-aligned-write-enforced`: programming dirty page fails `80709` (`conflict`) preserving entire page (`bool_output=true`); misaligned `program_aligned` fails `int_output=80708`.
- `nor-bit-clear-allows-one-to-zero-rejects-zero-to-one-at-last-byte`: `0xFF -> 0xF0` succeeds (`bool_output=true`, `int_output=240`), attempting `0xF0 -> 0xF1` in the **last** page byte fails `80709` leaving the entire page intact (`bool_secondary=true`).
- `overlapping-partitions-rejected`: overlapping sector ranges fail `80705` (`conflict`).
- `partition-permissions-read-only-and-append-only`: write to `.read_only` (`80707`), erase on `.append_only` (`int_output=80707`), out-of-order page write on `.append_only` (`int_secondary=80707`).
- `wear-stats-monotonic-and-worn-out-rejected`: `max_erase_cycles=2`, 3rd erase fails `80710` (`limit_exceeded`), `int_output=total_erases=2`, `int_secondary=worn_out_sectors=1`.
- `crc32c-raw-bitflip-detected-and-read-into-atomic`: raw bitflip causes `read_into` to fail `80711` (`corrupt`) without mutating caller `dst` (`bool_output=true`).
- `torn-write-fault-verifies-prefix-suffix-and-corrupt-read`: `torn_bytes=16` on 64B page returns `80712` (`unavailable`); `raw_page_bytes_into` verifies `int_secondary=16` modified prefix bytes AND `int_tertiary=48` untouched `0xFF` suffix bytes (`bool_secondary=true`), `read_page` fails `int_output=80711`, `bool_output=atomic_write_guaranteed=false`.
- `flash-closed-zero-value-and-unset-fail-closed`: closed flash -> `80703`, zero-value -> `int_output=80702`, `.unset` `WearLimitPolicy` -> `int_secondary=80701`.
- `flash-log-wear-leveled-rotation-skew-and-partition-isolation`: 20 rotations across 4 sectors yields `int_output=skew=0`, `int_secondary=log_erases=20`, isolated from sibling partition (`int_tertiary=3`), with exact surviving record parity (`bool_output=true`, `items=[81, 96]`).
- `flash-log-torn-write-and-bitflip-recovery-preserves-committed-records`: `torn_bytes=20` returns `80712` (`unavailable`), `recover()` preserves records 1..2 (`int_tertiary=2`, `bool_output=true`), bitflip on record 2 causes `read_by_seq_into` to fail `int_output=80711` without mutating `dst` (`bool_secondary=true`), and subsequent `recover()` preserves record 1 (`int_secondary=1`).
- `flash-log-min-two-sectors-preserves-latest-and-sync-uncertain`: `S=2, P=1` discloses `is_sync_uncertain()` on `io_sync_error` (`bool_output=true`), preserves `seq=2` in sector 1 across torn wrap on sector 0 (`int_output=write_sector=0`, `int_secondary=latest_seq=2`), and retry commits `int_tertiary=3` (`bool_secondary=true`).
- `flash-log-config-bounds-and-zero-value-fail-closed`: zero-value `FlashLog` (`int_output=80702`), `.unset` `LogSyncPolicy` (`int_secondary=80701`), single-sector partition (`bool_output=true`), `.read_only` partition (`int_tertiary=80707`), and oversized payload (`80714` `invalid_input`).
