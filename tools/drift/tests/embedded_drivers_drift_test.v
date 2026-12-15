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
import time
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

fn check_drift_f32_nz_bits(nz32 f32) !u64 {
	m1 := drivers.median3_f32(nz32, nz32, nz32)!
	m2 := drivers.median3_f32(f32(1.0), nz32, f32(-1.0))!
	return u64(math.f32_bits(m1)) | u64(math.f32_bits(m2))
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
		'median_network_sizes' {
			raw_items := ctx.when_any(case_id, 'samples')!.as_array()
			mut arr := []i64{len: raw_items.len, cap: raw_items.len}
			defer {
				unsafe { arr.free() }
			}
			for i in 0 .. raw_items.len {
				arr[i] = raw_items[i].i64()
			}
			m3 := drivers.median_i64(arr[0..3])!
			m5 := drivers.median_i64(arr[0..5])!
			m7 := drivers.median_i64(arr[0..7])!
			m9 := drivers.median_i64(arr[0..9])!
			items_out = []json2.Any{cap: 4}
			items_out << json2.Any(m3)
			items_out << json2.Any(m5)
			items_out << json2.Any(m7)
			items_out << json2.Any(m9)

			int_out = i64(drivers.MedianWindow.w3.comparison_count())
			int_sec = i64(drivers.MedianWindow.w5.comparison_count())
			int_tert = i64(drivers.MedianWindow.w9.comparison_count())
			text_out = '${drivers.MedianWindow.w3.comparison_count()}|${drivers.MedianWindow.w5.comparison_count()}|${drivers.MedianWindow.w7.comparison_count()}|${drivers.MedianWindow.w9.comparison_count()}'
			free_text = true

			ext_i64 := drivers.median3_i64(min_i64, max_i64, min_i64 + 1) == min_i64 + 1
			ext_i32 := drivers.median3_i32(min_i32, max_i32, min_i32 + 1) == min_i32 + 1
			bool_out = ext_i64 && ext_i32

			nz64 := math.f64_from_bits(u64(0x8000_0000_0000_0000))
			nz32 := math.f32_from_bits(u32(0x8000_0000))
			c64_a := drivers.median3_f64(nz64, nz64, nz64)!
			c64_b := drivers.median3_f64(1.0, nz64, -1.0)!
			c32_bits := check_drift_f32_nz_bits(nz32)!
			bool_sec = math.f64_bits(c64_a) == u64(0) && math.f64_bits(c64_b) == u64(0)
				&& c32_bits == u64(0)
		}
		'median_network_invalid' {
			bad_len := int(ctx.when_int(case_id, 'int_input')!)
			if _ := drivers.median3_f64(math.nan(), 1.0, 2.0) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if _ := drivers.median5_f64(1.0, math.inf(1), 2.0, 3.0, 4.0) {
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			zf := drivers.ScalarMedianFilter{}
			if _ := zf.median() {
			} else {
				int_tert = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if _ := drivers.new_scalar_median_filter(.unset) {
			} else {
				bool_out = errors.code_of(err) == drivers.err_invalid_config
				errors.destroy_error(err)
			}
			mut bad_buf := []f64{len: bad_len, cap: bad_len}
			defer {
				unsafe { bad_buf.free() }
			}
			if _ := drivers.median_f64(bad_buf) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'median_filter_reading_quality' {
			raw_items := ctx.when_any(case_id, 'samples')!.as_array()
			obs := make_drift_ts(1500)!
			inst := clock.monotonic_now()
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
			mut f3 := drivers.new_median_filter3(drivers.MedianFilterConfig{
				unit:                 units.unit_celsius()
				source_peripheral_id: 10
				calibration_version:  1
				quality_policy:       .require_all_good
			})!
			q0, qual0 := cal.apply(raw_items[0].i64(), obs)!
			f3.push(drivers.Reading{
				value:                q0
				raw_value:            raw_items[0].i64()
				quality:              qual0
				timestamp:            inst
				observed_at:          obs
				source_peripheral_id: 10
				calibration_version:  1
			})!
			if _ := f3.median() {
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			q1, qual1 := cal.apply(raw_items[1].i64(), obs)!
			q2, qual2 := cal.apply(raw_items[2].i64(), obs)!
			f3.push(drivers.Reading{
				value:                q1
				raw_value:            raw_items[1].i64()
				quality:              qual1
				timestamp:            inst
				observed_at:          obs
				source_peripheral_id: 10
				calibration_version:  1
			})!
			f3.push(drivers.Reading{
				value:                q2
				raw_value:            raw_items[2].i64()
				quality:              qual2
				timestamp:            inst
				observed_at:          obs
				source_peripheral_id: 10
				calibration_version:  1
			})!
			if _ := f3.push(drivers.Reading{
				value:                q1
				raw_value:            raw_items[1].i64()
				quality:              .stale
				timestamp:            inst
				observed_at:          obs
				source_peripheral_id: 10
				calibration_version:  1
			}) {
			} else {
				int_tert = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			m3 := f3.median()!
			bool_out = m3.quality == .good && i64(math.round(m3.value.value() * 100.0)) == 2000

			mut f5 := drivers.new_median_filter5(drivers.MedianFilterConfig{
				unit:                 units.unit_celsius()
				source_peripheral_id: 10
				calibration_version:  1
				quality_policy:       .propagate_worst_quality
			})!
			for i in 0 .. 5 {
				rv := raw_items[i].i64()
				qi, qu := cal.apply(rv, obs)!
				f5.push(drivers.Reading{
					value:                qi
					raw_value:            rv
					quality:              qu
					timestamp:            inst
					observed_at:          obs
					source_peripheral_id: 10
					calibration_version:  1
				})!
			}
			m5_sat := f5.median()!
			int_out = i64(math.round(m5_sat.value.value() * 100.0))
			f5.push(drivers.Reading{
				value:                q1
				raw_value:            raw_items[1].i64()
				quality:              .stale
				timestamp:            inst
				observed_at:          obs
				source_peripheral_id: 10
				calibration_version:  1
			})!
			m5_stale := f5.median()!
			exp_obs := make_drift_ts(2500)!
			q_exp, qual_exp := cal.apply(2200, exp_obs)!
			f5.push(drivers.Reading{
				value:                q_exp
				raw_value:            2200
				quality:              qual_exp
				timestamp:            inst
				observed_at:          exp_obs
				source_peripheral_id: 10
				calibration_version:  1
			})!
			m5_exp := f5.median()!
			bool_sec = m5_sat.quality != .good && m5_stale.quality != .good
				&& m5_exp.quality != .good
			if m5_sat.quality == .saturated && m5_stale.quality == .stale
				&& m5_exp.quality == .degraded_expired_calibration {
				text_out = 'saturated|stale|degraded_expired_calibration'
			}
		}
		'median_filter_reading_mismatch' {
			base_raw := ctx.when_int(case_id, 'int_input')!
			obs := make_drift_ts(1500)!
			obs_later := make_drift_ts(1600)!
			mut mc := clock.new_manual_clock(obs, 1000)!
			defer {
				mc.destroy()
			}
			inst := mc.monotonic_now()!
			mc.advance(500 * time.nanosecond)!
			inst_later := mc.monotonic_now()!
			mut f3 := drivers.new_median_filter3(drivers.MedianFilterConfig{
				unit:                 units.unit_celsius()
				source_peripheral_id: 10
				calibration_version:  1
				quality_policy:       .require_all_good
			})!
			f3.push(drivers.Reading{
				value:                units.new_quantity(f64(base_raw - 100) * 0.01, units.unit_celsius())!
				raw_value:            base_raw - 100
				quality:              .good
				timestamp:            inst
				observed_at:          obs
				source_peripheral_id: 10
				calibration_version:  1
			})!
			f3.push(drivers.Reading{
				value:                units.new_quantity(f64(base_raw) * 0.01, units.unit_celsius())!
				raw_value:            base_raw
				quality:              .good
				timestamp:            inst
				observed_at:          obs
				source_peripheral_id: 10
				calibration_version:  1
			})!
			f3.push(drivers.Reading{
				value:                units.new_quantity(f64(base_raw + 100) * 0.01, units.unit_celsius())!
				raw_value:            base_raw + 100
				quality:              .good
				timestamp:            inst
				observed_at:          obs
				source_peripheral_id: 10
				calibration_version:  1
			})!

			if _ := f3.push(drivers.Reading{
				value:                units.new_quantity(298.15, units.unit_kelvin())!
				raw_value:            9999
				quality:              .good
				timestamp:            inst_later
				observed_at:          obs_later
				source_peripheral_id: 10
				calibration_version:  1
			}) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if _ := f3.push(drivers.Reading{
				value:                units.new_quantity(99.0, units.unit_celsius())!
				raw_value:            9999
				quality:              .good
				timestamp:            inst_later
				observed_at:          obs_later
				source_peripheral_id: 99
				calibration_version:  1
			}) {
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if _ := f3.push(drivers.Reading{
				value:                units.new_quantity(99.0, units.unit_celsius())!
				raw_value:            9999
				quality:              .good
				timestamp:            inst_later
				observed_at:          obs_later
				source_peripheral_id: 10
				calibration_version:  2
			}) {
			} else {
				int_tert = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if _ := f3.push(drivers.Reading{
				value:                units.new_quantity(101325.0, units.unit_pascal())!
				raw_value:            9999
				quality:              .good
				timestamp:            inst_later
				observed_at:          obs_later
				source_peripheral_id: 10
				calibration_version:  1
			}) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			preserved := f3.median()!
			centi := i64(math.round(preserved.value.value() * 100.0))
			// Verify eviction order after rejections proves ring head was never shifted.
			f3.push(drivers.Reading{
				value:                units.new_quantity(f64(base_raw + 500) * 0.01, units.unit_celsius())!
				raw_value:            base_raw + 500
				quality:              .good
				timestamp:            inst_later
				observed_at:          obs_later
				source_peripheral_id: 10
				calibration_version:  1
			})!
			next_med := f3.median()!
			next_centi := i64(math.round(next_med.value.value() * 100.0))
			bool_out = f3.len() == 3 && centi == base_raw && preserved.raw_value == base_raw
				&& preserved.timestamp.nanos() == 1000
				&& preserved.observed_at.unix_seconds() == 1500
				&& next_centi == base_raw + 100
			text_out = 'preserved:${centi}'
			free_text = true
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
		'median-network-fixed-sizes-and-extremes',
		'median-network-rejects-nonfinite-and-unsupported-window',
		'median-filter-reading-sliding-window-and-quality-policy',
		'median-filter-reading-rejects-unit-and-provenance-mismatch-atomically',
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
