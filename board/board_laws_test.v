module board

import base.errors
import base.realtime

fn next_rand(state u64) u64 {
	return state * 6364136223846793005 + 1442695040888963407
}

fn pin_label_lit(i int) string {
	return match i {
		0 { 'P0' }
		1 { 'P1' }
		2 { 'P2' }
		3 { 'P3' }
		4 { 'P4' }
		5 { 'P5' }
		6 { 'P6' }
		else { 'P7' }
	}
}

fn periph_name_lit(i int) string {
	return match i {
		0 { 'PER0' }
		1 { 'PER1' }
		2 { 'PER2' }
		3 { 'PER3' }
		else { 'PER4' }
	}
}

fn all_pin_functions() []PinFunction {
	return [
		PinFunction.gpio_in,
		PinFunction.gpio_out,
		PinFunction.i2c_sda,
		PinFunction.i2c_scl,
		PinFunction.spi_mosi,
		PinFunction.spi_miso,
		PinFunction.spi_sck,
		PinFunction.spi_cs,
		PinFunction.uart_tx,
		PinFunction.uart_rx,
		PinFunction.adc_in,
		PinFunction.pwm_out,
	]
}

fn all_capability_kinds() []CapabilityKind {
	return [
		CapabilityKind.gpio,
		CapabilityKind.i2c,
		CapabilityKind.spi,
		CapabilityKind.uart,
		CapabilityKind.pwm,
		CapabilityKind.adc,
		CapabilityKind.dma,
		CapabilityKind.watchdog_hw,
		CapabilityKind.flash_xip,
		CapabilityKind.low_power_sleep,
		CapabilityKind.rtc,
		CapabilityKind.timer,
		CapabilityKind.can,
		CapabilityKind.ble,
	]
}

fn all_peripheral_kinds() []PeripheralKind {
	return [
		PeripheralKind.gpio_port,
		PeripheralKind.i2c_bus,
		PeripheralKind.spi_bus,
		PeripheralKind.uart_port,
		PeripheralKind.adc_unit,
		PeripheralKind.pwm_unit,
		PeripheralKind.timer_unit,
		PeripheralKind.flash_controller,
		PeripheralKind.watchdog_timer,
		PeripheralKind.sensor,
	]
}

struct Rng {
mut:
	s u64
}

fn (mut r Rng) next() u64 {
	r.s = next_rand(r.s)
	return r.s
}

fn build_pin_fns_from_rng(mut rng Rng, fns_pool []PinFunction) ([]PinFunction, u32) {
	count := int(rng.next() % 4) + 1
	mut fns := []PinFunction{cap: count}
	mut mask := u32(0)
	for _ in 0 .. count {
		idx := int(rng.next() % u64(fns_pool.len))
		f := fns_pool[idx]
		bit := u32(1) << int(f)
		if (mask & bit) == 0 {
			mask |= bit
			fns << f
		}
	}
	return fns, mask
}

