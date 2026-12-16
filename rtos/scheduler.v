// O(1) priority-bitmap ReadyQueue and deterministic fixed-priority Scheduler
// for embedded.rtos (AD-68).
//
// Design invariants:
// - Zero heap allocations on all successful hot paths after initialization / task
//   registration: enqueue, enqueue_front, dequeue_next, peek_next, remove, contains,
//   dispatch_next, yield_current, transition, should_preempt (rejected calls still
//   box standard base.errors literals; Scheduler.register clones the task name once).
// - Priority bitmap covers 1..256 priority classes using 1..4 u64 words plus a 4-bit
//   u64 summary word (single-word fast path when num_classes <= 64).
//   math.bits.trailing_zeros_64 / leading_zeros_64 are only invoked on non-zero words.
// - Intrusive array-indexed doubly-linked FIFO queues keyed by TaskRef.handle.index()
//   guarantee O(1) exact generational-handle removal on transition/terminate so stale
//   TaskRef handles never linger in ready queues.
// - Standalone ReadyQueue relies on its caller to supply live TaskRef handles;
//   Scheduler enforces full TaskTable-backed generational validation across all ops.
// - Single owner (not internally mutex-locked; externally synchronize or mask IRQs).
module rtos

import base.errors
import math.bits
import memory

// Local stable error codes for ready queue and scheduler operations (80500..80599).
pub const err_already_queued = 80513
pub const err_priority_out_of_range = 80514

// PriorityOrder explicitly defines which numeric priority value dispatches first.
// Zero value .unset fails closed.
pub enum PriorityOrder {
	unset
	lowest_value_first
	highest_value_first
}

// PreemptionPolicy explicitly defines whether dispatch_next() preempts a running
// task when a strictly higher-priority ready task is available.
// Zero value .unset fails closed.
pub enum PreemptionPolicy {
	unset
	cooperative
	preemptive
}

// ReadyQueueConfig configures a fixed-capacity O(1) priority-bitmap ReadyQueue.
pub struct ReadyQueueConfig {
pub:
	max_tasks      int
	min_priority   u8
	max_priority   u8
	priority_order PriorityOrder
}

struct ReadyNode {
mut:
	ref      TaskRef
	prev     int = -1
	next     int = -1
	prio_idx int
	queued   bool
}

struct PriorityClass {
mut:
	head  int = -1
	tail  int = -1
	count int
}

// ReadyQueue is a fixed-capacity O(1) priority-bitmap ready queue with per-class
// intrusive doubly-linked FIFO queues and O(1) generational-handle removal.
// Single owner; call destroy() idempotently under -gc none.
pub struct ReadyQueue {
mut:
	cfg         ReadyQueueConfig
	num_classes int
	num_words   int
	summary     u64
	word0       u64
	word1       u64
	word2       u64
	word3       u64
	classes     []PriorityClass
	nodes       []ReadyNode
	count       int
	valid       bool
}

// SchedulerConfig configures a deterministic fixed-priority Scheduler owning a
// TaskTable and ReadyQueue. Zero values and .unset policies fail closed.
pub struct SchedulerConfig {
pub:
	max_tasks       int
	min_priority    u8
	max_priority    u8
	min_stack_bytes u32
	max_generation  u32
	priority_order  PriorityOrder
	preemption      PreemptionPolicy
}

// SchedulerStats summarizes current scheduler occupancy and dispatch counters.
pub struct SchedulerStats {
pub:
	active_tasks     int
	ready_tasks      int
	has_running      bool
	dispatch_count   u64
	preemption_count u64
	yield_count      u64
}

// Scheduler couples TaskTable generational lifecycle management with an O(1)
// ReadyQueue for deterministic fixed-priority cooperative or preemptive dispatch.
// Single owner; call destroy() idempotently under -gc none.
pub struct Scheduler {
mut:
	table            TaskTable
	ready            ReadyQueue
	current_task     TaskRef
	has_current      bool
	preemption       PreemptionPolicy
	dispatch_count   u64
	preemption_count u64
	yield_count      u64
	valid            bool
}

