# Module `embedded.drivers`

**Import:** `import embedded.drivers` · **V6 surface:** `embedded.drivers` · **Layer:** 2 · **Error codes:** `80400..80499`

Sensor and peripheral driver adapters with versioned, temporally bounded
`Calibration` (`kernels.units`), verifiable `DeviceInfo`, and quality- and
provenance-annotated `Reading`.

## Runtime Dependencies

- Internal: `embedded.board`, `embedded.hal`
- External: `base.errors`, `base.clock`, `base.context`, `kernels.units`, `math`

## Error Codes (`80400..80499`)

| Constant | Code | Category | Meaning |
| --- | ---: | --- | --- |
| `err_invalid_config` | `80401` | `invalid_input` | Invalid calibration/device/driver config, `.unset` policy, NaN/Inf/zero scale, `min_valid > max_valid`, `valid_until <= issued_at` |
| `err_uninitialized` | `80402` | `invalid_input` | Operation on zero-value or destroyed `Calibration` / `DeviceInfo` / `Driver` |
| `err_closed` | `80403` | `closed` | `read` called on closed `Driver` |
| `err_uncalibrated` | `80404` | `conflict` | No calibration installed under `.require_valid_calibration` or `.allow_expired_degraded` |
| `err_calibration_expired` | `80405` | `timeout` | Installed calibration expired or not yet active at civil `now` under `.require_valid_calibration` |
| `err_invalid_timestamp` | `80406` | `invalid_input` | Invalid/unset `base.clock.Timestamp` supplied to calibration or read |
| `err_unit_mismatch` | `80407` | `invalid_input` | Calibration unit dimension differs from `DeviceInfo` unit dimension |
| `err_canceled` | `80408` | `canceled` | `base.context.Context` canceled |
| `err_deadline_exceeded` | `80409` | `timeout` | `base.context.Context` deadline exceeded |
| `err_provider_failed` | `80410` | `unavailable` | Underlying `hal.Peripheral` sample read callback failed |
| `err_invalid_sample` | `80411` | `corrupt` | HAL sample invalid, `.unset`/`.fault` quality, `|raw| > 2^53`, or non-finite calibrated result before clamping |
| `err_invalid_context` | `80412` | `invalid_input` | Uninitialized `base.context.Context` |
| `err_unsupported_capability` | `80413` | `unsupported` | Target `Board` lacks peripheral or capability declared in `DeviceInfo` |
| `err_unsupported_window` | `80414` | `invalid_input` | Slice length not in `{3, 5, 7, 9}` (`.unset` `MedianWindow` fails with `err_invalid_config` `80401`) |
| `err_provenance_mismatch` | `80415` | `conflict` | `Reading.source_peripheral_id` or `Reading.calibration_version` mismatches filter configuration |
| `err_window_not_ready` | `80416` | `conflict` | `median()` called before the sliding filter has collected `N` valid samples |

## Public API

- `pub const max_exact_raw_magnitude = i64(1) << 53`
- `pub enum ReadingQuality { unset, good, degraded_uncalibrated, degraded_expired_calibration, saturated, stale }`
- `pub enum CalibrationPolicy { unset, require_valid_calibration, allow_expired_degraded, raw_uncalibrated }`
- `pub enum MedianWindow { unset, w3, w5, w7, w9 }` (`is_valid()`, `size()`, `comparison_count()` -> `3, 7, 13, 19`)
- `pub enum MedianQualityPolicy { unset, require_all_good, propagate_worst_quality }`
- `combine_reading_quality(a ReadingQuality, b ReadingQuality) !ReadingQuality` (explicit non-enum-order semilattice: `.good < .degraded_uncalibrated < .saturated < .stale < .degraded_expired_calibration`)
- Stateless O(1) comparison-network medians (no heap allocation on valid inputs; exact comparator counts `3/7/13/19` for `N=3/5/7/9`):
  - `median3_f64`, `median5_f64`, `median7_f64`, `median9_f64`, `median_f64(samples []f64) !f64`
  - `median3_f32`, `median5_f32`, `median7_f32`, `median9_f32`, `median_f32(samples []f32) !f32`
  - `median3_i64`, `median5_i64`, `median7_i64`, `median9_i64`, `median_i64(samples []i64) !i64`
  - `median3_i32`, `median5_i32`, `median7_i32`, `median9_i32`, `median_i32(samples []i32) !i32`
