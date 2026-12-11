module main

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import drift_v
import embedded.board
import embedded.hal
import x.json2

struct DriftBusState {
mut:
	calls int
}

fn drift_bus_provider(user_data voidptr, ctx &bctx.Context, spec hal.BusTransferSpec, tx []u8, mut rx []u8) !hal.BusTransferResult {
	_ = ctx
	_ = spec
	mut st := unsafe { &DriftBusState(user_data) }
	st.calls++
	for i in 0 .. rx.len {
		rx[i] = if i < tx.len { tx[i] } else { u8(0) }
	}
	return hal.BusTransferResult{
		tx_bytes: tx.len
		rx_bytes: rx.len
	}
}

struct DriftPeriphState {
mut:
	close_calls int
}

fn drift_periph_read(user_data voidptr, ctx &bctx.Context) !hal.Sample {
	_ = user_data
	_ = ctx
	return hal.Sample{
		channel:   1
		raw_value: 420
		timestamp: clock.monotonic_now()
		quality:   .valid
		valid:     true
	}
}

fn drift_periph_close(user_data voidptr) {
	mut st := unsafe { &DriftPeriphState(user_data) }
	st.close_calls++
}

fn make_drift_hal_board(with_spi bool) !board.Board {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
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
	f_spi := [board.PinFunction.spi_mosi, board.PinFunction.spi_sck]
	defer {
		unsafe { f_spi.free() }
	}
	pins := [
		board.PinSpec{
			id:        1
			label:     'PA0'
			functions: f_gpio
		},
		board.PinSpec{
			id:        2
			label:     'PA1'
			functions: f_gpio
		},
		board.PinSpec{
			id:        3
			label:     'PB0'
			functions: f_i2c_sda
		},
		board.PinSpec{
			id:        4
			label:     'PB1'
			functions: f_i2c_scl
		},
		board.PinSpec{
			id:        5
			label:     'PC0'
			functions: f_spi
		},
	]
	defer {
		unsafe { pins.free() }
	}
	p_i2c := [u32(3), u32(4)]
	defer {
		unsafe { p_i2c.free() }
	}
	p_spi := [u32(5)]
	defer {
		unsafe { p_spi.free() }
	}
	p_adc := [u32(1)]
	defer {
		unsafe { p_adc.free() }
	}
	periphs := [
		board.PeripheralSpec{
			id:           10
			name:         'i2c0'
			kind:         .i2c_bus
			base_addr:    0x40005400
			pin_ids:      p_i2c
			max_clock_hz: 400_000
		},
		board.PeripheralSpec{
			id:           20
			name:         'spi0'
			kind:         .spi_bus
			base_addr:    0x40013000
			pin_ids:      p_spi
			max_clock_hz: 8_000_000
		},
		board.PeripheralSpec{
			id:           40
			name:         'adc0'
			kind:         .adc_unit
			base_addr:    0x40012000
			pin_ids:      p_adc
			max_clock_hz: 1_000_000
		},
	]
	defer {
		unsafe { periphs.free() }
	}
	spi_st := if with_spi { board.CapabilityState.supported } else { board.CapabilityState.unknown }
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
			kind:  .spi
			state: spi_st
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
		id:           'hal-drift'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      &prof
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})
}

fn bytes_from_text(s string) []u8 {
	mut out := []u8{len: s.len, cap: s.len}
	for i in 0 .. s.len {
		out[i] = s[i]
	}
	return out
}

fn text_from_bytes(b []u8) string {
	if b.len == 0 {
		return ''
	}
	return b.bytestr()
}

