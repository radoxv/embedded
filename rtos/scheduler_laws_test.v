module rtos

import base.errors

struct LawRng {
mut:
	state u64
}

fn (mut r LawRng) next_u64() u64 {
	r.state += u64(0x9e3779b97f4a7c15)
	mut z := r.state
	z = (z ^ (z >> 30)) * u64(0xbf58476d1ce4e5b9)
	z = (z ^ (z >> 27)) * u64(0x94d049bb133111eb)
	return z ^ (z >> 31)
}

fn (mut r LawRng) next_int(bound int) int {
	return int(r.next_u64() % u64(bound))
}

// White-box structural invariant verifier for ReadyQueue bitmap and intrusive FIFO lists.
fn verify_ready_queue_invariants(q &ReadyQueue) {
	assert q.valid
	mut total_nodes := 0
	mut seen := []bool{len: q.nodes.len, cap: q.nodes.len}
	defer {
		unsafe { seen.free() }
	}
	mut exp_words := [4]u64{}
	mut exp_summary := u64(0)

	for c in 0 .. q.classes.len {
		cls := q.classes[c]
		if cls.count == 0 {
			assert cls.head == -1
			assert cls.tail == -1
		} else {
			assert cls.head >= 0 && cls.head < q.nodes.len
			assert cls.tail >= 0 && cls.tail < q.nodes.len
			w := c >> 6
			bit := c & 63
			exp_words[w] |= u64(1) << u64(bit)
			exp_summary |= u64(1) << u64(w)

			mut walked := 0
			mut prev := -1
			mut cur := cls.head
			for cur != -1 {
				assert cur >= 0 && cur < q.nodes.len
				assert !seen[cur]
				seen[cur] = true
				node := q.nodes[cur]
				assert node.queued
				assert node.prio_idx == c
				assert node.prev == prev
				prev = cur
				cur = node.next
				walked++
				assert walked <= q.nodes.len
			}
			assert prev == cls.tail
			assert walked == cls.count
			total_nodes += walked
		}
	}
	assert total_nodes == q.count
	assert q.word0 == exp_words[0]
	assert q.word1 == exp_words[1]
	assert q.word2 == exp_words[2]
	assert q.word3 == exp_words[3]
	assert q.summary == exp_summary

	for i in 0 .. q.nodes.len {
		assert q.nodes[i].queued == seen[i]
	}
}

struct OracleReadyItem {
mut:
	ref      TaskRef
	order    u64
	occupied bool
}

struct OracleReadyModel {
mut:
	items      []OracleReadyItem
	next_order u64
	count      int
	order_pol  PriorityOrder
}

fn new_oracle_ready_model(max_tasks int, pol PriorityOrder) OracleReadyModel {
	return OracleReadyModel{
		items:      []OracleReadyItem{len: max_tasks, cap: max_tasks}
		next_order: 100_000
		order_pol:  pol
	}
}

fn (mut m OracleReadyModel) destroy() {
	if m.items.cap > 0 {
		unsafe { m.items.free() }
	}
	m = OracleReadyModel{}
}

fn (m &OracleReadyModel) outranks(a u8, b u8) bool {
	if a == b {
		return false
	}
	return if m.order_pol == .lowest_value_first { a < b } else { a > b }
}

fn (mut m OracleReadyModel) enqueue_back(ref TaskRef) {
	for i in 0 .. m.items.len {
		if !m.items[i].occupied {
			m.items[i] = OracleReadyItem{
				ref:      ref
				order:    m.next_order
				occupied: true
			}
			m.next_order++
			m.count++
			return
		}
	}
	assert false
}

fn (mut m OracleReadyModel) enqueue_front(ref TaskRef) {
	mut min_ord := m.next_order
	for i in 0 .. m.items.len {
		if m.items[i].occupied && m.items[i].order < min_ord {
			min_ord = m.items[i].order
		}
	}
	if min_ord <= 1 {
		for i in 0 .. m.items.len {
			if m.items[i].occupied {
				m.items[i].order += 1000
			}
		}
		m.next_order += 1000
		min_ord += 1000
	}
	for i in 0 .. m.items.len {
		if !m.items[i].occupied {
			m.items[i] = OracleReadyItem{
				ref:      ref
				order:    min_ord - 1
				occupied: true
			}
			m.count++
			return
		}
	}
	assert false
}

fn (m &OracleReadyModel) best_index() int {
	if m.count == 0 {
		return -1
	}
	mut best := -1
	for i in 0 .. m.items.len {
		if !m.items[i].occupied {
			continue
		}
		if best < 0 {
			best = i
			continue
		}
		cur_p := m.items[i].ref.priority()
		best_p := m.items[best].ref.priority()
		if m.outranks(cur_p, best_p)
			|| (cur_p == best_p && m.items[i].order < m.items[best].order) {
			best = i
		}
	}
	return best
}