// new_ready_queue constructs a fixed-capacity O(1) priority-bitmap ReadyQueue.
pub fn new_ready_queue(cfg ReadyQueueConfig) !ReadyQueue {
	if cfg.max_tasks <= 0 || cfg.min_priority > cfg.max_priority || cfg.priority_order == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid ready queue config')
	}
	if !memory.check_array_metadata_cap(cfg.max_tasks, u64(sizeof(ReadyNode))) {
		return errors.new_literal(err_overflow, .invalid_input, 'ready queue max_tasks exceeds addressable bounds')
	}
	num_classes := int(cfg.max_priority) - int(cfg.min_priority) + 1
	num_words := (num_classes + 63) / 64

	mut ok := false
	mut classes := []PriorityClass{len: num_classes, cap: num_classes, init: PriorityClass{
		head:  -1
		tail:  -1
		count: 0
	}}
	mut nodes := []ReadyNode{len: cfg.max_tasks, cap: cfg.max_tasks, init: ReadyNode{
		prev: -1
		next: -1
	}}
	defer {
		if !ok {
			if classes.cap > 0 {
				unsafe { classes.free() }
			}
			if nodes.cap > 0 {
				unsafe { nodes.free() }
			}
		}
	}
	ok = true
	return ReadyQueue{
		cfg:         cfg
		num_classes: num_classes
		num_words:   num_words
		classes:     classes
		nodes:       nodes
		valid:       true
	}
}

@[inline]
fn (q &ReadyQueue) word_at(w int) u64 {
	return match w {
		0 { q.word0 }
		1 { q.word1 }
		2 { q.word2 }
		else { q.word3 }
	}
}

@[inline]
fn (mut q ReadyQueue) set_word_bit(w int, bit int) {
	mask := u64(1) << u64(bit)
	match w {
		0 { q.word0 |= mask }
		1 { q.word1 |= mask }
		2 { q.word2 |= mask }
		else { q.word3 |= mask }
	}
	q.summary |= u64(1) << u64(w)
}

@[inline]
fn (mut q ReadyQueue) clear_word_bit(w int, bit int) {
	inv := ~(u64(1) << u64(bit))
	mut empty := false
	match w {
		0 {
			q.word0 &= inv
			empty = q.word0 == 0
		}
		1 {
			q.word1 &= inv
			empty = q.word1 == 0
		}
		2 {
			q.word2 &= inv
			empty = q.word2 == 0
		}
		else {
			q.word3 &= inv
			empty = q.word3 == 0
		}
	}
	if empty {
		q.summary &= ~(u64(1) << u64(w))
	}
}

@[inline]
fn (q &ReadyQueue) highest_class_idx() int {
	if q.num_words == 1 {
		if q.word0 == 0 {
			return -1
		}
		return if q.cfg.priority_order == .lowest_value_first {
			bits.trailing_zeros_64(q.word0)
		} else {
			63 - bits.leading_zeros_64(q.word0)
		}
	}
	if q.summary == 0 {
		return -1
	}
	w := if q.cfg.priority_order == .lowest_value_first {
		bits.trailing_zeros_64(q.summary)
	} else {
		63 - bits.leading_zeros_64(q.summary)
	}
	word := q.word_at(w)
	if word == 0 {
		return -1
	}
	bit := if q.cfg.priority_order == .lowest_value_first {
		bits.trailing_zeros_64(word)
	} else {
		63 - bits.leading_zeros_64(word)
	}
	return (w << 6) | bit
}