- Pure-value bounded sliding-window filters (own zero heap storage, no `destroy()`; valid operations allocate 0 bytes; error paths return standard `base.errors` literals):
  - `ScalarMedianFilter` (`new_scalar_median_filter(MedianWindow) !ScalarMedianFilter`, `push(f64) !`, `median() !f64`, `reset()`, `is_valid()`, `is_ready()`, `len()`, `window()`, `window_size()`)
  - `IntMedianFilter` (`new_int_median_filter(MedianWindow) !IntMedianFilter`, `push(i64) !`, `median() !i64`, `reset()`, `is_valid()`, `is_ready()`, `len()`, `window()`, `window_size()`)
  - `MedianFilterConfig`, `MedianFilter3`, `MedianFilter5`, `MedianFilter7`, `MedianFilter9` (`new_median_filter{3,5,7,9}(MedianFilterConfig) !`, `push(Reading) !`, `median() !Reading`, `reset()`, `is_valid()`, `is_ready()`, `len()`, `window_size()`, `comparison_count()`, `unit()`, `source_peripheral_id()`, `calibration_version()`, `quality_policy()`)
- `Calibration` (value type, 0 alloc; civil UTC `clock.Timestamp` validity across reboots):
  `new_calibration(CalibrationConfig) !Calibration`, `is_valid()`, `version()`,
  `unit() units.Unit`, `scale()`, `offset()`, `min_valid()`, `max_valid()`,
  `issued_at()`, `valid_until()`, `is_expired(now clock.Timestamp) !bool`,
  `apply(raw i64, now clock.Timestamp) !(units.Quantity, ReadingQuality)`
- `DeviceInfo` (single owner, `destroy()` idempotent):
  `new_device_info(DeviceInfoConfig) !DeviceInfo`, `is_valid()`, `vendor_id()`,
  `product_id()`, `revision()`, `serial()`, `peripheral_id()`, `unit()`,
  `has_capability(kind)`, `capability_count()`, `clone() !DeviceInfo`,
  `destroy()`
- `Reading` (value type, 0 alloc):
  `value units.Quantity`, `raw_value i64`, `quality ReadingQuality`,
  `timestamp clock.Instant`, `observed_at clock.Timestamp`,
  `source_peripheral_id u32`, `calibration_version u32`
- `Driver` (single owner composing over `hal.Peripheral`; `close()` is terminal; `destroy()` idempotent):
  `new_driver(mut h hal.Hal, claim hal.PeripheralClaim, cfg DriverConfig) !Driver`,
  `open() !`, `close() !`, `is_open()`, `is_valid()`, `set_calibration(cal) !`,
  `has_calibration()`, `calibration_version()`,
  `read(ctx &bctx.Context, now clock.Timestamp) !Reading`, `info_vendor_id()`,
  `info_product_id()`, `info_serial()`, `info_unit()`, `destroy()`

## Invariants

- `Driver` composes directly over an owned `hal.Peripheral` (zero duplicate
  open/close/read lifecycle state) and borrows `&DeviceInfo` in `DriverConfig`
  (deep-cloned on construction). `close()` is terminal; reopening fails with `err_closed`.
- Expired calibration is **never** reported as `ReadingQuality.good`: under
  `.require_valid_calibration` it fails closed with `err_calibration_expired`;
  under `.allow_expired_degraded` it returns `.degraded_expired_calibration`.
- Under `.raw_uncalibrated`, `Reading.value` uses `units.unit_scalar()`
  (dimensionless raw counts) with `.degraded_uncalibrated` and `calibration_version == 0`.
- `hal.SampleQuality.stale` propagates explicitly as `ReadingQuality.stale`.
- Raw values with `|raw| > 2^53` or non-finite affine intermediates fail closed
  with `err_invalid_sample` before clamping; finite values outside
  `[min_valid, max_valid]` clamp and tag `.saturated`.
- Fixed comparison-network medians (`N = 3, 5, 7, 9`) execute exact optimal
  oblivious comparator counts (`3, 7, 13, 19`) with no owning heap storage
  (successful calls perform zero heap allocations; error paths return standard
  `base.errors` literals). Float paths reject `NaN`/`Inf` fail-closed (using
  trap-independent bit classification for `f32`) and canonicalize finite `-0.0`
  to `+0.0` for bit-exact permutation invariance; integer paths use
  overflow-free relational comparisons across `min_i32..max_i32` and
  `min_i64..max_i64`. Fixed comparison counts remove data-dependent sorting
  loops but do not by themselves certify target hardware WCET.
- `MedianFilter3`/`5`/`7`/`9` enforce exact unit (dimension, scale, and offset),
  `source_peripheral_id`, `calibration_version`, contradictory
  `(calibration_version, quality)` rejection, and non-decreasing same-domain
  monotonic `timestamp` atomically on every `push`; emit the median sample's
  `(value, raw_value)` (breaking equal-value ties deterministically by
  `raw_value`) paired with the most recently pushed sample's `timestamp` and
  `observed_at`; and combine `ReadingQuality` across all `N` window slots via
  explicit `match` precedence (never implicit enum integer order) so no
  aggregate influenced by degraded, saturated, or stale samples is ever labeled
  `.good`.
