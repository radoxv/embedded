module board

import base.errors
import base.realtime

fn make_test_profile() !realtime.ExecutionProfile {
	return realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)
}

fn provider_ok(user_data voidptr) !Board {
	prof := unsafe { &realtime.ExecutionProfile(user_data) }
	pfns := [PinFunction.gpio_out, PinFunction.adc_in]
	defer {
		unsafe { pfns.free() }
	}
	pins := [
		PinSpec{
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
		PeripheralSpec{
			id:           10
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
		Capability{
			kind:  .adc
			state: .supported
		},
	]
	defer {
		unsafe { caps.free() }
	}
	return new_board(BoardConfig{
		id:           'prov-board'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      prof
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})
}

fn provider_fail(_ voidptr) !Board {
	return errors.new_literal(errors.Code.unavailable.int(), .unavailable, 'hardware probe failed')
}

fn provider_invalid_board(_ voidptr) !Board {
	return Board{}
}

fn test_board_valid_inventory_and_lookups() ! {
	mut prof := make_test_profile()!
	defer {
		prof.destroy()
	}

	p1_fns := [PinFunction.gpio_in, PinFunction.gpio_out, PinFunction.adc_in]
	defer {
		unsafe { p1_fns.free() }
	}
	p2_fns := [PinFunction.uart_tx, PinFunction.uart_rx]
	defer {
		unsafe { p2_fns.free() }
	}
	pins := [
		PinSpec{
			id:        1
			label:     'PA0'
			functions: p1_fns
		},
		PinSpec{
			id:        2
			label:     'PA1'
			functions: p2_fns
		},
	]
	defer {
		unsafe { pins.free() }
	}

	pr1_pins := [u32(1)]
	defer {
		unsafe { pr1_pins.free() }
	}
	pr2_pins := [u32(2)]
	defer {
		unsafe { pr2_pins.free() }
	}
	periphs := [
		PeripheralSpec{
			id:           10
			name:         'adc0'
			kind:         .adc_unit
			base_addr:    0x40012000
			pin_ids:      pr1_pins
			max_clock_hz: 16_000_000
			dma_capable:  true
		},
		PeripheralSpec{
			id:           20
			name:         'temp0'
			kind:         .sensor
			base_addr:    0x40013000
			pin_ids:      pr2_pins
			max_clock_hz: 400_000
			dma_capable:  false
		},
	]
	defer {
		unsafe { periphs.free() }
	}

	caps := [
		Capability{
			kind:  .gpio
			state: .supported
		},
		Capability{
			kind:  .adc
			state: .supported
		},
		Capability{
			kind:  .dma
			state: .supported
		},
		Capability{
			kind:  .i2c
			state: .unsupported
		},
	]
	defer {
		unsafe { caps.free() }
	}

	mut b := new_board(BoardConfig{
		id:           'eval-m4'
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

	assert b.is_valid()
	assert b.id() == 'eval-m4'
	assert b.revision() == 'rev-a'
	assert b.arch() == 'armv7e-m'
	assert b.target_name() == 'cortex-m4'
	assert b.memory_mode() == .gc_none
	assert b.scheduling() == .soft_deadline

	mut cloned_prof := b.clone_profile()!
	defer {
		cloned_prof.destroy()
	}
	assert cloned_prof.target() == 'cortex-m4'

	assert b.pin_count() == 2
	assert b.peripheral_count() == 2
	assert b.capability_count() == 4

	pv0 := b.pin_at(0) or { panic('expected pin 0') }
	assert pv0.id == 1 && pv0.label == 'PA0' && pv0.functions.len == 3
	assert b.pin_at(-1) == none
	assert b.pin_at(2) == none

	prv1 := b.peripheral_at(1) or { panic('expected periph 1') }
	assert prv1.id == 20 && prv1.name == 'temp0' && prv1.kind == .sensor
	assert b.peripheral_at(-1) == none
	assert b.peripheral_at(2) == none

	cap0 := b.capability_at(0) or { panic('expected cap 0') }
	assert cap0.kind == .gpio && cap0.state == .supported
	assert b.capability_at(-1) == none
	assert b.capability_at(4) == none

	fp := b.find_pin(2) or { panic('expected pin 2') }
	assert fp.label == 'PA1'
	assert b.find_pin(99) == none

	fpr := b.find_peripheral(10) or { panic('expected periph 10') }
	assert fpr.name == 'adc0' && fpr.dma_capable
	assert b.find_peripheral(99) == none

	assert b.capability(.adc) == .supported
	assert b.capability(.i2c) == .unsupported
	assert b.capability(.can) == .unknown
	assert b.capability(.unset) == .unset
	assert b.supports(.adc)
	assert !b.supports(.i2c)
	assert !b.supports(.can)

	b.require_capability(.adc)!
	if _ := b.require_capability(.can) {
		assert false, 'undeclared capability must fail'
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		assert errors.category_of(err) == .unsupported
		errors.destroy_error(err)
	}
	if _ := b.require_capability(.i2c) {
		assert false, 'unsupported capability must fail'
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		errors.destroy_error(err)
	}

	assert b.supports_pin_function(1, .adc_in)
	assert !b.supports_pin_function(1, .uart_tx)
	assert !b.supports_pin_function(1, .unset)
	assert !b.supports_pin_function(99, .adc_in)

	b.validate_pin_claim(1, .adc_in)!
	b.validate_peripheral(10, .adc_unit)!
	b.validate_peripheral(20, .sensor)!

	assert required_capability_for_peripheral(.gpio_port) == .gpio
	assert required_capability_for_peripheral(.i2c_bus) == .i2c
	assert required_capability_for_peripheral(.spi_bus) == .spi
	assert required_capability_for_peripheral(.uart_port) == .uart
	assert required_capability_for_peripheral(.adc_unit) == .adc
	assert required_capability_for_peripheral(.pwm_unit) == .pwm
	assert required_capability_for_peripheral(.timer_unit) == .timer
	assert required_capability_for_peripheral(.flash_controller) == .flash_xip
	assert required_capability_for_peripheral(.watchdog_timer) == .watchdog_hw
	assert required_capability_for_peripheral(.sensor) == .unset
	assert required_capability_for_peripheral(.unset) == .unset
}

fn make_dynamic_board(prof &realtime.ExecutionProfile) !Board {
	in_id := 'dyn-board'.clone()
	defer {
		unsafe { in_id.free() }
	}
	in_rev := 'rev-b'.clone()
	defer {
		unsafe { in_rev.free() }
	}
	in_arch := 'riscv32'.clone()
	defer {
		unsafe { in_arch.free() }
	}
	in_lbl := 'GPIO0'.clone()
	defer {
		unsafe { in_lbl.free() }
	}
	in_pname := 'spi0'.clone()
	defer {
		unsafe { in_pname.free() }
	}
	p_fns := [PinFunction.spi_mosi, PinFunction.spi_sck]
	defer {
		unsafe { p_fns.free() }
	}
	pins := [
		PinSpec{
			id:        7
			label:     in_lbl
			functions: p_fns
		},
	]
	defer {
		unsafe { pins.free() }
	}
	pr_pins := [u32(7)]
	defer {
		unsafe { pr_pins.free() }
	}
	periphs := [
		PeripheralSpec{
			id:           3
			name:         in_pname
			kind:         .spi_bus
			base_addr:    0x50000000
			pin_ids:      pr_pins
			max_clock_hz: 8_000_000
			dma_capable:  false
		},
	]
	defer {
		unsafe { periphs.free() }
	}
	caps := [
		Capability{
			kind:  .spi
			state: .supported
		},
	]
	defer {
		unsafe { caps.free() }
	}
	return new_board(BoardConfig{
		id:           in_id
		revision:     in_rev
		arch:         in_arch
		profile:      unsafe { prof }
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})
}

fn test_board_destroy_inputs_before_reading_board() ! {
	mut prof := make_test_profile()!
	mut b := make_dynamic_board(&prof)!
	prof.destroy()
	defer {
		b.destroy()
	}

	assert b.is_valid()
	assert b.id() == 'dyn-board'
	assert b.revision() == 'rev-b'
	assert b.arch() == 'riscv32'
	assert b.target_name() == 'cortex-m4'
	pv := b.find_pin(7) or { panic('expected pin 7') }
	assert pv.label == 'GPIO0'
	assert pv.functions.len == 2
	prv := b.find_peripheral(3) or { panic('expected periph 3') }
	assert prv.name == 'spi0'
	assert prv.pin_ids.len == 1 && prv.pin_ids[0] == 7
}

fn test_board_idempotent_double_destroy_and_zero_value() ! {
	mut zb := Board{}
	assert !zb.is_valid()
	assert zb.pin_count() == 0
	assert zb.peripheral_count() == 0
	assert zb.capability_count() == 0
	assert zb.pin_at(0) == none
	assert zb.peripheral_at(0) == none
	assert zb.capability_at(0) == none
	assert zb.find_pin(1) == none
	assert zb.find_peripheral(1) == none
	assert zb.capability(.gpio) == .unset
	assert !zb.supports(.gpio)
	assert !zb.supports_pin_function(1, .gpio_in)

	if mut p := zb.clone_profile() {
		p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := zb.require_capability(.gpio) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := zb.validate_pin_claim(1, .gpio_in) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if _ := zb.validate_peripheral(1, .gpio_port) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	if mut cb := zb.clone() {
		cb.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zb.destroy()
	zb.destroy()

	mut prof := make_test_profile()!
	defer {
		prof.destroy()
	}
	mut b := new_board(BoardConfig{
		id:       'b1'
		revision: 'r1'
		arch:     'arm'
		profile:  &prof
	})!
	b.destroy()
	b.destroy()
	assert !b.is_valid()
}

fn test_board_clone_independence() ! {
	mut prof := make_test_profile()!
	defer {
		prof.destroy()
	}
	fns := [PinFunction.gpio_out]
	defer {
		unsafe { fns.free() }
	}
	pins := [
		PinSpec{
			id:        5
			label:     'PB5'
			functions: fns
		},
	]
	defer {
		unsafe { pins.free() }
	}
	pr_pins := [u32(5)]
	defer {
		unsafe { pr_pins.free() }
	}
	periphs := [
		PeripheralSpec{
			id:      1
			name:    'gpio_b'
			kind:    .gpio_port
			pin_ids: pr_pins
		},
	]
	defer {
		unsafe { periphs.free() }
	}
	caps := [
		Capability{
			kind:  .gpio
			state: .supported
		},
	]
	defer {
		unsafe { caps.free() }
	}
	mut b1 := new_board(BoardConfig{
		id:           'orig'
		revision:     'r1'
		arch:         'arm'
		profile:      &prof
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})!
	mut b2 := b1.clone()!
	b1.destroy()
	defer {
		b2.destroy()
	}

	assert b2.is_valid()
	assert b2.id() == 'orig'
	assert b2.supports(.gpio)
	pv := b2.find_pin(5) or { panic('expected cloned pin 5') }
	assert pv.label == 'PB5'
	prv := b2.find_peripheral(1) or { panic('expected cloned periph 1') }
	assert prv.name == 'gpio_b'
}

fn test_board_invalid_configs_and_duplicates() ! {
	mut prof := make_test_profile()!
	defer {
		prof.destroy()
	}
	bad_prof := realtime.ExecutionProfile{}

	if mut b := new_board(BoardConfig{
		id:       ''
		revision: 'r1'
		arch:     'arm'
		profile:  &prof
	}) {
		b.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	if mut b := new_board(BoardConfig{
		id:       'id'
		revision: 'r1'
		arch:     'arm'
		profile:  &bad_prof
	}) {
		b.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	if mut b := new_board(BoardConfig{
		id:       'id'
		revision: 'r1'
		arch:     'arm'
		profile:  unsafe { nil }
	}) {
		b.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Duplicate pin ID.
	f_gpio := [PinFunction.gpio_in]
	defer {
		unsafe { f_gpio.free() }
	}
	dup_pins := [
		PinSpec{
			id:        1
			label:     'A'
			functions: f_gpio
		},
		PinSpec{
			id:        1
			label:     'B'
			functions: f_gpio
		},
	]
	defer {
		unsafe { dup_pins.free() }
	}
	if mut b := new_board(BoardConfig{
		id:       'id'
		revision: 'r1'
		arch:     'arm'
		profile:  &prof
		pins:     dup_pins
	}) {
		b.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_duplicate_pin
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}

	// Duplicate PinFunction on same pin.
	dup_fns := [PinFunction.gpio_in, PinFunction.gpio_in]
	defer {
		unsafe { dup_fns.free() }
	}
	dup_fn_pins := [
		PinSpec{
			id:        1
			label:     'A'
			functions: dup_fns
		},
	]
	defer {
		unsafe { dup_fn_pins.free() }
	}
	if mut b := new_board(BoardConfig{
		id:       'id'
		revision: 'r1'
		arch:     'arm'
		profile:  &prof
		pins:     dup_fn_pins
	}) {
		b.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_duplicate_pin
		errors.destroy_error(err)
	}

	// Unset PinFunction.
	unset_fns := [PinFunction.unset]
	defer {
		unsafe { unset_fns.free() }
	}
	unset_fn_pins := [
		PinSpec{
			id:        1
			label:     'A'
			functions: unset_fns
		},
	]
	defer {
		unsafe { unset_fn_pins.free() }
	}
	if mut b := new_board(BoardConfig{
		id:       'id'
		revision: 'r1'
		arch:     'arm'
		profile:  &prof
		pins:     unset_fn_pins
	}) {
		b.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Duplicate capability kind.
	dup_caps := [
		Capability{
			kind:  .spi
			state: .supported
		},
		Capability{
			kind:  .spi
			state: .unsupported
		},
	]
	defer {
		unsafe { dup_caps.free() }
	}
	if mut b := new_board(BoardConfig{
		id:           'id'
		revision:     'r1'
		arch:         'arm'
		profile:      &prof
		capabilities: dup_caps
	}) {
		b.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_duplicate_capability
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}

	// Duplicate peripheral ID.
	valid_pins := [
		PinSpec{
			id:        1
			label:     'A'
			functions: f_gpio
		},
	]
	defer {
		unsafe { valid_pins.free() }
	}
	pr_pins := [u32(1)]
	defer {
		unsafe { pr_pins.free() }
	}
	dup_periphs := [
		PeripheralSpec{
			id:      10
			name:    'p1'
			kind:    .sensor
			pin_ids: pr_pins
		},
		PeripheralSpec{
			id:      10
			name:    'p2'
			kind:    .sensor
			pin_ids: pr_pins
		},
	]
	defer {
		unsafe { dup_periphs.free() }
	}
	if mut b := new_board(BoardConfig{
		id:          'id'
		revision:    'r1'
		arch:        'arm'
		profile:     &prof
		pins:        valid_pins
		peripherals: dup_periphs
	}) {
		b.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_duplicate_peripheral
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}

	// Duplicate pin_id within peripheral.
	dup_pr_pins := [u32(1), u32(1)]
	defer {
		unsafe { dup_pr_pins.free() }
	}
	dup_pr_pin_periphs := [
		PeripheralSpec{
			id:      10
			name:    'p1'
			kind:    .sensor
			pin_ids: dup_pr_pins
		},
	]
	defer {
		unsafe { dup_pr_pin_periphs.free() }
	}
	if mut b := new_board(BoardConfig{
		id:          'id'
		revision:    'r1'
		arch:        'arm'
		profile:     &prof
		pins:        valid_pins
		peripherals: dup_pr_pin_periphs
	}) {
		b.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_duplicate_peripheral
		errors.destroy_error(err)
	}

	// Dangling pin reference.
	bad_pr_pins := [u32(99)]
	defer {
		unsafe { bad_pr_pins.free() }
	}
	bad_pr_periphs := [
		PeripheralSpec{
			id:      10
			name:    'p1'
			kind:    .sensor
			pin_ids: bad_pr_pins
		},
	]
	defer {
		unsafe { bad_pr_periphs.free() }
	}
	if mut b := new_board(BoardConfig{
		id:          'id'
		revision:    'r1'
		arch:        'arm'
		profile:     &prof
		pins:        valid_pins
		peripherals: bad_pr_periphs
	}) {
		b.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_unknown_pin
		assert errors.category_of(err) == .not_found
		errors.destroy_error(err)
	}

	// Contradictory DMA capability.
	dma_unsup := [
		Capability{
			kind:  .dma
			state: .unsupported
		},
	]
	defer {
		unsafe { dma_unsup.free() }
	}
	dma_periphs := [
		PeripheralSpec{
			id:          10
			name:        'p1'
			kind:        .sensor
			pin_ids:     pr_pins
			dma_capable: true
		},
	]
	defer {
		unsafe { dma_periphs.free() }
	}
	if mut b := new_board(BoardConfig{
		id:           'id'
		revision:     'r1'
		arch:         'arm'
		profile:      &prof
		pins:         valid_pins
		peripherals:  dma_periphs
		capabilities: dma_unsup
	}) {
		b.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Contradictory canonical capability.
	spi_unsup := [
		Capability{
			kind:  .spi
			state: .unsupported
		},
	]
	defer {
		unsafe { spi_unsup.free() }
	}
	spi_periphs := [
		PeripheralSpec{
			id:      10
			name:    'spi0'
			kind:    .spi_bus
			pin_ids: pr_pins
		},
	]
	defer {
		unsafe { spi_periphs.free() }
	}
	if mut b := new_board(BoardConfig{
		id:           'id'
		revision:     'r1'
		arch:         'arm'
		profile:      &prof
		pins:         valid_pins
		peripherals:  spi_periphs
		capabilities: spi_unsup
	}) {
		b.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

fn test_board_validation_errors() ! {
	mut prof := make_test_profile()!
	defer {
		prof.destroy()
	}
	f_gpio := [PinFunction.gpio_in]
	defer {
		unsafe { f_gpio.free() }
	}
	pins := [
		PinSpec{
			id:        1
			label:     'PA0'
			functions: f_gpio
		},
	]
	defer {
		unsafe { pins.free() }
	}
	pr_pins := [u32(1)]
	defer {
		unsafe { pr_pins.free() }
	}
	periphs := [
		PeripheralSpec{
			id:      10
			name:    'gpio0'
			kind:    .gpio_port
			pin_ids: pr_pins
		},
	]
	defer {
		unsafe { periphs.free() }
	}
	mut b := new_board(BoardConfig{
		id:          'b1'
		revision:    'r1'
		arch:        'arm'
		profile:     &prof
		pins:        pins
		peripherals: periphs
	})!
	defer {
		b.destroy()
	}

	if _ := b.require_capability(.unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := b.validate_pin_claim(1, .unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := b.validate_pin_claim(99, .gpio_in) {
		assert false
	} else {
		assert errors.code_of(err) == err_unknown_pin
		errors.destroy_error(err)
	}
	if _ := b.validate_pin_claim(1, .i2c_sda) {
		assert false
	} else {
		assert errors.code_of(err) == err_unsupported_function
		assert errors.category_of(err) == .unsupported
		errors.destroy_error(err)
	}
	if _ := b.validate_peripheral(10, .unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := b.validate_peripheral(99, .gpio_port) {
		assert false
	} else {
		assert errors.code_of(err) == err_unknown_peripheral
		errors.destroy_error(err)
	}
	if _ := b.validate_peripheral(10, .spi_bus) {
		assert false
	} else {
		assert errors.code_of(err) == err_unknown_peripheral
		errors.destroy_error(err)
	}
}

fn test_board_provider() ! {
	zero_prov := BoardProvider{}
	if mut zb := describe(zero_prov) {
		zb.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}

	if _ := new_board_provider(unsafe { nil }, unsafe { nil }) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	p_fail := new_board_provider(provider_fail, unsafe { nil })!
	if mut fb := describe(p_fail) {
		fb.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		assert errors.category_of(err) == .unavailable
		errors.destroy_error(err)
	}

	p_bad := new_board_provider(provider_invalid_board, unsafe { nil })!
	if mut ib := describe(p_bad) {
		ib.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}

	mut prof := make_test_profile()!
	defer {
		prof.destroy()
	}
	p_ok := new_board_provider(provider_ok, voidptr(&prof))!
	mut b := describe(p_ok)!
	defer {
		b.destroy()
	}
	assert b.is_valid()
	assert b.id() == 'prov-board'
	assert b.supports(.adc)
}