fn (q &ReadyQueue) validate_enqueue_ref(ref TaskRef) !(int, int) {
	if !q.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized ready queue')
	}
	if !ref.is_valid() {
		return errors.new_literal(err_stale_handle, .conflict, 'invalid task ref')
	}
	if ref.prio < q.cfg.min_priority || ref.prio > q.cfg.max_priority {
		return errors.new_literal(err_priority_out_of_range, .invalid_input, 'task priority out of ready queue range')
	}
	slot := int(ref.handle.index())
	if slot < 0 || slot >= q.nodes.len {
		return errors.new_literal(err_stale_handle, .conflict, 'task handle slot out of ready queue bounds')
	}
	if q.nodes[slot].queued {
		cur := q.nodes[slot].ref
		if cur.handle.equals(ref.handle) && cur.id == ref.id {
			return errors.new_literal(err_already_queued, .conflict, 'task already queued')
		}
		return errors.new_literal(err_stale_handle, .conflict, 'task slot occupied by another handle')
	}
	prio_idx := int(ref.prio) - int(q.cfg.min_priority)
	return slot, prio_idx
}

// enqueue appends ref to the FIFO tail of its priority class in O(1) (0 alloc).
pub fn (mut q ReadyQueue) enqueue(ref TaskRef) ! {
	slot, prio_idx := q.validate_enqueue_ref(ref)!
	tail := q.classes[prio_idx].tail
	q.nodes[slot] = ReadyNode{
		ref:      ref
		prev:     tail
		next:     -1
		prio_idx: prio_idx
		queued:   true
	}
	if tail == -1 {
		q.classes[prio_idx].head = slot
		q.classes[prio_idx].tail = slot
		q.set_word_bit(prio_idx >> 6, prio_idx & 63)
	} else {
		q.nodes[tail].next = slot
		q.classes[prio_idx].tail = slot
	}
	q.classes[prio_idx].count++
	q.count++
}

// enqueue_front prepends ref to the FIFO head of its priority class in O(1) (0 alloc).
// Used by preemptive scheduling to preserve SCHED_FIFO head order on preemption.
pub fn (mut q ReadyQueue) enqueue_front(ref TaskRef) ! {
	slot, prio_idx := q.validate_enqueue_ref(ref)!
	head := q.classes[prio_idx].head
	q.nodes[slot] = ReadyNode{
		ref:      ref
		prev:     -1
		next:     head
		prio_idx: prio_idx
		queued:   true
	}
	if head == -1 {
		q.classes[prio_idx].head = slot
		q.classes[prio_idx].tail = slot
		q.set_word_bit(prio_idx >> 6, prio_idx & 63)
	} else {
		q.nodes[head].prev = slot
		q.classes[prio_idx].head = slot
	}
	q.classes[prio_idx].count++
	q.count++
}

fn (mut q ReadyQueue) unlink_slot(slot int) TaskRef {
	node := q.nodes[slot]
	prio_idx := node.prio_idx
	prev := node.prev
	next := node.next

	if prev == -1 {
		q.classes[prio_idx].head = next
	} else {
		q.nodes[prev].next = next
	}
	if next == -1 {
		q.classes[prio_idx].tail = prev
	} else {
		q.nodes[next].prev = prev
	}

	q.classes[prio_idx].count--
	if q.classes[prio_idx].count == 0 {
		q.clear_word_bit(prio_idx >> 6, prio_idx & 63)
	}

	q.nodes[slot] = ReadyNode{
		prev: -1
		next: -1
	}
	q.count--
	return node.ref
}

// dequeue_next removes and returns the FIFO head of the highest-priority non-empty
// class in O(1) (0 alloc). Returns (TaskRef{}, false) when empty.
pub fn (mut q ReadyQueue) dequeue_next() !(TaskRef, bool) {
	if !q.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized ready queue')
	}
	prio_idx := q.highest_class_idx()
	if prio_idx < 0 {
		return TaskRef{}, false
	}
	head := q.classes[prio_idx].head
	if head < 0 {
		return TaskRef{}, false
	}
	return q.unlink_slot(head), true
}

// peek_next returns the next TaskRef to dispatch in O(1) without removing it,
// or none if q is empty or uninitialized.
pub fn (q &ReadyQueue) peek_next() ?TaskRef {
	if !q.valid {
		return none
	}
	prio_idx := q.highest_class_idx()
	if prio_idx < 0 {
		return none
	}
	head := q.classes[prio_idx].head
	if head < 0 {
		return none
	}
	return q.nodes[head].ref
}

