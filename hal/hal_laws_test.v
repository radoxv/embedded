module hal

import base.errors
import base.realtime
import embedded.board

fn hal_lcg_next(state u64) u64 {
	return state * 6364136223846793005 + 1442695040888963407
}

fn make_laws_board(prof &realtime.ExecutionProfile) !board.Board {
	f_gpio := [board.PinFunction.gpio_in, board.PinFunction.gpio_out]
	defer {
		unsafe { f_gpio.free() }
	}
	f_i2c_sda := [board.PinFunction.i2c_sda, board.PinFunction.gpio_in]
	defer {
		unsafe { f_i2c_sda.free() }
	}
	f_i2c_scl := [board.PinFunction.i2c_scl]
	defer {
		unsafe { f_i2c_scl.free() }
	}
	pins := [
		board.PinSpec{
			id:        1
			label:     'P1'
			functions: f_gpio
		},
		board.PinSpec{
			id:        2
			label:     'P2'
			functions: f_gpio
		},
		board.PinSpec{
			id:        3
			label:     'P3'
			functions: f_i2c_sda
		},
		board.PinSpec{
			id:        4
			label:     'P4'
			functions: f_i2c_scl
		},
	]
	defer {
		unsafe { pins.free() }
	}
	pr1_pins := [u32(3), u32(4)]
	defer {
		unsafe { pr1_pins.free() }
	}
	pr2_pins := [u32(1)]
	defer {
		unsafe { pr2_pins.free() }
	}
	periphs := [
		board.PeripheralSpec{
			id:      10
			name:    'i2c0'
			kind:    .i2c_bus
			pin_ids: pr1_pins
		},
		board.PeripheralSpec{
			id:      20
			name:    'adc0'
			kind:    .adc_unit
			pin_ids: pr2_pins
		},
	]
	defer {
		unsafe { periphs.free() }
	}
	caps := [
		board.Capability{
			kind:  .gpio
			state: .supported
		},
		board.Capability{
			kind:  .i2c
			state: .supported
		},
		board.Capability{
			kind:  .adc
			state: .supported
		},
	]
	defer {
		unsafe { caps.free() }
	}
	return board.new_board(board.BoardConfig{
		id:           'laws-brd'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      unsafe { prof }
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})
}

