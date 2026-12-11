module drivers

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import embedded.board
import embedded.hal
import kernels.units
import math

struct TestSensorState {
mut:
	raw_value   i64
	quality     hal.SampleQuality = .valid
	ts          clock.Instant
	should_fail bool
	read_calls  int
	close_calls int
}

fn sensor_read_cb(user_data voidptr, ctx &bctx.Context) !hal.Sample {
	_ = ctx
	mut st := unsafe { &TestSensorState(user_data) }
	st.read_calls++
	if st.should_fail {
		return error('sensor provider failure')
	}
	return hal.Sample{
		channel:   1
		raw_value: st.raw_value
		timestamp: st.ts
		quality:   st.quality
		valid:     true
	}
}

fn sensor_close_cb(user_data voidptr) {
	mut st := unsafe { &TestSensorState(user_data) }
	st.close_calls++
}

fn make_ts(unix_sec i64, ns int) !clock.Timestamp {
	return clock.new_timestamp(unix_sec, ns, 0, .utc_z, 0, .system_utc)
}

fn make_test_board(prof &realtime.ExecutionProfile, with_i2c bool) !board.Board {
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
		id:           'drv-board'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      unsafe { prof }
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})
}

fn test_calibration_fractional_and_civil_boundaries() ! {
	issued := make_ts(1000, 500)!
	until := make_ts(2000, 500)!
	cal := new_calibration(CalibrationConfig{
		version:     1
		unit:        units.unit_celsius()
		scale:       0.01
		offset:      0.0
		min_valid:   -40.0
		max_valid:   125.0
		issued_at:   issued
		valid_until: until
	})!
	assert cal.is_valid()
	assert cal.version() == 1

	before := make_ts(1000, 499)!
	after := make_ts(2000, 501)!
	assert cal.is_expired(before)!
	assert !cal.is_expired(issued)!
	assert !cal.is_expired(until)!
	assert cal.is_expired(after)!

	q, qual := cal.apply(2535, issued)!
	assert qual == .good
	assert math.abs(q.value() - 25.35) < 1e-9
}

fn test_calibration_saturation_exact_bounds_and_overflow() ! {
	issued := make_ts(100, 0)!
	until := make_ts(500, 0)!
	cal := new_calibration(CalibrationConfig{
		version:     2
		unit:        units.unit_celsius()
		scale:       0.01
		offset:      0.0
		min_valid:   -40.0
		max_valid:   125.0
		issued_at:   issued
		valid_until: until
	})!

	q_hi, qual_hi := cal.apply(50000, issued)!
	assert qual_hi == .saturated
	assert q_hi.value() == 125.0

	q_lo, qual_lo := cal.apply(-10000, issued)!
	assert qual_lo == .saturated
	assert q_lo.value() == -40.0

	// Exact ±2^53 accepted
	cal_wide := new_calibration(CalibrationConfig{
		version:     3
		unit:        units.unit_scalar()
		scale:       1.0
		offset:      0.0
		min_valid:   -1e20
		max_valid:   1e20
		issued_at:   issued
		valid_until: until
	})!
	_, q_max := cal_wide.apply(max_exact_raw_magnitude, issued)!
	assert q_max == .good
	_, q_min := cal_wide.apply(-max_exact_raw_magnitude, issued)!
	assert q_min == .good

	// ±(2^53 + 1) rejected
	if _, _ := cal_wide.apply(max_exact_raw_magnitude + 1, issued) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
	if _, _ := cal_wide.apply(-max_exact_raw_magnitude - 1, issued) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}

	// Finite overflow to +Inf before clamping must fail with err_invalid_sample
	cal_ovf := new_calibration(CalibrationConfig{
		version:     4
		unit:        units.unit_scalar()
		scale:       1e308
		offset:      0.0
		min_valid:   -100.0
		max_valid:   100.0
		issued_at:   issued
		valid_until: until
	})!
	if _, _ := cal_ovf.apply(10, issued) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_sample
		errors.destroy_error(err)
	}
}

