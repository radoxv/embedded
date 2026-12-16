module watchdog

import base.clock
import base.errors
import time

struct CallbackProbe {
mut:
	calls       int
	last_reason ResetReason
	last_ts     u64
}

fn on_expire_probe(reason ResetReason, ts u64, user_data voidptr) {
	if user_data == unsafe { nil } {
		return
	}
	mut probe := unsafe { &CallbackProbe(user_data) }
	probe.calls++
	probe.last_reason = reason
	probe.last_ts = ts
}

fn make_manual_clock(start_ns u64) clock.ManualClock {
	wall := clock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual) or {
		errors.destroy_error(err)
		panic('failed to create timestamp')
	}
	return clock.new_manual_clock(wall, start_ns) or {
		errors.destroy_error(err)
		panic('failed to create manual clock')
	}
}

fn base_cfg() WatchdogConfig {
	return WatchdogConfig{
		clock_domain:          .monotonic_manual
		timeout_ns:            1000
		degraded_threshold_ns: 800
		min_interval_ns:       200
		window_policy:         .windowed
		expiry_action:         .mark_expired
		history_overflow:      .drop_oldest
		max_history:           8
	}
}

fn make_cfg(clock_domain ClockDomainOverride, timeout_ns u64, degraded_ns u64, min_int_ns u64, wp WindowPolicy, ea ExpiryAction, ho HistoryOverflowPolicy, max_hist int, on_exp ResetCallbackFn, ud voidptr) WatchdogConfig {
	_ = clock_domain
	return WatchdogConfig{
		clock_domain:          .monotonic_manual
		timeout_ns:            timeout_ns
		degraded_threshold_ns: degraded_ns
		min_interval_ns:       min_int_ns
		window_policy:         wp
		expiry_action:         ea
		history_overflow:      ho
		max_history:           max_hist
		on_expire:             on_exp
		user_data:             ud
	}
}

type ClockDomainOverride = int

