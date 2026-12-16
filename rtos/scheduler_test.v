module rtos

import base.errors
import sync

fn expect_sched_err(err IError, expected int) {
	code := errors.code_of(err)
	errors.destroy_error(err)
	assert code == expected
}

fn assert_sched_state(s &Scheduler, r TaskRef, expected TaskState) ! {
	st := s.state(r)!
	assert st == expected
}

fn assert_tt_state(tt &TaskTable, r TaskRef, expected TaskState) ! {
	st := tt.state(r)!
	assert st == expected
}

fn test_ready_queue_fail_closed_configs_and_zero_value() ! {
	mut zq := ReadyQueue{}
	assert !zq.is_valid()
	assert zq.len() == 0
	assert zq.cap() == 0
	assert zq.is_empty()
	assert zq.peek_next() == none
	assert zq.class_len(0) == 0
	assert !zq.contains(TaskRef{})
	assert !zq.is_higher_priority(0, 1)
	if _ := zq.enqueue(TaskRef{}) {
		assert false
	} else {
		expect_sched_err(err, err_uninitialized)
	}
	if _, _ := zq.dequeue_next() {
		assert false
	} else {
		expect_sched_err(err, err_uninitialized)
	}
	if _, _ := zq.remove(TaskRef{}) {
		assert false
	} else {
		expect_sched_err(err, err_uninitialized)
	}
	zq.clear()
	zq.destroy()
	zq.destroy()

	// Invalid configs fail closed
	if mut q := new_ready_queue(ReadyQueueConfig{
		max_tasks:      0
		min_priority:   0
		max_priority:   15
		priority_order: .lowest_value_first
	})
	{
		q.destroy()
		assert false
	} else {
		expect_sched_err(err, err_invalid_config)
	}
	if mut q := new_ready_queue(ReadyQueueConfig{
		max_tasks:      8
		min_priority:   10
		max_priority:   5
		priority_order: .lowest_value_first
	})
	{
		q.destroy()
		assert false
	} else {
		expect_sched_err(err, err_invalid_config)
	}
	if mut q := new_ready_queue(ReadyQueueConfig{
		max_tasks:      8
		min_priority:   0
		max_priority:   15
		priority_order: .unset
	})
	{
		q.destroy()
		assert false
	} else {
		expect_sched_err(err, err_invalid_config)
	}
	if mut q := new_ready_queue(ReadyQueueConfig{
		max_tasks:      max_int
		min_priority:   0
		max_priority:   15
		priority_order: .lowest_value_first
	})
	{
		q.destroy()
		assert false
	} else {
		expect_sched_err(err, err_overflow)
	}
}