fn (mut m OracleReadyModel) pop_best() (TaskRef, bool) {
	idx := m.best_index()
	if idx < 0 {
		return TaskRef{}, false
	}
	ref := m.items[idx].ref
	m.items[idx] = OracleReadyItem{}
	m.count--
	return ref, true
}

fn (mut m OracleReadyModel) remove_by_id(tid u32) bool {
	for i in 0 .. m.items.len {
		if m.items[i].occupied && m.items[i].ref.task_id() == tid {
			m.items[i] = OracleReadyItem{}
			m.count--
			return true
		}
	}
	return false
}

fn run_scheduler_differential_oracle(num_prios int, order_pol PriorityOrder, pre_pol PreemptionPolicy, ops int, seed u64) ! {
	max_tasks := 64
	max_p := u8(num_prios - 1)
	mut sched := new_scheduler(SchedulerConfig{
		max_tasks:       max_tasks
		min_priority:    0
		max_priority:    max_p
		min_stack_bytes: 256
		max_generation:  2048
		priority_order:  order_pol
		preemption:      pre_pol
	})!
	defer {
		sched.destroy()
	}

	mut model := new_oracle_ready_model(max_tasks, order_pol)
	defer {
		model.destroy()
	}

	mut refs := []TaskRef{len: max_tasks, cap: max_tasks}
	mut states := []TaskState{len: max_tasks, cap: max_tasks, init: TaskState.unset}
	defer {
		unsafe { refs.free() }
		unsafe { states.free() }
	}
	mut cur_slot := -1
	mut rng := LawRng{
		state: seed
	}

	// Register initial 32 tasks across the priority space
	for i in 0 .. 32 {
		p := u8(rng.next_int(num_prios))
		r := sched.register(TaskSpec{
			name:        'init'
			priority:    p
			stack_bytes: 256
		})!
		refs[i] = r
		states[i] = .ready
		model.enqueue_back(r)
	}

	for step in 0 .. ops {
		op := rng.next_int(100)
		if op < 24 {
			// dispatch_next
			got, ok := sched.dispatch_next()!
			if cur_slot < 0 {
				m_got, m_ok := model.pop_best()
				assert ok == m_ok
				if ok {
					assert got.task_id() == m_got.task_id()
					for s in 0 .. max_tasks {
						if states[s] == .ready && refs[s].task_id() == m_got.task_id() {
							cur_slot = s
							states[s] = .running
							break
						}
					}
				}
			} else if pre_pol == .cooperative {
				assert ok
				assert got.task_id() == refs[cur_slot].task_id()
			} else {
				best_i := model.best_index()
				if best_i >= 0
					&& model.outranks(model.items[best_i].ref.priority(), refs[cur_slot].priority()) {
					m_got, m_ok := model.pop_best()
					assert ok && m_ok
					assert got.task_id() == m_got.task_id()
					prev_ref := refs[cur_slot]
					states[cur_slot] = .ready
					model.enqueue_front(prev_ref)
					for s in 0 .. max_tasks {
						if states[s] == .ready && refs[s].task_id() == m_got.task_id() {
							cur_slot = s
							states[s] = .running
							break
						}
					}
				} else {
					assert ok
					assert got.task_id() == refs[cur_slot].task_id()
				}
			}
		} else if op < 48 {
			// yield_current
			got, ok := sched.yield_current()!
			if cur_slot >= 0 {
				states[cur_slot] = .ready
				model.enqueue_back(refs[cur_slot])
				cur_slot = -1
			}
			m_got, m_ok := model.pop_best()
			assert ok == m_ok
			if ok {
				assert got.task_id() == m_got.task_id()
				for s in 0 .. max_tasks {
					if states[s] == .ready && refs[s].task_id() == m_got.task_id() {
						cur_slot = s
						states[s] = .running
						break
					}
				}
			}
		} else if op < 68 {
			// transition ready <-> blocked/suspended or running -> blocked
			s := rng.next_int(max_tasks)
			st := states[s]
			if st == .ready {
				next_st := if (step & 1) == 0 { TaskState.blocked } else { TaskState.suspended }
				sched.transition(refs[s], next_st)!
				assert model.remove_by_id(refs[s].task_id())
				states[s] = next_st
			} else if st == .running {
				sched.transition(refs[s], .blocked)!
				states[s] = .blocked
				cur_slot = -1
			} else if st == .blocked || st == .suspended {
				sched.transition(refs[s], .ready)!
				model.enqueue_back(refs[s])
				states[s] = .ready
			}
		} else if op < 84 {
			// cancel/terminate a live task and verify stale handle rejection
			s := rng.next_int(max_tasks)
			st := states[s]
			if st != .unset {
				old_ref := refs[s]
				sched.terminate(old_ref)!
				if st == .ready {
					assert model.remove_by_id(old_ref.task_id())
				} else if st == .running {
					cur_slot = -1
				}
				states[s] = .unset
				refs[s] = TaskRef{}
				assert !sched.is_ready(old_ref)
				if _ := sched.transition(old_ref, .ready) {
					assert false
				} else {
					code := errors.code_of(err)
					errors.destroy_error(err)
					assert code == err_stale_handle
				}
			}
		} else {
			// register a new task into any free slot
			for s in 0 .. max_tasks {
				if states[s] == .unset {
					p := u8(rng.next_int(num_prios))
					r := sched.register(TaskSpec{
						name:        'dyn'
						priority:    p
						stack_bytes: 256
					})!
					refs[s] = r
					states[s] = .ready
					model.enqueue_back(r)
					break
				}
			}
		}

		// Verify ready count and peek_next parity on every step!
		assert sched.ready_count() == model.count
		best_i := model.best_index()
		if best_i < 0 {
			assert sched.peek_next() == none
		} else {
			pk := sched.peek_next() or {
				assert false
				TaskRef{}
			}
			assert pk.task_id() == model.items[best_i].ref.task_id()
		}

		// Verify full white-box bitmap + intrusive doubly-linked list invariants periodically
		if (step & 31) == 0 {
			verify_ready_queue_invariants(&sched.ready)
		}
	}
	verify_ready_queue_invariants(&sched.ready)
}

