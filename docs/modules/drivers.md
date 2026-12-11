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

## Public API

- `pub const max_exact_raw_magnitude = i64(1) << 53`
- `pub enum ReadingQuality { unset, good, degraded_uncalibrated, degraded_expired_calibration, saturated, stale }`
- `pub enum CalibrationPolicy { unset, require_valid_calibration, allow_expired_degraded, raw_uncalibrated }`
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
