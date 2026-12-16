module hal

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import embedded.board
import io
import sync.stdatomic
import tasks.byteio
import time

struct MockBusState {
mut:
	calls      int
	active     i64
	max_active i64
	last_addr  u16
	last_mode  TransferMode
	last_tx    []u8
	fail_next  bool
	bad_counts bool
}

fn mock_bus_provider(user_data voidptr, ctx &bctx.Context, spec BusTransferSpec, tx []u8, mut rx []u8) !BusTransferResult {
	_ = ctx
	mut st := unsafe { &MockBusState(user_data) }
	cur := stdatomic.add_i64(&st.active, 1)
	prev_max := stdatomic.load_i64(&st.max_active)
	if cur > prev_max {
		stdatomic.store_i64(&st.max_active, cur)
	}
	defer {
		stdatomic.sub_i64(&st.active, 1)
	}
	st.calls++
	st.last_addr = spec.address
	st.last_mode = spec.mode
	if st.fail_next {
		st.fail_next = false
		return errors.new_literal(errors.Code.unavailable.int(), .unavailable, 'hardware nack')
	}
	if st.bad_counts {
		st.bad_counts = false
		return BusTransferResult{
			tx_bytes: tx.len + 1
			rx_bytes: 0
		}
	}
	if tx.len > 0 {
		for i in 0 .. tx.len {
			if i < st.last_tx.len {
				st.last_tx[i] = tx[i]
			}
		}
	}
	for i in 0 .. rx.len {
		if i < tx.len {
			rx[i] = tx[i] ^ 0xff
		} else {
			rx[i] = u8(0xa0 + i)
		}
	}
	return BusTransferResult{
		tx_bytes: tx.len
		rx_bytes: rx.len
	}
}

struct MockPeriphState {
mut:
	read_calls  int
	close_calls int
	fail_read   bool
	sample_val  i64
}

fn mock_periph_read(user_data voidptr, ctx &bctx.Context) !Sample {
	_ = ctx
	mut st := unsafe { &MockPeriphState(user_data) }
	st.read_calls++
	if st.fail_read {
		return errors.new_literal(errors.Code.unavailable.int(), .unavailable, 'sensor fault')
	}
	return Sample{
		channel:   1
		raw_value: st.sample_val
		timestamp: clock.monotonic_now()
		quality:   .valid
		valid:     true
	}
}

fn mock_periph_close(user_data voidptr) {
	mut st := unsafe { &MockPeriphState(user_data) }
	st.close_calls++
}

struct SliceReader {
	data    []u8
	fail_at int = -1
mut:
	pos int
}

fn mock_reader_read(user_data voidptr, mut buf []u8) !int {
	mut r := unsafe { &SliceReader(user_data) }
	if r.fail_at >= 0 && r.pos >= r.fail_at {
		return errors.new_literal(errors.Code.unavailable.int(), .unavailable, 'read error')
	}
	if r.pos >= r.data.len {
		return IError(io.Eof{})
	}
	mut n := r.data.len - r.pos
	if n > buf.len {
		n = buf.len
	}
	for i in 0 .. n {
		buf[i] = r.data[r.pos + i]
	}
	r.pos += n
	return n
}

fn make_test_board(prof &realtime.ExecutionProfile, with_spi bool) !board.Board {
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
	f_spi := [board.PinFunction.spi_mosi, board.PinFunction.spi_miso, board.PinFunction.spi_sck]
	defer {
		unsafe { f_spi.free() }
	}
	f_uart := [board.PinFunction.uart_tx, board.PinFunction.uart_rx]
	defer {
		unsafe { f_uart.free() }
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
		board.PinSpec{
			id:        6
			label:     'PD0'
			functions: f_uart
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
	p_uart := [u32(6)]
	defer {
		unsafe { p_uart.free() }
	}
	p_adc := [u32(1)]
	defer {
		unsafe { p_adc.free() }
	}
	p_empty := []u32{}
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
			id:           30
			name:         'uart0'
			kind:         .uart_port
			base_addr:    0x40011000
			pin_ids:      p_uart
			max_clock_hz: 115_200
		},
		board.PeripheralSpec{
			id:           40
			name:         'adc0'
			kind:         .adc_unit
			base_addr:    0x40012000
			pin_ids:      p_adc
			max_clock_hz: 1_000_000
		},
		board.PeripheralSpec{
			id:           50
			name:         'temp0'
			kind:         .sensor
			base_addr:    0x40014000
			pin_ids:      p_empty
			max_clock_hz: 100_000
		},
	]
	defer {
		unsafe { periphs.free() }
	}
	spi_state := if with_spi {
		board.CapabilityState.supported
	} else {
		board.CapabilityState.unknown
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
			kind:  .spi
			state: spi_state
		},
		board.Capability{
			kind:  .uart
			state: .supported
		},
		board.Capability{
			kind:  .adc
			state: .supported
		},
		board.Capability{
			kind:  .pwm
			state: .unsupported
		},
	]
	defer {
		unsafe { caps.free() }
	}
	return board.new_board(board.BoardConfig{
		id:           'hal-eval'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      unsafe { prof }
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})
}

