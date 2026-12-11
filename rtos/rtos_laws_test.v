module rtos

struct Rng64 {
mut:
	state u64
}

fn (mut r Rng64) next() u64 {
	mut x := r.state
	x ^= x << 13
	x ^= x >> 7
	x ^= x << 17
	r.state = x
	return x
}

fn test_law_spsc_irq_ring_fifo_and_conservation() ! {
	mut rng := Rng64{
		state: 0x9e3779b97f4a7c15
	}
	caps := [2, 4, 8]
	defer {
		unsafe { caps.free() }
	}
	for cap_n in caps {
		mut ring := new_spsc_irq_ring[u64](SpscIrqRingConfig{ capacity: cap_n })!
		mut model := []u64{cap: 512}
		mut head := 0
		mut accepted := u64(0)
		mut popped := u64(0)
		mut next_val := u64(1)

		for _ in 0 .. 400 {
			if (rng.next() & 1) == 0 {
				st := ring.try_push_irq(next_val)
				if model.len - head < cap_n {
					assert st == .ok
					model << next_val
					next_val++
					accepted++
				} else {
					assert st == .full
				}
			} else {
				val, st := ring.try_pop_irq()
				if head < model.len {
					assert st == .ok
					assert val == model[head]
					head++
					popped++
				} else {
					assert st == .empty
				}
			}
			assert u64(ring.len()) == accepted - popped
			assert ring.len() == model.len - head
		}

		ring.close()
		assert ring.try_push_irq(9999) == .closed
		for head < model.len {
			val, st := ring.try_pop_irq()
			assert st == .ok
			assert val == model[head]
			head++
			popped++
		}
		_, end_st := ring.try_pop_irq()
		assert end_st == .closed
		assert u64(ring.len()) == accepted - popped

		unsafe { model.free() }
		ring.destroy()
	}
}

fn q_push_int(mut q StaticQueue[u64], item u64) !int {
	ok := q.try_push(item)!
	return if ok { 1 } else { 0 }
}

fn q_pop_pair(mut q StaticQueue[u64]) !(u64, int) {
	val, ok := q.try_pop()!
	return val, if ok { 1 } else { 0 }
}

@[heap]
struct StaticQueueLawBox {
mut:
	q StaticQueue[u64]
}

fn run_static_queue_law_case(mut rng Rng64, policy OverflowPolicy, cap_n int) ! {
	mut box := &StaticQueueLawBox{
		q: new_static_queue[u64](StaticQueueConfig{
			capacity:         cap_n
			overflow_policy:  policy
			poll_interval_ns: 10_000
		})!
	}
	defer {
		box.q.destroy()
		unsafe { free(box) }
	}
	mut model := []u64{cap: 512}
	defer {
		unsafe { model.free() }
	}
	mut head := 0
	mut accepted := u64(0)
	mut popped := u64(0)
	mut evicted := u64(0)
	mut rejected := u64(0)
	mut next_val := u64(1)

	for _ in 0 .. 400 {
		if (rng.next() & 1) == 0 {
			ok_i := q_push_int(mut box.q, next_val)!
			if model.len - head < cap_n {
				assert ok_i == 1
				model << next_val
				next_val++
				accepted++
			} else if policy == .reject_new {
				assert ok_i == 0
				rejected++
			} else {
				assert ok_i == 1
				head++
				evicted++
				model << next_val
				next_val++
				accepted++
			}
		} else {
			val, ok_i := q_pop_pair(mut box.q)!
			if head < model.len {
				assert ok_i == 1
				assert val == model[head]
				head++
				popped++
			} else {
				assert ok_i == 0
			}
		}
		assert u64(box.q.len()) == accepted - popped - evicted
		assert box.q.rejected_count() == rejected
		assert box.q.evicted_count() == evicted
	}

	box.q.close()!
	for head < model.len {
		val, ok_i := q_pop_pair(mut box.q)!
		assert ok_i == 1
		assert val == model[head]
		head++
		popped++
	}
	assert u64(box.q.len()) == accepted - popped - evicted
}

fn test_law_static_queue_fifo_conservation_and_counters() ! {
	mut rng := Rng64{
		state: 0x517cc1b727220a95
	}
	policies := [OverflowPolicy.reject_new, OverflowPolicy.drop_oldest]
	defer {
		unsafe { policies.free() }
	}
	caps := [1, 3, 5]
	defer {
		unsafe { caps.free() }
	}
	for policy in policies {
		for cap_n in caps {
			run_static_queue_law_case(mut rng, policy, cap_n)!
		}
	}
}

fn test_law_event_flag_bitmask_algebra() ! {
	mut rng := Rng64{
		state: 0xa5a5a5a55a5a5a5a
	}
	mut f := new_event_flag(EventFlagConfig{
		initial_bits:     0
		poll_interval_ns: 10_000
	})!
	defer {
		f.destroy()
	}
	mut model := u64(0)

	for _ in 0 .. 500 {
		raw := rng.next() & event_flag_user_mask
		mask := if raw == 0 { u64(1) } else { raw }
		op := rng.next() % 4
		match op {
			0 {
				res := f.set(mask)!
				model |= mask
				assert res == model
			}
			1 {
				res := f.clear(mask)!
				model &= ~mask
				assert res == model
			}
			2 {
				clr := (rng.next() & 1) == 1
				bits, ok := f.try_wait(mask, .any_bits, clr)!
				expected_ok := (model & mask) != 0
				assert ok == expected_ok
				assert bits == model
				if expected_ok && clr {
					model &= ~mask
				}
			}
			else {
				clr := (rng.next() & 1) == 1
				bits, ok := f.try_wait(mask, .all_bits, clr)!
				expected_ok := (model & mask) == mask
				assert ok == expected_ok
				assert bits == model
				if expected_ok && clr {
					model &= ~mask
				}
			}
		}
		assert f.peek() == model
	}
}
