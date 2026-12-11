module main

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import drift_v
import embedded.board
import embedded.drivers
import embedded.hal
import kernels.units
import math
import x.json2

struct DriftDriverState {
mut:
	raw_value   i64
	quality     hal.SampleQuality = .valid
	ts          clock.Instant
	close_calls int
}

fn drift_driver_read(user_data voidptr, ctx &bctx.Context) !hal.Sample {
	_ = ctx
	st := unsafe { &DriftDriverState(user_data) }
	return hal.Sample{
		channel:   1
		raw_value: st.raw_value
		timestamp: st.ts
		quality:   st.quality
		valid:     true
	}
}

fn drift_driver_close(user_data voidptr) {
	mut st := unsafe { &DriftDriverState(user_data) }
	st.close_calls++
}

fn make_drift_driver_board(prof &realtime.ExecutionProfile, with_i2c bool) !board.Board {
	f_adc := [board.PinFunction.adc_in]
	defer {
		unsafe { f_adc.free() }
	}
	f_i2c := [board.PinFunction.i2c_sda, board.PinFunction.i2c_scl]
	defer {
		unsafe { f_i2c.free() }
	}
	pins := [
		board.PinSpec{
			id:        1
			label:     'PA0'
			functions: f_adc
		},
		board.PinSpec{
			id:        2
			label:     'PB0'
			functions: f_i2c
		},
	]
	defer {
		unsafe { pins.free() }
	}
	p_adc := [u32(1)]
	defer {
		unsafe { p_adc.free() }
	}
	p_sen := [u32(2)]
	defer {
		unsafe { p_sen.free() }
	}
	periphs := [
		board.PeripheralSpec{
			id:           10
			name:         'adc0'
			kind:         .adc_unit
			base_addr:    0x40012000
			pin_ids:      p_adc
			max_clock_hz: 1_000_000
		},
		board.PeripheralSpec{
			id:           20
			name:         'temp0'
			kind:         .sensor
			base_addr:    0x40014000
			pin_ids:      p_sen
			max_clock_hz: 400_000
		},
	]
	defer {
		unsafe { periphs.free() }
	}
	i2c_st := if with_i2c { board.CapabilityState.supported } else { board.CapabilityState.unknown }
	caps := [
		board.Capability{
			kind:  .adc
			state: .supported
		},
		board.Capability{
			kind:  .i2c
			state: i2c_st
		},
	]
	defer {
		unsafe { caps.free() }
	}
	return board.new_board(board.BoardConfig{
		id:           'drv-drift'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      unsafe { prof }
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})
}

fn make_drift_ts(unix_sec i64) !clock.Timestamp {
	return clock.new_timestamp(unix_sec, 0, 0, .utc_z, 0, .system_utc)
}