// remove unlinks the exact generational handle ref in O(1) (0 alloc).
// Returns (ref, true) if removed, or (TaskRef{}, false) if ref is not currently queued.
// Rejects uninitialized queue or invalid TaskRef.
pub fn (mut q ReadyQueue) remove(ref TaskRef) !(TaskRef, bool) {
	if !q.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized ready queue')
	}
	if !ref.is_valid() {
		return errors.new_literal(err_stale_handle, .conflict, 'invalid task ref')
	}
	slot := int(ref.handle.index())
	if slot < 0 || slot >= q.nodes.len {
		return TaskRef{}, false
	}
	if !q.nodes[slot].queued {
		return TaskRef{}, false
	}
	cur := q.nodes[slot].ref
	if !cur.handle.equals(ref.handle) || cur.id != ref.id {
		return TaskRef{}, false
	}
	return q.unlink_slot(slot), true
}

// contains reports in O(1) whether the exact generational handle ref is currently queued.
pub fn (q &ReadyQueue) contains(ref TaskRef) bool {
	if !q.valid || !ref.is_valid() {
		return false
	}
	slot := int(ref.handle.index())
	if slot < 0 || slot >= q.nodes.len || !q.nodes[slot].queued {
		return false
	}
	cur := q.nodes[slot].ref
	return cur.handle.equals(ref.handle) && cur.id == ref.id
}

// is_higher_priority reports whether priority a strictly outranks b under q's PriorityOrder.
pub fn (q &ReadyQueue) is_higher_priority(a u8, b u8) bool {
	if !q.valid || a == b {
		return false
	}
	return if q.cfg.priority_order == .lowest_value_first {
		a < b
	} else {
		a > b
	}
}

// len returns the total number of queued tasks (0 if invalid).
pub fn (q &ReadyQueue) len() int {
	return if q.valid { q.count } else { 0 }
}

// cap returns the maximum task slot capacity of q (0 if invalid).
pub fn (q &ReadyQueue) cap() int {
	return if q.valid { q.cfg.max_tasks } else { 0 }
}

// class_len returns the number of queued tasks at priority (0 if invalid or out of range).
pub fn (q &ReadyQueue) class_len(priority u8) int {
	if !q.valid || priority < q.cfg.min_priority || priority > q.cfg.max_priority {
		return 0
	}
	return q.classes[int(priority) - int(q.cfg.min_priority)].count
}

// is_empty reports whether q contains zero queued tasks.
pub fn (q &ReadyQueue) is_empty() bool {
	return !q.valid || q.count == 0
}

// is_valid reports whether q is initialized and not destroyed.
pub fn (q &ReadyQueue) is_valid() bool {
	return q.valid
}

// clear removes all queued tasks and resets bitmaps without freeing backing storage.
pub fn (mut q ReadyQueue) clear() {
	if !q.valid {
		return
	}
	for i in 0 .. q.classes.len {
		mut cur := q.classes[i].head
		for cur >= 0 {
			nxt := q.nodes[cur].next
			q.nodes[cur] = ReadyNode{
				prev: -1
				next: -1
			}
			cur = nxt
		}
		q.classes[i] = PriorityClass{
			head:  -1
			tail:  -1
			count: 0
		}
	}
	q.summary = 0
	q.word0 = 0
	q.word1 = 0
	q.word2 = 0
	q.word3 = 0
	q.count = 0
}

// destroy releases ReadyQueue backing arrays idempotently under -gc none.
pub fn (mut q ReadyQueue) destroy() {
	if q.classes.cap > 0 {
		unsafe { q.classes.free() }
	}
	if q.nodes.cap > 0 {
		unsafe { q.nodes.free() }
	}
	q = ReadyQueue{}
}

