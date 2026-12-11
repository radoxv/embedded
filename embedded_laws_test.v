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

fn law_next_rand(state u64) u64 {
	return state * 6364136223846793005 + 1442695040888963407
}

fn oracle_power_transition_allowed(from PowerState, to PowerState) bool {
	if from == .unset || to == .unset || to == .unknown || from == to {
		return false
	}
	if from == .unknown {
		return to == .active || to == .off
	}
	if from == .active {
		return to == .idle || to == .low_power || to == .sleep || to == .off
	}
	if from == .idle {
		return to == .active || to == .low_power || to == .sleep || to == .off
	}
	if from == .low_power {
		return to == .active || to == .idle || to == .sleep || to == .off
	}
	if from == .sleep {
		return to == .active || to == .off
	}
	if from == .off {
		return to == .active
	}
	return false
}

fn make_law_board(prof &realtime.ExecutionProfile) !board.Board {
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
	caps := [
		board.Capability{
			kind:  .adc
			state: .supported
		},
		board.Capability{
			kind:  .low_power_sleep
			state: .supported
		},
	]
	defer {
		unsafe { caps.free() }
	}
	return board.new_board(board.BoardConfig{
		id:           'law-m4'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      unsafe { prof }
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})
}

fn test_law_exhaustive_7x7_power_transition_matrix() ! {
	states := [
		PowerState.unset,
		PowerState.unknown,
		PowerState.active,
		PowerState.idle,
		PowerState.low_power,
		PowerState.sleep,
		PowerState.off,
	]
	defer {
		unsafe { states.free() }
	}

	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_law_board(&prof)!
	defer {
		brd.destroy()
	}

	for from in states {
		for to in states {
			expected := oracle_power_transition_allowed(from, to)
			assert is_power_transition_allowed(from, to) == expected
			if from == .unset {
				continue
			}
			mut dev := new_device(DeviceConfig{
				board_ref:     &brd
				initial_power: from
				max_io_bytes:  resources.finite_limit(16)
			})!
			if to == .unset || to == .unknown {
				if _ := dev.request_power_state(to) {
					assert false
				} else {
					assert errors.code_of(err) == err_invalid_config
					errors.destroy_error(err)
				}
				assert dev.power_state() == from
			} else if expected {
				got := dev.request_power_state(to)!
				assert got == to
				assert dev.power_state() == to
			} else {
				if _ := dev.request_power_state(to) {
					assert false
				} else {
					assert errors.code_of(err) == err_invalid_transition
					errors.destroy_error(err)
				}
				assert dev.power_state() == from
			}
			dev.destroy()
		}
	}
}

struct LawStreamState {
mut:
	data []u8
	pos  int
}

fn law_read_cb(user_data voidptr, mut dst []u8) !int {
	mut st := unsafe { &LawStreamState(user_data) }
	if st.pos >= st.data.len {
		return io.Eof{}
	}
	mut n := st.data.len - st.pos
	if dst.len < n {
		n = dst.len
	}
	for i in 0 .. n {
		dst[i] = st.data[st.pos + i]
	}
	st.pos += n
	return n
}

fn law_write_cb(user_data voidptr, src []u8) !int {
	mut st := unsafe { &LawStreamState(user_data) }
	for i in 0 .. src.len {
		if st.pos + i < st.data.len {
			st.data[st.pos + i] = src[i]
		}
	}
	st.pos += src.len
	return src.len
}

fn law_step_append(mut fb FixedBuffer, mut oracle []u8, oracle_len int, cap int, max_io int, step int, sz int) !int {
	mut chunk := []u8{len: sz, cap: sz}
	defer {
		unsafe { chunk.free() }
	}
	for i in 0 .. sz {
		chunk[i] = u8((step + i) & 0xff)
	}
	if sz <= max_io && oracle_len + sz <= cap {
		n := fb.append(chunk)!
		assert n == sz
		for i in 0 .. sz {
			oracle[oracle_len + i] = chunk[i]
		}
		return oracle_len + sz
	}
	if _ := fb.append(chunk) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	return oracle_len
}

fn law_step_copy_from_reader(mut fb FixedBuffer, mut ctx bctx.Context, mut oracle []u8, oracle_len int, cap int, max_io int, step int, sz int) !int {
	mut src := []u8{len: sz, cap: sz}
	defer {
		unsafe { src.free() }
	}
	for i in 0 .. sz {
		src[i] = u8((step * 3 + i) & 0xff)
	}
	mut rst := LawStreamState{
		data: src
		pos:  0
	}
	mut rr := byteio.new_reader_ref(law_read_cb, voidptr(&rst))!
	mut prog := byteio.TransferProgress{}
	if sz <= max_io && oracle_len + sz <= cap {
		n := fb.copy_from_reader(mut ctx, mut rr, sz, mut &prog)!
		assert n == sz
		assert prog.bytes_read == u64(sz)
		for i in 0 .. sz {
			oracle[oracle_len + i] = src[i]
		}
		return oracle_len + sz
	}
	if _ := fb.copy_from_reader(mut ctx, mut rr, sz, mut &prog) {
		assert false
	} else {
		assert errors.code_of(err) == err_limit_exceeded
		errors.destroy_error(err)
	}
	return oracle_len
}

