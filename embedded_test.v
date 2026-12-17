module embedded

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import base.resources
import embedded.board
import embedded.drivers
import embedded.hal
import io
import kernels.units
import tasks.byteio
import time

struct TestPowerState {
mut:
	calls          int
	fail_next      bool
	return_un      bool
	return_unknown bool
	return_sleep   bool
	last_target    PowerState
}

fn mock_power_cb(user_data voidptr, target PowerState) !PowerState {
	mut st := unsafe { &TestPowerState(user_data) }
	st.calls++
	st.last_target = target
	if st.fail_next {
		return errors.new_literal(999, .unavailable, 'hw power fault')
	}
	if st.return_un {
		return PowerState.unset
	}
	if st.return_unknown {
		return PowerState.unknown
	}
	if st.return_sleep {
		return PowerState.sleep
	}
	return target
}

struct TestSensorState {
mut:
	mc             &clock.ManualClock = unsafe { nil }
	advance_ns     i64
	raw_value      i64
	fail_driver    bool
	cancel_on_read &bctx.Cancel = unsafe { nil }
}

fn mock_sensor_read(user_data voidptr, ctx &bctx.Context) !hal.Sample {
	_ = ctx
	mut st := unsafe { &TestSensorState(user_data) }
	if st.cancel_on_read != unsafe { nil } {
		st.cancel_on_read.cancel()
	}
	if st.mc != unsafe { nil } && st.advance_ns > 0 {
		st.mc.advance(time.Duration(st.advance_ns))!
	}
	if st.fail_driver {
		return errors.new_literal(998, .unavailable, 'sensor bus fail')
	}
	ts := if st.mc != unsafe { nil } {
		st.mc.monotonic_now()!
	} else {
		clock.monotonic_now()
	}
	return hal.Sample{
		channel:   1
		raw_value: st.raw_value
		timestamp: ts
		quality:   .valid
		valid:     true
	}
}

struct TestReaderState {
mut:
	data        []u8
	pos         int
	chunk_limit int
	fail_after  int
}

fn mock_read_fn(user_data voidptr, mut dst []u8) !int {
	mut st := unsafe { &TestReaderState(user_data) }
	if st.fail_after > 0 && st.pos >= st.fail_after {
		return errors.new_literal(byteio.err_unexpected_eof, .unavailable, 'read fault')
	}
	if st.pos >= st.data.len {
		return io.Eof{}
	}
	mut n := st.data.len - st.pos
	if dst.len < n {
		n = dst.len
	}
	if st.chunk_limit > 0 && st.chunk_limit < n {
		n = st.chunk_limit
	}
	for i in 0 .. n {
		dst[i] = st.data[st.pos + i]
	}
	st.pos += n
	return n
}

struct TestWriterState {
mut:
	out         []u8
	chunk_limit int
	fail_after  int
}

fn mock_write_fn(user_data voidptr, src []u8) !int {
	mut st := unsafe { &TestWriterState(user_data) }
	if st.fail_after > 0 && st.out.len >= st.fail_after {
		return errors.new_literal(byteio.err_short_write, .unavailable, 'write fault')
	}
	mut n := src.len
	if st.chunk_limit > 0 && st.chunk_limit < n {
		n = st.chunk_limit
	}
	for i in 0 .. n {
		st.out << src[i]
	}
	return n
}

fn make_test_board(prof &realtime.ExecutionProfile, with_sleep bool) !board.Board {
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
		id:           'eval-m4'
		revision:     'rev-a'
		arch:         'armv7e-m'
		profile:      unsafe { prof }
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})
}

fn make_test_ts(unix_sec i64) !clock.Timestamp {
	return clock.new_timestamp(unix_sec, 0, 0, .utc_z, 0, .system_utc)
}

fn test_version_and_device_creation() ! {
	assert version == '0.3.1'

	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_test_board(&prof, true)!
	mut dev := new_device(DeviceConfig{
		board_ref:     &brd
		initial_power: .active
		max_io_bytes:  resources.finite_limit(64)
	})!
	defer {
		dev.destroy()
	}
	// Caller destroying its own board must not affect Device's cloned board.
	brd.destroy()

	assert dev.is_valid()
	assert dev.is_open()
	assert !dev.is_hard_realtime_certified()
	assert dev.board_id() == 'eval-m4'
	assert dev.board_revision() == 'rev-a'
	assert dev.supports(.adc)
	assert dev.supports(.low_power_sleep)
	assert dev.max_io_bytes() == 64
	assert dev.power_state() == .active
	assert dev.power_observation() == .caller_declared
}