// new_scheduler constructs a deterministic fixed-priority Scheduler owning a
// TaskTable and O(1) priority-bitmap ReadyQueue.
pub fn new_scheduler(cfg SchedulerConfig) !Scheduler {
	if cfg.priority_order == .unset || cfg.preemption == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid scheduler policy config')
	}
	mut ok := false
	mut table := new_task_table(TaskTableConfig{
		max_tasks:       cfg.max_tasks
		min_priority:    cfg.min_priority
		max_priority:    cfg.max_priority
		min_stack_bytes: cfg.min_stack_bytes
		max_generation:  cfg.max_generation
	})!
	defer {
		if !ok {
			table.destroy()
		}
	}
	mut ready := new_ready_queue(ReadyQueueConfig{
		max_tasks:      cfg.max_tasks
		min_priority:   cfg.min_priority
		max_priority:   cfg.max_priority
		priority_order: cfg.priority_order
	})!
	defer {
		if !ok {
			ready.destroy()
		}
	}
	ok = true
	return Scheduler{
		table:      table
		ready:      ready
		preemption: cfg.preemption
		valid:      true
	}
}

// register registers a new task in .ready state and enqueues it in the ReadyQueue.
// Atomic on error: cleans up table registration if ready-queue insertion fails.
pub fn (mut s Scheduler) register(spec TaskSpec) !TaskRef {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scheduler')
	}
	ref := s.table.register(spec)!
	s.ready.enqueue(ref) or {
		s.table.terminate(ref) or { errors.destroy_error(err) }
		return err
	}
	return ref
}

// state returns the current TaskState of live handle ref.
pub fn (s &Scheduler) state(ref TaskRef) !TaskState {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scheduler')
	}
	return s.table.state(ref)
}

// current returns the currently .running TaskRef, or none if idle or invalid.
pub fn (s &Scheduler) current() ?TaskRef {
	if !s.valid || !s.has_current {
		return none
	}
	return s.current_task
}

// peek_next returns the highest-priority ready TaskRef without dispatching it.
pub fn (s &Scheduler) peek_next() ?TaskRef {
	if !s.valid {
		return none
	}
	return s.ready.peek_next()
}

// should_preempt reports whether a strictly higher-priority ready task should
// preempt the currently running task under PreemptionPolicy.preemptive.
pub fn (s &Scheduler) should_preempt() bool {
	if !s.valid || s.preemption != .preemptive || !s.has_current {
		return false
	}
	if cand := s.ready.peek_next() {
		return s.ready.is_higher_priority(cand.priority(), s.current_task.priority())
	}
	return false
}

// dispatch_next selects and runs the next task in O(1) (0 alloc):
// - If idle, dispatches the FIFO head of the highest-priority non-empty class.
// - If a task is running under .cooperative, keeps it running.
// - If a task is running under .preemptive and a strictly higher-priority task is
//   ready, preempts the current task (returning it to the head of its class for
//   SCHED_FIFO fairness) and dispatches the higher-priority task.
pub fn (mut s Scheduler) dispatch_next() !(TaskRef, bool) {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scheduler')
	}
	if s.has_current {
		if s.preemption == .cooperative {
			return s.current_task, true
		}
		if cand := s.ready.peek_next() {
			if s.ready.is_higher_priority(cand.priority(), s.current_task.priority()) {
				next, ok := s.ready.dequeue_next()!
				if !ok {
					return s.current_task, true
				}
				prev := s.current_task
				s.table.transition(prev, .ready)!
				s.ready.enqueue_front(prev)!
				s.table.transition(next, .running)!
				s.current_task = next
				s.dispatch_count++
				s.preemption_count++
				return next, true
			}
		}
		return s.current_task, true
	}
	next, ok := s.ready.dequeue_next()!
	if !ok {
		return TaskRef{}, false
	}
	s.table.transition(next, .running)!
	s.current_task = next
	s.has_current = true
	s.dispatch_count++
	return next, true
}