fn test_ready_queue_priority_orders_fifo_and_o1_remove() ! {
	mut tt := new_task_table(TaskTableConfig{
		max_tasks:       8
		min_priority:    0
		max_priority:    255
		min_stack_bytes: 256
		max_generation:  4
	})!
	defer {
		tt.destroy()
	}

	r_lo := tt.register(TaskSpec{
		name:        'lo'
		priority:    0
		stack_bytes: 256
	})!
	r_mid_a := tt.register(TaskSpec{
		name:        'mid_a'
		priority:    70
		stack_bytes: 256
	})!
	r_mid_b := tt.register(TaskSpec{
		name:        'mid_b'
		priority:    70
		stack_bytes: 256
	})!
	r_mid_c := tt.register(TaskSpec{
		name:        'mid_c'
		priority:    70
		stack_bytes: 256
	})!
	r_hi := tt.register(TaskSpec{
		name:        'hi'
		priority:    255
		stack_bytes: 256
	})!

	// Lowest value first across all 256 classes (4 bitmap words)
	mut q_lo := new_ready_queue(ReadyQueueConfig{
		max_tasks:      8
		min_priority:   0
		max_priority:   255
		priority_order: .lowest_value_first
	})!
	defer {
		q_lo.destroy()
	}
	q_lo.enqueue(r_hi)!
	q_lo.enqueue(r_mid_a)!
	q_lo.enqueue(r_mid_b)!
	q_lo.enqueue(r_mid_c)!
	q_lo.enqueue(r_lo)!

	// Duplicate enqueue fails atomically with err_already_queued
	if _ := q_lo.enqueue(r_mid_b) {
		assert false
	} else {
		expect_sched_err(err, err_already_queued)
	}
	assert q_lo.len() == 5
	assert q_lo.class_len(70) == 3

	// O(1) remove from middle of FIFO class preserves remaining FIFO order
	rem, rem_ok := q_lo.remove(r_mid_b)!
	assert rem_ok && rem.task_id() == r_mid_b.task_id()
	assert !q_lo.contains(r_mid_b)
	assert q_lo.class_len(70) == 2

	// Removing again returns (_, false) cleanly
	_, rem_again := q_lo.remove(r_mid_b)!
	assert !rem_again

	// Invalid TaskRef rejected by remove/enqueue
	if _, _ := q_lo.remove(TaskRef{}) {
		assert false
	} else {
		expect_sched_err(err, err_stale_handle)
	}

	// Dequeue order: prio 0 -> prio 70 (mid_a, mid_c) -> prio 255
	d1, ok1 := q_lo.dequeue_next()!
	d2, ok2 := q_lo.dequeue_next()!
	d3, ok3 := q_lo.dequeue_next()!
	d4, ok4 := q_lo.dequeue_next()!
	_, ok5 := q_lo.dequeue_next()!
	assert ok1 && d1.task_id() == r_lo.task_id()
	assert ok2 && d2.task_id() == r_mid_a.task_id()
	assert ok3 && d3.task_id() == r_mid_c.task_id()
	assert ok4 && d4.task_id() == r_hi.task_id()
	assert !ok5
	assert q_lo.is_empty()

	// Highest value first across all 256 classes (tests leading_zeros_64 across 4 words)
	mut q_hi := new_ready_queue(ReadyQueueConfig{
		max_tasks:      8
		min_priority:   0
		max_priority:   255
		priority_order: .highest_value_first
	})!
	defer {
		q_hi.destroy()
	}
	q_hi.enqueue(r_lo)!
	q_hi.enqueue(r_mid_a)!
	q_hi.enqueue(r_mid_b)!
	q_hi.enqueue(r_hi)!
	q_hi.enqueue_front(r_mid_c)! // prepend ahead of mid_a in class 70

	h1, _ := q_hi.dequeue_next()!
	h2, _ := q_hi.dequeue_next()!
	h3, _ := q_hi.dequeue_next()!
	h4, _ := q_hi.dequeue_next()!
	h5, _ := q_hi.dequeue_next()!
	assert h1.task_id() == r_hi.task_id()
	assert h2.task_id() == r_mid_c.task_id()
	assert h3.task_id() == r_mid_a.task_id()
	assert h4.task_id() == r_mid_b.task_id()
	assert h5.task_id() == r_lo.task_id()

	// Priority out-of-range rejected
	mut q_narrow := new_ready_queue(ReadyQueueConfig{
		max_tasks:      8
		min_priority:   10
		max_priority:   20
		priority_order: .lowest_value_first
	})!
	defer {
		q_narrow.destroy()
	}
	if _ := q_narrow.enqueue(r_lo) {
		assert false
	} else {
		expect_sched_err(err, err_priority_out_of_range)
	}
	if _ := q_narrow.enqueue(r_hi) {
		assert false
	} else {
		expect_sched_err(err, err_priority_out_of_range)
	}
	assert_tt_state(&tt, r_lo, .ready)!
}