fn test_new_device_rejects_invalid_configs() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_test_board(&prof, false)!
	defer {
		brd.destroy()
	}

	if mut d := new_device(DeviceConfig{
		board_ref:     unsafe { nil }
		initial_power: .active
		max_io_bytes:  resources.finite_limit(16)
	}) {
		d.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	zero_brd := board.Board{}
	if mut d := new_device(DeviceConfig{
		board_ref:     &zero_brd
		initial_power: .active
		max_io_bytes:  resources.finite_limit(16)
	}) {
		d.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	if mut d := new_device(DeviceConfig{
		board_ref:     &brd
		initial_power: .unset
		max_io_bytes:  resources.finite_limit(16)
	}) {
		d.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	if mut d := new_device(DeviceConfig{
		board_ref:     &brd
		initial_power: .active
		max_io_bytes:  resources.unlimited_limit()
	}) {
		d.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	if mut d := new_device(DeviceConfig{
		board_ref:     &brd
		initial_power: .active
		max_io_bytes:  resources.finite_limit(0)
	}) {
		d.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	if mut d := new_device(DeviceConfig{
		board_ref:     &brd
		initial_power: .sleep
		max_io_bytes:  resources.finite_limit(16)
	}) {
		d.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		assert errors.category_of(err) == .unsupported
		errors.destroy_error(err)
	}
}

fn test_power_transitions_provider_and_simulated() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd_no_sleep := make_test_board(&prof, false)!
	defer {
		brd_no_sleep.destroy()
	}
	mut dev_sim := new_device(DeviceConfig{
		board_ref:     &brd_no_sleep
		initial_power: .active
		max_io_bytes:  resources.finite_limit(32)
	})!
	defer {
		dev_sim.destroy()
	}

	assert dev_sim.power_observation() == .caller_declared
	assert dev_sim.request_power_state(.idle)! == .idle
	assert dev_sim.power_observation() == .simulated_local
	assert dev_sim.power_state() == .idle

	// Entering .sleep or .low_power without .low_power_sleep fails atomically.
	if _ := dev_sim.request_power_state(.sleep) {
		assert false
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		errors.destroy_error(err)
	}
	assert dev_sim.power_state() == .idle

	if _ := dev_sim.request_power_state(.low_power) {
		assert false
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		errors.destroy_error(err)
	}
	assert dev_sim.power_state() == .idle

	// Illegal transition leaves state unchanged.
	_ = dev_sim.request_power_state(.off)!
	if _ := dev_sim.request_power_state(.idle) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_transition
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}
	assert dev_sim.power_state() == .off

	// Provider-observed transitions & failure modes.
	mut brd_sleep := make_test_board(&prof, true)!
	defer {
		brd_sleep.destroy()
	}
	mut pst := TestPowerState{}
	mut dev_prov := new_device(DeviceConfig{
		board_ref:       &brd_sleep
		initial_power:   .active
		max_io_bytes:    resources.finite_limit(32)
		power_fn:        mock_power_cb
		power_user_data: voidptr(&pst)
	})!
	defer {
		dev_prov.destroy()
	}
	assert dev_prov.power_observation() == .caller_declared
	assert pst.calls == 0
	assert dev_prov.request_power_state(.sleep)! == .sleep
	assert dev_prov.power_observation() == .provider_observed
	assert dev_prov.request_power_state(.active)! == .active
	assert pst.calls == 2

	// Provider error sets state to .unknown and returns err_provider_failed.
	pst.fail_next = true
	if _ := dev_prov.request_power_state(.idle) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		assert errors.category_of(err) == .unavailable
		errors.destroy_error(err)
	}
	assert dev_prov.power_state() == .unknown

	// Recover from .unknown -> .active, then test provider returning .unset.
	pst.fail_next = false
	assert dev_prov.request_power_state(.active)! == .active
	pst.return_un = true
	if _ := dev_prov.request_power_state(.off) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert dev_prov.power_state() == .unknown

	// Recover from .unknown -> .active, then test provider returning .unknown.
	pst.return_un = false
	assert dev_prov.request_power_state(.active)! == .active
	pst.return_unknown = true
	if _ := dev_prov.request_power_state(.idle) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert dev_prov.power_state() == .unknown

	// Provider returning .sleep on non-sleep board fails with err_provider_failed and sets .unknown.
	mut pst_ns := TestPowerState{
		return_sleep: true
	}
	mut dev_prov_ns := new_device(DeviceConfig{
		board_ref:       &brd_no_sleep
		initial_power:   .active
		max_io_bytes:    resources.finite_limit(32)
		power_fn:        mock_power_cb
		power_user_data: voidptr(&pst_ns)
	})!
	defer {
		dev_prov_ns.destroy()
	}
	if _ := dev_prov_ns.request_power_state(.idle) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert dev_prov_ns.power_state() == .unknown
}

fn test_read_sensor_bounded_boundaries_and_errors() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_test_board(&prof, true)!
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
		serial:        'SN-1'
		peripheral_id: 10
		unit:          units.unit_celsius()
		capabilities:  dcaps
	})!
	defer {
		info.destroy()
	}

	now_ts := make_test_ts(1000)!
	mut mc := clock.new_manual_clock(now_ts, 1_000_000)!
	defer {
		mc.destroy()
	}
	mut sst := TestSensorState{
		mc:         &mc
		advance_ns: 5_000_000
		raw_value:  2500
	}
	mut drv := drivers.new_driver(mut h, claim, drivers.DriverConfig{
		info:          &info
		expected_kind: .adc_unit
		policy:        .raw_uncalibrated
		read_fn:       mock_sensor_read
		user_data:     voidptr(&sst)
	})!
	defer {
		drv.destroy()
	}
	drv.open()!

	mut dev := new_device(DeviceConfig{
		board_ref:     &brd
		initial_power: .active
		max_io_bytes:  resources.finite_limit(32)
	})!
	defer {
		dev.destroy()
	}

	clk_src := mc.monotonic_source()!
	mut ctx := bctx.background_with_clock(clk_src)!
	defer {
		ctx.destroy()
	}

	// Exact boundary: elapsed == budget (5_000_000 == 5_000_000) -> deadline_met=true.
	rep_eq := dev.read_sensor_bounded(&ctx, mut drv, now_ts, time.Duration(5_000_000),
		.monotonic_manual, .fail_on_miss)!
	assert rep_eq.deadline_met
	assert rep_eq.elapsed_ns == 5_000_000
	assert rep_eq.budget_ns == 5_000_000
	assert rep_eq.overrun_ns == 0
	assert !rep_eq.is_hard_realtime_certified
	assert rep_eq.reading.raw_value == 2500

	// Boundary + 1: elapsed == budget + 1 under .report_overrun -> overrun_ns == 1.
	sst.advance_ns = 5_000_001
	rep_over := dev.read_sensor_bounded(&ctx, mut drv, now_ts, time.Duration(5_000_000),
		.monotonic_manual, .report_overrun)!
	assert !rep_over.deadline_met
	assert rep_over.elapsed_ns == 5_000_001
	assert rep_over.overrun_ns == 1
	assert !rep_over.is_hard_realtime_certified

	// Boundary + 1 under .fail_on_miss -> err_deadline_missed (80005).
	if _ := dev.read_sensor_bounded(&ctx, mut drv, now_ts, time.Duration(5_000_000),
		.monotonic_manual, .fail_on_miss) {
		assert false
	} else {
		assert errors.code_of(err) == err_deadline_missed
		assert errors.category_of(err) == .timeout
		errors.destroy_error(err)
	}

	// Clock domain mismatch: .monotonic_local with ManualClock.
	if _ := dev.read_sensor_bounded(&ctx, mut drv, now_ts, time.Duration(5_000_000),
		.monotonic_local, .fail_on_miss) {
		assert false
	} else {
		assert errors.code_of(err) == err_clock_domain_mismatch
		errors.destroy_error(err)
	}

	// Context canceled -> err_canceled (80006).
	mut cctx, mut cancel := bctx.with_cancel_bounded(mut ctx, 4, 4)!
	defer {
		cancel.close()
		cctx.destroy()
	}
	cancel.cancel()
	if _ := dev.read_sensor_bounded(&cctx, mut drv, now_ts, time.Duration(5_000_000),
		.monotonic_manual, .fail_on_miss) {
		assert false
	} else {
		assert errors.code_of(err) == err_canceled
		assert errors.category_of(err) == .canceled
		errors.destroy_error(err)
	}

	// Context deadline exceeded -> err_context_deadline_exceeded (80012).
	cur_ns := mc.monotonic_now_ns()
	mut dctx, mut dcancel := bctx.with_deadline_bounded(mut ctx, cur_ns + 100, 4, 4)!
	defer {
		dcancel.close()
		dctx.destroy()
	}
	mc.advance(time.Duration(200))!
	if _ := dev.read_sensor_bounded(&dctx, mut drv, now_ts, time.Duration(5_000_000),
		.monotonic_manual, .fail_on_miss) {
		assert false
	} else {
		assert errors.code_of(err) == err_context_deadline_exceeded
		assert errors.category_of(err) == .timeout
		errors.destroy_error(err)
	}

	// Context canceled during drv.read (inside provider callback) -> err_canceled (80006).
	mut cctx_mid, mut cancel_mid := bctx.with_cancel_bounded(mut ctx, 4, 4)!
	defer {
		cancel_mid.close()
		cctx_mid.destroy()
	}
	sst.advance_ns = 1_000_000
	sst.cancel_on_read = &cancel_mid
	if _ := dev.read_sensor_bounded(&cctx_mid, mut drv, now_ts, time.Duration(5_000_000),
		.monotonic_manual, .fail_on_miss) {
		sst.cancel_on_read = unsafe { nil }
		assert false
	} else {
		sst.cancel_on_read = unsafe { nil }
		assert errors.code_of(err) == err_canceled
		assert errors.category_of(err) == .canceled
		errors.destroy_error(err)
	}

	// Non-active power state -> err_invalid_transition (80004).
	_ = dev.request_power_state(.idle)!
	if _ := dev.read_sensor_bounded(&ctx, mut drv, now_ts, time.Duration(5_000_000),
		.monotonic_manual, .fail_on_miss) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_transition
		errors.destroy_error(err)
	}
}