fn test_calibration_invalid_configs_and_timestamps() ! {
	issued := make_ts(100, 0)!
	until := make_ts(200, 0)!
	if _ := new_calibration(CalibrationConfig{
		version:     1
		unit:        units.unit_celsius()
		scale:       0.0
		offset:      0.0
		min_valid:   0.0
		max_valid:   10.0
		issued_at:   issued
		valid_until: until
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	if _ := new_calibration(CalibrationConfig{
		version:     1
		unit:        units.unit_celsius()
		scale:       1.0
		offset:      0.0
		min_valid:   0.0
		max_valid:   10.0
		issued_at:   clock.Timestamp{}
		valid_until: until
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_timestamp
		errors.destroy_error(err)
	}

	if _ := new_calibration(CalibrationConfig{
		version:     1
		unit:        units.unit_celsius()
		scale:       1.0
		offset:      0.0
		min_valid:   0.0
		max_valid:   10.0
		issued_at:   until
		valid_until: issued
	}) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

fn test_driver_policies_unit_compatibility_and_lifecycle() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, true)!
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
	claim := h.claim_peripheral(10, .adc_unit)!
	caps := [board.CapabilityKind.adc]
	defer {
		unsafe { caps.free() }
	}
	mut info := new_device_info(DeviceInfoConfig{
		vendor_id:     0x1234
		product_id:    0x5678
		revision:      1
		serial:        'SN-001'
		peripheral_id: 10
		unit:          units.unit_celsius()
		capabilities:  caps
	})!
	mut st := TestSensorState{
		raw_value: 2535
		quality:   .valid
		ts:        clock.monotonic_now()
	}
	mut drv := new_driver(mut h, claim, DriverConfig{
		info:          &info
		expected_kind: .adc_unit
		policy:        .require_valid_calibration
		read_fn:       sensor_read_cb
		close_fn:      sensor_close_cb
		user_data:     voidptr(&st)
	})!
	// Destroy input DeviceInfo immediately to verify Driver deep-cloned it
	info.destroy()
	defer {
		drv.destroy()
	}
	assert drv.info_serial() == 'SN-001'
	assert drv.info_vendor_id() == 0x1234
	assert drv.info_product_id() == 0x5678

	issued := make_ts(1000, 0)!
	until := make_ts(2000, 0)!
	cal_c := new_calibration(CalibrationConfig{
		version:     1
		unit:        units.unit_celsius()
		scale:       0.01
		offset:      0.0
		min_valid:   -40.0
		max_valid:   125.0
		issued_at:   issued
		valid_until: until
	})!
	drv.set_calibration(cal_c)!

	// Same dimension, different unit (Kelvin vs Celsius) accepted
	cal_k := new_calibration(CalibrationConfig{
		version:     2
		unit:        units.unit_kelvin()
		scale:       0.01
		offset:      273.15
		min_valid:   200.0
		max_valid:   400.0
		issued_at:   issued
		valid_until: until
	})!
	drv.set_calibration(cal_k)!
	assert drv.calibration_version() == 2

	// Different dimension (Pascal) rejected atomically preserving v2
	cal_p := new_calibration(CalibrationConfig{
		version:     3
		unit:        units.unit_pascal()
		scale:       1.0
		offset:      0.0
		min_valid:   0.0
		max_valid:   1000.0
		issued_at:   issued
		valid_until: until
	})!
	if _ := drv.set_calibration(cal_p) {
		assert false
	} else {
		assert errors.code_of(err) == err_unit_mismatch
		errors.destroy_error(err)
	}
	assert drv.calibration_version() == 2

	drv.set_calibration(cal_c)!
	drv.open()!
	assert drv.is_open()

	bg := bctx.background()
	r := drv.read(&bg, make_ts(1500, 0)!)!
	assert r.quality == .good
	assert r.raw_value == 2535
	assert r.calibration_version == 1
	assert math.abs(r.value.value() - 25.35) < 1e-9

	// Expired under strict policy fails with err_calibration_expired
	if _ := drv.read(&bg, make_ts(2500, 0)!) {
		assert false
	} else {
		assert errors.code_of(err) == err_calibration_expired
		errors.destroy_error(err)
	}

	// Stale HAL sample propagates as .stale
	st.quality = .stale
	r_stale := drv.read(&bg, make_ts(1500, 0)!)!
	assert r_stale.quality == .stale

	// Terminal close invokes close_fn once and rejects reopen & read
	drv.close()!
	assert st.close_calls == 1
	assert !drv.is_open()
	if _ := drv.open() {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
	if _ := drv.read(&bg, make_ts(1500, 0)!) {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
	drv.destroy()
	drv.destroy()
	assert st.close_calls == 1
}

fn test_driver_degraded_raw_and_missing_capability() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, false)!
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
	c_sen := h.claim_peripheral(20, .sensor)!
	caps_i2c := [board.CapabilityKind.i2c]
	defer {
		unsafe { caps_i2c.free() }
	}
	mut info_i2c := new_device_info(DeviceInfoConfig{
		vendor_id:     1
		product_id:    2
		revision:      1
		serial:        'S-I2C'
		peripheral_id: 20
		unit:          units.unit_celsius()
		capabilities:  caps_i2c
	})!
	defer {
		info_i2c.destroy()
	}
	mut st := TestSensorState{
		raw_value: 2500
		quality:   .valid
		ts:        clock.monotonic_now()
	}
	if mut d_bad := new_driver(mut h, c_sen, DriverConfig{
		info:                &info_i2c
		expected_kind:       .sensor
		required_capability: .i2c
		policy:              .raw_uncalibrated
		read_fn:             sensor_read_cb
		user_data:           voidptr(&st)
	}) {
		d_bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		errors.destroy_error(err)
	}

	// Zero-value and unset fail closed
	mut zd := Driver{}
	defer {
		zd.destroy()
	}
	bg := bctx.background()
	if _ := zd.read(&bg, make_ts(100, 0)!) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	c_adc := h.claim_peripheral(10, .adc_unit)!
	caps_adc := [board.CapabilityKind.adc]
	defer {
		unsafe { caps_adc.free() }
	}
	mut info_adc := new_device_info(DeviceInfoConfig{
		vendor_id:     1
		product_id:    2
		revision:      1
		serial:        'S-ADC'
		peripheral_id: 10
		unit:          units.unit_celsius()
		capabilities:  caps_adc
	})!
	defer {
		info_adc.destroy()
	}
	if mut d_unset := new_driver(mut h, c_adc, DriverConfig{
		info:          &info_adc
		expected_kind: .adc_unit
		policy:        .unset
		read_fn:       sensor_read_cb
		user_data:     voidptr(&st)
	}) {
		d_unset.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	mut d_raw := new_driver(mut h, c_adc, DriverConfig{
		info:          &info_adc
		expected_kind: .adc_unit
		policy:        .raw_uncalibrated
		read_fn:       sensor_read_cb
		user_data:     voidptr(&st)
	})!
	defer {
		d_raw.destroy()
	}
	d_raw.open()!
	r_raw := d_raw.read(&bg, make_ts(100, 0)!)!
	assert r_raw.quality == .degraded_uncalibrated
	assert r_raw.calibration_version == 0
	assert r_raw.value.unit().dimension().equals(units.unit_scalar().dimension())
	assert r_raw.value.value() == 2500.0
}

fn test_driver_released_and_double_bound_claim_rejected() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, true)!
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
	caps := [board.CapabilityKind.adc]
	defer {
		unsafe { caps.free() }
	}
	mut info := new_device_info(DeviceInfoConfig{
		vendor_id:     1
		product_id:    2
		revision:      1
		serial:        'S-REL'
		peripheral_id: 10
		unit:          units.unit_celsius()
		capabilities:  caps
	})!
	defer {
		info.destroy()
	}
	mut st := TestSensorState{
		raw_value: 2500
		quality:   .valid
		ts:        clock.monotonic_now()
	}

	// Released claim rejected with err_invalid_config and 0 read callbacks.
	c_rel := h.claim_peripheral(10, .adc_unit)!
	h.release_peripheral(c_rel)!
	if mut d_rel := new_driver(mut h, c_rel, DriverConfig{
		info:          &info
		expected_kind: .adc_unit
		policy:        .raw_uncalibrated
		read_fn:       sensor_read_cb
		user_data:     voidptr(&st)
	}) {
		d_rel.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	assert st.read_calls == 0

	// Double-bound claim rejected with err_invalid_config and 0 read callbacks.
	c_live := h.claim_peripheral(10, .adc_unit)!
	mut d1 := new_driver(mut h, c_live, DriverConfig{
		info:          &info
		expected_kind: .adc_unit
		policy:        .raw_uncalibrated
		read_fn:       sensor_read_cb
		user_data:     voidptr(&st)
	})!
	defer {
		d1.destroy()
	}
	if mut d2 := new_driver(mut h, c_live, DriverConfig{
		info:          &info
		expected_kind: .adc_unit
		policy:        .raw_uncalibrated
		read_fn:       sensor_read_cb
		user_data:     voidptr(&st)
	}) {
		d2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	assert st.read_calls == 0
}