fn run_drivers_case(mut ctx drift_v.DriftContext, case_id string) ! {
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
	mut free_text := false
	mut items_out := []json2.Any{}

	match op {
		'driver_calibrated_good' {
			raw_in := ctx.when_int(case_id, 'int_input')!
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut b := make_drift_driver_board(&prof, true)!
			defer {
				b.destroy()
			}
			mut h := hal.new_hal(&b, hal.HalConfig{
				max_pins:        8
				max_peripherals: 4
				max_generation:  16
			})!
			defer {
				h.destroy()
			}
			c := h.claim_peripheral(10, .adc_unit)!
			caps := [board.CapabilityKind.adc]
			defer {
				unsafe { caps.free() }
			}
			mut info := drivers.new_device_info(drivers.DeviceInfoConfig{
				vendor_id:     1
				product_id:    2
				revision:      1
				serial:        'SN1'
				peripheral_id: 10
				unit:          units.unit_celsius()
				capabilities:  caps
			})!
			defer {
				info.destroy()
			}
			mut st := DriftDriverState{
				raw_value: raw_in
				quality:   .valid
				ts:        clock.monotonic_now()
			}
			mut d := drivers.new_driver(mut h, c, drivers.DriverConfig{
				info:          &info
				expected_kind: .adc_unit
				policy:        .require_valid_calibration
				read_fn:       drift_driver_read
				close_fn:      drift_driver_close
				user_data:     voidptr(&st)
			})!
			defer {
				d.destroy()
			}
			cal := drivers.new_calibration(drivers.CalibrationConfig{
				version:     1
				unit:        units.unit_celsius()
				scale:       0.01
				offset:      0.0
				min_valid:   -40.0
				max_valid:   125.0
				issued_at:   make_drift_ts(1000)!
				valid_until: make_drift_ts(2000)!
			})!
			d.set_calibration(cal)!
			d.open()!
			bg := bctx.background()
			r := d.read(&bg, make_drift_ts(1500)!)!
			int_out = r.raw_value
			int_sec = i64(r.calibration_version)
			centi := i64(math.round(r.value.value() * 100.0))
			int_tert = centi
			text_out = 'good:${centi / 100}.${centi % 100:02d}'
			free_text = true
		}
		'driver_expired_strict' {
			raw_in := ctx.when_int(case_id, 'int_input')!
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut b := make_drift_driver_board(&prof, true)!
			defer {
				b.destroy()
			}
			mut h := hal.new_hal(&b, hal.HalConfig{
				max_pins:        8
				max_peripherals: 4
				max_generation:  16
			})!
			defer {
				h.destroy()
			}
			c := h.claim_peripheral(10, .adc_unit)!
			caps := [board.CapabilityKind.adc]
			defer {
				unsafe { caps.free() }
			}
			mut info := drivers.new_device_info(drivers.DeviceInfoConfig{
				vendor_id:     1
				product_id:    2
				revision:      1
				serial:        'SN2'
				peripheral_id: 10
				unit:          units.unit_celsius()
				capabilities:  caps
			})!
			defer {
				info.destroy()
			}
			mut st := DriftDriverState{
				raw_value: raw_in
				quality:   .valid
				ts:        clock.monotonic_now()
			}
			mut d := drivers.new_driver(mut h, c, drivers.DriverConfig{
				info:          &info
				expected_kind: .adc_unit
				policy:        .require_valid_calibration
				read_fn:       drift_driver_read
				user_data:     voidptr(&st)
			})!
			defer {
				d.destroy()
			}
			cal := drivers.new_calibration(drivers.CalibrationConfig{
				version:     1
				unit:        units.unit_celsius()
				scale:       0.01
				offset:      0.0
				min_valid:   -40.0
				max_valid:   125.0
				issued_at:   make_drift_ts(1000)!
				valid_until: make_drift_ts(2000)!
			})!
			d.set_calibration(cal)!
			d.open()!
			bg := bctx.background()
			if _ := d.read(&bg, make_drift_ts(2500)!) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'driver_expired_and_raw' {
			raw_in := ctx.when_int(case_id, 'int_input')!
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut b := make_drift_driver_board(&prof, true)!
			defer {
				b.destroy()
			}
			mut h := hal.new_hal(&b, hal.HalConfig{
				max_pins:        8
				max_peripherals: 4
				max_generation:  16
			})!
			defer {
				h.destroy()
			}
			c1 := h.claim_peripheral(10, .adc_unit)!
			c2 := h.claim_peripheral(20, .sensor)!
			caps := [board.CapabilityKind.adc]
			defer {
				unsafe { caps.free() }
			}
			mut info1 := drivers.new_device_info(drivers.DeviceInfoConfig{
				vendor_id:     1
				product_id:    2
				revision:      1
				serial:        'SN3A'
				peripheral_id: 10
				unit:          units.unit_celsius()
				capabilities:  caps
			})!
			defer {
				info1.destroy()
			}
			mut info2 := drivers.new_device_info(drivers.DeviceInfoConfig{
				vendor_id:     1
				product_id:    3
				revision:      1
				serial:        'SN3B'
				peripheral_id: 20
				unit:          units.unit_celsius()
				capabilities:  caps
			})!
			defer {
				info2.destroy()
			}
			mut st := DriftDriverState{
				raw_value: raw_in
				quality:   .valid
				ts:        clock.monotonic_now()
			}
			mut d1 := drivers.new_driver(mut h, c1, drivers.DriverConfig{
				info:          &info1
				expected_kind: .adc_unit
				policy:        .allow_expired_degraded
				read_fn:       drift_driver_read
				user_data:     voidptr(&st)
			})!
			defer {
				d1.destroy()
			}
			cal := drivers.new_calibration(drivers.CalibrationConfig{
				version:     1
				unit:        units.unit_celsius()
				scale:       0.01
				offset:      0.0
				min_valid:   -40.0
				max_valid:   125.0
				issued_at:   make_drift_ts(1000)!
				valid_until: make_drift_ts(2000)!
			})!
			d1.set_calibration(cal)!
			d1.open()!
			bg := bctx.background()
			r1 := d1.read(&bg, make_drift_ts(2500)!)!
			int_out = i64(r1.calibration_version)

			mut d2 := drivers.new_driver(mut h, c2, drivers.DriverConfig{
				info:                &info2
				expected_kind:       .sensor
				required_capability: .adc
				policy:              .raw_uncalibrated
				read_fn:             drift_driver_read
				user_data:           voidptr(&st)
			})!
			defer {
				d2.destroy()
			}
			d2.open()!
			r2 := d2.read(&bg, make_drift_ts(2500)!)!
			bool_out = r2.value.unit().dimension().equals(units.unit_scalar().dimension())
				&& r2.value.unit().scale() == 1.0
			if r1.quality == .degraded_expired_calibration && r2.quality == .degraded_uncalibrated {
				text_out = 'degraded_expired_calibration|degraded_uncalibrated'
			}
		}
		'driver_saturated_stale_inexact' {
			raw_in := ctx.when_int(case_id, 'int_input')!
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut b := make_drift_driver_board(&prof, true)!
			defer {
				b.destroy()
			}
			mut h := hal.new_hal(&b, hal.HalConfig{
				max_pins:        8
				max_peripherals: 4
				max_generation:  16
			})!
			defer {
				h.destroy()
			}
			c := h.claim_peripheral(10, .adc_unit)!
			caps := [board.CapabilityKind.adc]
			defer {
				unsafe { caps.free() }
			}
			mut info := drivers.new_device_info(drivers.DeviceInfoConfig{
				vendor_id:     1
				product_id:    2
				revision:      1
				serial:        'SN4'
				peripheral_id: 10
				unit:          units.unit_celsius()
				capabilities:  caps
			})!
			defer {
				info.destroy()
			}
			mut st := DriftDriverState{
				raw_value: raw_in
				quality:   .valid
				ts:        clock.monotonic_now()
			}
			mut d := drivers.new_driver(mut h, c, drivers.DriverConfig{
				info:          &info
				expected_kind: .adc_unit
				policy:        .require_valid_calibration
				read_fn:       drift_driver_read
				user_data:     voidptr(&st)
			})!
			defer {
				d.destroy()
			}
			cal := drivers.new_calibration(drivers.CalibrationConfig{
				version:     1
				unit:        units.unit_celsius()
				scale:       0.01
				offset:      0.0
				min_valid:   -40.0
				max_valid:   125.0
				issued_at:   make_drift_ts(1000)!
				valid_until: make_drift_ts(2000)!
			})!
			d.set_calibration(cal)!
			d.open()!
			bg := bctx.background()
			r_sat := d.read(&bg, make_drift_ts(1500)!)!
			int_out = i64(r_sat.value.value())

			st.raw_value = 2500
			st.quality = .stale
			r_stale := d.read(&bg, make_drift_ts(1500)!)!
			if r_sat.quality == .saturated && r_stale.quality == .stale {
				text_out = 'saturated|stale'
			}

			st.raw_value = drivers.max_exact_raw_magnitude + 1
			st.quality = .valid
			if _ := d.read(&bg, make_drift_ts(1500)!) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'driver_unit_mismatch' {
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut b := make_drift_driver_board(&prof, true)!
			defer {
				b.destroy()
			}
			mut h := hal.new_hal(&b, hal.HalConfig{
				max_pins:        8
				max_peripherals: 4
				max_generation:  16
			})!
			defer {
				h.destroy()
			}
			c := h.claim_peripheral(10, .adc_unit)!
			caps := [board.CapabilityKind.adc]
			defer {
				unsafe { caps.free() }
			}
			mut info := drivers.new_device_info(drivers.DeviceInfoConfig{
				vendor_id:     1
				product_id:    2
				revision:      1
				serial:        'SN5'
				peripheral_id: 10
				unit:          units.unit_celsius()
				capabilities:  caps
			})!
			defer {
				info.destroy()
			}
			mut st := DriftDriverState{
				raw_value: 2500
				quality:   .valid
				ts:        clock.monotonic_now()
			}
			mut d := drivers.new_driver(mut h, c, drivers.DriverConfig{
				info:          &info
				expected_kind: .adc_unit
				policy:        .require_valid_calibration
				read_fn:       drift_driver_read
				user_data:     voidptr(&st)
			})!
			defer {
				d.destroy()
			}
			cal_ok := drivers.new_calibration(drivers.CalibrationConfig{
				version:     1
				unit:        units.unit_celsius()
				scale:       0.01
				offset:      0.0
				min_valid:   -40.0
				max_valid:   125.0
				issued_at:   make_drift_ts(1000)!
				valid_until: make_drift_ts(2000)!
			})!
			d.set_calibration(cal_ok)!
			cal_bad := drivers.new_calibration(drivers.CalibrationConfig{
				version:     2
				unit:        units.unit_pascal()
				scale:       1.0
				offset:      0.0
				min_valid:   0.0
				max_valid:   1000.0
				issued_at:   make_drift_ts(1000)!
				valid_until: make_drift_ts(2000)!
			})!
			if _ := d.set_calibration(cal_bad) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(d.calibration_version())
		}
		'driver_missing_capability' {
			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut b := make_drift_driver_board(&prof, false)!
			defer {
				b.destroy()
			}
			mut h := hal.new_hal(&b, hal.HalConfig{
				max_pins:        8
				max_peripherals: 4
				max_generation:  16
			})!
			defer {
				h.destroy()
			}
			c := h.claim_peripheral(20, .sensor)!
			caps := [board.CapabilityKind.i2c]
			defer {
				unsafe { caps.free() }
			}
			mut info := drivers.new_device_info(drivers.DeviceInfoConfig{
				vendor_id:     1
				product_id:    2
				revision:      1
				serial:        'SN6'
				peripheral_id: 20
				unit:          units.unit_celsius()
				capabilities:  caps
			})!
			defer {
				info.destroy()
			}
			mut st := DriftDriverState{
				raw_value: 2500
				quality:   .valid
				ts:        clock.monotonic_now()
			}
			if mut d := drivers.new_driver(mut h, c, drivers.DriverConfig{
				info:                &info
				expected_kind:       .sensor
				required_capability: .i2c
				policy:              .raw_uncalibrated
				read_fn:             drift_driver_read
				user_data:           voidptr(&st)
			}) {
				d.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'driver_invalid_timestamp' {
			if _ := drivers.new_calibration(drivers.CalibrationConfig{
				version:     1
				unit:        units.unit_celsius()
				scale:       0.01
				offset:      0.0
				min_valid:   -40.0
				max_valid:   125.0
				issued_at:   clock.Timestamp{}
				valid_until: make_drift_ts(2000)!
			}) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'driver_closed_zero_unset' {
			mut zd := drivers.Driver{}
			defer {
				zd.destroy()
			}
			bg := bctx.background()
			if _ := zd.read(&bg, make_drift_ts(1000)!) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}

			mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
			defer {
				prof.destroy()
			}
			mut b := make_drift_driver_board(&prof, true)!
			defer {
				b.destroy()
			}
			mut h := hal.new_hal(&b, hal.HalConfig{
				max_pins:        8
				max_peripherals: 4
				max_generation:  16
			})!
			defer {
				h.destroy()
			}
			c := h.claim_peripheral(10, .adc_unit)!
			caps := [board.CapabilityKind.adc]
			defer {
				unsafe { caps.free() }
			}
			mut info := drivers.new_device_info(drivers.DeviceInfoConfig{
				vendor_id:     1
				product_id:    2
				revision:      1
				serial:        'SN8'
				peripheral_id: 10
				unit:          units.unit_celsius()
				capabilities:  caps
			})!
			defer {
				info.destroy()
			}
			mut st := DriftDriverState{
				raw_value: 2500
				quality:   .valid
				ts:        clock.monotonic_now()
			}
			if mut d_unset := drivers.new_driver(mut h, c, drivers.DriverConfig{
				info:          &info
				expected_kind: .adc_unit
				policy:        .unset
				read_fn:       drift_driver_read
				user_data:     voidptr(&st)
			}) {
				d_unset.destroy()
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}

			mut d := drivers.new_driver(mut h, c, drivers.DriverConfig{
				info:          &info
				expected_kind: .adc_unit
				policy:        .raw_uncalibrated
				read_fn:       drift_driver_read
				close_fn:      drift_driver_close
				user_data:     voidptr(&st)
			})!
			defer {
				d.destroy()
			}
			d.open()!
			d.close()!
			if _ := d.open() {
			} else {
				int_tert = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if _ := d.read(&bg, make_drift_ts(1000)!) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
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
			if free_text && text_out != '' {
				text_out.free()
			}
			obs_map.free()
		}
	}
	ctx.check_projection(case_id, obs)!
	if !ctx.in_mutation {
		payload := json2.decode[json2.Any](obs)!
		ctx.record_observation_with_writes(case_id, payload, []string{})
	}
}

fn test_embedded_drivers_contract() ! {
	cases := [
		'calibrated-reading-good-with-provenance-and-value',
		'expired-calibration-rejected-under-strict-policy',
		'expired-degraded-and-raw-uncalibrated-scalar-unit',
		'calibration-saturation-stale-and-inexact-raw-rejected',
		'unit-dimension-mismatch-rejected-atomically',
		'driver-missing-board-capability-rejected',
		'calibration-invalid-timestamp-rejected',
		'driver-terminal-close-zero-value-and-unset-fail-closed',
	]
	defer {
		unsafe { cases.free() }
	}
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'embedded-drivers'
		test:     'tools.drift.tests.embedded_drivers_drift_test#test_embedded_drivers_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_drivers_case(mut ctx, cid)!
		}
	})!
	if outcome != '' {
		unsafe { outcome.free() }
	}
}