fn test_fixed_buffer_streaming_and_partial_progress() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_test_board(&prof, false)!
	defer {
		brd.destroy()
	}
	mut dev := new_device(DeviceConfig{
		board_ref:     &brd
		initial_power: .active
		max_io_bytes:  resources.finite_limit(8)
	})!
	defer {
		dev.destroy()
	}

	mut fb := dev.new_fixed_buffer(16, 8, true)!
	defer {
		fb.destroy()
	}
	assert fb.is_valid()
	assert fb.cap() == 16
	assert fb.len() == 0
	assert fb.remaining() == 16

	p1 := [u8(1), 2, 3, 4]
	defer {
		unsafe { p1.free() }
	}
	assert fb.append(p1)! == 4
	assert fb.len() == 4

	mut out := []u8{len: 4, cap: 4}
	defer {
		unsafe { out.free() }
	}
	assert fb.read_into(0, mut out)! == 4
	assert out == p1

	// Exceeding max_io_bytes=8 fails atomically.
	too_big := []u8{len: 9, cap: 9, init: u8(0xAA)}
	defer {
		unsafe { too_big.free() }
	}
	if _ := fb.append(too_big) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	assert fb.len() == 4
	fb.clear()
	assert fb.len() == 0

	// copy_from_reader with partial failure preserves progress and buffered bytes.
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}
	src_bytes := [u8(10), 20, 30, 40, 50, 60]
	defer {
		unsafe { src_bytes.free() }
	}
	mut rst := TestReaderState{
		data:        src_bytes
		chunk_limit: 3
		fail_after:  3
	}
	mut rr := byteio.new_reader_ref(mock_read_fn, voidptr(&rst))!
	mut rprog := byteio.TransferProgress{}
	if _ := fb.copy_from_reader(mut ctx, mut rr, 6, mut &rprog) {
		assert false
	} else {
		errors.destroy_error(err)
	}
	assert rprog.bytes_read == 3
	assert rprog.bytes_written == 3
	assert fb.len() == 3

	// copy_to_writer with partial failure preserves progress.
	mut wst := TestWriterState{
		out:         []u8{cap: 8}
		chunk_limit: 2
		fail_after:  2
	}
	defer {
		unsafe { wst.out.free() }
	}
	mut wr := byteio.new_writer_ref(mock_write_fn, voidptr(&wst))!
	mut wprog := byteio.TransferProgress{}
	if _ := fb.copy_to_writer(mut ctx, mut wr, mut &wprog) {
		assert false
	} else {
		errors.destroy_error(err)
	}
	assert wprog.bytes_written == 2
	assert wst.out.len == 2
}