fn test_hal_pin_claim_gpio_and_release() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, true)!
	mut h := new_hal(&b, HalConfig{
		max_pins:        4
		max_peripherals: 4
		max_generation:  4
	})!
	// Board is cloned by Hal, so destroying b immediately is safe.
	b.destroy()
	defer {
		h.destroy()
	}

	assert h.is_valid()
	assert h.claimed_count() == 0
	assert !h.is_pin_claimed(1)

	p1 := h.claim_pin(1, .gpio_out, .output_push_pull)!
	assert p1.is_valid()
	assert p1.pin_id() == 1
	assert p1.function() == .gpio_out
	assert p1.mode() == .output_push_pull
	assert h.claimed_count() == 1
	assert h.is_pin_claimed(1)
	assert h.read_pin(p1)! == .low

	h.write_pin(p1, .high)!
	assert h.read_pin(p1)! == .high

	// Double claim fails with err_pin_busy.
	if _ := h.claim_pin(1, .gpio_in, .input_floating) {
		assert false
	} else {
		assert errors.code_of(err) == err_pin_busy
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}

	// Input pin write denied, simulated input works.
	p2 := h.claim_pin(2, .gpio_in, .input_pull_up)!
	if _ := h.write_pin(p2, .high) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_mode
		assert errors.category_of(err) == .unsupported
		errors.destroy_error(err)
	}
	h.set_simulated_input_level(2, .high)!
	assert h.read_pin(p2)! == .high

	// Release invalidates handle permanently.
	h.release_pin(p1)!
	assert !h.is_pin_claimed(1)
	assert h.claimed_count() == 1
	if _ := h.read_pin(p1) {
		assert false
	} else {
		assert errors.code_of(err) == err_stale_handle
		errors.destroy_error(err)
	}
	if _ := h.release_pin(p1) {
		assert false
	} else {
		assert errors.code_of(err) == err_stale_handle
		errors.destroy_error(err)
	}
	h.release_pin(p2)!
	assert h.claimed_count() == 0
}

fn test_hal_pin_errors_and_pool_exhaustion() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, true)!
	defer {
		b.destroy()
	}

	// Invalid HalConfig.
	if mut bad_h := new_hal(unsafe { nil }, HalConfig{
		max_pins:        1
		max_peripherals: 1
		max_generation:  1
	}) {
		bad_h.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if mut bad_h := new_hal(&b, HalConfig{
		max_pins:        0
		max_peripherals: 1
		max_generation:  1
	}) {
		bad_h.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	mut h := new_hal(&b, HalConfig{
		max_pins:        1
		max_peripherals: 1
		max_generation:  1
	})!
	defer {
		h.destroy()
	}

	// Unset enum values fail closed.
	if _ := h.claim_pin(1, .gpio_in, .unset) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := h.claim_pin(99, .gpio_in, .input_floating) {
		assert false
	} else {
		assert errors.code_of(err) == err_unknown_pin
		errors.destroy_error(err)
	}
	if _ := h.claim_pin(1, .i2c_sda, .alternate) {
		assert false
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		errors.destroy_error(err)
	}
	if _ := h.claim_pin(1, .gpio_in, .output_push_pull) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_mode
		errors.destroy_error(err)
	}
	if _ := h.claim_pin(3, .i2c_sda, .input_floating) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_mode
		errors.destroy_error(err)
	}

	// Pool exhaustion & retire_slot.
	p := h.claim_pin(1, .gpio_in, .input_floating)!
	if _ := h.claim_pin(2, .gpio_in, .input_floating) {
		assert false
	} else {
		assert errors.code_of(err) == err_pool_exhausted
		assert errors.category_of(err) == .limit_exceeded
		errors.destroy_error(err)
	}
	h.release_pin(p)!
	// max_generation=1 retires the only slot permanently.
	if _ := h.claim_pin(2, .gpio_in, .input_floating) {
		assert false
	} else {
		assert errors.code_of(err) == err_pool_exhausted
		errors.destroy_error(err)
	}
}

fn test_hal_peripheral_claim_conflicts() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, true)!
	defer {
		b.destroy()
	}
	mut h := new_hal(&b, HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  4
	})!
	defer {
		h.destroy()
	}

	// Claim pin 3 directly first; claiming i2c0 (pins 3, 4) must fail atomically without claiming pin 4!
	p3 := h.claim_pin(3, .gpio_in, .input_floating)!
	if _ := h.claim_peripheral(10, .i2c_bus) {
		assert false
	} else {
		assert errors.code_of(err) == err_pin_busy
		errors.destroy_error(err)
	}
	assert !h.is_peripheral_claimed(10)
	assert !h.is_pin_claimed(4)
	h.release_pin(p3)!

	// Claim i2c0 succeeds and reserves pins 3 & 4.
	c := h.claim_peripheral(10, .i2c_bus)!
	assert c.is_valid()
	assert c.peripheral_id() == 10
	assert c.kind() == .i2c_bus
	assert h.is_peripheral_claimed(10)
	assert h.is_pin_claimed(3)
	assert h.is_pin_claimed(4)

	// Double peripheral claim fails with err_peripheral_busy.
	if _ := h.claim_peripheral(10, .i2c_bus) {
		assert false
	} else {
		assert errors.code_of(err) == err_peripheral_busy
		assert errors.category_of(err) == .conflict
		errors.destroy_error(err)
	}

	// Claiming pin 3 while i2c0 owns it fails with err_pin_busy.
	if _ := h.claim_pin(3, .gpio_in, .input_floating) {
		assert false
	} else {
		assert errors.code_of(err) == err_pin_busy
		errors.destroy_error(err)
	}

	// Release peripheral frees pins 3 & 4 and invalidates claim.
	h.release_peripheral(c)!
	assert !h.is_peripheral_claimed(10)
	assert !h.is_pin_claimed(3)
	assert !h.is_pin_claimed(4)
	if _ := h.release_peripheral(c) {
		assert false
	} else {
		assert errors.code_of(err) == err_stale_handle
		errors.destroy_error(err)
	}
	p3_again := h.claim_pin(3, .gpio_in, .input_floating)!
	h.release_pin(p3_again)!
}

