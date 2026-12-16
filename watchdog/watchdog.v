// Module watchdog provides deterministic monotonic heartbeat monitoring,
// windowed/timeout expiry detection, explicit .unknown vs .healthy/.degraded/.expired
// Health classification, and ResetReason diagnostics.
// Not a hardware safety supervisor (Health.is_safety_supervisor is always false).
// Layer 0: imports base.{errors,clock,realtime}, collections.queue.
module watchdog

import base.clock
import base.errors
import base.realtime
import collections.queue

// Local stable error codes for module embedded.watchdog (80600..80699).
pub const err_invalid_config = 80601
pub const err_uninitialized = 80602
pub const err_not_started = 80603
pub const err_already_started = 80604
pub const err_clock_domain_mismatch = 80605
pub const err_clock_regression = 80606
pub const err_early_kick = 80607
pub const err_expired = 80608
pub const err_overflow = 80609

// HealthStatus classifies observed liveness explicitly separating .unknown from .healthy.
// Zero value .unset fails closed.
pub enum HealthStatus {
	unset
	unknown
	healthy
	degraded
	expired
}

// ResetReason records the provider-reported cause of a target reset.
// Zero value .unset fails closed.
pub enum ResetReason {
	unset
	unknown
	power_on
	external_pin
	watchdog_timeout
	brownout
	software_request
	lockup
	wake_from_deep_sleep
}

// WindowPolicy selects timeout-only vs windowed (minimum-interval) heartbeat enforcement.
// In .windowed mode, the first kick after start() establishes liveness; subsequent kicks
// must occur at least min_interval_ns after the previous accepted kick.
// Zero value .unset fails closed.
pub enum WindowPolicy {
	unset
	timeout_only
	windowed
}

// ExpiryAction controls whether expiry only marks state or also invokes a callback.
// Expiry latches .expired before invoking on_expire(.watchdog_timeout, now_ns, user_data)
// at most once per start() cycle. Zero value .unset fails closed.
pub enum ExpiryAction {
	unset
	mark_expired
	invoke_callback
}

// HistoryOverflowPolicy selects behaviour when the bounded diagnostic event ring is full.
// Zero value .unset fails closed.
pub enum HistoryOverflowPolicy {
	unset
	drop_oldest
	reject_new
}

// EventKind classifies entries stored in the Watchdog bounded history ring.
// Zero value .unset fails closed.
pub enum EventKind {
	unset
	started
	heartbeat_ok
	early_kick_rejected
	expired
	reset_recorded
	stopped
}

// ResetCallbackFn is invoked once on transition to .expired when expiry_action == .invoke_callback.
// Receives ResetReason, monotonic expiry timestamp in ns, and caller-owned borrowed user_data.
pub type ResetCallbackFn = fn (ResetReason, u64, voidptr)

// WatchdogConfig explicitly configures a Watchdog instance (zero hidden defaults).
pub struct WatchdogConfig {
pub:
	clock_domain          realtime.ClockDomain
	timeout_ns            u64
	degraded_threshold_ns u64
	min_interval_ns       u64
	window_policy         WindowPolicy
	expiry_action         ExpiryAction
	history_overflow      HistoryOverflowPolicy
	max_history           int
	on_expire             ResetCallbackFn = unsafe { nil }
	user_data             voidptr
}

// Heartbeat records a single accepted monotonic watchdog kick and its new Deadline.
pub struct Heartbeat {
pub:
	sequence  u64
	timestamp clock.Instant
	deadline  realtime.Deadline
	source_id u32
}

// Health captures observed watchdog diagnostics. is_safety_supervisor is always false.
pub struct Health {
pub:
	status               HealthStatus
	last_heartbeat_seq   u64
	has_heartbeat        bool
	missed_count         u64
	early_kick_count     u64
	reset_count          u64
	last_reset           ResetReason
	time_since_last_ns   u64
	remaining_ns         u64
	is_safety_supervisor bool
}

// WatchdogEvent records one bounded diagnostic event in Watchdog history.
pub struct WatchdogEvent {
pub:
	kind         EventKind
	seq          u64
	timestamp_ns u64
	reason       ResetReason
}

