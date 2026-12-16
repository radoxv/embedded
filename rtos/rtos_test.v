module rtos

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import sync.stdatomic
import time

@[heap]
struct AtomicU64 {
mut:
	val u64
}

@[heap]
struct SpscRingBox {
mut:
	r SpscIrqRing[u64]
}

@[heap]
struct StaticQueueBox {
mut:
	q StaticQueue[u64]
}

@[heap]
struct EventFlagBox {
mut:
	f EventFlag
}

const rt_test_timeout_ns = i64(5_000_000_000)

fn expect_err_code(err IError, expected int) {
	code := errors.code_of(err)
	errors.destroy_error(err)
	assert code == expected
}

fn spsc_producer(r_ptr &SpscIrqRing[u64], count u64, stop_ptr &AtomicU64, fail_ptr &AtomicU64) {
	mut r := unsafe { r_ptr }
	mut stop_flag := unsafe { stop_ptr }
	mut fail_flag := unsafe { fail_ptr }
	start_ns := time.sys_mono_now()
	for i := u64(0); i < count; i++ {
		for {
			if stdatomic.load_u64(&stop_flag.val) != 0 {
				return
			}
			st := r.try_push_irq(i + 1)
			if st == .ok {
				break
			}
			if st != .full || time.sys_mono_now() - start_ns > rt_test_timeout_ns {
				stdatomic.store_u64(&fail_flag.val, 1)
				stdatomic.store_u64(&stop_flag.val, 1)
				return
			}
			time.sleep(10 * time.microsecond)
		}
	}
}

fn spsc_consumer(r_ptr &SpscIrqRing[u64], count u64, ok_ptr &AtomicU64, stop_ptr &AtomicU64, fail_ptr &AtomicU64) {
	mut r := unsafe { r_ptr }
	mut ok_flag := unsafe { ok_ptr }
	mut stop_flag := unsafe { stop_ptr }
	mut fail_flag := unsafe { fail_ptr }
	start_ns := time.sys_mono_now()
	for i := u64(0); i < count; i++ {
		for {
			if stdatomic.load_u64(&stop_flag.val) != 0 {
				return
			}
			val, st := r.try_pop_irq()
			if st == .ok {
				if val != i + 1 {
					stdatomic.store_u64(&fail_flag.val, 1)
					stdatomic.store_u64(&stop_flag.val, 1)
					return
				}
				break
			}
			if st != .empty || time.sys_mono_now() - start_ns > rt_test_timeout_ns {
				stdatomic.store_u64(&fail_flag.val, 1)
				stdatomic.store_u64(&stop_flag.val, 1)
				return
			}
			time.sleep(10 * time.microsecond)
		}
	}
	stdatomic.store_u64(&ok_flag.val, 1)
}

fn spsc_close_race_producer(r_ptr &SpscIrqRing[u64], count u64, stop_ptr &AtomicU64, fail_ptr &AtomicU64) {
	mut r := unsafe { r_ptr }
	mut stop_flag := unsafe { stop_ptr }
	mut fail_flag := unsafe { fail_ptr }
	start_ns := time.sys_mono_now()
	for i := u64(0); i < count; i++ {
		for {
			if stdatomic.load_u64(&stop_flag.val) != 0 {
				return
			}
			st := r.try_push_irq(i + 1)
			if st == .ok {
				break
			}
			if st != .full || time.sys_mono_now() - start_ns > rt_test_timeout_ns {
				stdatomic.store_u64(&fail_flag.val, 1)
				stdatomic.store_u64(&stop_flag.val, 1)
				return
			}
		}
	}
	r.close()
}

fn spsc_close_race_consumer(r_ptr &SpscIrqRing[u64], count u64, stop_ptr &AtomicU64, fail_ptr &AtomicU64, last_seen_ptr &AtomicU64) {
	mut r := unsafe { r_ptr }
	mut stop_flag := unsafe { stop_ptr }
	mut fail_flag := unsafe { fail_ptr }
	mut last_seen := unsafe { last_seen_ptr }
	start_ns := time.sys_mono_now()
	mut expected := u64(1)
	for {
		if stdatomic.load_u64(&stop_flag.val) != 0 {
			return
		}
		val, st := r.try_pop_irq()
		if st == .ok {
			if val != expected {
				stdatomic.store_u64(&fail_flag.val, 1)
				stdatomic.store_u64(&stop_flag.val, 1)
				return
			}
			stdatomic.store_u64(&last_seen.val, val)
			expected++
			continue
		}
		if st == .closed {
			if expected != count + 1 {
				stdatomic.store_u64(&fail_flag.val, 1)
				stdatomic.store_u64(&stop_flag.val, 1)
			}
			return
		}
		if st != .empty || time.sys_mono_now() - start_ns > rt_test_timeout_ns {
			stdatomic.store_u64(&fail_flag.val, 1)
			stdatomic.store_u64(&stop_flag.val, 1)
			return
		}
	}
}