fn test_hal_bus_matrix_limits_context_and_copy() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, true)!
	defer {
		b.destroy()
	}
	mut h := new_hal(&b, HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  4
	})!
	defer {
		h.destroy()
	}

	// Matrix check.
	assert is_transfer_mode_allowed(.spi, .full_duplex)
	assert !is_transfer_mode_allowed(.i2c, .full_duplex)
	assert !is_transfer_mode_allowed(.uart, .full_duplex)
	assert is_transfer_mode_allowed(.i2c, .write_then_read)
	assert !is_transfer_mode_allowed(.unset, .read_only)
	assert !is_transfer_mode_allowed(.spi, .unset)

	c_i2c := h.claim_peripheral(10, .i2c_bus)!
	c_spi := h.claim_peripheral(20, .spi_bus)!
	c_uart := h.claim_peripheral(30, .uart_port)!

	mut st_i2c := MockBusState{
		last_tx: []u8{len: 8, cap: 8}
	}
	defer {
		unsafe { st_i2c.last_tx.free() }
	}
	mut st_spi := MockBusState{
		last_tx: []u8{len: 8, cap: 8}
	}
	defer {
		unsafe { st_spi.last_tx.free() }
	}
	mut st_uart := MockBusState{
		last_tx: []u8{len: 8, cap: 8}
	}
	defer {
		unsafe { st_uart.last_tx.free() }
	}

	mut i2c := new_bus(mut h, c_i2c, BusConfig{
		peripheral_id:      10
		kind:               .i2c
		clock_hz:           400_000
		max_transfer_bytes: 4
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st_i2c)
	})!
	defer {
		i2c.destroy()
	}

	mut spi := new_bus(mut h, c_spi, BusConfig{
		peripheral_id:      20
		kind:               .spi
		clock_hz:           1_000_000
		max_transfer_bytes: 4
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st_spi)
	})!
	defer {
		spi.destroy()
	}

	mut uart := new_bus(mut h, c_uart, BusConfig{
		peripheral_id:      30
		kind:               .uart
		clock_hz:           115_200
		max_transfer_bytes: 4
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st_uart)
	})!
	defer {
		uart.destroy()
	}

	mut bg := bctx.background()
	mut tx := [u8(1), 2, 3, 4]
	defer {
		unsafe { tx.free() }
	}
	mut rx := []u8{len: 4, cap: 4}
	defer {
		unsafe { rx.free() }
	}

	// I2C full_duplex rejected.
	if _ := i2c.transfer(&bg, 0x48, .full_duplex, tx, mut rx) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_mode
		errors.destroy_error(err)
	}

	// SPI full_duplex succeeds.
	res_spi := spi.transfer(&bg, 0, .full_duplex, tx, mut rx)!
	assert res_spi.tx_bytes == 4 && res_spi.rx_bytes == 4
	assert rx[0] == u8(1 ^ 0xff)
	assert spi.transfer_count() == 1
	assert spi.bytes_transferred() == 8

	// UART nonzero address rejected.
	if _ := uart.write_bytes(&bg, 1, tx) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	assert uart.write_bytes(&bg, 0, tx)! == 4

	// Max transfer bytes enforced.
	mut big := [u8(1), 2, 3, 4, 5]
	defer {
		unsafe { big.free() }
	}
	if _ := i2c.write_bytes(&bg, 0x48, big) {
		assert false
	} else {
		assert errors.code_of(err) == err_transfer_too_large
		errors.destroy_error(err)
	}

	// Canceled context rejected before provider.
	mut cctx, mut cancel := bctx.with_cancel_bounded(mut bg, 4, 4)!
	defer {
		cctx.destroy()
	}
	defer {
		cancel.close()
	}
	cancel.cancel()
	before_calls := st_i2c.calls
	if _ := i2c.write_bytes(&cctx, 0x48, tx) {
		assert false
	} else {
		assert errors.code_of(err) == err_canceled
		errors.destroy_error(err)
	}
	assert st_i2c.calls == before_calls

	// copy_to_bus with partial progress on error.
	src_bytes := [u8(10), 20, 30, 40, 50, 60]
	defer {
		unsafe { src_bytes.free() }
	}
	mut sr := SliceReader{
		data:    src_bytes
		fail_at: 4
	}
	mut rref := byteio.new_reader_ref(mock_reader_read, voidptr(&sr))!
	mut prog := byteio.TransferProgress{}
	if _ := i2c.copy_to_bus(mut bg, mut rref, 0x48, 2, mut &prog) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert prog.bytes_read == 4
	assert prog.bytes_written == 4

	// Clean EOF copy_to_bus.
	mut sr2 := SliceReader{
		data: src_bytes
	}
	mut rref2 := byteio.new_reader_ref(mock_reader_read, voidptr(&sr2))!
	mut prog2 := byteio.TransferProgress{}
	written := i2c.copy_to_bus(mut bg, mut rref2, 0x48, 4, mut &prog2)!
	assert written == 6
	assert prog2.bytes_read == 6 && prog2.bytes_written == 6

	// Close is terminal.
	assert i2c.is_open()
	i2c.close()!
	assert !i2c.is_open()
	if _ := i2c.write_bytes(&bg, 0x48, tx) {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
}

