module watchdog

import base.clock
import base.errors
import time

struct TimelineModel {
mut:
	timeout_ns            u64
	degraded_threshold_ns u64
	min_interval_ns       u64
	max_history           int
	running               bool
	expired               bool
	has_hb                bool
	deadline              u64
	last_kick             u64
	seq                   u64
	missed_count          u64
	early_kick_count      u64
	reset_count           u64
	history_count         int
	history_dropped       u64
}

fn (mut m TimelineModel) push_hist() {
	if m.history_count >= m.max_history {
		m.history_dropped++
	} else {
		m.history_count++
	}
}

fn (m &TimelineModel) expected_status(now_ns u64) HealthStatus {
	if !m.running {
		return .unknown
	}
	if m.expired || now_ns > m.deadline {
		return .expired
	}
	if !m.has_hb {
		return .unknown
	}
	if now_ns - m.last_kick >= m.degraded_threshold_ns {
		return .degraded
	}
	return .healthy
}

fn xorshift64(s u64) u64 {
	mut x := s
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	return x
}

fn test_watchdog_timeline_laws_pinned_seed() {
	wall := clock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual) or {
		errors.destroy_error(err)
		assert false
		return
	}
	mut mc := clock.new_manual_clock(wall, 10_000) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		mc.destroy()
	}

	timeout_ns := u64(1000)
	degraded_ns := u64(700)
	min_int_ns := u64(250)
	max_hist := 6

	mut w := new_watchdog(WatchdogConfig{
		clock_domain:          .monotonic_manual
		timeout_ns:            timeout_ns
		degraded_threshold_ns: degraded_ns
		min_interval_ns:       min_int_ns
		window_policy:         .windowed
		expiry_action:         .mark_expired
		history_overflow:      .drop_oldest
		max_history:           max_hist
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
	defer {
		w.destroy()
	}

	mut model := TimelineModel{
		timeout_ns:            timeout_ns
		degraded_threshold_ns: degraded_ns
		min_interval_ns:       min_int_ns
		max_history:           max_hist
	}

	mut rng := u64(0x5eed_cafe_beef_1234)
	for step in 0 .. 200 {
		// Advance by 0..600ns (covers early kicks, healthy, degraded, and late/expired).
		rng = xorshift64(rng)
		dt := rng % 601
		mc.advance(time.Duration(i64(dt))) or {
			errors.destroy_error(err)
			assert false
			return
		}
		now := mc.monotonic_now() or {
			errors.destroy_error(err)
			assert false
			return
		}
		now_ns := now.nanos()
		rng = xorshift64(rng)
		op := rng % 10

		if op < 2 {
			// start
			if !model.running {
				w.start(now, .power_on) or {
					errors.destroy_error(err)
					assert false
					return
				}
				model.running = true
				model.expired = false
				model.has_hb = false
				model.last_kick = now_ns
				model.deadline = now_ns + timeout_ns
				model.push_hist()
			} else {
				w.start(now, .power_on) or {
					assert errors.code_of(err) == err_already_started
					errors.destroy_error(err)
				}
			}
		} else if op < 6 {
			// kick
			if !model.running {
				if _ := w.kick(now, u32(step)) {
					assert false
				} else {
					assert errors.code_of(err) == err_not_started
					errors.destroy_error(err)
				}
			} else if model.expired {
				if _ := w.kick(now, u32(step)) {
					assert false
				} else {
					assert errors.code_of(err) == err_expired
					errors.destroy_error(err)
				}
			} else if now_ns > model.deadline {
				if _ := w.kick(now, u32(step)) {
					assert false
				} else {
					assert errors.code_of(err) == err_expired
					errors.destroy_error(err)
				}
				model.expired = true
				model.missed_count++
				model.push_hist()
			} else if model.has_hb && (now_ns - model.last_kick) < min_int_ns {
				if _ := w.kick(now, u32(step)) {
					assert false
				} else {
					assert errors.code_of(err) == err_early_kick
					errors.destroy_error(err)
				}
				model.early_kick_count++
				model.push_hist()
			} else {
				hb := w.kick(now, u32(step)) or {
					errors.destroy_error(err)
					assert false
					return
				}
				model.has_hb = true
				model.last_kick = now_ns
				model.deadline = now_ns + timeout_ns
				model.seq++
				model.push_hist()
				assert hb.sequence == model.seq
				assert hb.deadline.target_ns() == model.deadline
			}
		} else if op < 8 {
			// evaluate
			if !model.running {
				if _ := w.evaluate(now) {
					assert false
				} else {
					assert errors.code_of(err) == err_not_started
					errors.destroy_error(err)
				}
			} else {
				if !model.expired && now_ns > model.deadline {
					model.expired = true
					model.missed_count++
					model.push_hist()
				}
				h := w.evaluate(now) or {
					errors.destroy_error(err)
					assert false
					return
				}
				assert h.status == model.expected_status(now_ns)
				assert !h.is_safety_supervisor
			}
		} else if op == 8 {
			// record_reset
			w.record_reset(now, .software_request) or {
				errors.destroy_error(err)
				assert false
				return
			}
			model.running = false
			model.expired = false
			model.reset_count++
			model.push_hist()
		} else {
			// stop
			if !model.running {
				w.stop(now) or {
					assert errors.code_of(err) == err_not_started
					errors.destroy_error(err)
				}
			} else {
				w.stop(now) or {
					errors.destroy_error(err)
					assert false
					return
				}
				model.running = false
				model.expired = false
				model.push_hist()
			}
		}

		// Verify read-only health(), deadline_ns(), and history bounds every step.
		h_ro := w.health(now) or {
			errors.destroy_error(err)
			assert false
			return
		}
		assert h_ro.status == model.expected_status(now_ns)
		assert h_ro.last_heartbeat_seq == model.seq
		assert h_ro.missed_count == model.missed_count
		assert h_ro.early_kick_count == model.early_kick_count
		assert h_ro.reset_count == model.reset_count
		assert !h_ro.is_safety_supervisor
		expected_dl := if model.running { model.deadline } else { u64(0) }
		assert w.deadline_ns() == expected_dl
		assert w.history_len() == model.history_count
		assert w.history_dropped_count() == model.history_dropped
	}
}