fn test_law_scheduler_differential_oracle_64_priorities_preemptive() ! {
	run_scheduler_differential_oracle(64, .lowest_value_first, .preemptive, 10_000, u64(0x64a01))!
}

fn test_law_scheduler_differential_oracle_64_priorities_highest_first_cooperative() ! {
	run_scheduler_differential_oracle(64, .highest_value_first, .cooperative, 10_000,
		u64(0x64b02))!
}

fn test_law_scheduler_differential_oracle_256_priorities_four_word_bitmap() ! {
	run_scheduler_differential_oracle(256, .lowest_value_first, .preemptive, 10_000, u64(0x256c03))!
}

fn test_law_ready_queue_bitmap_edge_bits_0_63_64_127_128_191_192_255() ! {
	edge_prios := [u8(0), 1, 62, 63, 64, 65, 126, 127, 128, 129, 190, 191, 192, 193, 254, 255]
	defer {
		unsafe { edge_prios.free() }
	}
	mut tt := new_task_table(TaskTableConfig{
		max_tasks:       16
		min_priority:    0
		max_priority:    255
		min_stack_bytes: 256
		max_generation:  4
	})!
	defer {
		tt.destroy()
	}
	mut refs := []TaskRef{len: edge_prios.len, cap: edge_prios.len}
	defer {
		unsafe { refs.free() }
	}
	for idx, p in edge_prios {
		refs[idx] = tt.register(TaskSpec{
			name:        'e'
			priority:    p
			stack_bytes: 256
		})!
	}

	// Lowest value first: ascending 0..255
	mut q_lo := new_ready_queue(ReadyQueueConfig{
		max_tasks:      16
		min_priority:   0
		max_priority:   255
		priority_order: .lowest_value_first
	})!
	defer {
		q_lo.destroy()
	}
	for i := refs.len - 1; i >= 0; i-- {
		q_lo.enqueue(refs[i])!
		verify_ready_queue_invariants(&q_lo)
	}
	for i in 0 .. edge_prios.len {
		got, ok := q_lo.dequeue_next()!
		assert ok && got.priority() == edge_prios[i]
		verify_ready_queue_invariants(&q_lo)
	}
	assert q_lo.summary == 0 && q_lo.word0 == 0 && q_lo.word1 == 0 && q_lo.word2 == 0
		&& q_lo.word3 == 0

	// Highest value first: descending 255..0
	mut q_hi := new_ready_queue(ReadyQueueConfig{
		max_tasks:      16
		min_priority:   0
		max_priority:   255
		priority_order: .highest_value_first
	})!
	defer {
		q_hi.destroy()
	}
	for i in 0 .. refs.len {
		q_hi.enqueue(refs[i])!
		verify_ready_queue_invariants(&q_hi)
	}
	for i := edge_prios.len - 1; i >= 0; i-- {
		got, ok := q_hi.dequeue_next()!
		assert ok && got.priority() == edge_prios[i]
		verify_ready_queue_invariants(&q_hi)
	}
	assert q_hi.summary == 0 && q_hi.word0 == 0 && q_hi.word1 == 0 && q_hi.word2 == 0
		&& q_hi.word3 == 0
}