fn queue_producer_worker(q_ptr &StaticQueue[u64], start u64, count u64, stop_ptr &AtomicU64, fail_ptr &AtomicU64) {
	mut q := unsafe { q_ptr }
	mut stop_flag := unsafe { stop_ptr }
	mut fail_flag := unsafe { fail_ptr }
	mut bg := bctx.background()
	defer {
		bg.destroy()
	}
	mut to_ctx, mut to_cancel := bctx.with_timeout_bounded(mut bg, 5 * time.second, 4,
		4) or {
		errors.destroy_error(err)
		stdatomic.store_u64(&fail_flag.val, 1)
		stdatomic.store_u64(&stop_flag.val, 1)
		return
	}
	defer {
		to_cancel.close()
		to_ctx.destroy()
	}
	for i := u64(0); i < count; i++ {
		if stdatomic.load_u64(&stop_flag.val) != 0 {
			return
		}
		q.push(&to_ctx, .task, start + i) or {
			errors.destroy_error(err)
			stdatomic.store_u64(&fail_flag.val, 1)
			stdatomic.store_u64(&stop_flag.val, 1)
			return
		}
	}
}

fn queue_consumer_worker(q_ptr &StaticQueue[u64], consumed_ptr &AtomicU64, closed_ptr &AtomicU64, stop_ptr &AtomicU64, fail_ptr &AtomicU64) {
	mut q := unsafe { q_ptr }
	mut consumed := unsafe { consumed_ptr }
	mut closed_count := unsafe { closed_ptr }
	mut stop_flag := unsafe { stop_ptr }
	mut fail_flag := unsafe { fail_ptr }
	mut bg := bctx.background()
	defer {
		bg.destroy()
	}
	mut to_ctx, mut to_cancel := bctx.with_timeout_bounded(mut bg, 5 * time.second, 4,
		4) or {
		errors.destroy_error(err)
		stdatomic.store_u64(&fail_flag.val, 1)
		stdatomic.store_u64(&stop_flag.val, 1)
		return
	}
	defer {
		to_cancel.close()
		to_ctx.destroy()
	}
	for {
		if stdatomic.load_u64(&stop_flag.val) != 0 {
			return
		}
		val := q.pop(&to_ctx, .task) or {
			if errors.code_of(err) == err_closed {
				stdatomic.add_u64(&closed_count.val, 1)
			} else {
				stdatomic.store_u64(&fail_flag.val, 1)
				stdatomic.store_u64(&stop_flag.val, 1)
			}
			errors.destroy_error(err)
			return
		}
		_ = val
		stdatomic.add_u64(&consumed.val, 1)
	}
}

fn event_flag_waiter_worker(f_ptr &EventFlag, wins_ptr &AtomicU64, closed_ptr &AtomicU64, stop_ptr &AtomicU64, fail_ptr &AtomicU64) {
	mut f := unsafe { f_ptr }
	mut wins := unsafe { wins_ptr }
	mut closed_hits := unsafe { closed_ptr }
	mut stop_flag := unsafe { stop_ptr }
	mut fail_flag := unsafe { fail_ptr }
	mut bg := bctx.background()
	defer {
		bg.destroy()
	}
	mut to_ctx, mut to_cancel := bctx.with_timeout_bounded(mut bg, 5 * time.second, 4,
		4) or {
		errors.destroy_error(err)
		stdatomic.store_u64(&fail_flag.val, 1)
		stdatomic.store_u64(&stop_flag.val, 1)
		return
	}
	defer {
		to_cancel.close()
		to_ctx.destroy()
	}
	for {
		if stdatomic.load_u64(&stop_flag.val) != 0 {
			return
		}
		bits := f.wait(&to_ctx, .task, 1, .any_bits, true) or {
			if errors.code_of(err) == err_closed {
				stdatomic.add_u64(&closed_hits.val, 1)
			} else {
				stdatomic.store_u64(&fail_flag.val, 1)
				stdatomic.store_u64(&stop_flag.val, 1)
			}
			errors.destroy_error(err)
			return
		}
		if (bits & 1) != 0 {
			stdatomic.add_u64(&wins.val, 1)
		}
	}
}

