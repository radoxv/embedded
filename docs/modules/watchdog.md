# Module `embedded.watchdog`

**Import:** `import embedded.watchdog` · **V6 surface:** `embedded.watchdog` · **Layer:** 0 · **Error codes:** `80600..80699`

Monotonic heartbeat diagnostics and health monitoring (`Watchdog`, `Heartbeat`,
`Health`, `ResetReason`, `WatchdogEvent`) with explicit `.unknown` vs
`.healthy`/`.degraded`/`.expired` status, timeout and windowed kick policies,
and bounded event history. Explicitly **not** a safety supervisor
(`Health.is_safety_supervisor` is always `false`).

## Runtime Dependencies

- Internal: none (Layer 0)
- External: `base.errors`, `base.clock`, `base.realtime`, `collections.queue`

## Error Codes (`80600..80699`)

| Constant | Code | Category | Meaning |
| --- | ---: | --- | --- |
| `err_invalid_config` | `80601` | `invalid_input` | Invalid timeout/degraded/window/history config, `.unset` enum, or nil callback when `.invoke_callback` |
| `err_uninitialized` | `80602` | `invalid_input` | Operation on zero-value or destroyed `Watchdog` |
| `err_not_started` | `80603` | `conflict` | `kick`, `evaluate`, or `stop` called before `start` |
| `err_already_started` | `80604` | `conflict` | `start` called while already running |
| `err_clock_domain_mismatch` | `80605` | `invalid_input` | `clock.Instant` domain differs from configured `realtime.ClockDomain` or active run's domain ID |
| `err_clock_regression` | `80606` | `invalid_input` | Monotonic timestamp precedes last observed event timestamp |
| `err_early_kick` | `80607` | `conflict` | Kick arrived before `min_interval_ns` in `.windowed` mode (atomic: deadline unchanged) |
| `err_expired` | `80608` | `timeout` | Watchdog deadline expired; must restart/reset before kicking again |
| `err_overflow` | `80609` | `invalid_input` | Monotonic deadline addition or heartbeat sequence overflow |

## Public API

- `pub enum HealthStatus { unset, unknown, healthy, degraded, expired }`
- `pub enum ResetReason { unset, unknown, power_on, external_pin, watchdog_timeout, brownout, software_request, lockup, wake_from_deep_sleep }`
- `pub enum WindowPolicy { unset, timeout_only, windowed }`
- `pub enum ExpiryAction { unset, mark_expired, invoke_callback }`
- `pub enum HistoryOverflowPolicy { unset, drop_oldest, reject_new }`
- `pub enum EventKind { unset, started, heartbeat_ok, early_kick_rejected, expired, reset_recorded, stopped }`
- `pub type ResetCallbackFn = fn (ResetReason, u64, voidptr)`
- `Heartbeat`: `sequence u64`, `timestamp clock.Instant`, `deadline realtime.Deadline`, `source_id u32`
- `Health`: `status HealthStatus`, `last_heartbeat_seq u64`, `has_heartbeat bool`,
  `missed_count u64`, `early_kick_count u64`, `reset_count u64`,
  `last_reset ResetReason`, `time_since_last_ns u64`, `remaining_ns u64`,
  `is_safety_supervisor bool` (always `false`)
- `Watchdog`: `new_watchdog(WatchdogConfig) !Watchdog`,
  `start(now clock.Instant, boot_reason ResetReason) !`,
  `kick(now clock.Instant, source_id u32) !Heartbeat`,
  `evaluate(now clock.Instant) !Health`,
  `health(now clock.Instant) !Health` (read-only, zero mutation/callbacks),
  `record_reset(now clock.Instant, reason ResetReason) !`,
  `stop(now clock.Instant) !`, `is_valid()`, `is_running()`, `deadline_ns()`,
  `history_len()`, `history_dropped_count()`,
  `drain_events(mut out []WatchdogEvent) int`, `destroy()`

## State Machine, Invariants & Boundaries

- **States & transitions:**
  - `stopped` (initial, after `stop()`, or after `record_reset()`): `start(now, boot_reason)` arms deadline `now + timeout_ns` and enters `running_unknown` (`Health.status == .unknown`, `has_heartbeat == false`).
  - `running_unknown`: first valid `kick(now, src)` (with `start_ns <= now <= deadline`) establishes liveness (`has_heartbeat = true`, `seq = 1`) and arms `now + timeout_ns` (`running_healthy`). If `now > deadline`, transitions to `expired`.
  - `running_healthy` / `running_degraded`: `elapsed < degraded_threshold_ns` -> `.healthy`; `degraded_threshold_ns <= elapsed <= timeout_ns` -> `.degraded`; `now > deadline` -> latches `.expired` before invoking `on_expire(.watchdog_timeout, now_ns, user_data)` at most once and increments `missed_count` (NOT `reset_count`).
  - `expired`: `kick` returns `err_expired`; recovery requires `record_reset(now, reason)` or `stop(now)` before calling `start(...)` again.
- **Windowed kick anchor & atomicity:** in `.windowed` mode, `min_interval_ns`
  applies between consecutive kicks (after the first kick establishes liveness).
  An early kick returns `err_early_kick`, leaving `deadline_ns()`, `Health.status`,
  and `last_heartbeat_seq` unchanged while recording `early_kick_count++` and an
  `early_kick_rejected` history event.
- **Overflow & purity:** `now.nanos() > max_u64 - timeout_ns` fails atomically
  with `err_overflow`. `health(now)` is strictly read-only (zero state mutation,
  zero history writes, zero callback invocation).
- `Health.is_safety_supervisor` is always `false`; software heartbeat tracking
  never substitutes for an independent hardware safety supervisor.