fn test_config_validation() {
	mut c := WatchdogConfig{
		clock_domain:          .unset
		timeout_ns:            1000
		degraded_threshold_ns: 800
		min_interval_ns:       200
		window_policy:         .windowed
		expiry_action:         .mark_expired
		history_overflow:      .drop_oldest
		max_history:           8
	}
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c = make_cfg(0, 1000, 800, 200, .unset, .mark_expired, .drop_oldest, 8, unsafe { nil },
		unsafe { nil })
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c = make_cfg(0, 1000, 800, 200, .windowed, .unset, .drop_oldest, 8, unsafe { nil },
		unsafe { nil })
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c = make_cfg(0, 1000, 800, 200, .windowed, .mark_expired, .unset, 8, unsafe { nil },
		unsafe { nil })
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c = make_cfg(0, 0, 800, 200, .windowed, .mark_expired, .drop_oldest, 8, unsafe { nil },
		unsafe { nil })
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c = make_cfg(0, u64(max_i64) + 1, 800, 200, .windowed, .mark_expired, .drop_oldest, 8, unsafe { nil },
		unsafe { nil })
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c = make_cfg(0, 1000, 0, 200, .windowed, .mark_expired, .drop_oldest, 8, unsafe { nil },
		unsafe { nil })
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c = make_cfg(0, 1000, 1001, 200, .windowed, .mark_expired, .drop_oldest, 8, unsafe { nil },
		unsafe { nil })
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c = make_cfg(0, 1000, 800, 200, .windowed, .mark_expired, .drop_oldest, 0, unsafe { nil },
		unsafe { nil })
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c = make_cfg(0, 1000, 800, 0, .windowed, .mark_expired, .drop_oldest, 8, unsafe { nil },
		unsafe { nil })
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c = make_cfg(0, 1000, 800, 1000, .windowed, .mark_expired, .drop_oldest, 8, unsafe { nil },
		unsafe { nil })
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c = make_cfg(0, 1000, 800, 100, .timeout_only, .mark_expired, .drop_oldest, 8, unsafe { nil },
		unsafe { nil })
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	c = make_cfg(0, 1000, 800, 200, .windowed, .invoke_callback, .drop_oldest, 8, unsafe { nil },
		unsafe { nil })
	if _ := new_watchdog(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

fn test_zero_value_and_destroyed_fail_closed() {
	mut mc := make_manual_clock(1000)
	defer {
		mc.destroy()
	}
	now := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}

	mut z := Watchdog{}
	assert !z.is_valid()
	assert !z.is_running()
	assert z.history_len() == 0
	assert z.history_dropped_count() == 0
	assert z.deadline_ns() == 0

	mut evs := []WatchdogEvent{len: 2}
	defer {
		unsafe { evs.free() }
	}
	assert z.drain_events(mut evs) == 0

	if _ := z.health(now) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := z.start(now, .power_on) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := z.kick(now, 1) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := z.evaluate(now) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := z.record_reset(now, .power_on) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := z.stop(now) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	mut w := new_watchdog(base_cfg()) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert w.is_valid()
	w.destroy()
	w.destroy()
	assert !w.is_valid()
	if _ := w.health(now) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
}

fn test_state_transitions_and_boundaries() {
	mut mc := make_manual_clock(1000)
	defer {
		mc.destroy()
	}
	mut probe := &CallbackProbe{}
	defer {
		unsafe { free(probe) }
	}
	cfg := make_cfg(0, 1000, 800, 200, .windowed, .invoke_callback, .drop_oldest, 8,
		on_expire_probe, voidptr(probe))

	mut w := new_watchdog(cfg) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		w.destroy()
	}

	t0 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	w.start(t0, .power_on) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert w.is_running()
	assert w.deadline_ns() == 2000

	// Double start fails with err_already_started.
	if _ := w.start(t0, .power_on) {
		assert false
	} else {
		assert errors.code_of(err) == err_already_started
		errors.destroy_error(err)
	}

	h0 := w.health(t0) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert h0.status == .unknown
	assert !h0.has_heartbeat
	assert !h0.is_safety_supervisor
	assert h0.remaining_ns == 1000
	assert h0.last_reset == .power_on

	// First kick establishes liveness -> .healthy.
	hb1 := w.kick(t0, 7) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert hb1.sequence == 1
	assert hb1.source_id == 7
	assert w.deadline_ns() == 2000

	// Advance 799ns -> still .healthy (< degraded_threshold_ns 800).
	mc.advance(time.Duration(799)) or {
		errors.destroy_error(err)
		assert false
		return
	}
	t_799 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	h799 := w.health(t_799) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert h799.status == .healthy
	assert h799.time_since_last_ns == 799
	assert h799.remaining_ns == 201

	// Advance 1ns -> 800ns elapsed -> .degraded.
	mc.advance(time.Duration(1)) or {
		errors.destroy_error(err)
		assert false
		return
	}
	t_800 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	h800 := w.health(t_800) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert h800.status == .degraded
	assert h800.remaining_ns == 200

	// Advance 200ns -> exact deadline (1000ns elapsed) -> still .degraded, not expired.
	mc.advance(time.Duration(200)) or {
		errors.destroy_error(err)
		assert false
		return
	}
	t_1000 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	h1000 := w.evaluate(t_1000) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert h1000.status == .degraded
	assert h1000.remaining_ns == 0
	assert probe.calls == 0

	// Advance 1ns -> past deadline -> .expired, callback invoked once, latched before callback.
	mc.advance(time.Duration(1)) or {
		errors.destroy_error(err)
		assert false
		return
	}
	t_1001 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	hexp := w.evaluate(t_1001) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert hexp.status == .expired
	assert hexp.missed_count == 1
	assert hexp.reset_count == 0
	assert !hexp.is_safety_supervisor
	assert probe.calls == 1
	assert probe.last_reason == .watchdog_timeout
	assert probe.last_ts == 2001

	// Second evaluate does not re-trigger callback.
	_ = w.evaluate(t_1001) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert probe.calls == 1

	// Kick after expiry fails with err_expired (80608).
	if _ := w.kick(t_1001, 7) {
		assert false
	} else {
		assert errors.code_of(err) == err_expired
		assert errors.category_of(err) == .timeout
		errors.destroy_error(err)
	}

	// record_reset disarms and preserves reason.
	w.record_reset(t_1001, .brownout) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert !w.is_running()
	assert w.deadline_ns() == 0
	hreset := w.health(t_1001) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert hreset.status == .unknown
	assert hreset.last_reset == .brownout
	assert hreset.reset_count == 1

	// Restart succeeds.
	w.start(t_1001, .software_request) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert w.is_running()
	hrestart := w.health(t_1001) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert hrestart.status == .unknown
	assert !hrestart.has_heartbeat
	assert hrestart.last_reset == .software_request
}