fn test_scheduler_fail_closed_and_cooperative_vs_preemptive() ! {
	mut zs := Scheduler{}
	assert !zs.is_valid()
	assert zs.active_count() == 0
	assert zs.ready_count() == 0
	assert zs.cap() == 0
	assert zs.current() == none
	assert zs.peek_next() == none
	assert !zs.should_preempt()
	if _, _ := zs.dispatch_next() {
		assert false
	} else {
		expect_sched_err(err, err_uninitialized)
	}
	if _, _ := zs.yield_current() {
		assert false
	} else {
		expect_sched_err(err, err_uninitialized)
	}
	zs.destroy()
	zs.destroy()

	// .unset policies rejected
	if mut s := new_scheduler(SchedulerConfig{
		max_tasks:       4
		min_priority:    0
		max_priority:    15
		min_stack_bytes: 256
		max_generation:  4
		priority_order:  .unset
		preemption:      .preemptive
	})
	{
		s.destroy()
		assert false
	} else {
		expect_sched_err(err, err_invalid_config)
	}
	if mut s := new_scheduler(SchedulerConfig{
		max_tasks:       4
		min_priority:    0
		max_priority:    15
		min_stack_bytes: 256
		max_generation:  4
		priority_order:  .lowest_value_first
		preemption:      .unset
	})
	{
		s.destroy()
		assert false
	} else {
		expect_sched_err(err, err_invalid_config)
	}

	// Cooperative scheduler: running low-priority task is NOT preempted by dispatch_next()
	mut coop := new_scheduler(SchedulerConfig{
		max_tasks:       4
		min_priority:    0
		max_priority:    15
		min_stack_bytes: 256
		max_generation:  4
		priority_order:  .lowest_value_first
		preemption:      .cooperative
	})!
	defer {
		coop.destroy()
	}
	c_lo := coop.register(TaskSpec{
		name:        'lo'
		priority:    10
		stack_bytes: 256
	})!
	d1, ok1 := coop.dispatch_next()!
	assert ok1 && d1.task_id() == c_lo.task_id()
	assert_sched_state(&coop, c_lo, .running)!

	c_hi := coop.register(TaskSpec{
		name:        'hi'
		priority:    1
		stack_bytes: 256
	})!
	assert !coop.should_preempt()
	d2, ok2 := coop.dispatch_next()!
	assert ok2 && d2.task_id() == c_lo.task_id() // stays running under cooperative
	assert coop.stats().preemption_count == 0

	// yield_current hands control to higher-priority c_hi
	d3, ok3 := coop.yield_current()!
	assert ok3 && d3.task_id() == c_hi.task_id()
	assert_sched_state(&coop, c_hi, .running)!
	assert_sched_state(&coop, c_lo, .ready)!

	// Preemptive scheduler: dispatch_next preempts and keeps preempted task at class head (SCHED_FIFO)
	mut pre := new_scheduler(SchedulerConfig{
		max_tasks:       8
		min_priority:    0
		max_priority:    63
		min_stack_bytes: 256
		max_generation:  4
		priority_order:  .lowest_value_first
		preemption:      .preemptive
	})!
	defer {
		pre.destroy()
	}
	p_a := pre.register(TaskSpec{
		name:        'a'
		priority:    5
		stack_bytes: 256
	})!
	p_b := pre.register(TaskSpec{
		name:        'b'
		priority:    5
		stack_bytes: 256
	})!
	r1, _ := pre.dispatch_next()!
	assert r1.task_id() == p_a.task_id()

	p_urgent := pre.register(TaskSpec{
		name:        'urgent'
		priority:    1
		stack_bytes: 256
	})!
	assert pre.should_preempt()
	r2, _ := pre.dispatch_next()!
	assert r2.task_id() == p_urgent.task_id()
	assert pre.stats().preemption_count == 1
	assert pre.is_ready(p_a)

	// Terminate urgent -> p_a must resume ahead of p_b (SCHED_FIFO head preservation on preemption!)
	pre.terminate(p_urgent)!
	r3, _ := pre.dispatch_next()!
	assert r3.task_id() == p_a.task_id()

	// yield_current rotates p_a to tail -> p_b runs next!
	r4, _ := pre.yield_current()!
	assert r4.task_id() == p_b.task_id()
	assert pre.stats().yield_count == 1
}