fn run_board_law_trial(seed u64) ! {
	mut rng := Rng{
		s: seed
	}
	mut prof := realtime.new_profile('law-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}

	fns_pool := all_pin_functions()
	defer {
		unsafe { fns_pool.free() }
	}
	cap_pool := all_capability_kinds()
	defer {
		unsafe { cap_pool.free() }
	}
	periph_pool := all_peripheral_kinds()
	defer {
		unsafe { periph_pool.free() }
	}

	num_pins := int(rng.next() % 6) + 1
	mut pins := []PinSpec{cap: num_pins}
	defer {
		for i in 0 .. pins.len {
			if pins[i].functions.cap > 0 {
				unsafe { pins[i].functions.free() }
			}
		}
		if pins.cap > 0 {
			unsafe { pins.free() }
		}
	}

	mut ref_pins := map[u32]u32{}
	defer {
		unsafe { ref_pins.free() }
	}

	mut next_pid := u32(1)
	for i in 0 .. num_pins {
		next_pid += u32(rng.next() % 3) + 1
		fns, mask := build_pin_fns_from_rng(mut rng, fns_pool)
		pins << PinSpec{
			id:        next_pid
			label:     pin_label_lit(i)
			functions: fns
		}
		ref_pins[next_pid] = mask
	}

	num_caps := int(rng.next() % 7)
	mut caps := []Capability{cap: num_caps}
	defer {
		if caps.cap > 0 {
			unsafe { caps.free() }
		}
	}
	mut ref_caps := map[int]CapabilityState{}
	defer {
		unsafe { ref_caps.free() }
	}

	for _ in 0 .. num_caps {
		ck := cap_pool[int(rng.next() % u64(cap_pool.len))]
		if int(ck) in ref_caps {
			continue
		}
		st := match int(rng.next() % 3) {
			0 { CapabilityState.supported }
			1 { CapabilityState.unsupported }
			else { CapabilityState.unknown }
		}
		caps << Capability{
			kind:  ck
			state: st
		}
		ref_caps[int(ck)] = st
	}

	num_periphs := int(rng.next() % 4)
	mut periphs := []PeripheralSpec{cap: num_periphs}
	defer {
		for i in 0 .. periphs.len {
			if periphs[i].pin_ids.cap > 0 {
				unsafe { periphs[i].pin_ids.free() }
			}
		}
		if periphs.cap > 0 {
			unsafe { periphs.free() }
		}
	}
	mut ref_periphs := map[u32]PeripheralKind{}
	defer {
		unsafe { ref_periphs.free() }
	}

	for i in 0 .. num_periphs {
		pk := periph_pool[int(rng.next() % u64(periph_pool.len))]
		req_cap := required_capability_for_peripheral(pk)
		if req_cap != .unset && (ref_caps[int(req_cap)] or { CapabilityState.unknown }) == .unsupported {
			continue
		}
		dma := (rng.next() % 2) == 0 && (ref_caps[int(CapabilityKind.dma)] or { CapabilityState.unknown }) != .unsupported
		pr_id := u32(100 + i)
		pin_idx := int(rng.next() % u64(pins.len))
		mut pids := []u32{len: 1, cap: 1}
		pids[0] = pins[pin_idx].id
		periphs << PeripheralSpec{
			id:           pr_id
			name:         periph_name_lit(i)
			kind:         pk
			base_addr:    u64(0x40000000 + i * 0x1000)
			pin_ids:      pids
			max_clock_hz: 1_000_000
			dma_capable:  dma
		}
		ref_periphs[pr_id] = pk
	}

	mut b := new_board(BoardConfig{
		id:           'law-board'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      &prof
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})!
	defer {
		b.destroy()
	}

	assert b.pin_count() == ref_pins.len
	assert b.peripheral_count() == ref_periphs.len
	assert b.capability_count() == ref_caps.len

	for pid in u32(0) .. u32(25) {
		expected_present := pid in ref_pins
		if pv := b.find_pin(pid) {
			assert expected_present
			assert pv.id == pid
		} else {
			assert !expected_present
		}
		mask := ref_pins[pid] or { u32(0) }
		for f in fns_pool {
			exp_fn := expected_present && ((mask & (u32(1) << int(f))) != 0)
			assert b.supports_pin_function(pid, f) == exp_fn
			if exp_fn {
				b.validate_pin_claim(pid, f)!
			} else if _ := b.validate_pin_claim(pid, f) {
				assert false
			} else {
				exp_code := if expected_present {
					err_unsupported_function
				} else {
					err_unknown_pin
				}
				assert errors.code_of(err) == exp_code
				errors.destroy_error(err)
			}
		}
	}

	assert b.capability(.unset) == .unset
	for ck in cap_pool {
		exp_state := ref_caps[int(ck)] or { CapabilityState.unknown }
		assert b.capability(ck) == exp_state
		assert b.supports(ck) == (exp_state == .supported)
		if exp_state == .supported {
			b.require_capability(ck)!
		} else if _ := b.require_capability(ck) {
			assert false
		} else {
			assert errors.code_of(err) == err_unsupported_capability
			errors.destroy_error(err)
		}
	}

	for pr_id in u32(98) .. u32(106) {
		for pk in periph_pool {
			exp_ok := (pr_id in ref_periphs) && (ref_periphs[pr_id] == pk)
			if exp_ok {
				b.validate_peripheral(pr_id, pk)!
			} else if _ := b.validate_peripheral(pr_id, pk) {
				assert false
			} else {
				assert errors.code_of(err) == err_unknown_peripheral
				errors.destroy_error(err)
			}
		}
	}

	mut cloned := b.clone()!
	defer {
		cloned.destroy()
	}
	assert cloned.pin_count() == b.pin_count()
	assert cloned.peripheral_count() == b.peripheral_count()
	assert cloned.capability_count() == b.capability_count()
	for ck in cap_pool {
		assert cloned.capability(ck) == b.capability(ck)
	}
}

fn test_board_laws_oracle() ! {
	seeds := [
		u64(0x13579bdf2468ace0),
		u64(0xdeadbeefcafebabe),
		u64(0x0123456789abcdef),
		u64(0x9e3779b97f4a7c15),
		u64(0x55555555aaaaaaaa),
		u64(0xfeedface12345678),
		u64(0x0000000000000001),
		u64(0xffffffffffffffff),
		u64(0x4242424242424242),
		u64(0x7777777711111111),
	]
	defer {
		unsafe { seeds.free() }
	}
	for s in seeds {
		run_board_law_trial(s)!
	}
}