fn run_hal_case(mut ctx drift_v.DriftContext, case_id string) ! {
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
		'hal_pin_double_claim' {
			pin_id := u32(ctx.when_int(case_id, 'int_input')!)
			mut b := make_drift_hal_board(true)!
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
			p := h.claim_pin(pin_id, .gpio_out, .output_push_pull)!
			if _ := h.claim_pin(pin_id, .gpio_in, .input_floating) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			h.release_pin(p)!

			c := h.claim_peripheral(10, .i2c_bus)!
			if _ := h.claim_peripheral(10, .i2c_bus) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			if _ := h.claim_pin(3, .gpio_in, .input_floating) {
			} else {
				int_sec = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			h.release_peripheral(c)!
		}
		'hal_pin_mode_and_release' {
			pin_id := u32(ctx.when_int(case_id, 'int_input')!)
			mut b := make_drift_hal_board(true)!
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
			p := h.claim_pin(pin_id, .gpio_in, .input_floating)!
			if _ := h.write_pin(p, .high) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			h.release_pin(p)!
			if _ := h.read_pin(p) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			int_sec = i64(h.claimed_count())
		}
		'hal_bus_mode_matrix' {
			bool_out = hal.is_transfer_mode_allowed(.spi, .full_duplex)
			bool_sec = hal.is_transfer_mode_allowed(.i2c, .full_duplex)

			mut b := make_drift_hal_board(true)!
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
			c := h.claim_peripheral(10, .i2c_bus)!
			mut st := DriftBusState{}
			mut bus := hal.new_bus(mut h, c, hal.BusConfig{
				peripheral_id:      10
				kind:               .i2c
				clock_hz:           400_000
				max_transfer_bytes: 16
				provider_fn:        drift_bus_provider
				user_data:          voidptr(&st)
			})!
			defer {
				bus.destroy()
			}
			bg := bctx.background()
			tx := [u8(1), 2]
			defer {
				unsafe { tx.free() }
			}
			mut rx := []u8{len: 2, cap: 2}
			defer {
				unsafe { rx.free() }
			}
			if _ := bus.transfer(&bg, 0x48, .full_duplex, tx, mut rx) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'hal_bus_transfer_limit' {
			lim := int(ctx.when_int(case_id, 'int_limit')!)
			t_ok := ctx.when_str(case_id, 'text_arg')!
			t_bad := ctx.when_str(case_id, 'text_extra')!
			mut b := make_drift_hal_board(true)!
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
			c := h.claim_peripheral(20, .spi_bus)!
			mut st := DriftBusState{}
			mut bus := hal.new_bus(mut h, c, hal.BusConfig{
				peripheral_id:      20
				kind:               .spi
				clock_hz:           1_000_000
				max_transfer_bytes: lim
				provider_fn:        drift_bus_provider
				user_data:          voidptr(&st)
			})!
			defer {
				bus.destroy()
			}
			bg := bctx.background()
			tx_ok := bytes_from_text(t_ok)
			defer {
				unsafe { tx_ok.free() }
			}
			mut rx_ok := []u8{len: tx_ok.len, cap: tx_ok.len}
			defer {
				unsafe { rx_ok.free() }
			}
			res := bus.transfer(&bg, 0, .full_duplex, tx_ok, mut rx_ok)!
			int_out = i64(res.tx_bytes)
			int_sec = i64(bus.transfer_count())
			text_out = text_from_bytes(rx_ok)

			tx_bad := bytes_from_text(t_bad)
			defer {
				unsafe { tx_bad.free() }
			}
			mut empty := []u8{}
			if _ := bus.transfer(&bg, 0, .write_only, tx_bad, mut empty) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'hal_bus_canceled' {
			mut b := make_drift_hal_board(true)!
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
			c := h.claim_peripheral(10, .i2c_bus)!
			mut st := DriftBusState{}
			mut bus := hal.new_bus(mut h, c, hal.BusConfig{
				peripheral_id:      10
				kind:               .i2c
				clock_hz:           400_000
				max_transfer_bytes: 8
				provider_fn:        drift_bus_provider
				user_data:          voidptr(&st)
			})!
			defer {
				bus.destroy()
			}
			mut bg := bctx.background()
			mut cctx, mut cancel := bctx.with_cancel_bounded(mut bg, 4, 4)!
			defer {
				cctx.destroy()
			}
			defer {
				cancel.close()
			}
			cancel.cancel()
			tx := [u8(1)]
			defer {
				unsafe { tx.free() }
			}
			if _ := bus.write_bytes(&cctx, 0x48, tx) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			int_out = i64(st.calls)
		}
		'hal_peripheral_lifecycle' {
			mut b := make_drift_hal_board(true)!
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
			c := h.claim_peripheral(40, .adc_unit)!
			mut pst := DriftPeriphState{}
			mut p := hal.new_peripheral(mut h, c, hal.PeripheralConfig{
				peripheral_id: 40
				expected_kind: .adc_unit
				read_fn:       drift_periph_read
				close_fn:      drift_periph_close
				user_data:     voidptr(&pst)
			})!
			defer {
				p.destroy()
			}
			p.open()!
			bg := bctx.background()
			s := p.read_sample(&bg)!
			int_out = s.raw_value
			p.close()!
			int_sec = i64(pst.close_calls)
			if _ := p.read_sample(&bg) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
			if _ := p.open() {
			} else {
				int_tert = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
		}
		'hal_bus_missing_cap' {
			mut b := make_drift_hal_board(false)!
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
			c := h.claim_peripheral(20, .spi_bus)!
			mut st := DriftBusState{}
			if mut bus := hal.new_bus(mut h, c, hal.BusConfig{
				peripheral_id:      20
				kind:               .spi
				clock_hz:           1_000_000
				max_transfer_bytes: 8
				provider_fn:        drift_bus_provider
				user_data:          voidptr(&st)
			}) {
				bus.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'hal_zero_unset' {
			mut b := make_drift_hal_board(true)!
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
			if _ := h.claim_pin(1, .gpio_in, .unset) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			mut zh := hal.Hal{}
			defer {
				zh.destroy()
			}
			if _ := zh.claim_pin(1, .gpio_in, .input_floating) {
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
			if text_out != '' {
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

fn test_embedded_hal_contract() ! {
	cases := [
		'pin-exclusive-claim-and-peripheral-pin-conflict-rejected',
		'pin-input-write-denied-and-release-invalidates',
		'bus-protocol-mode-matrix-and-i2c-full-duplex-rejected',
		'bus-transfer-ok-and-max-bytes-enforced',
		'bus-canceled-context-rejected-before-provider',
		'peripheral-terminal-close-rejects-reopen-and-read',
		'bus-requires-supported-board-capability',
		'hal-zero-value-and-unset-fail-closed',
	]
	defer {
		unsafe { cases.free() }
	}
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'embedded-hal'
		test:     'tools.drift.tests.embedded_hal_drift_test#test_embedded_hal_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_hal_case(mut ctx, cid)!
		}
	})!
	if outcome != '' {
		unsafe { outcome.free() }
	}
}
