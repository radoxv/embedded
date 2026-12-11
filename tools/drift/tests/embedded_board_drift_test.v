module main

import base.errors
import base.realtime
import drift_v
import embedded.board
import x.json2

fn cap_state_str(st board.CapabilityState) string {
	return match st {
		.unset { 'unset' }
		.unknown { 'unknown' }
		.supported { 'supported' }
		.unsupported { 'unsupported' }
	}
}

fn drift_provider_ok(user_data voidptr) !board.Board {
	prof := unsafe { &realtime.ExecutionProfile(user_data) }
	pfns := [board.PinFunction.gpio_out]
	defer {
		unsafe { pfns.free() }
	}
	pins := [
		board.PinSpec{
			id:        1
			label:     'PA0'
			functions: pfns
		},
	]
	defer {
		unsafe { pins.free() }
	}
	caps := [
		board.Capability{
			kind:  .gpio
			state: .supported
		},
	]
	defer {
		unsafe { caps.free() }
	}
	return board.new_board(board.BoardConfig{
		id:           'prov-m4'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      prof
		pins:         pins
		capabilities: caps
	})
}

fn run_board_case(mut ctx drift_v.DriftContext, case_id string) ! {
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

	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}

	match op {
		'board_valid_lookup' {
			board_name := ctx.when_str(case_id, 'text_arg')!
			p1_fns := [board.PinFunction.gpio_out, board.PinFunction.adc_in]
			defer {
				unsafe { p1_fns.free() }
			}
			p2_fns := [board.PinFunction.gpio_in]
			defer {
				unsafe { p2_fns.free() }
			}
			pins := [
				board.PinSpec{
					id:        1
					label:     'PA0'
					functions: p1_fns
				},
				board.PinSpec{
					id:        2
					label:     'PA1'
					functions: p2_fns
				},
			]
			defer {
				unsafe { pins.free() }
			}
			ppins := [u32(1)]
			defer {
				unsafe { ppins.free() }
			}
			periphs := [
				board.PeripheralSpec{
					id:           1
					name:         'adc0'
					kind:         .adc_unit
					base_addr:    0x40012000
					pin_ids:      ppins
					max_clock_hz: 16_000_000
					dma_capable:  false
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
					kind:  .adc
					state: .supported
				},
			]
			defer {
				unsafe { caps.free() }
			}
			mut b := board.new_board(board.BoardConfig{
				id:           board_name
				revision:     'rev-a'
				arch:         'armv7e-m'
				profile:      &prof
				pins:         pins
				peripherals:  periphs
				capabilities: caps
			})!
			defer {
				b.destroy()
			}
			text_out = b.id().clone()
			int_out = i64(b.pin_count())
			int_sec = i64(b.peripheral_count())
			bool_out = b.supports(.adc)
		}
		'board_undeclared_capability' {
			pfns := [board.PinFunction.gpio_in]
			defer {
				unsafe { pfns.free() }
			}
			pins := [
				board.PinSpec{
					id:        1
					label:     'PA0'
					functions: pfns
				},
			]
			defer {
				unsafe { pins.free() }
			}
			mut b := board.new_board(board.BoardConfig{
				id:       'eval-m4'
				revision: 'rev-a'
				arch:     'armv7e-m'
				profile:  &prof
				pins:     pins
			})!
			defer {
				b.destroy()
			}
			text_out = cap_state_str(b.capability(.can))
			bool_out = b.supports(.can)
			if _ := b.require_capability(.can) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'board_duplicate_pin' {
			pfns := [board.PinFunction.gpio_in]
			defer {
				unsafe { pfns.free() }
			}
			pins := [
				board.PinSpec{
					id:        1
					label:     'PA0'
					functions: pfns
				},
				board.PinSpec{
					id:        1
					label:     'PA1'
					functions: pfns
				},
			]
			defer {
				unsafe { pins.free() }
			}
			if mut b := board.new_board(board.BoardConfig{
				id:       'eval-m4'
				revision: 'rev-a'
				arch:     'armv7e-m'
				profile:  &prof
				pins:     pins
			}) {
				b.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'board_duplicate_periph_cap' {
			pfns := [board.PinFunction.gpio_in]
			defer {
				unsafe { pfns.free() }
			}
			pins := [
				board.PinSpec{
					id:        1
					label:     'PA0'
					functions: pfns
				},
			]
			defer {
				unsafe { pins.free() }
			}
			dup_caps := [
				board.Capability{
					kind:  .spi
					state: .supported
				},
				board.Capability{
					kind:  .spi
					state: .unsupported
				},
			]
			defer {
				unsafe { dup_caps.free() }
			}
			if mut bc := board.new_board(board.BoardConfig{
				id:           'eval-m4'
				revision:     'rev-a'
				arch:         'armv7e-m'
				profile:      &prof
				pins:         pins
				capabilities: dup_caps
			}) {
				bc.destroy()
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}

			ppins := [u32(1)]
			defer {
				unsafe { ppins.free() }
			}
			dup_periphs := [
				board.PeripheralSpec{
					id:      10
					name:    's0'
					kind:    .sensor
					pin_ids: ppins
				},
				board.PeripheralSpec{
					id:      10
					name:    's1'
					kind:    .sensor
					pin_ids: ppins
				},
			]
			defer {
				unsafe { dup_periphs.free() }
			}
			if mut bp := board.new_board(board.BoardConfig{
				id:          'eval-m4'
				revision:    'rev-a'
				arch:        'armv7e-m'
				profile:     &prof
				pins:        pins
				peripherals: dup_periphs
			}) {
				bp.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'board_dangling_pin_ref' {
			bad_pin := u32(ctx.when_int(case_id, 'int_input')!)
			pfns := [board.PinFunction.gpio_in]
			defer {
				unsafe { pfns.free() }
			}
			pins := [
				board.PinSpec{
					id:        1
					label:     'PA0'
					functions: pfns
				},
			]
			defer {
				unsafe { pins.free() }
			}
			ppins := [bad_pin]
			defer {
				unsafe { ppins.free() }
			}
			periphs := [
				board.PeripheralSpec{
					id:      10
					name:    's0'
					kind:    .sensor
					pin_ids: ppins
				},
			]
			defer {
				unsafe { periphs.free() }
			}
			if mut b := board.new_board(board.BoardConfig{
				id:          'eval-m4'
				revision:    'rev-a'
				arch:        'armv7e-m'
				profile:     &prof
				pins:        pins
				peripherals: periphs
			}) {
				b.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'board_dma_contradiction' {
			pfns := [board.PinFunction.gpio_in]
			defer {
				unsafe { pfns.free() }
			}
			pins := [
				board.PinSpec{
					id:        1
					label:     'PA0'
					functions: pfns
				},
			]
			defer {
				unsafe { pins.free() }
			}
			ppins := [u32(1)]
			defer {
				unsafe { ppins.free() }
			}
			periphs := [
				board.PeripheralSpec{
					id:          10
					name:        's0'
					kind:        .sensor
					pin_ids:     ppins
					dma_capable: true
				},
			]
			defer {
				unsafe { periphs.free() }
			}
			caps := [
				board.Capability{
					kind:  .dma
					state: .unsupported
				},
			]
			defer {
				unsafe { caps.free() }
			}
			if mut b := board.new_board(board.BoardConfig{
				id:           'eval-m4'
				revision:     'rev-a'
				arch:         'armv7e-m'
				profile:      &prof
				pins:         pins
				peripherals:  periphs
				capabilities: caps
			}) {
				b.destroy()
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'board_pin_unsupported_fn' {
			pfns := [board.PinFunction.gpio_in]
			defer {
				unsafe { pfns.free() }
			}
			pins := [
				board.PinSpec{
					id:        1
					label:     'PA0'
					functions: pfns
				},
			]
			defer {
				unsafe { pins.free() }
			}
			mut b := board.new_board(board.BoardConfig{
				id:       'eval-m4'
				revision: 'rev-a'
				arch:     'armv7e-m'
				profile:  &prof
				pins:     pins
			})!
			defer {
				b.destroy()
			}
			if _ := b.validate_pin_claim(1, .i2c_sda) {
			} else {
				ok = false
				err_code = '${errors.code_of(err)}'
				category = errors.code_name(errors.category_of(err))
				errors.destroy_error(err)
			}
		}
		'board_provider_and_zero' {
			if _ := board.new_board_provider(unsafe { nil }, unsafe { nil }) {
			} else {
				int_out = i64(errors.code_of(err))
				errors.destroy_error(err)
			}
			valid_prov := board.new_board_provider(drift_provider_ok, voidptr(&prof))!
			mut vb := board.describe(valid_prov)!
			bool_out = vb.is_valid()
			vb.destroy()

			if mut zb := board.describe(board.BoardProvider{}) {
				zb.destroy()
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

fn test_embedded_board_contract() ! {
	cases := [
		'board-valid-inventory-and-lookup',
		'undeclared-capability-resolves-to-unknown',
		'duplicate-pin-id-rejected',
		'duplicate-peripheral-or-capability-rejected',
		'dangling-peripheral-pin-ref-rejected',
		'contradictory-dma-capability-rejected',
		'pin-claim-validation-rejects-unsupported-function',
		'board-provider-and-zero-value-fail-closed',
	]
	defer {
		unsafe { cases.free() }
	}
	outcome := drift_v.run_drift_case(drift_v.RunOptions{
		contract: 'embedded-board'
		test:     'tools.drift.tests.embedded_board_drift_test#test_embedded_board_contract'
		cases:    cases
	}, fn (mut ctx drift_v.DriftContext) ! {
		for cid in ctx.cases {
			run_board_case(mut ctx, cid)!
		}
	})!
	if outcome != '' {
		unsafe { outcome.free() }
	}
}