fn test_scheduler_transitions_stale_handles_and_retirement() ! {
	mut s := new_scheduler(SchedulerConfig{
		max_tasks:       2
		min_priority:    0
		max_priority:    31
		min_stack_bytes: 256
		max_generation:  2
		priority_order:  .lowest_value_first
		preemption:      .preemptive
	})!
	defer {
		s.destroy()
	}

	t1 := s.register(TaskSpec{
		name:        't1'
		priority:    2
		stack_bytes: 256
	})!
	t2 := s.register(TaskSpec{
		name:        't2'
		priority:    4
		stack_bytes: 256
	})!

	// Direct transition to .running rejected (must use dispatch_next)
	if _ := s.transition(t1, .running) {
		assert false
	} else {
		expect_sched_err(err, err_invalid_state)
	}
	assert s.is_ready(t1)

	// Transition .ready -> .blocked removes t1 in O(1); dispatch_next skips to t2
	s.transition(t1, .blocked)!
	assert !s.is_ready(t1)
	assert s.ready_count() == 1
	d1, ok1 := s.dispatch_next()!
	assert ok1 && d1.task_id() == t2.task_id()

	// Unconditional rejection of transition(..., .running), even when already .running
	if _ := s.transition(t2, .running) {
		assert false
	} else {
		expect_sched_err(err, err_invalid_state)
	}

	// Terminate running task t2 -> current becomes none, stale ref rejected
	s.terminate(t2)!
	assert s.current() == none
	if _ := s.transition(t2, .ready) {
		assert false
	} else {
		expect_sched_err(err, err_stale_handle)
	}
	if _ := s.terminate(t2) {
		assert false
	} else {
		expect_sched_err(err, err_stale_handle)
	}

	// Re-register reuses slot with bumped generation (gen 2), then retires permanently at max_generation=2
	t3 := s.register(TaskSpec{
		name:        't3'
		priority:    3
		stack_bytes: 256
	})!
	// Stale t2 MUST NOT affect t3 occupying the same slot!
	assert !s.is_ready(t2)
	assert s.is_ready(t3)
	s.terminate(t3)!
	// Slot permanently retired after max_generation=2; only 1 slot (t1) remains!
	if _ := s.register(TaskSpec{
		name:        't4'
		priority:    1
		stack_bytes: 256
	})
	{
		assert false
	} else {
		expect_sched_err(err, err_limit_exceeded)
	}

	// Unblock t1 -> .ready -> .terminated transition -> terminate
	s.transition(t1, .ready)!
	assert s.is_ready(t1)
	s.transition(t1, .terminated)!
	assert !s.is_ready(t1)
	if _ := s.transition(t1, .ready) {
		assert false
	} else {
		expect_sched_err(err, err_invalid_state)
	}
	s.terminate(t1)!
	assert s.active_count() == 0
}

// External synchronization wrapper for TSan multi-thread scheduler verification.
@[heap]
struct SyncedScheduler {
mut:
	mtx   &sync.Mutex = unsafe { nil }
	sched Scheduler
	ops   u64
}

fn sched_worker(box_ptr &SyncedScheduler, iters int) {
	mut box := unsafe { box_ptr }
	for _ in 0 .. iters {
		box.mtx.lock()
		if _, ok := box.sched.yield_current() {
			if ok {
				box.ops++
			}
		} else {
			errors.destroy_error(err)
		}
		box.mtx.unlock()
	}
}