fn test_hal_bus_capability_and_clock_checks() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, false)!
	defer {
		b.destroy()
	}
	mut h := new_hal(&b, HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  4
	})!
	defer {
		h.destroy()
	}
	c_spi := h.claim_peripheral(20, .spi_bus)!
	mut st := MockBusState{}
	if mut bad := new_bus(mut h, c_spi, BusConfig{
		peripheral_id:      20
		kind:               .spi
		clock_hz:           1_000_000
		max_transfer_bytes: 8
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st)
	}) {
		bad.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		errors.destroy_error(err)
	}

	c_i2c := h.claim_peripheral(10, .i2c_bus)!
	if mut bad_clk := new_bus(mut h, c_i2c, BusConfig{
		peripheral_id:      10
		kind:               .i2c
		clock_hz:           1_000_000
		max_transfer_bytes: 8
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st)
	}) {
		bad_clk.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

fn test_hal_peripheral_lifecycle_and_idempotent_destroy() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, true)!
	defer {
		b.destroy()
	}
	mut h := new_hal(&b, HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  4
	})!
	defer {
		h.destroy()
	}

	c_adc := h.claim_peripheral(40, .adc_unit)!
	mut pst := MockPeriphState{
		sample_val: 420
	}
	mut p := new_peripheral(mut h, c_adc, PeripheralConfig{
		peripheral_id: 40
		expected_kind: .adc_unit
		read_fn:       mock_periph_read
		close_fn:      mock_periph_close
		user_data:     voidptr(&pst)
	})!
	assert p.state() == .closed
	assert p.peripheral_id() == 40

	bg := bctx.background()
	if _ := p.read_sample(&bg) {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}

	p.open()!
	assert p.state() == .open
	s := p.read_sample(&bg)!
	assert s.valid && s.quality == .valid && s.raw_value == 420

	p.close()!
	assert p.state() == .closed
	assert pst.close_calls == 1
	// Idempotent close & destroy invoke close_fn at most once.
	p.close()!
	p.destroy()
	p.destroy()
	assert p.state() == .unset
	assert pst.close_calls == 1

	// Reopen after close fails with err_closed.
	c_adc2 := h.claim_peripheral(50, .sensor)!
	mut p2 := new_peripheral(mut h, c_adc2, PeripheralConfig{
		peripheral_id:       50
		expected_kind:       .sensor
		required_capability: .adc
		read_fn:             mock_periph_read
		close_fn:            mock_periph_close
		user_data:           voidptr(&pst)
	})!
	p2.open()!
	p2.close()!
	if _ := p2.open() {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
	p2.destroy()
}

struct AtomicCounter {
mut:
	val i64
}

fn bus_worker(bus_in &Bus, iters int, addr u16, ok_cnt &AtomicCounter) {
	mut b := unsafe { &Bus(bus_in) }
	mut cnt := unsafe { &AtomicCounter(ok_cnt) }
	bg := bctx.background()
	mut tx := [u8(0xaa), 0x55]
	defer {
		unsafe { tx.free() }
	}
	for _ in 0 .. iters {
		if n := b.write_bytes(&bg, addr, tx) {
			if n == 2 {
				stdatomic.add_i64(&cnt.val, 1)
			}
		} else {
			errors.destroy_error(err)
		}
	}
}

fn pin_worker(hal_in &Hal, pin_id u32, iters int, wins &AtomicCounter, busy &AtomicCounter, unexpected &AtomicCounter) {
	mut h := unsafe { &Hal(hal_in) }
	mut w := unsafe { &AtomicCounter(wins) }
	mut b := unsafe { &AtomicCounter(busy) }
	mut bad := unsafe { &AtomicCounter(unexpected) }
	for _ in 0 .. iters {
		if p := h.claim_pin(pin_id, .gpio_out, .output_push_pull) {
			stdatomic.add_i64(&w.val, 1)
			h.write_pin(p, .high) or {
				stdatomic.add_i64(&bad.val, 1)
				errors.destroy_error(err)
			}
			h.release_pin(p) or {
				stdatomic.add_i64(&bad.val, 1)
				errors.destroy_error(err)
			}
		} else {
			if errors.code_of(err) == err_pin_busy {
				stdatomic.add_i64(&b.val, 1)
			} else {
				stdatomic.add_i64(&bad.val, 1)
			}
			errors.destroy_error(err)
		}
	}
}

fn run_concurrent_hal_workers(bus_in &Bus, hal_in &Hal, mut st MockBusState) {
	mut b_ok := &AtomicCounter{}
	defer {
		unsafe { free(b_ok) }
	}
	t1 := spawn bus_worker(bus_in, 40, 0x20, b_ok)
	t2 := spawn bus_worker(bus_in, 40, 0x21, b_ok)
	t1.wait()
	t2.wait()

	assert stdatomic.load_i64(&b_ok.val) == 80
	assert st.max_active == 1

	mut p_wins := &AtomicCounter{}
	mut p_busy := &AtomicCounter{}
	mut p_bad := &AtomicCounter{}
	defer {
		unsafe {
			free(p_wins)
			free(p_busy)
			free(p_bad)
		}
	}
	pt1 := spawn pin_worker(hal_in, 1, 50, p_wins, p_busy, p_bad)
	pt2 := spawn pin_worker(hal_in, 1, 50, p_wins, p_busy, p_bad)
	pt1.wait()
	pt2.wait()

	wins_total := stdatomic.load_i64(&p_wins.val)
	busy_total := stdatomic.load_i64(&p_busy.val)
	assert stdatomic.load_i64(&p_bad.val) == 0
	assert wins_total >= 1 && wins_total <= 100
	assert wins_total + busy_total == 100
}

fn test_hal_concurrent_bus_and_pin_tsan() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, true)!
	defer {
		b.destroy()
	}
	mut h := new_hal(&b, HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  1024
	})!
	defer {
		h.destroy()
	}

	c_i2c := h.claim_peripheral(10, .i2c_bus)!
	mut st := MockBusState{
		last_tx: []u8{len: 4, cap: 4}
	}
	defer {
		unsafe { st.last_tx.free() }
	}
	mut bus := new_bus(mut h, c_i2c, BusConfig{
		peripheral_id:      10
		kind:               .i2c
		clock_hz:           400_000
		max_transfer_bytes: 8
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st)
	})!
	defer {
		bus.destroy()
	}

	run_concurrent_hal_workers(&bus, &h, mut st)

	assert bus.transfer_count() == 80
	assert bus.bytes_transferred() == 160
	assert !h.is_pin_claimed(1)
	assert h.claimed_count() == 0
}

