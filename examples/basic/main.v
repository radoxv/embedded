module main

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import base.resources
import codec
import embedded
import embedded.board
import embedded.drivers
import embedded.flash
import embedded.hal
import embedded.rtos
import embedded.staticmem
import embedded.watchdog
import kernels.units
import storage.pages
import time

fn example_read_sample(user_data voidptr, ctx &bctx.Context) !hal.Sample {
	ctx.check()!
	clk := unsafe { &clock.ManualClock(user_data) }
	now := clk.monotonic_now()!
	return hal.Sample{
		channel:   0
		raw_value: 2500
		timestamp: now
		quality:   .valid
		valid:     true
	}
}

fn example_bus_transfer(_ voidptr, ctx &bctx.Context, spec hal.BusTransferSpec, tx []u8, mut rx []u8) !hal.BusTransferResult {
	ctx.check()!
	mut n := tx.len
	if rx.len < n {
		n = rx.len
	}
	for i in 0 .. n {
		rx[i] = tx[i]
	}
	return hal.BusTransferResult{
		tx_bytes: tx.len
		rx_bytes: if spec.mode == .write_only { 0 } else { n }
	}
}

fn check_pin_level(mut h hal.Hal, pin hal.Pin, expected hal.PinLevel) ! {
	lvl := h.read_pin(pin)!
	assert lvl == expected
}

fn tour_static_buffer() ! {
	mut sbuf := staticmem.new_static_buffer(staticmem.StaticBufferConfig{
		capacity:      64
		align:         8
		zero_on_clear: true
	})!
	payload := [u8(`o`), `k`]
	n := sbuf.append(payload) or {
		unsafe { payload.free() }
		sbuf.destroy()
		return err
	}
	unsafe { payload.free() }
	sbuf.destroy()
	assert n == 2
}

fn tour_fixed_pool() bool {
	mut pool := staticmem.new_fixed_pool[u64](staticmem.FixedPoolConfig{
		capacity:        4
		max_generation:  16
		wrap_policy:     .retire_slot
		zero_on_release: true
	}) or {
		errors.destroy_error(err)
		return false
	}
	slot_h := pool.acquire(u64(99)) or {
		errors.destroy_error(err)
		pool.destroy()
		return false
	}
	val := pool.get(slot_h) or {
		errors.destroy_error(err)
		pool.destroy()
		return false
	}
	if val != u64(99) {
		pool.destroy()
		return false
	}
	rel := pool.release(slot_h) or {
		errors.destroy_error(err)
		pool.destroy()
		return false
	}
	pool.destroy()
	return rel == u64(99)
}

fn tour_staticmem() ! {
	tour_static_buffer()!
	if !tour_fixed_pool() {
		return errors.new_literal(embedded.err_invalid_config, .internal, 'fixed pool tour failed')
	}
}

