# Module `embedded` (Root Facade)

**Import:** `import embedded` · **V6 surface:** `embedded` · **Layer:** 3 · **Error codes:** `80000..80099`

Root coordination surface exposing library `version`, capability-checked
`Device` handles with explicit observed `PowerState` transitions, bounded I/O
`FixedBuffer` (`staticmem.StaticBuffer` + `tasks.byteio` + `base.resources.Limit`),
and monotonic deadline-checked `BoundedReadReport`.

## Runtime Dependencies

- Internal: `embedded.board`, `embedded.drivers`, `embedded.staticmem`
- External: `base.errors`, `base.clock`, `base.context`, `base.realtime`,
  `base.resources`, `tasks.byteio`, `time`

## Error Codes (`80000..80099`)

| Constant | Code | Category | Meaning |
| --- | ---: | --- | --- |
| `err_invalid_config` | `80001` | `invalid_input` | Invalid config, `.unset` policy/state, nil board, non-positive budget/limit |
| `err_uninitialized` | `80002` | `invalid_input` | Operation on zero-value or destroyed `Device` / `FixedBuffer` |
| `err_closed` | `80003` | `closed` | Operation on closed `Device` |
| `err_invalid_transition` | `80004` | `conflict` | Illegal `PowerState` transition |
| `err_deadline_missed` | `80005` | `timeout` | Observed sensor read duration exceeded `budget` under `DeadlinePolicy.fail_on_miss` |
| `err_canceled` | `80006` | `canceled` | `base.context.Context` canceled |
| `err_limit_exceeded` | `80007` | `limit_exceeded` | Transfer exceeds `max_io_bytes` or `FixedBuffer` capacity |
| `err_unsupported_capability` | `80008` | `unsupported` | Target `Board` lacks required capability (e.g. `.low_power_sleep`) |
| `err_provider_failed` | `80009` | `unavailable` | Power provider returned error or `.unset` state (device state transitions to `.unknown`) |
| `err_invalid_context` | `80010` | `invalid_input` | Uninitialized `base.context.Context` |
| `err_clock_domain_mismatch` | `80011` | `invalid_input` | `ctx.clock_source()` domain differs from declared `realtime.ClockDomain` |
| `err_context_deadline_exceeded` | `80012` | `timeout` | `base.context.Context` deadline expired before or during call |

## Public API

- `pub const version = '0.3.0'`
- `pub enum PowerState { unset, unknown, active, idle, low_power, sleep, off }`
- `pub enum PowerObservation { unset, caller_declared, provider_observed, simulated_local }`
- `pub enum DeadlinePolicy { unset, fail_on_miss, report_overrun }`
- `pub type PowerProviderFn = fn (voidptr, PowerState) !PowerState`
- `pub struct DeviceConfig { board_ref &board.Board, initial_power PowerState, max_io_bytes resources.Limit, power_fn PowerProviderFn, power_user_data voidptr }`
- `pub struct BoundedReadReport { reading drivers.Reading, elapsed_ns u64, budget_ns u64, deadline_met bool, overrun_ns u64, is_hard_realtime_certified bool }`
- `pub fn is_power_transition_allowed(from PowerState, to PowerState) bool`
- `pub fn new_device(cfg DeviceConfig) !Device`
- `Device`: `power_state()`, `power_observation()`,
  `request_power_state(target) !PowerState`,
  `read_sensor_bounded(ctx, mut drv, now clock.Timestamp, budget, domain, policy) !BoundedReadReport`,
  `new_fixed_buffer(capacity, align, zero_on_clear) !FixedBuffer`,
  `board_id()`, `board_revision()`, `supports(kind)`, `max_io_bytes()`,
  `is_open()`, `is_valid()`, `is_hard_realtime_certified() bool` (always `false`),
  `close() !`, `destroy()`
- `pub struct FixedBufferConfig { capacity int, align u64, zero_on_clear bool, max_io_bytes resources.Limit }`
- `pub fn new_fixed_buffer(cfg FixedBufferConfig) !FixedBuffer`
- `FixedBuffer`: `append(src) !int`, `read_into(offset, mut dst) !int`,
  `copy_from_reader(mut ctx, mut r byteio.ReaderRef, max_bytes int, mut progress &byteio.TransferProgress) !int`,
  `copy_to_writer(mut ctx, mut w byteio.WriterRef, mut progress &byteio.TransferProgress) !int`,
  `len()`, `cap()`, `remaining()`, `clear()`, `is_valid()`, `destroy()`

## Invariants & Boundaries

- Legal `PowerState` transitions: `unknown -> active|off`;
  `active -> idle|low_power|sleep|off`; `idle -> active|low_power|sleep|off`;
  `low_power -> active|idle|sleep|off`; `sleep -> active|off`; `off -> active`.
  Entering `.low_power` or `.sleep` requires `board.supports(.low_power_sleep)`.
- Pre-validation failure leaves `power_state()` unchanged; if `power_fn` fails
  after an attempted external transition, `power_state()` becomes `.unknown`
  (honest uncertain hardware completion) and `err_provider_failed` is returned.
- `read_sensor_bounded` samples `ctx.clock_source().now_ns()` immediately before
  and after `drv.read(ctx, now)`, validating `domain` against `domain_id()`,
  and never promises WCET/hard-RT (`is_hard_realtime_certified` is always `false`).
- Canonical owners of `InterruptEvent` (`embedded.rtos`), `Driver`
  (`embedded.drivers`), `StaticBuffer`/`FixedPool`/`MemoryRegion`
  (`embedded.staticmem`), `Pin`/`Bus`/`Peripheral` (`embedded.hal`), `Watchdog`
  (`embedded.watchdog`), and `FlashDevice` (`embedded.flash`) remain in their
  respective submodules.