fn test_hal_zero_value_and_double_destroy() ! {
	mut zh := Hal{}
	assert !zh.is_valid()
	assert zh.claimed_count() == 0
	assert !zh.is_pin_claimed(1)
	assert !zh.is_peripheral_claimed(10)
	if _ := zh.claim_pin(1, .gpio_in, .input_floating) {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zh.destroy()
	zh.destroy()

	mut zb := Bus{}
	assert !zb.is_open()
	assert zb.transfer_count() == 0
	assert zb.bytes_transferred() == 0
	if _ := zb.close() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zb.destroy()
	zb.destroy()

	mut zp := Peripheral{}
	assert zp.state() == .unset
	assert zp.peripheral_id() == 0
	if _ := zp.open() {
		assert false
	} else {
		assert errors.code_of(err) == err_uninitialized
		errors.destroy_error(err)
	}
	zp.destroy()
	zp.destroy()
}

struct ShortWriteBusState {
mut:
	calls        int
	received     [16]u8
	received_len int
}

fn short_write_bus_provider(user_data voidptr, ctx &bctx.Context, spec BusTransferSpec, tx []u8, mut rx []u8) !BusTransferResult {
	_ = ctx
	_ = spec
	_ = rx
	mut st := unsafe { &ShortWriteBusState(user_data) }
	st.calls++
	n := if tx.len > 2 { 2 } else { tx.len }
	for i in 0 .. n {
		if st.received_len < st.received.len {
			st.received[st.received_len] = tx[i]
			st.received_len++
		}
	}
	return BusTransferResult{
		tx_bytes: n
		rx_bytes: 0
	}
}

struct StallAfterPartialBusState {
mut:
	calls        int
	received     [8]u8
	received_len int
}

fn stall_after_partial_bus_provider(user_data voidptr, ctx &bctx.Context, spec BusTransferSpec, tx []u8, mut rx []u8) !BusTransferResult {
	_ = ctx
	_ = spec
	_ = rx
	mut st := unsafe { &StallAfterPartialBusState(user_data) }
	st.calls++
	if st.calls == 1 {
		n := if tx.len > 2 { 2 } else { tx.len }
		for i in 0 .. n {
			st.received[st.received_len] = tx[i]
			st.received_len++
		}
		return BusTransferResult{
			tx_bytes: n
			rx_bytes: 0
		}
	}
	return BusTransferResult{
		tx_bytes: 0
		rx_bytes: 0
	}
}

fn zero_progress_reader(user_data voidptr, mut buf []u8) !int {
	_ = user_data
	_ = buf
	return 0
}

fn test_hal_claim_liveness_foreign_released_and_double_bind() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, true)!
	defer {
		b.destroy()
	}
	mut h1 := new_hal(&b, HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  8
	})!
	defer {
		h1.destroy()
	}
	mut h2 := new_hal(&b, HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  8
	})!
	defer {
		h2.destroy()
	}

	assert !h1.is_claim_live(PeripheralClaim{})

	// Released claim rejected by both new_bus and new_peripheral with err_stale_handle and 0 provider calls.
	c_i2c_rel := h1.claim_peripheral(10, .i2c_bus)!
	assert h1.is_claim_live(c_i2c_rel)
	assert !h2.is_claim_live(c_i2c_rel)
	h1.release_peripheral(c_i2c_rel)!
	assert !h1.is_claim_live(c_i2c_rel)

	mut st_bus := MockBusState{}
	if mut bad_bus := new_bus(mut h1, c_i2c_rel, BusConfig{
		peripheral_id:      10
		kind:               .i2c
		clock_hz:           400_000
		max_transfer_bytes: 8
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st_bus)
	}) {
		bad_bus.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_stale_handle
		errors.destroy_error(err)
	}
	assert st_bus.calls == 0

	c_adc_rel := h1.claim_peripheral(40, .adc_unit)!
	assert h1.is_claim_live(c_adc_rel)
	h1.release_peripheral(c_adc_rel)!
	assert !h1.is_claim_live(c_adc_rel)

	mut st_periph := MockPeriphState{
		sample_val: 100
	}
	if mut bad_p := new_peripheral(mut h1, c_adc_rel, PeripheralConfig{
		peripheral_id: 40
		expected_kind: .adc_unit
		read_fn:       mock_periph_read
		close_fn:      mock_periph_close
		user_data:     voidptr(&st_periph)
	}) {
		bad_p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_stale_handle
		errors.destroy_error(err)
	}
	assert st_periph.read_calls == 0
	assert st_periph.close_calls == 0

	// Foreign-Hal claim rejected by new_bus and new_peripheral with err_stale_handle.
	c_i2c := h1.claim_peripheral(10, .i2c_bus)!
	if mut foreign_bus := new_bus(mut h2, c_i2c, BusConfig{
		peripheral_id:      10
		kind:               .i2c
		clock_hz:           400_000
		max_transfer_bytes: 8
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st_bus)
	}) {
		foreign_bus.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_stale_handle
		errors.destroy_error(err)
	}
	assert st_bus.calls == 0

	c_adc := h1.claim_peripheral(40, .adc_unit)!
	if mut foreign_p := new_peripheral(mut h2, c_adc, PeripheralConfig{
		peripheral_id: 40
		expected_kind: .adc_unit
		read_fn:       mock_periph_read
		close_fn:      mock_periph_close
		user_data:     voidptr(&st_periph)
	}) {
		foreign_p.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_stale_handle
		errors.destroy_error(err)
	}

	// Single-use binding: second new_bus / new_peripheral on live bound claim fails with err_peripheral_busy.
	mut bus1 := new_bus(mut h1, c_i2c, BusConfig{
		peripheral_id:      10
		kind:               .i2c
		clock_hz:           400_000
		max_transfer_bytes: 8
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st_bus)
	})!
	defer {
		bus1.destroy()
	}
	if mut bus2 := new_bus(mut h1, c_i2c, BusConfig{
		peripheral_id:      10
		kind:               .i2c
		clock_hz:           400_000
		max_transfer_bytes: 8
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st_bus)
	}) {
		bus2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_peripheral_busy
		errors.destroy_error(err)
	}

	mut p1 := new_peripheral(mut h1, c_adc, PeripheralConfig{
		peripheral_id: 40
		expected_kind: .adc_unit
		read_fn:       mock_periph_read
		close_fn:      mock_periph_close
		user_data:     voidptr(&st_periph)
	})!
	defer {
		p1.destroy()
	}
	if mut p2 := new_peripheral(mut h1, c_adc, PeripheralConfig{
		peripheral_id: 40
		expected_kind: .adc_unit
		read_fn:       mock_periph_read
		close_fn:      mock_periph_close
		user_data:     voidptr(&st_periph)
	}) {
		p2.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_peripheral_busy
		errors.destroy_error(err)
	}
}