fn law_step_copy_to_writer(fb &FixedBuffer, mut ctx bctx.Context, oracle []u8, oracle_len int, cap int, max_io int) ! {
	mut sink := []u8{len: cap, cap: cap}
	defer {
		unsafe { sink.free() }
	}
	mut wst := LawStreamState{
		data: sink
		pos:  0
	}
	mut wr := byteio.new_writer_ref(law_write_cb, voidptr(&wst))!
	mut prog := byteio.TransferProgress{}
	if oracle_len <= max_io {
		n := fb.copy_to_writer(mut ctx, mut wr, mut &prog)!
		assert n == oracle_len
		for i in 0 .. oracle_len {
			assert wst.data[i] == oracle[i]
		}
	} else {
		if _ := fb.copy_to_writer(mut ctx, mut wr, mut &prog) {
			assert false
		} else {
			assert errors.code_of(err) == err_limit_exceeded
			errors.destroy_error(err)
		}
	}
}

fn test_law_fixed_buffer_io_conservation_oracle() ! {
	cap := 64
	max_io := 16
	mut fb := new_fixed_buffer(FixedBufferConfig{
		capacity:      cap
		align:         8
		zero_on_clear: true
		max_io_bytes:  resources.finite_limit(u64(max_io))
	})!
	defer {
		fb.destroy()
	}

	mut oracle := []u8{len: cap, cap: cap}
	defer {
		unsafe { oracle.free() }
	}
	mut oracle_len := 0
	mut rng := u64(0x5EED_C0DE_0001)
	mut ctx := bctx.background()
	defer {
		ctx.destroy()
	}

	for step in 0 .. 120 {
		rng = law_next_rand(rng)
		op := int(rng % 4)
		match op {
			0 {
				rng = law_next_rand(rng)
				sz := int(rng % 20) + 1
				oracle_len = law_step_append(mut fb, mut oracle, oracle_len, cap, max_io,
					step, sz)!
			}
			1 {
				rng = law_next_rand(rng)
				sz := int(rng % 20) + 1
				oracle_len = law_step_copy_from_reader(mut fb, mut ctx, mut oracle, oracle_len,
					cap, max_io, step, sz)!
			}
			2 {
				law_step_copy_to_writer(&fb, mut ctx, oracle, oracle_len, cap, max_io)!
			}
			else {
				if oracle_len > (cap * 3) / 4 {
					fb.clear()
					oracle_len = 0
				}
			}
		}
		assert fb.len() == oracle_len
		assert fb.remaining() == cap - oracle_len
	}
}

struct LawSensorState {
mut:
	mc         &clock.ManualClock = unsafe { nil }
	advance_ns i64
}

fn law_sensor_read(user_data voidptr, ctx &bctx.Context) !hal.Sample {
	_ = ctx
	mut st := unsafe { &LawSensorState(user_data) }
	if st.advance_ns > 0 {
		st.mc.advance(time.Duration(st.advance_ns))!
	}
	return hal.Sample{
		channel:   1
		raw_value: 100
		timestamp: st.mc.monotonic_now()!
		quality:   .valid
		valid:     true
	}
}

fn test_law_deadline_latency_oracle() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut brd := make_law_board(&prof)!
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
		serial:        'LAW-1'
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
	mut sst := LawSensorState{
		mc: &mc
	}
	mut drv := drivers.new_driver(mut h, claim, drivers.DriverConfig{
		info:          &info
		expected_kind: .adc_unit
		policy:        .raw_uncalibrated
		read_fn:       law_sensor_read
		user_data:     voidptr(&sst)
	})!
	defer {
		drv.destroy()
	}
	drv.open()!
	mut dev := new_device(DeviceConfig{
		board_ref:     &brd
		initial_power: .active
		max_io_bytes:  resources.finite_limit(16)
	})!
	defer {
		dev.destroy()
	}
	clk_src := mc.monotonic_source()!
	mut ctx := bctx.background_with_clock(clk_src)!
	defer {
		ctx.destroy()
	}

	mut rng := u64(0xDEAD_BEEF_1234)
	for _ in 0 .. 40 {
		rng = law_next_rand(rng)
		budget_ns := i64((rng % 5000) + 100)
		rng = law_next_rand(rng)
		elapsed_ns := i64(rng % 8000)
		sst.advance_ns = elapsed_ns

		rep_over := dev.read_sensor_bounded(&ctx, mut drv, now_ts, time.Duration(budget_ns),
			.monotonic_manual, .report_overrun)!
		assert rep_over.elapsed_ns == u64(elapsed_ns)
		assert rep_over.budget_ns == u64(budget_ns)
		assert !rep_over.is_hard_realtime_certified
		if elapsed_ns <= budget_ns {
			assert rep_over.deadline_met
			assert rep_over.overrun_ns == 0
			rep_fail := dev.read_sensor_bounded(&ctx, mut drv, now_ts, time.Duration(budget_ns),
				.monotonic_manual, .fail_on_miss)!
			assert rep_fail.deadline_met
		} else {
			assert !rep_over.deadline_met
			assert rep_over.overrun_ns == u64(elapsed_ns - budget_ns)
			if _ := dev.read_sensor_bounded(&ctx, mut drv, now_ts, time.Duration(budget_ns),
				.monotonic_manual, .fail_on_miss) {
				assert false
			} else {
				assert errors.code_of(err) == err_deadline_missed
				errors.destroy_error(err)
			}
		}
	}
}