fn test_windowed_early_kick_and_boundaries() {
	mut mc := make_manual_clock(1000)
	defer {
		mc.destroy()
	}
	mut w := new_watchdog(base_cfg()) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		w.destroy()
	}

	t0 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	w.start(t0, .power_on) or {
		errors.destroy_error(err)
		assert false
		return
	}
	_ = w.kick(t0, 1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	dl_before := w.deadline_ns()

	// min_interval_ns - 1 -> rejected atomically.
	mc.advance(time.Duration(199)) or {
		errors.destroy_error(err)
		assert false
		return
	}
	t199 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := w.kick(t199, 1) {
		assert false
	} else {
		assert errors.code_of(err) == err_early_kick
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}
	assert w.deadline_ns() == dl_before
	h_early := w.health(t199) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert h_early.last_heartbeat_seq == 1
	assert h_early.early_kick_count == 1

	// Exactly min_interval_ns -> accepted.
	mc.advance(time.Duration(1)) or {
		errors.destroy_error(err)
		assert false
		return
	}
	t200 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	hb2 := w.kick(t200, 1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert hb2.sequence == 2
	assert w.deadline_ns() == 2200
}

fn test_clock_domain_regression_and_overflow() {
	mut mc1 := make_manual_clock(5000)
	defer {
		mc1.destroy()
	}
	mut mc2 := make_manual_clock(5000)
	defer {
		mc2.destroy()
	}

	mut w := new_watchdog(base_cfg()) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		w.destroy()
	}

	// System monotonic_local instant rejected by monotonic_manual watchdog.
	sys_now := clock.monotonic_now()
	if _ := w.start(sys_now, .power_on) {
		assert false
	} else {
		assert errors.code_of(err) == err_clock_domain_mismatch
		errors.destroy_error(err)
	}

	// Invalid instant rejected.
	if _ := w.start(clock.Instant{}, .power_on) {
		assert false
	} else {
		assert errors.code_of(err) == err_clock_domain_mismatch
		errors.destroy_error(err)
	}

	t1 := mc1.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	w.start(t1, .power_on) or {
		errors.destroy_error(err)
		assert false
		return
	}

	// Different ManualClock instance rejected.
	t2 := mc2.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := w.kick(t2, 1) {
		assert false
	} else {
		assert errors.code_of(err) == err_clock_domain_mismatch
		errors.destroy_error(err)
	}

	// Advance mc1, then pass earlier t1 -> err_clock_regression.
	mc1.advance(time.Duration(300)) or {
		errors.destroy_error(err)
		assert false
		return
	}
	t1_later := mc1.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	_ = w.kick(t1_later, 1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := w.kick(t1, 1) {
		assert false
	} else {
		assert errors.code_of(err) == err_clock_regression
		errors.destroy_error(err)
	}
	if _ := w.health(t1) {
		assert false
	} else {
		assert errors.code_of(err) == err_clock_regression
		errors.destroy_error(err)
	}

	// Overflow on start() and kick() fails atomically.
	mut mc_ovf := make_manual_clock(max_u64 - 500)
	defer {
		mc_ovf.destroy()
	}
	t_ovf := mc_ovf.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut w_ovf := new_watchdog(base_cfg()) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		w_ovf.destroy()
	}
	if _ := w_ovf.start(t_ovf, .power_on) {
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		errors.destroy_error(err)
	}
	assert !w_ovf.is_running()

	mut mc_ovf2 := make_manual_clock(max_u64 - 1000)
	defer {
		mc_ovf2.destroy()
	}
	t_ovf2 := mc_ovf2.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	w_ovf.start(t_ovf2, .power_on) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert w_ovf.deadline_ns() == max_u64
	mc_ovf2.advance(time.Duration(500)) or {
		errors.destroy_error(err)
		assert false
		return
	}
	t_ovf2_kick := mc_ovf2.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := w_ovf.kick(t_ovf2_kick, 1) {
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		errors.destroy_error(err)
	}
	assert w_ovf.deadline_ns() == max_u64
}