// Watchdog monitors monotonic heartbeats and tracks ResetReason and bounded event history.
// Single owner; call destroy() idempotently under -gc none.
pub struct Watchdog {
mut:
	cfg              WatchdogConfig
	history          queue.Ring[WatchdogEvent]
	running          bool
	expired_state    bool
	has_heartbeat    bool
	active_domain_id u64
	last_event_ns    u64
	last_kick_ns     u64
	deadline         realtime.Deadline
	seq              u64
	missed_count     u64
	early_kick_count u64
	reset_count      u64
	history_dropped  u64
	last_reset       ResetReason
	valid            bool
}

// new_watchdog validates cfg and constructs an armed-ready Watchdog with bounded history.
pub fn new_watchdog(cfg WatchdogConfig) !Watchdog {
	if cfg.clock_domain == .unset || cfg.window_policy == .unset || cfg.expiry_action == .unset
		|| cfg.history_overflow == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset watchdog config enum')
	}
	if cfg.timeout_ns == 0 || cfg.timeout_ns > u64(max_i64) || cfg.degraded_threshold_ns == 0
		|| cfg.degraded_threshold_ns > cfg.timeout_ns || cfg.max_history <= 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid watchdog thresholds or history size')
	}
	if cfg.window_policy == .windowed {
		if cfg.min_interval_ns == 0 || cfg.min_interval_ns >= cfg.timeout_ns {
			return errors.new_literal(err_invalid_config, .invalid_input, 'invalid windowed min_interval_ns')
		}
	} else if cfg.min_interval_ns != 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'min_interval_ns must be zero for timeout_only')
	}
	if cfg.expiry_action == .invoke_callback && cfg.on_expire == unsafe { nil } {
		return errors.new_literal(err_invalid_config, .invalid_input, 'on_expire callback required')
	}
	history := queue.new_ring[WatchdogEvent](cfg.max_history) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to allocate history ring')
	}
	return Watchdog{
		cfg:        cfg
		history:    history
		last_reset: .unset
		valid:      true
	}
}

fn (w &Watchdog) validate_instant(now clock.Instant, check_running_domain bool) ! {
	if !now.is_valid() {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'invalid clock instant')
	}
	if w.cfg.clock_domain == .monotonic_local && now.domain_id() != 0 {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'monotonic_local requires domain_id == 0')
	}
	if w.cfg.clock_domain == .monotonic_manual && now.domain_id() == 0 {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'monotonic_manual requires domain_id > 0')
	}
	if check_running_domain && now.domain_id() != w.active_domain_id {
		return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'clock domain mismatch with active run')
	}
}

fn (w &Watchdog) make_deadline(now clock.Instant) !realtime.Deadline {
	if w.cfg.timeout_ns > max_u64 - now.nanos() {
		return errors.new_literal(err_overflow, .invalid_input, 'deadline target overflow')
	}
	dl := realtime.new_deadline(w.cfg.clock_domain, now, i64(w.cfg.timeout_ns)) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == realtime.err_overflow {
			return errors.new_literal(err_overflow, .invalid_input, 'deadline target overflow')
		}
		if code == realtime.err_clock_domain_mismatch {
			return errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'clock domain mismatch')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid deadline')
	}
	return dl
}

fn (mut w Watchdog) push_event(kind EventKind, seq u64, timestamp_ns u64, reason ResetReason) {
	ev := WatchdogEvent{
		kind:         kind
		seq:          seq
		timestamp_ns: timestamp_ns
		reason:       reason
	}
	if w.history.is_full() {
		if w.cfg.history_overflow == .drop_oldest {
			_ = w.history.pop()
			w.history_dropped++
			w.history.push(ev) or { errors.destroy_error(err) }
		} else {
			w.history_dropped++
		}
		return
	}
	w.history.push(ev) or { errors.destroy_error(err) }
}

