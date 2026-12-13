module main

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import base.resources
import drift_v
import embedded
import embedded.board
import embedded.drivers
import embedded.hal
import kernels.units
import os
import time
import x.json2

struct DriftPowerState {
mut:
	calls     int
	fail_next bool
}

fn drift_power_cb(user_data voidptr, target embedded.PowerState) !embedded.PowerState {
	mut st := unsafe { &DriftPowerState(user_data) }
	st.calls++
	if st.fail_next {
		return errors.new_literal(901, .unavailable, 'provider hw failure')
	}
	return target
}

struct DriftSensorState {
mut:
	mc         &clock.ManualClock = unsafe { nil }
	advance_ns i64
}

fn drift_core_sensor_read(user_data voidptr, ctx &bctx.Context) !hal.Sample {
	_ = ctx
	mut st := unsafe { &DriftSensorState(user_data) }
	if st.mc != unsafe { nil } && st.advance_ns > 0 {
		st.mc.advance(time.Duration(st.advance_ns))!
	}
	return hal.Sample{
		channel:   1
		raw_value: 2500
		timestamp: st.mc.monotonic_now()!
		quality:   .valid
		valid:     true
	}
}

fn make_core_drift_board(prof &realtime.ExecutionProfile, with_sleep bool) !board.Board {
	f_adc := [board.PinFunction.adc_in]
	defer {
		unsafe { f_adc.free() }
	}
	pins := [
		board.PinSpec{
			id:        1
			label:     'PA0'
			functions: f_adc
		},
	]
	defer {
		unsafe { pins.free() }
	}
	p_pins := [u32(1)]
	defer {
		unsafe { p_pins.free() }
	}
	periphs := [
		board.PeripheralSpec{
			id:           10
			name:         'adc0'
			kind:         .adc_unit
			base_addr:    0x40012000
			pin_ids:      p_pins
			max_clock_hz: 1_000_000
		},
	]
	defer {
		unsafe { periphs.free() }
	}
	sleep_st := if with_sleep {
		board.CapabilityState.supported
	} else {
		board.CapabilityState.unsupported
	}
	caps := [
		board.Capability{
			kind:  .adc
			state: .supported
		},
		board.Capability{
			kind:  .low_power_sleep
			state: sleep_st
		},
	]
	defer {
		unsafe { caps.free() }
	}
	return board.new_board(board.BoardConfig{
		id:           'core-drift'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      unsafe { prof }
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})
}

fn power_obs_label(obs embedded.PowerObservation) string {
	return match obs {
		.unset { 'unset' }
		.caller_declared { 'caller_declared' }
		.provider_observed { 'provider_observed' }
		.simulated_local { 'simulated_local' }
	}
}

fn read_vmod_version() !string {
	raw := os.read_file('v.mod')!
	defer {
		unsafe { raw.free() }
	}
	needle := "version: '"
	mut pos := 0
	for pos + needle.len <= raw.len {
		mut matched := true
		for j in 0 .. needle.len {
			if raw[pos + j] != needle[j] {
				matched = false
				break
			}
		}
		if matched {
			start := pos + needle.len
			mut end := start
			for end < raw.len && raw[end] != `'` {
				end++
			}
			if end > start && end < raw.len {
				return raw[start..end].clone()
			}
		}
		pos++
	}
	return errors.new_literal(embedded.err_invalid_config, .invalid_input, 'v.mod version not found')
}

fn power_state_label(st embedded.PowerState) string {
	return match st {
		.unset { 'unset' }
		.unknown { 'unknown' }
		.active { 'active' }
		.idle { 'idle' }
		.low_power { 'low_power' }
		.sleep { 'sleep' }
		.off { 'off' }
	}
}