fn test_hal_bus_short_write_copy_zero_progress_and_transfer_shape() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, true)!
	defer {
		b.destroy()
	}
	mut h := new_hal(&b, HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  8
	})!
	defer {
		h.destroy()
	}

	c_i2c := h.claim_peripheral(10, .i2c_bus)!
	mut sw_st := ShortWriteBusState{}
	mut bus := new_bus(mut h, c_i2c, BusConfig{
		peripheral_id:      10
		kind:               .i2c
		clock_hz:           400_000
		max_transfer_bytes: 8
		provider_fn:        short_write_bus_provider
		user_data:          voidptr(&sw_st)
	})!
	defer {
		bus.destroy()
	}

	mut bg := bctx.background()
	src := [u8(`A`), `B`, `C`, `D`, `E`, `F`]
	defer {
		unsafe { src.free() }
	}
	mut sr := SliceReader{
		data: src
	}
	mut rref := byteio.new_reader_ref(mock_reader_read, voidptr(&sr))!
	mut prog := byteio.TransferProgress{}
	written := bus.copy_to_bus(mut bg, mut rref, 0x48, 4, mut &prog)!
	assert written == 6
	assert prog.bytes_read == 6
	assert prog.bytes_written == 6
	assert sw_st.received_len == 6
	for i in 0 .. 6 {
		assert sw_st.received[i] == src[i]
	}

	// Zero-progress non-EOF reader rejected with err_provider_failed.
	mut zref := byteio.new_reader_ref(zero_progress_reader, unsafe { nil })!
	mut zprog := byteio.TransferProgress{}
	if _ := bus.copy_to_bus(mut bg, mut zref, 0x48, 4, mut &zprog) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert zprog.bytes_read == 0
	assert zprog.bytes_written == 0

	// Short write followed by zero-progress bus write (tx_bytes == 0) fails closed
	// with err_provider_failed and preserves exact partial progress.
	c_spi := h.claim_peripheral(20, .spi_bus)!
	mut stall_st := StallAfterPartialBusState{}
	mut sbus := new_bus(mut h, c_spi, BusConfig{
		peripheral_id:      20
		kind:               .spi
		clock_hz:           1_000_000
		max_transfer_bytes: 8
		provider_fn:        stall_after_partial_bus_provider
		user_data:          voidptr(&stall_st)
	})!
	defer {
		sbus.destroy()
	}
	src4 := [u8(`A`), `B`, `C`, `D`]
	defer {
		unsafe { src4.free() }
	}
	mut sr4 := SliceReader{
		data: src4
	}
	mut rref4 := byteio.new_reader_ref(mock_reader_read, voidptr(&sr4))!
	mut sprog := byteio.TransferProgress{}
	if _ := sbus.copy_to_bus(mut bg, mut rref4, 0, 4, mut &sprog) {
		assert false
	} else {
		assert errors.code_of(err) == err_provider_failed
		errors.destroy_error(err)
	}
	assert sprog.bytes_read == 4
	assert sprog.bytes_written == 2
	assert stall_st.received_len == 2
	assert stall_st.received[0] == `A`
	assert stall_st.received[1] == `B`
	assert stall_st.calls == 2

	// Bus.transfer buffer-shape checks.
	tx := [u8(1), 2]
	defer {
		unsafe { tx.free() }
	}
	mut rx := []u8{len: 2, cap: 2}
	defer {
		unsafe { rx.free() }
	}
	mut empty := []u8{}
	if _ := bus.transfer(&bg, 0x48, .read_only, tx, mut rx) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := bus.transfer(&bg, 0x48, .write_only, tx, mut rx) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := bus.transfer(&bg, 0x48, .write_then_read, empty, mut rx) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	if _ := bus.transfer(&bg, 0x48, .write_then_read, tx, mut empty) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
}

struct PostLockCancelState {
mut:
	in_provider    u64
	waiter_started u64
	release        u64
	timed_out      u64
	calls          u64
	waiter_err     u64
}

fn blocking_bus_provider(user_data voidptr, ctx &bctx.Context, spec BusTransferSpec, tx []u8, mut rx []u8) !BusTransferResult {
	_ = ctx
	_ = spec
	_ = rx
	mut st := unsafe { &PostLockCancelState(user_data) }
	stdatomic.add_u64(&st.calls, 1)
	stdatomic.store_u64(&st.in_provider, 1)
	deadline := time.sys_mono_now() + u64(5_000_000_000)
	for stdatomic.load_u64(&st.release) == 0 {
		if time.sys_mono_now() >= deadline {
			stdatomic.store_u64(&st.timed_out, 1)
			break
		}
		time.sleep(1 * time.millisecond)
	}
	return BusTransferResult{
		tx_bytes: tx.len
		rx_bytes: 0
	}
}