fn test_health_purity_zero_callbacks() {
	mut mc := make_manual_clock(1000)
	defer {
		mc.destroy()
	}
	mut probe := &CallbackProbe{}
	defer {
		unsafe { free(probe) }
	}
	cfg := make_cfg(0, 1000, 800, 200, .windowed, .invoke_callback, .drop_oldest, 8,
		on_expire_probe, voidptr(probe))

	mut w := new_watchdog(cfg) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		w.destroy()
	}
	t0 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	w.start(t0, .power_on) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mc.advance(time.Duration(1500)) or {
		errors.destroy_error(err)
		assert false
		return
	}
	t_after := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	for _ in 0 .. 3 {
		h := w.health(t_after) or {
			errors.destroy_error(err)
			assert false
			return
		}
		assert h.status == .expired
		assert h.missed_count == 0
		assert !h.is_safety_supervisor
	}
	assert probe.calls == 0
	assert w.history_len() == 1
}

fn test_history_overflow_policies_and_drain() {
	mut mc := make_manual_clock(1000)
	defer {
		mc.destroy()
	}

	// .drop_oldest with cap 3
	cfg_drop := make_cfg(0, 1000, 800, 0, .timeout_only, .mark_expired, .drop_oldest,
		3, unsafe { nil }, unsafe { nil })
	mut w1 := new_watchdog(cfg_drop) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		w1.destroy()
	}
	t0 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	w1.start(t0, .power_on) or {
		errors.destroy_error(err)
		assert false
		return
	}
	for i in 0 .. 4 {
		mc.advance(time.Duration(100)) or {
			errors.destroy_error(err)
			assert false
			return
		}
		ti := mc.monotonic_now() or {
			errors.destroy_error(err)
			assert false
			return
		}
		_ = w1.kick(ti, u32(i + 1)) or {
			errors.destroy_error(err)
			assert false
			return
		}
	}
	// Total 5 events: started(0), kick(1), kick(2), kick(3), kick(4) -> dropped 2, kept seq 2,3,4
	assert w1.history_len() == 3
	assert w1.history_dropped_count() == 2
	mut out := []WatchdogEvent{len: 5}
	defer {
		unsafe { out.free() }
	}
	drained := w1.drain_events(mut out)
	assert drained == 3
	assert w1.history_len() == 0
	assert out[0].seq == 2
	assert out[1].seq == 3
	assert out[2].seq == 4

	// .reject_new with cap 3
	cfg_rej := make_cfg(0, 1000, 800, 0, .timeout_only, .mark_expired, .reject_new,
		3, unsafe { nil }, unsafe { nil })
	mut w2 := new_watchdog(cfg_rej) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		w2.destroy()
	}
	t2 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	w2.start(t2, .power_on) or {
		errors.destroy_error(err)
		assert false
		return
	}
	for i in 0 .. 4 {
		mc.advance(time.Duration(100)) or {
			errors.destroy_error(err)
			assert false
			return
		}
		ti := mc.monotonic_now() or {
			errors.destroy_error(err)
			assert false
			return
		}
		_ = w2.kick(ti, u32(i + 1)) or {
			errors.destroy_error(err)
			assert false
			return
		}
	}
	assert w2.history_len() == 3
	assert w2.history_dropped_count() == 2
	drained2 := w2.drain_events(mut out)
	assert drained2 == 3
	assert out[0].kind == .started
	assert out[1].seq == 1
	assert out[2].seq == 2
}