fn tour_rtos_watchdog_flash() ! {
	wall_start := clock.parse('2026-01-01T00:00:00Z')!
	mut clk := clock.new_manual_clock(wall_start, 1_000_000)!
	defer {
		clk.destroy()
	}
	t0 := clk.monotonic_now()!

	mut irq_ring := rtos.new_spsc_irq_ring[rtos.InterruptEvent](rtos.SpscIrqRingConfig{
		capacity: 4
	})!
	defer {
		irq_ring.destroy()
	}
	assert irq_ring.try_push_irq(rtos.InterruptEvent{
		irq_id:    7
		code:      1
		payload:   0x55
		timestamp: t0
	}) == .ok

	mut sched := rtos.new_scheduler(rtos.SchedulerConfig{
		max_tasks:       8
		min_priority:    0
		max_priority:    63
		min_stack_bytes: 256
		max_generation:  4
		priority_order:  .lowest_value_first
		preemption:      .preemptive
	})!
	defer {
		sched.destroy()
	}
	t_bg := sched.register(rtos.TaskSpec{
		name:        'telemetry'
		priority:    10
		stack_bytes: 512
	})!
	t_ctrl := sched.register(rtos.TaskSpec{
		name:        'control'
		priority:    1
		stack_bytes: 512
	})!
	first_run, has_first := sched.dispatch_next()!
	assert has_first && first_run.task_id() == t_ctrl.task_id()
	sched.transition(t_ctrl, .blocked)!
	next_run, has_next := sched.dispatch_next()!
	assert has_next && next_run.task_id() == t_bg.task_id()

	mut wdg := watchdog.new_watchdog(watchdog.WatchdogConfig{
		clock_domain:          .monotonic_manual
		timeout_ns:            5_000_000
		degraded_threshold_ns: 4_000_000
		min_interval_ns:       500_000
		window_policy:         .windowed
		expiry_action:         .mark_expired
		history_overflow:      .drop_oldest
		max_history:           8
	})!
	defer {
		wdg.destroy()
	}
	wdg.start(t0, .power_on)!
	_ = wdg.kick(t0, 1)!

	parts := [
		flash.PartitionSpec{
			id:           1
			name:         'cfg'
			start_sector: 0
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
		flash.PartitionSpec{
			id:           2
			name:         'log'
			start_sector: 2
			sector_count: 2
			access:       .read_write
			checksum:     codec.ChecksumPolicy.crc32c
		},
	]
	defer {
		unsafe { parts.free() }
	}
	mut fl := flash.new_flash_memory(flash.FlashConfig{
		geometry:          flash.FlashGeometry{
			page_size:        64
			sector_size:      256
			sector_count:     4
			write_align:      4
			erased_byte:      0xff
			max_erase_cycles: 100
		}
		program_policy:    .strict_erased_only
		durability:        pages.DurabilityMode.memory_only
		wear_source:       .measured_exact
		wear_limit_policy: .fail_on_worn_out
	}, parts)!
	defer {
		fl.destroy()
	}
	mut page_buf := []u8{len: 64, cap: 64, init: u8(0x5a)}
	defer {
		unsafe { page_buf.free() }
	}
	fl.program_page(1, 0, page_buf)!

	mut flog := flash.open_flash_log(&fl, flash.FlashLogConfig{
		partition_id: 2
		sync_policy:  .no_sync
	})!
	defer {
		flog.destroy()
	}
	rec_payload := [u8(0x10), 0x20, 0x30, 0x40]
	mut rec_dst := []u8{len: 36, cap: 36}
	defer {
		unsafe {
			rec_payload.free()
			rec_dst.free()
		}
	}
	seq := flog.append(mut fl, rec_payload)!
	rec_info := flog.read_latest_into(&fl, mut rec_dst)!
	assert rec_info.seq == seq && rec_info.payload_len == 4 && rec_dst[0] == 0x10
}

fn build_demo_board(prof &realtime.ExecutionProfile) !board.Board {
	pin1_fns := [board.PinFunction.gpio_out, board.PinFunction.adc_in]
	defer {
		unsafe { pin1_fns.free() }
	}
	pin2_fns := [board.PinFunction.i2c_scl]
	defer {
		unsafe { pin2_fns.free() }
	}
	pin3_fns := [board.PinFunction.i2c_sda]
	defer {
		unsafe { pin3_fns.free() }
	}
	pins := [
		board.PinSpec{
			id:        1
			label:     'PA0'
			functions: pin1_fns
		},
		board.PinSpec{
			id:        2
			label:     'PB6'
			functions: pin2_fns
		},
		board.PinSpec{
			id:        3
			label:     'PB7'
			functions: pin3_fns
		},
	]
	defer {
		unsafe { pins.free() }
	}
	p1_pins := [u32(1)]
	defer {
		unsafe { p1_pins.free() }
	}
	p2_pins := [u32(2), u32(3)]
	defer {
		unsafe { p2_pins.free() }
	}
	periphs := [
		board.PeripheralSpec{
			id:           1
			name:         'adc0'
			kind:         .adc_unit
			base_addr:    0x40012000
			pin_ids:      p1_pins
			max_clock_hz: 16_000_000
			dma_capable:  false
		},
		board.PeripheralSpec{
			id:           2
			name:         'i2c0'
			kind:         .i2c_bus
			base_addr:    0x40005400
			pin_ids:      p2_pins
			max_clock_hz: 400_000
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
		board.Capability{
			kind:  .i2c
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

	brd := board.new_board(board.BoardConfig{
		id:           'eval-m4'
		revision:     'rev-a'
		arch:         'armv7e-m'
		profile:      unsafe { prof }
		pins:         pins
		peripherals:  periphs
		capabilities: caps
	})!
	return brd
}

fn run_hal_driver_device(b &board.Board, clk &clock.ManualClock, wall_start clock.Timestamp, wall_valid_until clock.Timestamp) ! {
	mut h := hal.new_hal(b, hal.HalConfig{
		max_pins:        8
		max_peripherals: 4
		max_generation:  16
	})!
	defer {
		h.destroy()
	}
	pin := h.claim_pin(1, .gpio_out, .output_push_pull)!
	h.write_pin(pin, .high)!
	check_pin_level(mut h, pin, .high)!
	h.release_pin(pin)!

	i2c_claim := h.claim_peripheral(2, .i2c_bus)!
	mut bus := hal.new_bus(mut h, i2c_claim, hal.BusConfig{
		peripheral_id:      2
		kind:               .i2c
		clock_hz:           100_000
		max_transfer_bytes: 16
		provider_fn:        example_bus_transfer
	})!
	defer {
		bus.destroy()
	}

	ctx_src := clk.monotonic_source()!
	ctx := bctx.background_with_clock(ctx_src)!

	payload := [u8(`o`), `k`]
	defer {
		unsafe { payload.free() }
	}
	mut rx := []u8{len: 2, cap: 2}
	defer {
		unsafe { rx.free() }
	}
	res := bus.transfer(&ctx, u16(0x48), .write_then_read, payload, mut rx)!
	assert res.rx_bytes == 2

	adc_claim := h.claim_peripheral(1, .adc_unit)!
	drv_caps := [board.CapabilityKind.adc]
	defer {
		unsafe { drv_caps.free() }
	}
	mut info := drivers.new_device_info(drivers.DeviceInfoConfig{
		vendor_id:     0x1234
		product_id:    0x0001
		revision:      1
		serial:        'SN-TOUR'
		peripheral_id: 1
		unit:          units.unit_celsius()
		capabilities:  drv_caps
	})!
	defer {
		info.destroy()
	}
	mut drv := drivers.new_driver(mut h, adc_claim, drivers.DriverConfig{
		info:                &info
		expected_kind:       .adc_unit
		required_capability: .adc
		policy:              .require_valid_calibration
		read_fn:             example_read_sample
		user_data:           voidptr(clk)
	})!
	defer {
		drv.destroy()
	}
	cal := drivers.new_calibration(drivers.CalibrationConfig{
		version:     1
		unit:        units.unit_celsius()
		scale:       0.01
		offset:      0.0
		min_valid:   -40.0
		max_valid:   125.0
		issued_at:   wall_start
		valid_until: wall_valid_until
	})!
	drv.set_calibration(cal)!
	drv.open()!

	mut dev := embedded.new_device(embedded.DeviceConfig{
		board_ref:     unsafe { b }
		initial_power: .active
		max_io_bytes:  resources.finite_limit(64)
	})!
	defer {
		dev.destroy()
	}
	now_wall := clk.now()!
	report := dev.read_sensor_bounded(&ctx, mut drv, now_wall, 5 * time.millisecond, .monotonic_manual,
		.fail_on_miss)!
	assert report.deadline_met

	mut mf := drivers.new_median_filter3(drivers.MedianFilterConfig{
		unit:                 units.unit_celsius()
		source_peripheral_id: 1
		calibration_version:  1
		quality_policy:       .require_all_good
	})!
	mf.push(report.reading)!
	mf.push(drv.read(&ctx, now_wall)!)!
	mf.push(drv.read(&ctx, now_wall)!)!
	filtered := mf.median()!
	assert filtered.quality == .good && filtered.value.value() == 25.0
}

fn run_tour() ! {
	mut prof := realtime.new_profile('cortex-m4-sim', 'freertos-sim', .gc_none, .soft_deadline)!
	defer {
		prof.destroy()
	}
	mut b := build_demo_board(&prof)!
	defer {
		b.destroy()
	}
	wall_start := clock.parse('2026-01-01T00:00:00Z')!
	wall_valid_until := clock.parse('2027-01-01T00:00:00Z')!
	mut clk := clock.new_manual_clock(wall_start, 1_000_000)!
	defer {
		clk.destroy()
	}
	tour_staticmem()!
	run_hal_driver_device(&b, &clk, wall_start, wall_valid_until)!
	tour_rtos_watchdog_flash()!
	println(embedded.version)
}

fn main() {
	run_tour() or {
		errors.destroy_error(err)
		eprintln('embedded example failed')
		exit(1)
	}
}