fn test_closed_zero_value_and_idempotent_destroy() ! {
	mut zero_dev := Device{}
	assert !zero_dev.is_valid()
	assert !zero_dev.is_open()
	assert zero_dev.power_state() == .unset
	assert zero_dev.power_observation() == .unset
	assert zero_dev.max_io_bytes() == 0
	if _ := zero_dev.request_power_state(.active) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zero_dev.destroy()
	zero_dev.destroy()

	mut zero_fb := FixedBuffer{}
	assert !zero_fb.is_valid()
	one_byte := [u8(1)]
	defer {
		unsafe { one_byte.free() }
	}
	if _ := zero_fb.append(one_byte) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zero_fb.destroy()
	zero_fb.destroy()

	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_test_board(&prof, false)!
	defer {
		brd.destroy()
	}
	mut dev := new_device(DeviceConfig{
		board_ref:     &brd
		initial_power: .active
		max_io_bytes:  resources.finite_limit(16)
	})!
	defer {
		dev.destroy()
	}
	dev.close()!
	dev.close()! // idempotent
	assert !dev.is_open()
	if _ := dev.request_power_state(.idle) {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		assert errors.category_of(err) == .closed
		errors.destroy_error(err)
	}
	if mut fb := dev.new_fixed_buffer(8, 8, false) {
		fb.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
	dev.destroy()
	dev.destroy()
}