fn (w &Watchdog) compute_health(now clock.Instant) Health {
	if !w.running {
		return Health{
			status:               .unknown
			last_heartbeat_seq:   w.seq
			has_heartbeat:        w.has_heartbeat
			missed_count:         w.missed_count
			early_kick_count:     w.early_kick_count
			reset_count:          w.reset_count
			last_reset:           w.last_reset
			time_since_last_ns:   0
			remaining_ns:         0
			is_safety_supervisor: false
		}
	}
	if w.expired_state || now.nanos() > w.deadline.target_ns() {
		elapsed := if w.has_heartbeat && now.nanos() >= w.last_kick_ns {
			now.nanos() - w.last_kick_ns
		} else {
			u64(0)
		}
		return Health{
			status:               .expired
			last_heartbeat_seq:   w.seq
			has_heartbeat:        w.has_heartbeat
			missed_count:         w.missed_count
			early_kick_count:     w.early_kick_count
			reset_count:          w.reset_count
			last_reset:           w.last_reset
			time_since_last_ns:   elapsed
			remaining_ns:         0
			is_safety_supervisor: false
		}
	}
	if !w.has_heartbeat {
		return Health{
			status:               .unknown
			last_heartbeat_seq:   w.seq
			has_heartbeat:        false
			missed_count:         w.missed_count
			early_kick_count:     w.early_kick_count
			reset_count:          w.reset_count
			last_reset:           w.last_reset
			time_since_last_ns:   0
			remaining_ns:         w.deadline.target_ns() - now.nanos()
			is_safety_supervisor: false
		}
	}
	elapsed := now.nanos() - w.last_kick_ns
	rem := w.deadline.target_ns() - now.nanos()
	status := if elapsed >= w.cfg.degraded_threshold_ns {
		HealthStatus.degraded
	} else {
		HealthStatus.healthy
	}
	return Health{
		status:               status
		last_heartbeat_seq:   w.seq
		has_heartbeat:        true
		missed_count:         w.missed_count
		early_kick_count:     w.early_kick_count
		reset_count:          w.reset_count
		last_reset:           w.last_reset
		time_since_last_ns:   elapsed
		remaining_ns:         rem
		is_safety_supervisor: false
	}
}

// start arms w at monotonic instant now with an explicit boot ResetReason.
pub fn (mut w Watchdog) start(now clock.Instant, boot_reason ResetReason) ! {
	if !w.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized watchdog')
	}
	if w.running {
		return errors.new_literal(err_already_started, .conflict, 'watchdog already started')
	}
	if boot_reason == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset boot reason')
	}
	w.validate_instant(now, false)!
	dl := w.make_deadline(now)!
	w.running = true
	w.expired_state = false
	w.has_heartbeat = false
	w.active_domain_id = now.domain_id()
	w.last_event_ns = now.nanos()
	w.last_kick_ns = now.nanos()
	w.deadline = dl
	w.last_reset = boot_reason
	w.push_event(.started, w.seq, now.nanos(), boot_reason)
}

// kick validates monotonic time and window policy, refreshing the watchdog deadline.
pub fn (mut w Watchdog) kick(now clock.Instant, source_id u32) !Heartbeat {
	if !w.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized watchdog')
	}
	if !w.running {
		return errors.new_literal(err_not_started, .conflict, 'watchdog not started')
	}
	w.validate_instant(now, true)!
	if now.nanos() < w.last_event_ns {
		return errors.new_literal(err_clock_regression, .invalid_input, 'clock regression on kick')
	}
	if w.expired_state {
		return errors.new_literal(err_expired, .timeout, 'watchdog already expired')
	}
	if now.nanos() > w.deadline.target_ns() {
		w.expired_state = true
		w.missed_count++
		w.last_event_ns = now.nanos()
		w.push_event(.expired, w.seq, now.nanos(), .watchdog_timeout)
		if w.cfg.expiry_action == .invoke_callback {
			w.cfg.on_expire(.watchdog_timeout, now.nanos(), w.cfg.user_data)
		}
		return errors.new_literal(err_expired, .timeout, 'watchdog deadline expired')
	}
	if w.cfg.window_policy == .windowed && w.has_heartbeat
		&& (now.nanos() - w.last_kick_ns) < w.cfg.min_interval_ns {
		w.early_kick_count++
		w.last_event_ns = now.nanos()
		w.push_event(.early_kick_rejected, w.seq, now.nanos(), .unset)
		return errors.new_literal(err_early_kick, .conflict, 'early kick rejected')
	}
	if w.seq == max_u64 {
		return errors.new_literal(err_overflow, .invalid_input, 'heartbeat sequence overflow')
	}
	dl := w.make_deadline(now)!
	w.deadline = dl
	w.has_heartbeat = true
	w.last_kick_ns = now.nanos()
	w.last_event_ns = now.nanos()
	w.seq++
	w.push_event(.heartbeat_ok, w.seq, now.nanos(), .unset)
	return Heartbeat{
		sequence:  w.seq
		timestamp: now
		deadline:  dl
		source_id: source_id
	}
}