fn test_scheduler_externally_synchronized_concurrent_tsan() ! {
	mut box := &SyncedScheduler{
		mtx:   sync.new_mutex()
		sched: new_scheduler(SchedulerConfig{
			max_tasks:       16
			min_priority:    0
			max_priority:    63
			min_stack_bytes: 256
			max_generation:  8
			priority_order:  .lowest_value_first
			preemption:      .preemptive
		})!
	}
	defer {
		box.sched.destroy()
		box.mtx.destroy()
		unsafe {
			free(box.mtx)
			free(box)
		}
	}
	for i in 0 .. 12 {
		_ = box.sched.register(TaskSpec{
			name:        'w'
			priority:    u8(i % 4)
			stack_bytes: 256
		})!
	}
	_, _ := box.sched.dispatch_next()!
	t1 := spawn sched_worker(box, 200)
	t2 := spawn sched_worker(box, 200)
	t1.wait()
	t2.wait()
	assert box.ops == 400
	assert box.sched.stats().yield_count == 400
}

fn test_ready_queue_nonzero_base_priority_word_boundaries_and_single_class() ! {
	// Non-zero min_priority (5..135 = 131 classes across 3 bitmap words):
	// tests class indices 0 (prio 5), 63 (prio 68), 64 (prio 69), 127 (prio 132), 128 (prio 133), 130 (prio 135).
	prios := [u8(5), 68, 69, 132, 133, 135]
	defer {
		unsafe { prios.free() }
	}
	mut tt := new_task_table(TaskTableConfig{
		max_tasks:       8
		min_priority:    5
		max_priority:    135
		min_stack_bytes: 256
		max_generation:  4
	})!
	defer {
		tt.destroy()
	}
	mut refs := []TaskRef{len: prios.len, cap: prios.len}
	defer {
		unsafe { refs.free() }
	}
	for idx, p in prios {
		refs[idx] = tt.register(TaskSpec{
			name:        'nb'
			priority:    p
			stack_bytes: 256
		})!
	}

	mut q_lo := new_ready_queue(ReadyQueueConfig{
		max_tasks:      8
		min_priority:   5
		max_priority:   135
		priority_order: .lowest_value_first
	})!
	defer {
		q_lo.destroy()
	}
	for i := refs.len - 1; i >= 0; i-- {
		q_lo.enqueue(refs[i])!
	}
	for p in prios {
		got, ok := q_lo.dequeue_next()!
		assert ok && got.priority() == p
	}
	assert q_lo.is_empty()

	mut q_hi := new_ready_queue(ReadyQueueConfig{
		max_tasks:      8
		min_priority:   5
		max_priority:   135
		priority_order: .highest_value_first
	})!
	defer {
		q_hi.destroy()
	}
	for r in refs {
		q_hi.enqueue(r)!
	}
	for i := prios.len - 1; i >= 0; i-- {
		got, ok := q_hi.dequeue_next()!
		assert ok && got.priority() == prios[i]
	}
	assert q_hi.is_empty()

	// Single priority class edge (min_priority == max_priority == 255) and
	// Scheduler transition(running, .terminated) -> dispatch_next -> terminate.
	mut s := new_scheduler(SchedulerConfig{
		max_tasks:       4
		min_priority:    255
		max_priority:    255
		min_stack_bytes: 256
		max_generation:  4
		priority_order:  .highest_value_first
		preemption:      .preemptive
	})!
	defer {
		s.destroy()
	}
	a := s.register(TaskSpec{
		name:        'a'
		priority:    255
		stack_bytes: 256
	})!
	b := s.register(TaskSpec{
		name:        'b'
		priority:    255
		stack_bytes: 256
	})!
	r1, ok1 := s.dispatch_next()!
	assert ok1 && r1.task_id() == a.task_id()
	s.transition(a, .terminated)!
	assert s.current() == none
	assert_sched_state(&s, a, .terminated)!
	r2, ok2 := s.dispatch_next()!
	assert ok2 && r2.task_id() == b.task_id()
	s.terminate(a)!
	assert s.active_count() == 1
	assert s.current() or { TaskRef{} }.task_id() == b.task_id()
	s.terminate(b)!
	assert s.active_count() == 0
}
