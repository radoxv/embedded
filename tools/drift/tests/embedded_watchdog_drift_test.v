module main

import base.clock
import base.errors
import drift_v
import embedded.watchdog
import time
import x.json2

struct DriftCbProbe {
mut:
	calls int
}

fn on_drift_expire(_watchdog_reason watchdog.ResetReason, _ts u64, user_data voidptr) {
	if user_data == unsafe { nil } {
		return
	}
	mut probe := unsafe { &DriftCbProbe(user_data) }
	probe.calls++
}

fn obs_map(ok bool, error_code string, category string, int_output i64, int_secondary i64, int_tertiary i64, bool_output bool, text_output string) json2.Any {
	return json2.Any({
		'ok':            json2.Any(ok)
		'error_code':    json2.Any(error_code)
		'category':      json2.Any(category)
		'int_output':    json2.Any(int_output)
		'int_secondary': json2.Any(int_secondary)
		'int_tertiary':  json2.Any(int_tertiary)
		'bool_output':   json2.Any(bool_output)
		'text_output':   json2.Any(text_output)
	})
}

fn status_label(st watchdog.HealthStatus) string {
	return match st {
		.unset { 'unset' }
		.unknown { 'unknown' }
		.healthy { 'healthy' }
		.degraded { 'degraded' }
		.expired { 'expired' }
	}
}

fn reset_label(r watchdog.ResetReason) string {
	return match r {
		.unset { 'unset' }
		.unknown { 'unknown' }
		.power_on { 'power_on' }
		.external_pin { 'external_pin' }
		.watchdog_timeout { 'watchdog_timeout' }
		.brownout { 'brownout' }
		.software_request { 'software_request' }
		.lockup { 'lockup' }
		.wake_from_deep_sleep { 'wake_from_deep_sleep' }
	}
}

fn record_and_check(mut ctx drift_v.DriftContext, case_id string, obs json2.Any) ! {
	ctx.record_observation_with_writes(case_id, obs, [])
	obs_json := obs.str()
	defer {
		unsafe { obs_json.free() }
	}
	ctx.check_projection(case_id, obs_json)!
}

fn new_mc(start_ns u64) !clock.ManualClock {
	wall := clock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	return clock.new_manual_clock(wall, start_ns)
}