// evaluate advances expiry state at monotonic instant now and returns updated Health.
pub fn (mut w Watchdog) evaluate(now clock.Instant) !Health {
	if !w.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized watchdog')
	}
	if !w.running {
		return errors.new_literal(err_not_started, .conflict, 'watchdog not started')
	}
	w.validate_instant(now, true)!
	if now.nanos() < w.last_event_ns {
		return errors.new_literal(err_clock_regression, .invalid_input, 'clock regression on evaluate')
	}
	if !w.expired_state && now.nanos() > w.deadline.target_ns() {
		w.expired_state = true
		w.missed_count++
		w.last_event_ns = now.nanos()
		w.push_event(.expired, w.seq, now.nanos(), .watchdog_timeout)
		if w.cfg.expiry_action == .invoke_callback {
			w.cfg.on_expire(.watchdog_timeout, now.nanos(), w.cfg.user_data)
		}
	} else {
		w.last_event_ns = now.nanos()
	}
	return w.compute_health(now)
}

// health inspects Health at monotonic instant now without mutating state or firing callbacks.
pub fn (w &Watchdog) health(now clock.Instant) !Health {
	if !w.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized watchdog')
	}
	w.validate_instant(now, w.running)!
	if w.running && now.nanos() < w.last_event_ns {
		return errors.new_literal(err_clock_regression, .invalid_input, 'clock regression on health')
	}
	return w.compute_health(now)
}

// record_reset logs an external/provider ResetReason and disarms w until restarted.
pub fn (mut w Watchdog) record_reset(now clock.Instant, reason ResetReason) ! {
	if !w.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized watchdog')
	}
	if reason == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'unset reset reason')
	}
	w.validate_instant(now, w.running)!
	if w.running && now.nanos() < w.last_event_ns {
		return errors.new_literal(err_clock_regression, .invalid_input, 'clock regression on record_reset')
	}
	w.running = false
	w.expired_state = false
	w.last_reset = reason
	w.reset_count++
	w.last_event_ns = now.nanos()
	w.push_event(.reset_recorded, w.seq, now.nanos(), reason)
}

// stop disarms monitoring cleanly while preserving counters and history.
pub fn (mut w Watchdog) stop(now clock.Instant) ! {
	if !w.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized watchdog')
	}
	if !w.running {
		return errors.new_literal(err_not_started, .conflict, 'watchdog not started')
	}
	w.validate_instant(now, true)!
	if now.nanos() < w.last_event_ns {
		return errors.new_literal(err_clock_regression, .invalid_input, 'clock regression on stop')
	}
	w.running = false
	w.expired_state = false
	w.last_event_ns = now.nanos()
	w.push_event(.stopped, w.seq, now.nanos(), .unset)
}

// is_valid reports whether w is initialized and not destroyed.
pub fn (w &Watchdog) is_valid() bool {
	return w.valid
}

// is_running reports whether w is currently armed and monitoring heartbeats.
pub fn (w &Watchdog) is_running() bool {
	return w.valid && w.running
}

// history_len returns the number of buffered diagnostic events in history.
pub fn (w &Watchdog) history_len() int {
	return if w.valid { w.history.len() } else { 0 }
}

// history_dropped_count returns total diagnostic events dropped or evicted due to history saturation.
pub fn (w &Watchdog) history_dropped_count() u64 {
	return if w.valid { w.history_dropped } else { 0 }
}

// deadline_ns returns the active monotonic deadline in ns (0 if not running or invalid).
pub fn (w &Watchdog) deadline_ns() u64 {
	return if w.valid && w.running && w.deadline.is_valid() { w.deadline.target_ns() } else { 0 }
}

// drain_events pops up to out.len oldest events into out and returns the count drained.
pub fn (mut w Watchdog) drain_events(mut out []WatchdogEvent) int {
	if !w.valid || out.len == 0 {
		return 0
	}
	mut count := 0
	for count < out.len {
		ev := w.history.pop() or { break }
		out[count] = ev
		count++
	}
	return count
}

// destroy releases internal history ring storage idempotently under -gc none.
pub fn (mut w Watchdog) destroy() {
	w.history.destroy()
	w = Watchdog{}
}