fn test_hal_pin_and_peripheral_claim_oracle() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_laws_board(&prof)!
	defer {
		b.destroy()
	}
	mut h := new_hal(&b, HalConfig{
		max_pins:        16
		max_peripherals: 8
		max_generation:  256
	})!
	defer {
		h.destroy()
	}

	// Independent oracle model for pins 1..4 (indices 0..3) and peripherals 10 (idx 0, pins 3,4), 20 (idx 1, pin 1).
	mut pin_owned := [4]bool{}
	mut pin_is_out := [4]bool{}
	mut pin_levels := [4]PinLevel{}
	mut pin_handles := [4]Pin{}
	for i in 0 .. 4 {
		pin_levels[i] = .low
	}
	mut periph_owned := [2]bool{}
	mut periph_handles := [2]PeripheralClaim{}

	mut rng := u64(0x9e3779b97f4a7c15)
	for _ in 0 .. 200 {
		rng = hal_lcg_next(rng)
		op := int(rng % 6)
		rng = hal_lcg_next(rng)
		pidx := int(rng % 4)
		pin_id := u32(pidx + 1)

		match op {
			0 {
				// Claim pin.
				is_out := (rng & 1) == 0 && pidx < 2
				func := if pidx == 3 {
					board.PinFunction.i2c_scl
				} else if is_out {
					board.PinFunction.gpio_out
				} else {
					board.PinFunction.gpio_in
				}
				mode := if pidx == 3 {
					PinMode.alternate
				} else if is_out {
					PinMode.output_push_pull
				} else {
					PinMode.input_floating
				}
				busy_by_periph := (pidx == 0 && periph_owned[1])
					|| ((pidx == 2 || pidx == 3) && periph_owned[0])
				expect_busy := pin_owned[pidx] || busy_by_periph
				if p := h.claim_pin(pin_id, func, mode) {
					assert !expect_busy
					pin_owned[pidx] = true
					pin_is_out[pidx] = is_out
					pin_handles[pidx] = p
				} else {
					assert expect_busy
					assert errors.code_of(err) == err_pin_busy
					errors.destroy_error(err)
				}
			}
			1 {
				// Release pin.
				if pin_owned[pidx] {
					h.release_pin(pin_handles[pidx])!
					pin_owned[pidx] = false
					pin_is_out[pidx] = false
				} else {
					if _ := h.release_pin(pin_handles[pidx]) {
						assert false
					} else {
						assert errors.code_of(err) == err_stale_handle
						errors.destroy_error(err)
					}
				}
			}
			2 {
				// Write/Read pin.
				lvl := if (rng & 2) != 0 { PinLevel.high } else { PinLevel.low }
				if pin_owned[pidx] {
					if pin_is_out[pidx] {
						h.write_pin(pin_handles[pidx], lvl)!
						pin_levels[pidx] = lvl
					} else {
						if _ := h.write_pin(pin_handles[pidx], lvl) {
							assert false
						} else {
							assert errors.code_of(err) == err_invalid_mode
							errors.destroy_error(err)
						}
					}
					assert h.read_pin(pin_handles[pidx])! == pin_levels[pidx]
				} else {
					if _ := h.read_pin(pin_handles[pidx]) {
						assert false
					} else {
						assert errors.code_of(err) == err_stale_handle
						errors.destroy_error(err)
					}
				}
			}
			3 {
				// Claim peripheral.
				pr_idx := int(rng & 1)
				pr_id := if pr_idx == 0 { u32(10) } else { u32(20) }
				pr_kind := if pr_idx == 0 {
					board.PeripheralKind.i2c_bus
				} else {
					board.PeripheralKind.adc_unit
				}
				pin_conflict := if pr_idx == 0 {
					pin_owned[2] || pin_owned[3]
				} else {
					pin_owned[0]
				}
				if c := h.claim_peripheral(pr_id, pr_kind) {
					assert !periph_owned[pr_idx] && !pin_conflict
					periph_owned[pr_idx] = true
					periph_handles[pr_idx] = c
				} else {
					if periph_owned[pr_idx] {
						assert errors.code_of(err) == err_peripheral_busy
					} else {
						assert pin_conflict
						assert errors.code_of(err) == err_pin_busy
					}
					errors.destroy_error(err)
				}
			}
			4 {
				// Release peripheral.
				pr_idx := int(rng & 1)
				if periph_owned[pr_idx] {
					h.release_peripheral(periph_handles[pr_idx])!
					periph_owned[pr_idx] = false
				} else {
					if _ := h.release_peripheral(periph_handles[pr_idx]) {
						assert false
					} else {
						assert errors.code_of(err) == err_stale_handle
						errors.destroy_error(err)
					}
				}
			}
			else {
				// Simulated input level.
				lvl := if (rng & 4) != 0 { PinLevel.high } else { PinLevel.low }
				h.set_simulated_input_level(pin_id, lvl)!
				pin_levels[pidx] = lvl
			}
		}

		// Verify state invariants against oracle.
		mut expected_standalone := 0
		for i in 0 .. 4 {
			if pin_owned[i] {
				expected_standalone++
			}
			expected_claimed := pin_owned[i] || (i == 0 && periph_owned[1])
				|| ((i == 2 || i == 3) && periph_owned[0])
			assert h.is_pin_claimed(u32(i + 1)) == expected_claimed
		}
		assert h.claimed_count() == expected_standalone
		assert h.is_peripheral_claimed(10) == periph_owned[0]
		assert h.is_peripheral_claimed(20) == periph_owned[1]
	}
}