fn run_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	ctx.record_touched_symbol('embedded.watchdog.Watchdog')
	match op {
		'wdg_unknown_then_healthy' {
			mut mc := new_mc(1000)!
			defer {
				mc.destroy()
			}
			mut w := watchdog.new_watchdog(watchdog.WatchdogConfig{
				clock_domain:          .monotonic_manual
				timeout_ns:            1000
				degraded_threshold_ns: 800
				min_interval_ns:       200
				window_policy:         .windowed
				expiry_action:         .mark_expired
				history_overflow:      .drop_oldest
				max_history:           8
			})!
			defer {
				w.destroy()
			}
			t0 := mc.monotonic_now()!
			w.start(t0, .power_on)!
			h0 := w.health(t0)!
			hb := w.kick(t0, 1)!
			h1 := w.health(t0)!
			txt := '${status_label(h0.status)}->${status_label(h1.status)}'
			record_and_check(mut ctx, case_id, obs_map(true, '', '', i64(hb.sequence), 0,
				0, h0.is_safety_supervisor, txt))!
		}
		'wdg_degraded_and_expire' {
			mut mc := new_mc(1000)!
			defer {
				mc.destroy()
			}
			mut probe := &DriftCbProbe{}
			defer {
				unsafe { free(probe) }
			}
			mut w := watchdog.new_watchdog(watchdog.WatchdogConfig{
				clock_domain:          .monotonic_manual
				timeout_ns:            1000
				degraded_threshold_ns: 800
				min_interval_ns:       200
				window_policy:         .windowed
				expiry_action:         .invoke_callback
				history_overflow:      .drop_oldest
				max_history:           8
				on_expire:             on_drift_expire
				user_data:             voidptr(probe)
			})!
			defer {
				w.destroy()
			}
			t0 := mc.monotonic_now()!
			w.start(t0, .power_on)!
			_ = w.kick(t0, 1)!
			mc.advance(time.Duration(800))!
			t_deg := mc.monotonic_now()!
			h_deg := w.health(t_deg)!
			mc.advance(time.Duration(201))!
			t_exp := mc.monotonic_now()!
			h_exp := w.evaluate(t_exp)!
			mut err_code := ''
			mut cat := ''
			if _ := w.kick(t_exp, 1) {
				return error('expected err_expired')
			} else {
				err_code = '${errors.code_of(err)}'
				cat = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			txt := '${status_label(h_deg.status)}->${status_label(h_exp.status)}'
			record_and_check(mut ctx, case_id, obs_map(false, err_code, cat, i64(h_exp.missed_count),
				i64(probe.calls), 0, false, txt))!
		}
		'wdg_window_early_kick' {
			mut mc := new_mc(1000)!
			defer {
				mc.destroy()
			}
			mut w := watchdog.new_watchdog(watchdog.WatchdogConfig{
				clock_domain:          .monotonic_manual
				timeout_ns:            1000
				degraded_threshold_ns: 800
				min_interval_ns:       200
				window_policy:         .windowed
				expiry_action:         .mark_expired
				history_overflow:      .drop_oldest
				max_history:           8
			})!
			defer {
				w.destroy()
			}
			t0 := mc.monotonic_now()!
			w.start(t0, .power_on)!
			_ = w.kick(t0, 1)!
			dl_before := w.deadline_ns()
			mc.advance(time.Duration(100))!
			t_early := mc.monotonic_now()!
			mut err_code := ''
			mut cat := ''
			if _ := w.kick(t_early, 1) {
				return error('expected err_early_kick')
			} else {
				err_code = '${errors.code_of(err)}'
				cat = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			dl_after := w.deadline_ns()
			h := w.health(t_early)!
			record_and_check(mut ctx, case_id, obs_map(false, err_code, cat, i64(h.early_kick_count),
				i64(h.last_heartbeat_seq), 0, dl_after == dl_before, ''))!
		}
		'wdg_clock_guards' {
			mut mc := new_mc(5000)!
			defer {
				mc.destroy()
			}
			mut w := watchdog.new_watchdog(watchdog.WatchdogConfig{
				clock_domain:          .monotonic_manual
				timeout_ns:            1000
				degraded_threshold_ns: 800
				min_interval_ns:       0
				window_policy:         .timeout_only
				expiry_action:         .mark_expired
				history_overflow:      .drop_oldest
				max_history:           8
			})!
			defer {
				w.destroy()
			}
			mut dom_code := ''
			mut dom_cat := ''
			w.start(clock.monotonic_now(), .power_on) or {
				dom_code = '${errors.code_of(err)}'
				dom_cat = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			t0 := mc.monotonic_now()!
			w.start(t0, .power_on)!
			mc.advance(time.Duration(100))!
			t1 := mc.monotonic_now()!
			_ = w.kick(t1, 1)!
			mut reg_code := i64(0)
			if _ := w.kick(t0, 1) {
				return error('expected err_clock_regression')
			} else {
				reg_code = i64(errors.code_of(err))
				errors.destroy_error(err)
			}

			mut mc_ovf := new_mc(max_u64 - 500)!
			defer {
				mc_ovf.destroy()
			}
			mut w_ovf := watchdog.new_watchdog(watchdog.WatchdogConfig{
				clock_domain:          .monotonic_manual
				timeout_ns:            1000
				degraded_threshold_ns: 800
				min_interval_ns:       0
				window_policy:         .timeout_only
				expiry_action:         .mark_expired
				history_overflow:      .drop_oldest
				max_history:           8
			})!
			defer {
				w_ovf.destroy()
			}
			t_ovf := mc_ovf.monotonic_now()!
			mut ovf_code := i64(0)
			w_ovf.start(t_ovf, .power_on) or {
				ovf_code = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			record_and_check(mut ctx, case_id, obs_map(false, dom_code, dom_cat, reg_code,
				ovf_code, 0, false, ''))!
		}
		'wdg_record_reset' {
			mut mc := new_mc(1000)!
			defer {
				mc.destroy()
			}
			mut w := watchdog.new_watchdog(watchdog.WatchdogConfig{
				clock_domain:          .monotonic_manual
				timeout_ns:            1000
				degraded_threshold_ns: 800
				min_interval_ns:       0
				window_policy:         .timeout_only
				expiry_action:         .mark_expired
				history_overflow:      .drop_oldest
				max_history:           8
			})!
			defer {
				w.destroy()
			}
			t0 := mc.monotonic_now()!
			w.start(t0, .power_on)!
			w.record_reset(t0, .brownout)!
			h := w.health(t0)!
			record_and_check(mut ctx, case_id, obs_map(true, '', '', i64(h.reset_count),
				0, 0, w.is_running(), reset_label(h.last_reset)))!
		}
		'wdg_health_purity' {
			mut mc := new_mc(1000)!
			defer {
				mc.destroy()
			}
			mut probe := &DriftCbProbe{}
			defer {
				unsafe { free(probe) }
			}
			mut w := watchdog.new_watchdog(watchdog.WatchdogConfig{
				clock_domain:          .monotonic_manual
				timeout_ns:            1000
				degraded_threshold_ns: 800
				min_interval_ns:       0
				window_policy:         .timeout_only
				expiry_action:         .invoke_callback
				history_overflow:      .drop_oldest
				max_history:           8
				on_expire:             on_drift_expire
				user_data:             voidptr(probe)
			})!
			defer {
				w.destroy()
			}
			t0 := mc.monotonic_now()!
			w.start(t0, .power_on)!
			mc.advance(time.Duration(1500))!
			t_after := mc.monotonic_now()!
			h := w.health(t_after)!
			record_and_check(mut ctx, case_id, obs_map(true, '', '', i64(probe.calls),
				0, 0, h.is_safety_supervisor, status_label(h.status)))!
		}
		'wdg_history_drain' {
			limit := int(ctx.when_int(case_id, 'int_limit')!)
			mut mc := new_mc(1000)!
			defer {
				mc.destroy()
			}
			mut w := watchdog.new_watchdog(watchdog.WatchdogConfig{
				clock_domain:          .monotonic_manual
				timeout_ns:            1000
				degraded_threshold_ns: 800
				min_interval_ns:       0
				window_policy:         .timeout_only
				expiry_action:         .mark_expired
				history_overflow:      .drop_oldest
				max_history:           limit
			})!
			defer {
				w.destroy()
			}
			t0 := mc.monotonic_now()!
			w.start(t0, .power_on)!
			for i in 0 .. 4 {
				mc.advance(time.Duration(100))!
				ti := mc.monotonic_now()!
				_ = w.kick(ti, u32(i + 1))!
			}
			mut out := []watchdog.WatchdogEvent{len: 8}
			defer {
				unsafe { out.free() }
			}
			drained := w.drain_events(mut out)
			rem := w.history_len()
			record_and_check(mut ctx, case_id, obs_map(true, '', '', i64(drained), i64(rem),
				0, false, ''))!
		}
		'wdg_zero_unset' {
			mut mc := new_mc(1000)!
			defer {
				mc.destroy()
			}
			t0 := mc.monotonic_now()!
			z := watchdog.Watchdog{}
			mut z_code := ''
			mut z_cat := ''
			if _ := z.health(t0) {
				return error('expected err_uninitialized')
			} else {
				z_code = '${errors.code_of(err)}'
				z_cat = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			mut unset_code := i64(0)
			if _ := watchdog.new_watchdog(watchdog.WatchdogConfig{
				clock_domain:          .monotonic_manual
				timeout_ns:            1000
				degraded_threshold_ns: 800
				min_interval_ns:       0
				window_policy:         .unset
				expiry_action:         .mark_expired
				history_overflow:      .drop_oldest
				max_history:           4
			})
			{
				return error('expected err_invalid_config')
			} else {
				unset_code = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			record_and_check(mut ctx, case_id, obs_map(false, z_code, z_cat, unset_code,
				0, 0, false, ''))!
		}
		else {
			return error('unknown operation: ${op}')
		}
	}
}

fn test_embedded_watchdog_drift() {
	cases := [
		'unknown-before-first-kick-then-healthy',
		'degraded-threshold-and-expiry-triggers-callback-once',
		'windowed-early-kick-preserves-deadline-and-sequence',
		'clock-domain-regression-and-deadline-overflow-rejected',
		'record-reset-disarms-and-preserves-reason',
		'health-is-pure-readonly-and-never-safety-supervisor',
		'history-ring-bounded-and-drainable',
		'watchdog-zero-value-and-unset-fail-closed',
	]
	_ = drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'embedded-watchdog'
		test:     'WatchdogDriftTest#test_embedded_watchdog_drift'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for case_id in ctx.cases {
			run_case(mut ctx, case_id)!
		}
	}) or {
		errors.destroy_error(err)
		assert false
		return
	}
}