// yield_current cooperatively yields the currently running task to the FIFO tail
// of its priority class and immediately dispatches the highest-priority ready task
// in O(1) (0 alloc).
pub fn (mut s Scheduler) yield_current() !(TaskRef, bool) {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scheduler')
	}
	if s.has_current {
		prev := s.current_task
		s.table.transition(prev, .ready)!
		s.ready.enqueue(prev)!
		s.current_task = TaskRef{}
		s.has_current = false
		s.yield_count++
	}
	next, ok := s.ready.dequeue_next()!
	if !ok {
		return TaskRef{}, false
	}
	s.table.transition(next, .running)!
	s.current_task = next
	s.has_current = true
	s.dispatch_count++
	return next, true
}

// transition updates a live task's state while maintaining strict ReadyQueue and
// running-task coherence in O(1) (0 alloc). Entering .running directly is rejected
// (use dispatch_next / yield_current); leaving .ready removes ref in O(1).
pub fn (mut s Scheduler) transition(ref TaskRef, next TaskState) ! {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scheduler')
	}
	if next == .unset {
		return errors.new_literal(err_invalid_state, .conflict, 'cannot transition to unset state')
	}
	rec := s.table.lookup_task(ref)!
	if rec.state == .terminated {
		return errors.new_literal(err_invalid_state, .conflict, 'cannot transition out of terminated state')
	}
	if next == .running {
		return errors.new_literal(err_invalid_state, .conflict, 'cannot transition directly to running; use dispatch_next')
	}
	if next == rec.state {
		return
	}
	if rec.state == .ready {
		_, _ := s.ready.remove(ref)!
		s.table.transition(ref, next)!
		return
	}
	if rec.state == .running {
		s.has_current = false
		s.current_task = TaskRef{}
		s.table.transition(ref, next)!
		if next == .ready {
			s.ready.enqueue(ref)!
		}
		return
	}
	// Transitioning from .blocked or .suspended.
	s.table.transition(ref, next)!
	if next == .ready {
		s.ready.enqueue(ref)!
	}
}

// terminate removes ref from the ReadyQueue or running slot in O(1), frees its
// owned task metadata, and permanently invalidates ref.
pub fn (mut s Scheduler) terminate(ref TaskRef) ! {
	if !s.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized scheduler')
	}
	rec := s.table.lookup_task(ref)!
	if rec.state == .ready {
		_, _ := s.ready.remove(ref)!
	} else if s.has_current && s.current_task.handle.equals(ref.handle)
		&& s.current_task.id == ref.id {
		s.has_current = false
		s.current_task = TaskRef{}
	}
	s.table.terminate(ref)!
}

// is_ready reports in O(1) whether ref is currently queued in the ReadyQueue.
pub fn (s &Scheduler) is_ready(ref TaskRef) bool {
	return s.valid && s.ready.contains(ref)
}

// stats returns current occupancy and dispatch counters.
pub fn (s &Scheduler) stats() SchedulerStats {
	if !s.valid {
		return SchedulerStats{}
	}
	return SchedulerStats{
		active_tasks:     s.table.active_count()
		ready_tasks:      s.ready.len()
		has_running:      s.has_current
		dispatch_count:   s.dispatch_count
		preemption_count: s.preemption_count
		yield_count:      s.yield_count
	}
}

// active_count returns the number of live registered tasks.
pub fn (s &Scheduler) active_count() int {
	return if s.valid { s.table.active_count() } else { 0 }
}

// ready_count returns the number of tasks currently in the ReadyQueue.
pub fn (s &Scheduler) ready_count() int {
	return if s.valid { s.ready.len() } else { 0 }
}

// cap returns the maximum task capacity of s.
pub fn (s &Scheduler) cap() int {
	return if s.valid { s.table.cap() } else { 0 }
}

// is_valid reports whether s is initialized and not destroyed.
pub fn (s &Scheduler) is_valid() bool {
	return s.valid
}

// destroy releases TaskTable and ReadyQueue storage idempotently under -gc none.
pub fn (mut s Scheduler) destroy() {
	s.ready.destroy()
	s.table.destroy()
	s = Scheduler{}
}