struct ReentrantLatchProbe {
mut:
	wdg_ptr     voidptr
	now_instant clock.Instant
	saw_expired bool
	saw_missed  u64
	calls       int
}

fn bind_reentrant_probe(p_in &ReentrantLatchProbe, w &Watchdog) {
	mut p := unsafe { p_in }
	p.wdg_ptr = voidptr(w)
}

fn on_expire_reentrant_check(reason ResetReason, ts u64, user_data voidptr) {
	_ = reason
	_ = ts
	mut p := unsafe { &ReentrantLatchProbe(user_data) }
	p.calls++
	if p.wdg_ptr != unsafe { nil } {
		w := unsafe { &Watchdog(p.wdg_ptr) }
		if h := w.health(p.now_instant) {
			p.saw_expired = h.status == .expired
			p.saw_missed = h.missed_count
		} else {
			errors.destroy_error(err)
		}
	}
}

fn run_reentrant_latch_check(mut mc clock.ManualClock, probe &ReentrantLatchProbe, mut w Watchdog) {
	bind_reentrant_probe(probe, &w)
	mut p := unsafe { probe }
	t0 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	w.start(t0, .power_on) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mc.advance(time.Duration(1001)) or {
		errors.destroy_error(err)
		assert false
		return
	}
	t_exp := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	p.now_instant = t_exp
	h := w.evaluate(t_exp) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert h.status == .expired
	assert p.calls == 1
	assert p.saw_expired
	assert p.saw_missed == 1
}

fn test_expiry_latches_before_invoking_callback() {
	mut mc := make_manual_clock(1000)
	defer {
		mc.destroy()
	}
	mut probe := &ReentrantLatchProbe{}
	defer {
		unsafe { free(probe) }
	}
	cfg := make_cfg(0, 1000, 800, 0, .timeout_only, .invoke_callback, .drop_oldest, 8,
		on_expire_reentrant_check, voidptr(probe))
	mut w := new_watchdog(cfg) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		w.destroy()
	}
	run_reentrant_latch_check(mut mc, probe, mut w)
}

fn test_watchdog_kick_sequence_overflow_and_max_history_overflow_atomic() {
	// max_history == max_int fails closed cleanly without panicking or allocating.
	if mut w_big := new_watchdog(make_cfg(0, 1000, 800, 0, .timeout_only, .mark_expired,
		.drop_oldest, max_int, unsafe { nil }, unsafe { nil }))
	{
		w_big.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	mut mc := make_manual_clock(1000)
	defer {
		mc.destroy()
	}
	mut w := new_watchdog(base_cfg()) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		w.destroy()
	}
	t0 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	w.start(t0, .power_on) or {
		errors.destroy_error(err)
		assert false
		return
	}
	_ = w.kick(t0, 1) or {
		errors.destroy_error(err)
		assert false
		return
	}

	// Simulate sequence saturation at max_u64: next kick must fail atomically with err_overflow
	// without wrapping w.seq to 0 or advancing deadline / mutating history.
	w.seq = max_u64
	dl_before := w.deadline_ns()
	hist_before := w.history_len()
	mc.advance(time.Duration(300)) or {
		errors.destroy_error(err)
		assert false
		return
	}
	t1 := mc.monotonic_now() or {
		errors.destroy_error(err)
		assert false
		return
	}
	if _ := w.kick(t1, 1) {
		assert false
	} else {
		assert errors.code_of(err) == err_overflow
		assert errors.category_of(err) == .invalid_input
		errors.destroy_error(err)
	}
	assert w.seq == max_u64
	assert w.deadline_ns() == dl_before
	assert w.history_len() == hist_before
	h := w.health(t1) or {
		errors.destroy_error(err)
		assert false
		return
	}
	assert h.last_heartbeat_seq == max_u64
	assert h.status == .healthy
}