fn post_lock_holder_worker(bus_ptr &Bus, ctx_ptr &bctx.Context) {
	mut b := unsafe { bus_ptr }
	tx := [u8(0xaa)]
	defer {
		unsafe { tx.free() }
	}
	mut empty := []u8{}
	if _ := b.transfer(ctx_ptr, 0x48, .write_only, tx, mut empty) {
	} else {
		errors.destroy_error(err)
	}
}

fn post_lock_waiter_worker(bus_ptr &Bus, ctx_ptr &bctx.Context, st_ptr &PostLockCancelState) {
	mut b := unsafe { bus_ptr }
	mut st := unsafe { st_ptr }
	tx := [u8(0xbb)]
	defer {
		unsafe { tx.free() }
	}
	mut empty := []u8{}
	stdatomic.store_u64(&st.waiter_started, 1)
	if _ := b.transfer(ctx_ptr, 0x48, .write_only, tx, mut empty) {
		stdatomic.store_u64(&st.waiter_err, 0)
	} else {
		stdatomic.store_u64(&st.waiter_err, u64(errors.code_of(err)))
		errors.destroy_error(err)
	}
}

fn run_post_lock_cancel_workers(bus_ptr &Bus, bg_ptr &bctx.Context, wctx_ptr &bctx.Context, mut wcancel bctx.Cancel, st_ptr &PostLockCancelState) {
	mut st := unsafe { st_ptr }
	th_hold := spawn post_lock_holder_worker(bus_ptr, bg_ptr)
	wait_dl := time.sys_mono_now() + u64(5_000_000_000)
	for stdatomic.load_u64(&st.in_provider) == 0 && time.sys_mono_now() < wait_dl {
		time.sleep(1 * time.millisecond)
	}
	holder_ready := stdatomic.load_u64(&st.in_provider) == 1

	th_wait := spawn post_lock_waiter_worker(bus_ptr, wctx_ptr, st_ptr)
	for stdatomic.load_u64(&st.waiter_started) == 0 && time.sys_mono_now() < wait_dl {
		time.sleep(1 * time.millisecond)
	}
	waiter_ready := stdatomic.load_u64(&st.waiter_started) == 1
	time.sleep(15 * time.millisecond)
	wcancel.cancel()
	stdatomic.store_u64(&st.release, 1)

	th_hold.wait()
	th_wait.wait()
	assert holder_ready
	assert waiter_ready
	assert stdatomic.load_u64(&st.timed_out) == 0
}

fn test_hal_bus_post_lock_context_cancel_skips_provider() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, true)!
	defer {
		b.destroy()
	}
	mut h := new_hal(&b, HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  8
	})!
	defer {
		h.destroy()
	}
	c_i2c := h.claim_peripheral(10, .i2c_bus)!
	mut st := &PostLockCancelState{
		waiter_err: 99999
	}
	defer {
		unsafe { free(st) }
	}
	mut bus := new_bus(mut h, c_i2c, BusConfig{
		peripheral_id:      10
		kind:               .i2c
		clock_hz:           400_000
		max_transfer_bytes: 8
		provider_fn:        blocking_bus_provider
		user_data:          voidptr(st)
	})!
	defer {
		bus.destroy()
	}

	mut bg := bctx.background()
	mut wctx, mut wcancel := bctx.with_cancel_bounded(mut bg, 4, 4)!
	defer {
		wcancel.close()
		wctx.destroy()
	}

	run_post_lock_cancel_workers(&bus, &bg, &wctx, mut wcancel, st)
	assert stdatomic.load_u64(&st.waiter_err) == u64(err_canceled)
	assert stdatomic.load_u64(&st.calls) == 1
}

fn test_hal_claim_pin_requires_supported_board_capability() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}

	// 1. Unknown board capability (.spi == .unknown) rejects spi pin claim atomically.
	mut b_no_spi := make_test_board(&prof, false)!
	defer {
		b_no_spi.destroy()
	}
	mut h_no_spi := new_hal(&b_no_spi, HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  4
	})!
	defer {
		h_no_spi.destroy()
	}
	if _ := h_no_spi.claim_pin(5, .spi_mosi, .alternate) {
		assert false
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		assert errors.category_of(err) == .unsupported
		errors.destroy_error(err)
	}
	assert !h_no_spi.is_pin_claimed(5)
	assert h_no_spi.claimed_count() == 0

	// 2. Explicitly unsupported (.pwm == .unsupported) and undeclared (.gpio == .unknown)
	//    board capabilities reject pin claims atomically.
	f_pwm_gpio := [board.PinFunction.pwm_out, board.PinFunction.gpio_out]
	defer {
		unsafe { f_pwm_gpio.free() }
	}
	pins := [
		board.PinSpec{
			id:        1
			label:     'PA0'
			functions: f_pwm_gpio
		},
	]
	defer {
		unsafe { pins.free() }
	}
	caps := [
		board.Capability{
			kind:  .pwm
			state: .unsupported
		},
	]
	defer {
		unsafe { caps.free() }
	}
	mut b_caps := board.new_board(board.BoardConfig{
		id:           'cap-gate'
		revision:     'r1'
		arch:         'armv7e-m'
		profile:      &prof
		pins:         pins
		peripherals:  []board.PeripheralSpec{}
		capabilities: caps
	})!
	defer {
		b_caps.destroy()
	}
	mut h_caps := new_hal(&b_caps, HalConfig{
		max_pins:        4
		max_peripherals: 2
		max_generation:  4
	})!
	defer {
		h_caps.destroy()
	}
	if _ := h_caps.claim_pin(1, .pwm_out, .alternate) {
		assert false
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		errors.destroy_error(err)
	}
	if _ := h_caps.claim_pin(1, .gpio_out, .output_push_pull) {
		assert false
	} else {
		assert errors.code_of(err) == err_unsupported_capability
		errors.destroy_error(err)
	}
	assert !h_caps.is_pin_claimed(1)
	assert h_caps.claimed_count() == 0
}