fn test_check_deadline() ! {
	wall := clock.new_timestamp(1_700_000_000, 0, 0, .utc_z, 0, .manual)!
	mut mc := clock.new_manual_clock(wall, 1000)!
	defer {
		mc.destroy()
	}
	t0 := mc.monotonic_now()!
	dl := realtime.new_deadline(.monotonic_manual, t0, time.Duration(500))!
	check_deadline(dl, t0)!

	mc.advance(time.Duration(500))!
	t1 := mc.monotonic_now()!
	check_deadline(dl, t1)!

	mc.advance(time.Duration(1))!
	t2 := mc.monotonic_now()!
	if _ := check_deadline(dl, t2) {
		assert false
	} else {
		expect_err_code(err, err_deadline_exceeded)
	}

	sys_now := clock.monotonic_now()
	if _ := check_deadline(dl, sys_now) {
		assert false
	} else {
		expect_err_code(err, err_clock_domain_mismatch)
	}

	if _ := check_deadline(realtime.Deadline{}, t0) {
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
}

fn test_spsc_irq_ring_unit_and_lifecycle() ! {
	bad_caps := [0, 1, 3, -4]
	defer {
		unsafe { bad_caps.free() }
	}
	for bad_cap in bad_caps {
		if mut r_bad := new_spsc_irq_ring[u64](SpscIrqRingConfig{ capacity: bad_cap }) {
			r_bad.destroy()
			assert false
		} else {
			expect_err_code(err, err_invalid_config)
		}
	}

	mut zero_r := SpscIrqRing[u64]{}
	assert !zero_r.is_valid()
	assert !zero_r.is_closed()
	assert zero_r.len() == 0
	assert zero_r.cap() == 0
	assert zero_r.try_push_irq(1) == .uninitialized
	_, zst := zero_r.try_pop_irq()
	assert zst == .uninitialized
	zero_r.destroy()
	zero_r.destroy()

	mut r := new_spsc_irq_ring[u64](SpscIrqRingConfig{ capacity: 4 })!
	defer {
		r.destroy()
	}
	assert r.is_valid()
	assert r.cap() == 4
	assert r.len() == 0
	_, est := r.try_pop_irq()
	assert est == .empty

	assert r.try_push_irq(10) == .ok
	assert r.try_push_irq(20) == .ok
	assert r.try_push_irq(30) == .ok
	assert r.try_push_irq(40) == .ok
	assert r.len() == 4
	assert r.try_push_irq(50) == .full

	v1, s1 := r.try_pop_irq()
	assert s1 == .ok && v1 == 10
	assert r.try_push_irq(50) == .ok

	r.close()
	assert r.is_closed()
	assert r.try_push_irq(60) == .closed

	expected_items := [u64(20), 30, 40, 50]
	defer {
		unsafe { expected_items.free() }
	}
	for expected in expected_items {
		v, st := r.try_pop_irq()
		assert st == .ok && v == expected
	}
	_, cst := r.try_pop_irq()
	assert cst == .closed

	r.destroy()
	r.destroy()
	assert !r.is_valid()
	assert r.try_push_irq(1) == .uninitialized
}

fn test_spsc_irq_ring_concurrent_mt() ! {
	mut box := &SpscRingBox{
		r: new_spsc_irq_ring[u64](SpscIrqRingConfig{ capacity: 8 })!
	}
	defer {
		box.r.destroy()
		unsafe { free(box) }
	}
	mut ok_flag := &AtomicU64{}
	mut stop_flag := &AtomicU64{}
	mut fail_flag := &AtomicU64{}
	defer {
		unsafe {
			free(ok_flag)
			free(stop_flag)
			free(fail_flag)
		}
	}
	total := u64(500)
	tp := spawn spsc_producer(&box.r, total, stop_flag, fail_flag)
	tc := spawn spsc_consumer(&box.r, total, ok_flag, stop_flag, fail_flag)
	tp.wait()
	tc.wait()
	assert stdatomic.load_u64(&fail_flag.val) == 0
	assert stdatomic.load_u64(&ok_flag.val) == 1
	box.r.close()
	_, st := box.r.try_pop_irq()
	assert st == .closed
}

fn test_spsc_irq_ring_close_never_misses_final_item() ! {
	items_per_iter := u64(16)
	for _ in 0 .. 200 {
		mut box := &SpscRingBox{
			r: new_spsc_irq_ring[u64](SpscIrqRingConfig{ capacity: 4 })!
		}
		mut stop_flag := &AtomicU64{}
		mut fail_flag := &AtomicU64{}
		mut last_seen := &AtomicU64{}
		tp := spawn spsc_close_race_producer(&box.r, items_per_iter, stop_flag, fail_flag)
		tc := spawn spsc_close_race_consumer(&box.r, items_per_iter, stop_flag, fail_flag,
			last_seen)
		tp.wait()
		tc.wait()
		failed := stdatomic.load_u64(&fail_flag.val)
		seen := stdatomic.load_u64(&last_seen.val)
		box.r.destroy()
		unsafe {
			free(box)
			free(stop_flag)
			free(fail_flag)
			free(last_seen)
		}
		assert failed == 0
		assert seen == items_per_iter
	}
}

fn q_push_expect(mut q StaticQueue[u64], item u64, expected bool) ! {
	ok := q.try_push(item)!
	assert ok == expected
}

fn q_pop_expect(mut q StaticQueue[u64], expected_val u64, expected_ok bool) ! {
	val, ok := q.try_pop()!
	assert ok == expected_ok
	if expected_ok {
		assert val == expected_val
	}
}

fn test_static_queue_unit_and_policies() ! {
	bad_cfgs := [
		StaticQueueConfig{
			capacity:         0
			overflow_policy:  .reject_new
			poll_interval_ns: 1000
		},
		StaticQueueConfig{
			capacity:         2
			overflow_policy:  .unset
			poll_interval_ns: 1000
		},
		StaticQueueConfig{
			capacity:         2
			overflow_policy:  .reject_new
			poll_interval_ns: 0
		},
		StaticQueueConfig{
			capacity:         2
			overflow_policy:  .reject_new
			poll_interval_ns: u64(max_i64) + 1
		},
	]
	defer {
		unsafe { bad_cfgs.free() }
	}
	for cfg in bad_cfgs {
		if mut q_bad := new_static_queue[u64](cfg) {
			q_bad.destroy()
			assert false
		} else {
			expect_err_code(err, err_invalid_config)
		}
	}

	mut zq := StaticQueue[u64]{}
	assert !zq.is_valid()
	assert zq.len() == 0
	assert zq.cap() == 0
	assert zq.rejected_count() == 0
	assert zq.evicted_count() == 0
	assert !zq.is_closed()
	if _ := zq.try_push(1) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _, _ := zq.try_pop() {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _ := zq.close() {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	zq.destroy()
	zq.destroy()

	mut qr := new_static_queue[u64](StaticQueueConfig{
		capacity:         2
		overflow_policy:  .reject_new
		poll_interval_ns: 50_000
	})!
	q_push_expect(mut qr, 10, true)!
	q_push_expect(mut qr, 20, true)!
	q_push_expect(mut qr, 30, false)!
	assert qr.rejected_count() == 1
	assert qr.evicted_count() == 0

	mut bg := bctx.background()
	defer {
		bg.destroy()
	}
	if _ := qr.push(&bg, .isr, 1) {
		assert false
	} else {
		expect_err_code(err, err_isr_not_allowed)
	}
	if _ := qr.pop(&bg, .isr) {
		assert false
	} else {
		expect_err_code(err, err_isr_not_allowed)
	}
	if _ := qr.push(&bg, .unset, 1) {
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
	uninit_ctx := bctx.Context{}
	if _ := qr.push(&uninit_ctx, .task, 1) {
		assert false
	} else {
		expect_err_code(err, err_invalid_context)
	}

	mut to_ctx, mut to_cancel := bctx.with_timeout_bounded(mut bg, 200 * time.microsecond,
		4, 4)!
	defer {
		to_cancel.close()
		to_ctx.destroy()
	}
	if _ := qr.push(&to_ctx, .task, 99) {
		assert false
	} else {
		expect_err_code(err, err_deadline_exceeded)
	}
	assert qr.rejected_count() == 1

	qr.close()!
	if _ := qr.try_push(40) {
		assert false
	} else {
		expect_err_code(err, err_closed)
	}
	q_pop_expect(mut qr, 10, true)!
	q_pop_expect(mut qr, 20, true)!
	if _, _ := qr.try_pop() {
		assert false
	} else {
		expect_err_code(err, err_closed)
	}
	qr.destroy()

	mut qd := new_static_queue[u64](StaticQueueConfig{
		capacity:         2
		overflow_policy:  .drop_oldest
		poll_interval_ns: 50_000
	})!
	q_push_expect(mut qd, 1, true)!
	q_push_expect(mut qd, 2, true)!
	q_push_expect(mut qd, 3, true)!
	assert qd.evicted_count() == 1
	assert qd.rejected_count() == 0
	q_pop_expect(mut qd, 2, true)!
	q_pop_expect(mut qd, 3, true)!

	mut c_ctx, mut c_cancel := bctx.with_cancel_bounded(mut bg, 4, 4)!
	defer {
		c_cancel.close()
		c_ctx.destroy()
	}
	c_cancel.cancel()
	if _ := qd.pop(&c_ctx, .task) {
		assert false
	} else {
		expect_err_code(err, err_canceled)
	}
	qd.destroy()
}

fn test_static_queue_concurrent_mt() ! {
	mut box := &StaticQueueBox{
		q: new_static_queue[u64](StaticQueueConfig{
			capacity:         4
			overflow_policy:  .reject_new
			poll_interval_ns: 50_000
		})!
	}
	defer {
		box.q.destroy()
		unsafe { free(box) }
	}
	mut consumed := &AtomicU64{}
	mut closed_count := &AtomicU64{}
	mut stop_flag := &AtomicU64{}
	mut fail_flag := &AtomicU64{}
	defer {
		unsafe {
			free(consumed)
			free(closed_count)
			free(stop_flag)
			free(fail_flag)
		}
	}
	tp1 := spawn queue_producer_worker(&box.q, 1, 40, stop_flag, fail_flag)
	tp2 := spawn queue_producer_worker(&box.q, 1001, 40, stop_flag, fail_flag)
	tc1 := spawn queue_consumer_worker(&box.q, consumed, closed_count, stop_flag, fail_flag)
	tc2 := spawn queue_consumer_worker(&box.q, consumed, closed_count, stop_flag, fail_flag)

	tp1.wait()
	tp2.wait()
	start_ns := time.sys_mono_now()
	for stdatomic.load_u64(&consumed.val) < 80 && stdatomic.load_u64(&stop_flag.val) == 0 {
		if time.sys_mono_now() - start_ns > rt_test_timeout_ns {
			stdatomic.store_u64(&fail_flag.val, 1)
			stdatomic.store_u64(&stop_flag.val, 1)
			break
		}
		time.sleep(50 * time.microsecond)
	}
	box.q.close()!
	tc1.wait()
	tc2.wait()
	assert stdatomic.load_u64(&fail_flag.val) == 0
	assert stdatomic.load_u64(&consumed.val) == 80
	assert stdatomic.load_u64(&closed_count.val) == 2
}

fn test_event_flag_unit_and_errors() ! {
	bad_cfgs := [
		EventFlagConfig{
			initial_bits:     event_flag_closed_bit
			poll_interval_ns: 1000
		},
		EventFlagConfig{
			initial_bits:     0
			poll_interval_ns: 0
		},
		EventFlagConfig{
			initial_bits:     0
			poll_interval_ns: u64(max_i64) + 1
		},
	]
	defer {
		unsafe { bad_cfgs.free() }
	}
	for bad_cfg in bad_cfgs {
		if mut f_bad := new_event_flag(bad_cfg) {
			f_bad.destroy()
			assert false
		} else {
			expect_err_code(err, err_invalid_config)
		}
	}

	mut zf := EventFlag{}
	assert !zf.is_valid()
	assert !zf.is_closed()
	assert zf.peek() == 0
	if _ := zf.set(1) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _ := zf.clear(1) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	if _, _ := zf.try_wait(1, .any_bits, false) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	zf.destroy()
	zf.destroy()

	mut f := new_event_flag(EventFlagConfig{
		initial_bits:     0b001
		poll_interval_ns: 50_000
	})!
	defer {
		f.destroy()
	}
	assert f.set(0b100)! == 0b101
	assert f.clear(0b001)! == 0b100
	assert f.peek() == 0b100

	if _ := f.set(0) {
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
	if _ := f.set(event_flag_closed_bit) {
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}
	if _, _ := f.try_wait(1, .unset, false) {
		assert false
	} else {
		expect_err_code(err, err_invalid_config)
	}

	_, m1 := f.try_wait(0b110, .all_bits, false)!
	assert !m1
	b2, m2 := f.try_wait(0b110, .any_bits, true)!
	assert m2 && b2 == 0b100
	assert f.peek() == 0

	mut bg := bctx.background()
	defer {
		bg.destroy()
	}
	if _ := f.wait(&bg, .isr, 1, .any_bits, false) {
		assert false
	} else {
		expect_err_code(err, err_isr_not_allowed)
	}
	uninit_ctx := bctx.Context{}
	if _ := f.wait(&uninit_ctx, .task, 1, .any_bits, false) {
		assert false
	} else {
		expect_err_code(err, err_invalid_context)
	}

	mut to_ctx, mut to_cancel := bctx.with_timeout_bounded(mut bg, 200 * time.microsecond,
		4, 4)!
	defer {
		to_cancel.close()
		to_ctx.destroy()
	}
	if _ := f.wait(&to_ctx, .task, 1, .any_bits, false) {
		assert false
	} else {
		expect_err_code(err, err_deadline_exceeded)
	}

	mut c_ctx, mut c_cancel := bctx.with_cancel_bounded(mut bg, 4, 4)!
	defer {
		c_cancel.close()
		c_ctx.destroy()
	}
	c_cancel.cancel()
	if _ := f.wait(&c_ctx, .task, 1, .any_bits, false) {
		assert false
	} else {
		expect_err_code(err, err_canceled)
	}

	f.close()!
	assert f.is_closed()
	if _ := f.set(1) {
		assert false
	} else {
		expect_err_code(err, err_closed)
	}
	if _ := f.clear(1) {
		assert false
	} else {
		expect_err_code(err, err_closed)
	}
	if _, _ := f.try_wait(1, .any_bits, false) {
		assert false
	} else {
		expect_err_code(err, err_closed)
	}
}

fn test_event_flag_concurrent_mt() ! {
	mut box := &EventFlagBox{
		f: new_event_flag(EventFlagConfig{
			initial_bits:     0
			poll_interval_ns: 50_000
		})!
	}
	defer {
		box.f.destroy()
		unsafe { free(box) }
	}
	mut wins := &AtomicU64{}
	mut closed_hits := &AtomicU64{}
	mut stop_flag := &AtomicU64{}
	mut fail_flag := &AtomicU64{}
	defer {
		unsafe {
			free(wins)
			free(closed_hits)
			free(stop_flag)
			free(fail_flag)
		}
	}
	w1 := spawn event_flag_waiter_worker(&box.f, wins, closed_hits, stop_flag, fail_flag)
	w2 := spawn event_flag_waiter_worker(&box.f, wins, closed_hits, stop_flag, fail_flag)
	w3 := spawn event_flag_waiter_worker(&box.f, wins, closed_hits, stop_flag, fail_flag)
	w4 := spawn event_flag_waiter_worker(&box.f, wins, closed_hits, stop_flag, fail_flag)

	time.sleep(200 * time.microsecond)
	_ = box.f.set(1)!
	start_ns := time.sys_mono_now()
	for stdatomic.load_u64(&wins.val) < 1 && stdatomic.load_u64(&stop_flag.val) == 0 {
		if time.sys_mono_now() - start_ns > rt_test_timeout_ns {
			stdatomic.store_u64(&fail_flag.val, 1)
			stdatomic.store_u64(&stop_flag.val, 1)
			break
		}
		time.sleep(50 * time.microsecond)
	}
	time.sleep(200 * time.microsecond)
	box.f.close()!
	w1.wait()
	w2.wait()
	w3.wait()
	w4.wait()
	assert stdatomic.load_u64(&fail_flag.val) == 0
	assert stdatomic.load_u64(&wins.val) == 1
	assert stdatomic.load_u64(&closed_hits.val) == 4
}

fn test_task_table_lifecycle_and_overflow() ! {
	bad_cfgs := [
		TaskTableConfig{
			max_tasks:       0
			min_priority:    1
			max_priority:    10
			min_stack_bytes: 256
			max_generation:  4
		},
		TaskTableConfig{
			max_tasks:       2
			min_priority:    10
			max_priority:    5
			min_stack_bytes: 256
			max_generation:  4
		},
		TaskTableConfig{
			max_tasks:       2
			min_priority:    1
			max_priority:    10
			min_stack_bytes: 0
			max_generation:  4
		},
		TaskTableConfig{
			max_tasks:       2
			min_priority:    1
			max_priority:    10
			min_stack_bytes: 256
			max_generation:  0
		},
	]
	defer {
		unsafe { bad_cfgs.free() }
	}
	for bad_cfg in bad_cfgs {
		if mut t_bad := new_task_table(bad_cfg) {
			t_bad.destroy()
			assert false
		} else {
			expect_err_code(err, err_invalid_config)
		}
	}

	mut zt := TaskTable{}
	assert !zt.is_valid()
	assert zt.active_count() == 0
	assert zt.cap() == 0
	if _ := zt.register(TaskSpec{ name: 'a', priority: 1, stack_bytes: 256 }) {
		assert false
	} else {
		expect_err_code(err, err_uninitialized)
	}
	zt.destroy()
	zt.destroy()

	mut tt := new_task_table(TaskTableConfig{
		max_tasks:       1
		min_priority:    1
		max_priority:    10
		min_stack_bytes: 256
		max_generation:  1
	})!
	defer {
		tt.destroy()
	}
	assert tt.is_valid()
	assert tt.cap() == 1

	bad_specs := [
		TaskSpec{
			name:        ''
			priority:    5
			stack_bytes: 512
		},
		TaskSpec{
			name:        'lo'
			priority:    0
			stack_bytes: 512
		},
		TaskSpec{
			name:        'hi'
			priority:    11
			stack_bytes: 512
		},
		TaskSpec{
			name:        'sm'
			priority:    5
			stack_bytes: 128
		},
	]
	defer {
		unsafe { bad_specs.free() }
	}
	for bad_spec in bad_specs {
		if _ := tt.register(bad_spec) {
			assert false
		} else {
			expect_err_code(err, err_invalid_config)
		}
	}

	r1 := tt.register(TaskSpec{
		name:        'sensor'
		priority:    4
		stack_bytes: 512
	})!
	assert r1.is_valid()
	assert r1.task_id() == 1
	assert r1.priority() == 4
	assert r1.stack_bytes() == 512
	assert tt.active_count() == 1
	assert tt.state(r1)! == .ready

	if _ := tt.register(TaskSpec{ name: 'extra', priority: 4, stack_bytes: 512 }) {
		assert false
	} else {
		expect_err_code(err, err_limit_exceeded)
	}

	if _ := tt.transition(r1, .unset) {
		assert false
	} else {
		expect_err_code(err, err_invalid_state)
	}
	tt.transition(r1, .running)!
	assert tt.state(r1)! == .running
	tt.transition(r1, .terminated)!
	if _ := tt.transition(r1, .ready) {
		assert false
	} else {
		expect_err_code(err, err_invalid_state)
	}

	tt.terminate(r1)!
	assert tt.active_count() == 0
	if _ := tt.state(r1) {
		assert false
	} else {
		expect_err_code(err, err_stale_handle)
	}
	if _ := tt.terminate(r1) {
		assert false
	} else {
		expect_err_code(err, err_stale_handle)
	}

	// max_generation == 1 + retire_slot permanently retired the only slot
	if _ := tt.register(TaskSpec{ name: 'after_retire', priority: 4, stack_bytes: 512 }) {
		assert false
	} else {
		expect_err_code(err, err_limit_exceeded)
	}

	mut tt_ovf := new_task_table(TaskTableConfig{
		max_tasks:       2
		min_priority:    1
		max_priority:    10
		min_stack_bytes: 256
		max_generation:  4
	})!
	defer {
		tt_ovf.destroy()
	}
	tt_ovf.next_id = max_u32
	if _ := tt_ovf.register(TaskSpec{ name: 'ovf', priority: 5, stack_bytes: 512 }) {
		assert false
	} else {
		expect_err_code(err, err_overflow)
	}
	assert tt_ovf.active_count() == 0
	tt_ovf.next_id = 1
	_ = tt_ovf.register(TaskSpec{ name: 'live_on_destroy', priority: 5, stack_bytes: 512 })!
}

fn queue_drop_oldest_producer_worker(q_ptr &StaticQueue[u64], start u64, count u64, accepted_ptr &AtomicU64, fail_ptr &AtomicU64) {
	mut q := unsafe { q_ptr }
	mut acc := unsafe { accepted_ptr }
	mut fail := unsafe { fail_ptr }
	for i := u64(0); i < count; i++ {
		ok := q.try_push(start + i) or {
			errors.destroy_error(err)
			stdatomic.store_u64(&fail.val, 1)
			return
		}
		if ok {
			stdatomic.add_u64(&acc.val, 1)
		}
	}
}

@[heap]
struct AtomicSeen4 {
mut:
	w0 u64
	w1 u64
	w2 u64
	w3 u64
}

fn (mut s AtomicSeen4) mark_unique(bit_idx int) bool {
	word_ptr := match bit_idx / 64 {
		0 { &s.w0 }
		1 { &s.w1 }
		2 { &s.w2 }
		else { &s.w3 }
	}
	bit := u64(1) << u64(bit_idx % 64)
	for {
		cur := stdatomic.load_u64(word_ptr)
		if (cur & bit) != 0 {
			return false
		}
		if stdatomic.compare_and_swap_u64(word_ptr, cur, cur | bit) {
			return true
		}
	}
	return false
}

fn queue_drop_oldest_consumer_worker(q_ptr &StaticQueue[u64], popped_ptr &AtomicU64, closed_ptr &AtomicU64, fail_ptr &AtomicU64, seen_ptr &AtomicSeen4) {
	mut q := unsafe { q_ptr }
	mut popped := unsafe { popped_ptr }
	mut closed_hits := unsafe { closed_ptr }
	mut fail := unsafe { fail_ptr }
	mut seen := unsafe { seen_ptr }
	start_ns := time.sys_mono_now()
	for {
		val, got := q.try_pop() or {
			if errors.code_of(err) == err_closed {
				stdatomic.add_u64(&closed_hits.val, 1)
			} else {
				stdatomic.store_u64(&fail.val, 1)
			}
			errors.destroy_error(err)
			return
		}
		if got {
			if val < 1 || val > 206 || !seen.mark_unique(int(val - 1)) {
				stdatomic.store_u64(&fail.val, 1)
				return
			}
			stdatomic.add_u64(&popped.val, 1)
		} else {
			if time.sys_mono_now() - start_ns > u64(rt_test_timeout_ns) {
				stdatomic.store_u64(&fail.val, 1)
				return
			}
			time.sleep(20 * time.microsecond)
		}
	}
}

fn event_flag_all_bits_waiter(f_ptr &EventFlag, ready_ptr &AtomicU64, matched_ptr &AtomicU64, closed_ptr &AtomicU64, fail_ptr &AtomicU64) {
	mut f := unsafe { f_ptr }
	mut ready := unsafe { ready_ptr }
	mut matched := unsafe { matched_ptr }
	mut closed_hits := unsafe { closed_ptr }
	mut fail := unsafe { fail_ptr }
	mut bg := bctx.background()
	defer {
		bg.destroy()
	}
	mut to_ctx, mut to_cancel := bctx.with_timeout_bounded(mut bg, 5 * time.second, 4,
		4) or {
		errors.destroy_error(err)
		stdatomic.store_u64(&fail.val, 1)
		return
	}
	defer {
		to_cancel.close()
		to_ctx.destroy()
	}
	mask := u64(0b110)
	stdatomic.add_u64(&ready.val, 1)
	for {
		bits := f.wait(&to_ctx, .task, mask, .all_bits, true) or {
			if errors.code_of(err) == err_closed {
				stdatomic.add_u64(&closed_hits.val, 1)
			} else {
				stdatomic.store_u64(&fail.val, 1)
			}
			errors.destroy_error(err)
			return
		}
		if (bits & mask) == mask {
			stdatomic.add_u64(&matched.val, 1)
		} else {
			stdatomic.store_u64(&fail.val, 1)
			return
		}
	}
}

fn test_static_queue_drop_oldest_and_event_flag_all_bits_tsan() ! {
	// 1. Concurrent drop_oldest StaticQueue conservation + uniqueness + forced eviction under TSan:
	//    len() + popped + evicted == accepted, rejected == 0, evicted >= 2, no duplicate/corrupt items.
	mut qbox := &StaticQueueBox{
		q: new_static_queue[u64](StaticQueueConfig{
			capacity:         4
			overflow_policy:  .drop_oldest
			poll_interval_ns: 50_000
		})!
	}
	mut accepted := &AtomicU64{}
	mut popped := &AtomicU64{}
	mut q_closed := &AtomicU64{}
	mut q_fail := &AtomicU64{}
	mut seen := &AtomicSeen4{}
	defer {
		qbox.q.destroy()
		unsafe {
			free(seen)
			free(qbox)
			free(accepted)
			free(popped)
			free(q_closed)
			free(q_fail)
		}
	}
	// Pre-fill 6 items into capacity-4 queue to guarantee >= 2 evictions before concurrent phase.
	for i := u64(1); i <= 6; i++ {
		q_push_expect(mut qbox.q, i, true)!
		stdatomic.add_u64(&accepted.val, 1)
	}
	assert qbox.q.evicted_count() == 2

	p1 := spawn queue_drop_oldest_producer_worker(&qbox.q, 7, 100, accepted, q_fail)
	p2 := spawn queue_drop_oldest_producer_worker(&qbox.q, 107, 100, accepted, q_fail)
	c1 := spawn queue_drop_oldest_consumer_worker(&qbox.q, popped, q_closed, q_fail, seen)
	c2 := spawn queue_drop_oldest_consumer_worker(&qbox.q, popped, q_closed, q_fail, seen)
	p1.wait()
	p2.wait()
	qbox.q.close()!
	c1.wait()
	c2.wait()
	assert stdatomic.load_u64(&q_fail.val) == 0
	assert stdatomic.load_u64(&accepted.val) == 206
	assert stdatomic.load_u64(&q_closed.val) == 2
	assert qbox.q.len() == 0
	assert qbox.q.rejected_count() == 0
	assert qbox.q.evicted_count() >= 2
	assert stdatomic.load_u64(&popped.val) + qbox.q.evicted_count() == 206

	// 2. Concurrent EventFlag .all_bits single-winner CAS and clean close under TSan.
	mut fbox := &EventFlagBox{
		f: new_event_flag(EventFlagConfig{
			initial_bits:     0
			poll_interval_ns: 50_000
		})!
	}
	mut ready := &AtomicU64{}
	mut matched := &AtomicU64{}
	mut f_closed := &AtomicU64{}
	mut f_fail := &AtomicU64{}
	defer {
		fbox.f.destroy()
		unsafe {
			free(fbox)
			free(ready)
			free(matched)
			free(f_closed)
			free(f_fail)
		}
	}
	w1 := spawn event_flag_all_bits_waiter(&fbox.f, ready, matched, f_closed, f_fail)
	w2 := spawn event_flag_all_bits_waiter(&fbox.f, ready, matched, f_closed, f_fail)
	ready_start := time.sys_mono_now()
	for stdatomic.load_u64(&ready.val) < 2 && stdatomic.load_u64(&f_fail.val) == 0 {
		if time.sys_mono_now() - ready_start > u64(rt_test_timeout_ns) {
			stdatomic.store_u64(&f_fail.val, 1)
			break
		}
		time.sleep(50 * time.microsecond)
	}
	// Setting only bit 1 (0b010) must not satisfy .all_bits(0b110).
	_ = fbox.f.set(0b010)!
	time.sleep(200 * time.microsecond)
	assert stdatomic.load_u64(&matched.val) == 0
	// Setting bit 2 (0b100) completes mask 0b110; exactly one waiter claims it via atomic CAS.
	_ = fbox.f.set(0b100)!
	start_ns := time.sys_mono_now()
	for stdatomic.load_u64(&matched.val) < 1 && stdatomic.load_u64(&f_fail.val) == 0 {
		if time.sys_mono_now() - start_ns > u64(rt_test_timeout_ns) {
			stdatomic.store_u64(&f_fail.val, 1)
			break
		}
		time.sleep(50 * time.microsecond)
	}
	fbox.f.close()!
	w1.wait()
	w2.wait()
	assert stdatomic.load_u64(&f_fail.val) == 0
	assert stdatomic.load_u64(&ready.val) == 2
	assert stdatomic.load_u64(&matched.val) == 1
	assert stdatomic.load_u64(&f_closed.val) == 2
}

fn test_spsc_irq_ring_len_across_u64_counter_rollover() ! {
	mut r := new_spsc_irq_ring[u64](SpscIrqRingConfig{ capacity: 4 })!
	defer {
		r.destroy()
	}
	// Seed head and tail right below max_u64 so pushes cross 2^64 -> 0 rollover.
	stdatomic.store_u64(&r.state.head, max_u64 - 1)
	stdatomic.store_u64(&r.state.tail, max_u64 - 1)
	assert r.len() == 0

	assert r.try_push_irq(101) == .ok // tail = max_u64
	assert r.len() == 1
	assert r.try_push_irq(102) == .ok // tail = 0 (rolled over!)
	assert r.len() == 2
	assert r.try_push_irq(103) == .ok // tail = 1
	assert r.len() == 3
	assert r.try_push_irq(104) == .ok // tail = 2 (full!)
	assert r.len() == 4
	assert r.try_push_irq(105) == .full

	v1, s1 := r.try_pop_irq()
	assert s1 == .ok && v1 == 101 && r.len() == 3
	v2, s2 := r.try_pop_irq()
	assert s2 == .ok && v2 == 102 && r.len() == 2
	v3, s3 := r.try_pop_irq()
	assert s3 == .ok && v3 == 103 && r.len() == 1
	v4, s4 := r.try_pop_irq()
	assert s4 == .ok && v4 == 104 && r.len() == 0
	_, s5 := r.try_pop_irq()
	assert s5 == .empty

	// Stale-tail snapshot where head has overtaken tail by 1 must report 0 (never cap).
	stdatomic.store_u64(&r.state.tail, 5)
	stdatomic.store_u64(&r.state.head, 6)
	assert r.len() == 0
}