fn run_core_case(mut ctx drift_v.DriftContext, case_id string) ! {
	op := ctx.when_str(case_id, 'operation')!
	mut ok := true
	mut err_code := ''
	mut category := ''
	mut int_out := i64(0)
	mut int_sec := i64(0)
	mut int_tert := i64(0)
	mut bool_out := false
	mut bool_sec := false
	mut text_out := ''
	mut items_out := []json2.Any{}

	match op {
		'version_and_device_flags' {
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut brd := make_core_drift_board(&prof, true)!
			defer {
				brd.destroy()
			}
			mut dev := embedded.new_device(embedded.DeviceConfig{
				board_ref:     &brd
				initial_power: .active
				max_io_bytes:  resources.finite_limit(64)
			})!
			defer {
				dev.destroy()
			}
			vmod_ver := read_vmod_version()!
			text_out = if embedded.version != '' && embedded.version == vmod_ver {
				'matches_vmod'
			} else {
				'mismatch'
			}
			unsafe { vmod_ver.free() }
			bool_out = dev.is_valid()
			bool_sec = dev.is_hard_realtime_certified()
		}
		'power_transition_valid' {
			use_prov := ctx.when_any(case_id, 'flag')!.bool()
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut brd := make_core_drift_board(&prof, true)!
			defer {
				brd.destroy()
			}
			mut pst := DriftPowerState{}
			pfn := if use_prov {
				embedded.PowerProviderFn(drift_power_cb)
			} else {
				unsafe { nil }
			}
			mut dev := embedded.new_device(embedded.DeviceConfig{
				board_ref:       &brd
				initial_power:   .active
				max_io_bytes:    resources.finite_limit(64)
				power_fn:        pfn
				power_user_data: voidptr(&pst)
			})!
			defer {
				dev.destroy()
			}
			s1 := dev.request_power_state(.sleep)!
			s2 := dev.request_power_state(.active)!
			int_out = i64(pst.calls)
			text_out = '${power_obs_label(dev.power_observation())}:${power_state_label(s1)}->${power_state_label(s2)}'
		}
		'power_transition_illegal' {
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut brd := make_core_drift_board(&prof, true)!
			defer {
				brd.destroy()
			}
			mut dev := embedded.new_device(embedded.DeviceConfig{
				board_ref:     &brd
				initial_power: .off
				max_io_bytes:  resources.finite_limit(64)
			})!
			defer {
				dev.destroy()
			}
			if _ := dev.request_power_state(.sleep) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			text_out = power_state_label(dev.power_state())
		}
		'power_sleep_and_provider_fail' {
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut brd_no_sleep := make_core_drift_board(&prof, false)!
			defer {
				brd_no_sleep.destroy()
			}
			mut dev1 := embedded.new_device(embedded.DeviceConfig{
				board_ref:     &brd_no_sleep
				initial_power: .active
				max_io_bytes:  resources.finite_limit(64)
			})!
			defer {
				dev1.destroy()
			}
			if _ := dev1.request_power_state(.sleep) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}

			mut brd_sleep := make_core_drift_board(&prof, true)!
			defer {
				brd_sleep.destroy()
			}
			mut pst := DriftPowerState{
				fail_next: true
			}
			mut dev2 := embedded.new_device(embedded.DeviceConfig{
				board_ref:       &brd_sleep
				initial_power:   .active
				max_io_bytes:    resources.finite_limit(64)
				power_fn:        drift_power_cb
				power_user_data: voidptr(&pst)
			})!
			defer {
				dev2.destroy()
			}
			if _ := dev2.request_power_state(.sleep) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			text_out = power_state_label(dev2.power_state())
		}
		'bounded_read_observed_latency' {
			budget_ns := ctx.when_int(case_id, 'int_input')!
			adv1 := ctx.when_int(case_id, 'int_arg')!
			adv2 := ctx.when_int(case_id, 'int_extra')!
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut brd := make_core_drift_board(&prof, true)!
			defer {
				brd.destroy()
			}
			mut h := hal.new_hal(&brd, hal.HalConfig{
				max_pins:        4
				max_peripherals: 2
				max_generation:  8
			})!
			defer {
				h.destroy()
			}
			claim := h.claim_peripheral(10, .adc_unit)!
			dcaps := [board.CapabilityKind.adc]
			defer {
				unsafe { dcaps.free() }
			}
			mut info := drivers.new_device_info(drivers.DeviceInfoConfig{
				vendor_id:     1
				product_id:    2
				revision:      1
				serial:        'CORE-1'
				peripheral_id: 10
				unit:          units.unit_celsius()
				capabilities:  dcaps
			})!
			defer {
				info.destroy()
			}
			now_ts := clock.new_timestamp(1000, 0, 0, .utc_z, 0, .system_utc)!
			mut mc := clock.new_manual_clock(now_ts, 1_000_000)!
			defer {
				mc.destroy()
			}
			mut sst := DriftSensorState{
				mc:         &mc
				advance_ns: adv1
			}
			mut drv := drivers.new_driver(mut h, claim, drivers.DriverConfig{
				info:          &info
				expected_kind: .adc_unit
				policy:        .raw_uncalibrated
				read_fn:       drift_core_sensor_read
				user_data:     voidptr(&sst)
			})!
			defer {
				drv.destroy()
			}
			drv.open()!
			mut dev := embedded.new_device(embedded.DeviceConfig{
				board_ref:     &brd
				initial_power: .active
				max_io_bytes:  resources.finite_limit(64)
			})!
			defer {
				dev.destroy()
			}
			clk_src := mc.monotonic_source()!
			mut bctx_inst := bctx.background_with_clock(clk_src)!
			defer {
				bctx_inst.destroy()
			}

			r1 := dev.read_sensor_bounded(&bctx_inst, mut drv, now_ts, time.Duration(budget_ns),
				.monotonic_manual, .fail_on_miss)!
			int_out = i64(r1.elapsed_ns)
			bool_out = r1.deadline_met
			bool_sec = r1.is_hard_realtime_certified

			sst.advance_ns = adv2
			r2 := dev.read_sensor_bounded(&bctx_inst, mut drv, now_ts, time.Duration(budget_ns),
				.monotonic_manual, .report_overrun)!
			int_sec = i64(r2.overrun_ns)
		}
		'bounded_read_missed' {
			budget_ns := ctx.when_int(case_id, 'int_input')!
			adv := ctx.when_int(case_id, 'int_arg')!
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut brd := make_core_drift_board(&prof, true)!
			defer {
				brd.destroy()
			}
			mut h := hal.new_hal(&brd, hal.HalConfig{
				max_pins:        4
				max_peripherals: 2
				max_generation:  8
			})!
			defer {
				h.destroy()
			}
			claim := h.claim_peripheral(10, .adc_unit)!
			dcaps := [board.CapabilityKind.adc]
			defer {
				unsafe { dcaps.free() }
			}
			mut info := drivers.new_device_info(drivers.DeviceInfoConfig{
				vendor_id:     1
				product_id:    2
				revision:      1
				serial:        'CORE-2'
				peripheral_id: 10
				unit:          units.unit_celsius()
				capabilities:  dcaps
			})!
			defer {
				info.destroy()
			}
			now_ts := clock.new_timestamp(1000, 0, 0, .utc_z, 0, .system_utc)!
			mut mc := clock.new_manual_clock(now_ts, 1_000_000)!
			defer {
				mc.destroy()
			}
			mut sst := DriftSensorState{
				mc:         &mc
				advance_ns: adv
			}
			mut drv := drivers.new_driver(mut h, claim, drivers.DriverConfig{
				info:          &info
				expected_kind: .adc_unit
				policy:        .raw_uncalibrated
				read_fn:       drift_core_sensor_read
				user_data:     voidptr(&sst)
			})!
			defer {
				drv.destroy()
			}
			drv.open()!
			mut dev := embedded.new_device(embedded.DeviceConfig{
				board_ref:     &brd
				initial_power: .active
				max_io_bytes:  resources.finite_limit(64)
			})!
			defer {
				dev.destroy()
			}
			clk_src := mc.monotonic_source()!
			mut bctx_inst := bctx.background_with_clock(clk_src)!
			defer {
				bctx_inst.destroy()
			}
			if _ := dev.read_sensor_bounded(&bctx_inst, mut drv, now_ts, time.Duration(budget_ns),
				.monotonic_manual, .fail_on_miss) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'fixed_buffer_limit' {
			lim := u64(ctx.when_int(case_id, 'int_limit')!)
			over_len := int(ctx.when_int(case_id, 'int_input')!)
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut brd := make_core_drift_board(&prof, true)!
			defer {
				brd.destroy()
			}
			mut dev := embedded.new_device(embedded.DeviceConfig{
				board_ref:     &brd
				initial_power: .active
				max_io_bytes:  resources.finite_limit(lim)
			})!
			defer {
				dev.destroy()
			}
			mut fb := dev.new_fixed_buffer(32, 8, true)!
			defer {
				fb.destroy()
			}
			p4 := [u8(1), 2, 3, 4]
			defer {
				unsafe { p4.free() }
			}
			_ = fb.append(p4)!
			big := []u8{len: over_len, cap: over_len, init: u8(0x55)}
			defer {
				unsafe { big.free() }
			}
			if _ := fb.append(big) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(fb.len())
		}
		'device_closed_and_zero' {
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut brd := make_core_drift_board(&prof, true)!
			defer {
				brd.destroy()
			}
			mut dev := embedded.new_device(embedded.DeviceConfig{
				board_ref:     &brd
				initial_power: .active
				max_io_bytes:  resources.finite_limit(64)
			})!
			defer {
				dev.destroy()
			}
			dev.close()!
			if _ := dev.request_power_state(.idle) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}

			mut zdev := embedded.Device{}
			defer {
				zdev.destroy()
			}
			if _ := zdev.request_power_state(.active) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}

			if mut bad_dev := embedded.new_device(embedded.DeviceConfig{
				board_ref:     &brd
				initial_power: .unset
				max_io_bytes:  resources.finite_limit(64)
			}) {
				bad_dev.destroy()
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
		}
		else {
			return error('unsupported operation: ${op}')
		}
	}

	mut obs_map := map[string]json2.Any{}
	obs_map['ok'] = json2.Any(ok)
	obs_map['error_code'] = json2.Any(err_code)
	obs_map['category'] = json2.Any(category)
	obs_map['int_output'] = json2.Any(int_out)
	obs_map['int_secondary'] = json2.Any(int_sec)
	obs_map['int_tertiary'] = json2.Any(int_tert)
	obs_map['bool_output'] = json2.Any(bool_out)
	obs_map['bool_secondary'] = json2.Any(bool_sec)
	obs_map['text_output'] = json2.Any(text_out)
	obs_map['items'] = json2.Any(items_out)
	obs := json2.Any(obs_map).json_str()
	defer {
		unsafe {
			if items_out.cap > 0 {
				items_out.free()
			}
			obs.free()
			if err_code != '' {
				err_code.free()
			}
			if text_out != '' && op != 'version_and_device_flags' && op != 'power_transition_illegal'
				&& op != 'power_sleep_and_provider_fail' {
				text_out.free()
			}
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn test_embedded_core_contract() ! {
	cases := [
		'version-parity-and-non-hard-rt-flag',
		'power-transition-provider-vs-simulated-provenance',
		'power-transition-illegal-rejected-atomically',
		'power-sleep-requires-board-capability-and-provider-fail-marks-unknown',
		'bounded-read-measures-provider-latency-and-report-overrun',
		'bounded-read-fail-on-miss-rejects-overrun',
		'fixed-buffer-enforces-io-limit-atomically',
		'device-closed-zero-value-and-unset-fail-closed',
	]
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'embedded-core'
		test:     'tools.drift.tests.embedded_core_drift_test#test_embedded_core_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_core_case(mut ctx, cid)!
		}
	})!
	assert outcome == 'passed'
}