fn test_hal_copy_to_bus_fail_closed_preserves_reader_and_max_transfer_bounds() ! {
	mut prof := realtime.new_profile('cortex-m4', 'freertos', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := make_test_board(&prof, true)!
	defer {
		b.destroy()
	}
	mut h := new_hal(&b, HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  8
	})!
	defer {
		h.destroy()
	}

	// 1. max_transfer_bytes > max_int - 64 rejected without binding claim.
	c_i2c := h.claim_peripheral(10, .i2c_bus)!
	mut st_i2c := MockBusState{
		last_tx: []u8{len: 8, cap: 8}
	}
	defer {
		unsafe { st_i2c.last_tx.free() }
	}
	if mut bad_bus := new_bus(mut h, c_i2c, BusConfig{
		peripheral_id:      10
		kind:               .i2c
		clock_hz:           400_000
		max_transfer_bytes: max_int
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st_i2c)
	}) {
		bad_bus.destroy()
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}

	// Claim stayed unbound and works for a valid bus.
	mut i2c := new_bus(mut h, c_i2c, BusConfig{
		peripheral_id:      10
		kind:               .i2c
		clock_hz:           400_000
		max_transfer_bytes: 8
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st_i2c)
	})!
	defer {
		i2c.destroy()
	}

	// 2. Closed bus rejects copy_to_bus before reading from reader or mutating progress.
	i2c.close()!
	mut bg := bctx.background()
	src := [u8(1), 2, 3, 4]
	defer {
		unsafe { src.free() }
	}
	mut sr_closed := SliceReader{
		data: src
	}
	mut rref_closed := byteio.new_reader_ref(mock_reader_read, voidptr(&sr_closed))!
	mut prog_closed := byteio.TransferProgress{}
	if _ := i2c.copy_to_bus(mut bg, mut rref_closed, 0x48, 4, mut &prog_closed) {
		assert false
	} else {
		assert errors.code_of(err) == err_closed
		errors.destroy_error(err)
	}
	assert sr_closed.pos == 0
	assert prog_closed.bytes_read == 0
	assert prog_closed.bytes_written == 0

	// 3. UART copy_to_bus with nonzero address rejects before reading from reader or mutating progress.
	c_uart := h.claim_peripheral(30, .uart_port)!
	mut st_uart := MockBusState{
		last_tx: []u8{len: 8, cap: 8}
	}
	defer {
		unsafe { st_uart.last_tx.free() }
	}
	mut uart := new_bus(mut h, c_uart, BusConfig{
		peripheral_id:      30
		kind:               .uart
		clock_hz:           115_200
		max_transfer_bytes: 8
		provider_fn:        mock_bus_provider
		user_data:          voidptr(&st_uart)
	})!
	defer {
		uart.destroy()
	}
	mut sr_uart := SliceReader{
		data: src
	}
	mut rref_uart := byteio.new_reader_ref(mock_reader_read, voidptr(&sr_uart))!
	mut prog_uart := byteio.TransferProgress{}
	if _ := uart.copy_to_bus(mut bg, mut rref_uart, 1, 4, mut &prog_uart) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	assert sr_uart.pos == 0
	assert prog_uart.bytes_read == 0
	assert prog_uart.bytes_written == 0
	assert st_uart.calls == 0

	// 4. Canceled context rejects copy_to_bus before reading from reader.
	mut cctx, mut ccancel := bctx.with_cancel_bounded(mut bg, 4, 4)!
	defer {
		ccancel.close()
		cctx.destroy()
	}
	ccancel.cancel()
	mut sr_can := SliceReader{
		data: src
	}
	mut rref_can := byteio.new_reader_ref(mock_reader_read, voidptr(&sr_can))!
	mut prog_can := byteio.TransferProgress{}
	if _ := uart.copy_to_bus(mut cctx, mut rref_can, 0, 4, mut &prog_can) {
		assert false
	} else {
		assert errors.code_of(err) == err_canceled
		errors.destroy_error(err)
	}
	assert sr_can.pos == 0
	assert prog_can.bytes_read == 0
	assert prog_can.bytes_written == 0

	// 5. Cumulative transfer counters saturate at max_u64 instead of wrapping,
	//    and copy_to_bus rejects near-max TransferProgress headroom before reading.
	uart.tx_count = max_u64
	uart.bytes_moved = max_u64 - 1
	assert uart.write_bytes(&bg, 0, src)! == 4
	assert uart.transfer_count() == max_u64
	assert uart.bytes_transferred() == max_u64

	mut sr_ovf_r := SliceReader{
		data: src
	}
	mut rref_ovf_r := byteio.new_reader_ref(mock_reader_read, voidptr(&sr_ovf_r))!
	mut prog_ovf_r := byteio.TransferProgress{
		bytes_read:    max_u64 - 1
		bytes_written: 0
	}
	if _ := uart.copy_to_bus(mut bg, mut rref_ovf_r, 0, 4, mut &prog_ovf_r) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	assert sr_ovf_r.pos == 0
	assert prog_ovf_r.bytes_read == max_u64 - 1
	assert prog_ovf_r.bytes_written == 0

	mut sr_ovf_w := SliceReader{
		data: src
	}
	mut rref_ovf_w := byteio.new_reader_ref(mock_reader_read, voidptr(&sr_ovf_w))!
	mut prog_ovf_w := byteio.TransferProgress{
		bytes_read:    0
		bytes_written: max_u64 - 1
	}
	if _ := uart.copy_to_bus(mut bg, mut rref_ovf_w, 0, 4, mut &prog_ovf_w) {
		assert false
	} else {
		assert errors.code_of(err) == err_invalid_config
		errors.destroy_error(err)
	}
	assert sr_ovf_w.pos == 0
	assert prog_ovf_w.bytes_read == 0
	assert prog_ovf_w.bytes_written == max_u64 - 1
}
