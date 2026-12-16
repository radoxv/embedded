// Module rtos provides RTOS interoperability primitives with clear separation between:
// - Lock-free, zero-allocation single-producer/single-consumer SpscIrqRing[T] (requires
//   target 64-bit atomic load/store and strictly 1 producer / 1 consumer topology).
// - Host/task thread-safe mutex-synchronized StaticQueue[T] (not bare-metal IRQ-reentrant
//   without target IRQ masking).
// - Single-word atomic EventFlag (63 user bits + bit 63 closed sentinel; requires 64-bit CAS).
// - Generational TaskRef / TaskTable with permanent retirement invalidation.
// ExecutionContext is a caller-declared cooperative guard (host OS cannot read MCU IPSR).
// Layer 1: imports base.{errors,clock,context,realtime}, collections.{queue,slots}, memory, sync, sync.stdatomic, time.
module rtos

import base.clock
import base.context as bctx
import base.errors
import base.realtime
import collections.queue
import collections.slots
import memory
import sync
import sync.stdatomic
import time

// Local stable error codes for module embedded.rtos (80500..80599).
pub const err_invalid_config = 80501
pub const err_uninitialized = 80502
pub const err_closed = 80503
pub const err_overflow = 80504
pub const err_isr_not_allowed = 80505
pub const err_canceled = 80506
pub const err_deadline_exceeded = 80507
pub const err_stale_handle = 80508
pub const err_invalid_state = 80509
pub const err_invalid_context = 80510
pub const err_limit_exceeded = 80511
pub const err_clock_domain_mismatch = 80512

// Bit 63 is reserved as the atomic closed sentinel in EventFlag's single 64-bit state word.
// Valid user bit masks occupy bits 0..62 (event_flag_user_mask).
pub const event_flag_closed_bit = u64(1) << 63
pub const event_flag_user_mask = event_flag_closed_bit - 1

// ExecutionContext is a caller-declared context guard distinguishing task vs ISR calls.
// Blocking APIs fail closed with err_isr_not_allowed when called with .isr. Zero value .unset fails closed.
pub enum ExecutionContext {
	unset
	task
	isr
}

// IrqStatus is an allocation-free status code returned by lock-free SpscIrqRing operations.
pub enum IrqStatus {
	uninitialized
	ok
	full
	empty
	closed
}

// OverflowPolicy selects bounded queue saturation behaviour. Zero value .unset fails closed.
pub enum OverflowPolicy {
	unset
	reject_new
	drop_oldest
}

// TaskState tracks explicit RTOS task lifecycle state. Zero value .unset fails closed.
pub enum TaskState {
	unset
	ready
	running
	blocked
	suspended
	terminated
}

// WaitMode controls whether EventFlag matches any bit or all bits of a mask.
// Zero value .unset fails closed.
pub enum WaitMode {
	unset
	any_bits
	all_bits
}

// InterruptEvent is a bounded, zero-allocation value event emitted from an ISR.
// Never carries arbitrary heap closures or callbacks.
pub struct InterruptEvent {
pub:
	irq_id         u32
	code           u32
	payload        u64
	timestamp      clock.Instant
	dropped_before u64
}

// SpscIrqRingConfig configures a lock-free SPSC ring (capacity must be a power of two >= 2).
// T must be a trivially copyable, non-owning value type.
pub struct SpscIrqRingConfig {
pub:
	capacity int
}

@[heap]
struct SpscIrqState {
mut:
	head   u64
	tail   u64
	closed u64
}

// SpscIrqRing[T] is a lock-free, zero-allocation (post-init) single-producer / single-consumer
// fixed-capacity FIFO ring using 64-bit atomic head/tail counters.
// Topology contract: strictly ONE producer (e.g. IRQ or single thread) and ONE consumer.
// Teardown contract: stop producer -> close() -> drain consumer -> exclusive destroy().
pub struct SpscIrqRing[T] {
mut:
	buf   memory.Buffer[T]
	state &SpscIrqState = unsafe { nil }
	mask  u64
	cap_n int
	valid bool
}

// StaticQueueConfig explicitly configures a fixed-capacity task-level StaticQueue[T].
// T must be a trivially copyable, non-owning value type (container does not run inner
// destructors on eviction or destroy).
pub struct StaticQueueConfig {
pub:
	capacity         int
	overflow_policy  OverflowPolicy
	poll_interval_ns u64
}

// StaticQueue[T] is a fixed-capacity, mutex-synchronized, task-level thread-safe FIFO queue
// backed by collections.queue.Ring[T]. Not bare-metal IRQ-reentrant without target IRQ masking.
// Conservation law: len == accepted_pushes - popped - evicted.
// Teardown contract: close() -> join all concurrent callers -> exclusive destroy().
pub struct StaticQueue[T] {
mut:
	mtx              &sync.Mutex = unsafe { nil }
	ring             queue.Ring[T]
	overflow_policy  OverflowPolicy
	poll_interval_ns u64
	rejected         u64
	evicted          u64
	closed           bool
	valid            bool
}

// EventFlagConfig explicitly configures a single-word atomic 63-bit EventFlag.
// initial_bits must not set bit 63 (event_flag_closed_bit).
pub struct EventFlagConfig {
pub:
	initial_bits     u64
	poll_interval_ns u64
}

@[heap]
struct EventFlagState {
mut:
	word u64
}

// EventFlag is a lock-free single-word atomic 63-bit event bitmask (bit 63 = closed sentinel)
// using 64-bit sync.stdatomic CAS loops (requires target 64-bit atomic CAS).
// Single owner; close() -> join waiters -> exclusive destroy() idempotently under -gc none.
pub struct EventFlag {
mut:
	state            &EventFlagState = unsafe { nil }
	poll_interval_ns u64
	valid            bool
}

// TaskRef is an opaque generational handle to a registered RTOS task.
// Zero value TaskRef{} is invalid (is_valid() == false).
pub struct TaskRef {
	handle   slots.Handle
	id       u32
	prio     u8
	stack_sz u32
}

// is_valid reports whether r carries a valid generational handle.
pub fn (r TaskRef) is_valid() bool {
	return r.handle.is_valid() && r.id > 0
}

// task_id returns the monotonic task identifier of r.
pub fn (r TaskRef) task_id() u32 {
	return r.id
}

// priority returns the validated task priority of r.
pub fn (r TaskRef) priority() u8 {
	return r.prio
}

// stack_bytes returns the configured static stack size in bytes of r.
pub fn (r TaskRef) stack_bytes() u32 {
	return r.stack_sz
}

// TaskSpec configures a new task registered in TaskTable.
pub struct TaskSpec {
pub:
	name        string
	priority    u8
	stack_bytes u32
}

// TaskTableConfig explicitly configures bounded task registration limits.
// Internally uses WrapPolicy.retire_slot so terminated TaskRefs are permanently invalidated.
pub struct TaskTableConfig {
pub:
	max_tasks       int
	min_priority    u8
	max_priority    u8
	min_stack_bytes u32
	max_generation  u32
}

struct TaskRecord {
mut:
	id          u32
	name        string
	priority    u8
	stack_bytes u32
	state       TaskState
}

// TaskTable manages bounded RTOS task metadata with generational TaskRef handles.
// Single owner; call destroy() idempotently under -gc none.
pub struct TaskTable {
mut:
	cfg     TaskTableConfig
	tasks   slots.SlotMap[TaskRecord]
	next_id u32
	valid   bool
}

// check_deadline verifies monotonic instant now against realtime.Deadline dl,
// translating deadline miss and clock-domain errors to rtos error codes.
pub fn check_deadline(dl realtime.Deadline, now clock.Instant) ! {
	dl.check(now) or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		return match code {
			realtime.err_deadline_missed {
				errors.new_literal(err_deadline_exceeded, .timeout, 'deadline exceeded')
			}
			realtime.err_clock_domain_mismatch {
				errors.new_literal(err_clock_domain_mismatch, .invalid_input, 'clock domain mismatch')
			}
			else {
				errors.new_literal(err_invalid_config, .invalid_input, 'invalid deadline or instant')
			}
		}
	}
}

fn check_bctx(ctx &bctx.Context) ! {
	ctx.check() or {
		code := errors.code_of(err)
		errors.destroy_error(err)
		return match code {
			bctx.err_canceled {
				errors.new_literal(err_canceled, .canceled, 'context canceled')
			}
			bctx.err_deadline_exceeded {
				errors.new_literal(err_deadline_exceeded, .timeout, 'deadline exceeded')
			}
			else {
				errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
			}
		}
	}
}

fn sleep_poll_step(ctx &bctx.Context, poll_ns u64) {
	mut wait_ns := poll_ns
	if rem := ctx.remaining() {
		if rem <= 0 {
			return
		}
		if u64(rem) < wait_ns {
			wait_ns = u64(rem)
		}
	}
	if wait_ns > 0 {
		time.sleep(time.Duration(i64(wait_ns)))
	}
}

// new_spsc_irq_ring constructs a lock-free power-of-two SpscIrqRing[T].
pub fn new_spsc_irq_ring[T](cfg SpscIrqRingConfig) !SpscIrqRing[T] {
	if cfg.capacity < 2 || !memory.is_power_of_two(u64(cfg.capacity)) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'spsc ring capacity must be a power of two >= 2')
	}
	mut ok := false
	mut buf := memory.buffer[T](cfg.capacity) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to allocate spsc ring buffer')
	}
	defer {
		if !ok {
			buf.destroy()
		}
	}
	state := &SpscIrqState{}
	ok = true
	return SpscIrqRing[T]{
		buf:   buf
		state: state
		mask:  u64(cfg.capacity - 1)
		cap_n: cfg.capacity
		valid: true
	}
}

// try_push_irq performs a lock-free, allocation-free SPSC push (producer side only).
pub fn (mut r SpscIrqRing[T]) try_push_irq(item T) IrqStatus {
	if !r.valid || r.state == unsafe { nil } {
		return .uninitialized
	}
	if stdatomic.load_u64(&r.state.closed) != 0 {
		return .closed
	}
	tail := stdatomic.load_u64(&r.state.tail)
	head := stdatomic.load_u64(&r.state.head)
	if tail - head >= u64(r.cap_n) {
		return .full
	}
	idx := int(tail & r.mask)
	r.buf.set(idx, item) or {
		errors.destroy_error(err)
		return .uninitialized
	}
	stdatomic.store_u64(&r.state.tail, tail + 1)
	return .ok
}

// try_pop_irq performs a lock-free, allocation-free SPSC pop (consumer side only),
// draining remaining items FIFO after close() before returning .closed.
pub fn (mut r SpscIrqRing[T]) try_pop_irq() (T, IrqStatus) {
	if !r.valid || r.state == unsafe { nil } {
		return T{}, .uninitialized
	}
	head := stdatomic.load_u64(&r.state.head)
	tail := stdatomic.load_u64(&r.state.tail)
	if head == tail {
		if stdatomic.load_u64(&r.state.closed) != 0 {
			// Re-load tail after observing closed so a final item published
			// immediately before close() is always drained before returning .closed.
			tail_after := stdatomic.load_u64(&r.state.tail)
			if head == tail_after {
				return T{}, .closed
			}
		} else {
			return T{}, .empty
		}
	}
	idx := int(head & r.mask)
	item := r.buf.at(idx) or {
		errors.destroy_error(err)
		return T{}, .uninitialized
	}
	stdatomic.store_u64(&r.state.head, head + 1)
	return item, .ok
}

// close marks r closed atomically (producer side stops pushing; consumer drains remaining FIFO).
pub fn (mut r SpscIrqRing[T]) close() {
	if r.valid && r.state != unsafe { nil } {
		stdatomic.store_u64(&r.state.closed, 1)
	}
}

// len returns an approximate atomic count of queued elements (0 if invalid).
// Uses modular u64 subtraction so len() stays accurate across 2^64 counter rollover;
// loading tail before head guarantees any stale-tail snapshot where head overtakes tail
// wraps past cap_n and reports 0.
pub fn (r &SpscIrqRing[T]) len() int {
	if !r.valid || r.state == unsafe { nil } {
		return 0
	}
	tail := stdatomic.load_u64(&r.state.tail)
	head := stdatomic.load_u64(&r.state.head)
	diff := tail - head
	if diff > u64(r.cap_n) {
		return 0
	}
	return int(diff)
}

// cap returns the fixed power-of-two capacity of r.
pub fn (r &SpscIrqRing[T]) cap() int {
	return if r.valid { r.cap_n } else { 0 }
}

// is_closed reports whether r has been closed.
pub fn (r &SpscIrqRing[T]) is_closed() bool {
	if !r.valid || r.state == unsafe { nil } {
		return false
	}
	return stdatomic.load_u64(&r.state.closed) != 0
}

// is_valid reports whether r is initialized and not destroyed.
pub fn (r &SpscIrqRing[T]) is_valid() bool {
	return r.valid && r.state != unsafe { nil }
}

// destroy releases ring buffer and atomic state idempotently (requires producer/consumer quiescence).
pub fn (mut r SpscIrqRing[T]) destroy() {
	if r.state != unsafe { nil } {
		unsafe { free(r.state) }
	}
	r.buf.destroy()
	r = SpscIrqRing[T]{}
}

// new_static_queue constructs a fixed-capacity task-level StaticQueue[T] with explicit policy.
pub fn new_static_queue[T](cfg StaticQueueConfig) !StaticQueue[T] {
	if cfg.capacity <= 0 || cfg.overflow_policy == .unset || cfg.poll_interval_ns == 0
		|| cfg.poll_interval_ns > u64(max_i64) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid static queue config')
	}
	mut ok := false
	mut ring := queue.new_ring[T](cfg.capacity) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid queue capacity')
	}
	defer {
		if !ok {
			ring.destroy()
		}
	}
	mtx := sync.new_mutex()
	ok = true
	return StaticQueue[T]{
		mtx:              mtx
		ring:             ring
		overflow_policy:  cfg.overflow_policy
		poll_interval_ns: cfg.poll_interval_ns
		valid:            true
	}
}

// try_push attempts a non-blocking mutex-synchronized task push (not bare-metal IRQ-reentrant).
pub fn (mut q StaticQueue[T]) try_push(item T) !bool {
	if !q.valid || q.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized queue')
	}
	q.mtx.lock()
	defer {
		q.mtx.unlock()
	}
	if q.closed {
		return errors.new_literal(err_closed, .closed, 'queue is closed')
	}
	if q.ring.is_full() {
		if q.overflow_policy == .reject_new {
			q.rejected++
			return false
		}
		_ = q.ring.pop()
		q.evicted++
	}
	q.ring.push(item) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .invalid_input, 'queue push failed')
	}
	return true
}

fn (mut q StaticQueue[T]) try_push_wait_step(item T) !bool {
	if !q.valid || q.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized queue')
	}
	q.mtx.lock()
	defer {
		q.mtx.unlock()
	}
	if q.closed {
		return errors.new_literal(err_closed, .closed, 'queue is closed')
	}
	if q.ring.is_full() {
		if q.overflow_policy == .reject_new {
			return false
		}
		_ = q.ring.pop()
		q.evicted++
	}
	q.ring.push(item) or {
		errors.destroy_error(err)
		return errors.new_literal(err_overflow, .invalid_input, 'queue push failed')
	}
	return true
}

// try_pop attempts a non-blocking mutex-synchronized FIFO pop (drains FIFO after close).
pub fn (mut q StaticQueue[T]) try_pop() !(T, bool) {
	if !q.valid || q.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized queue')
	}
	q.mtx.lock()
	defer {
		q.mtx.unlock()
	}
	if val := q.ring.pop() {
		return val, true
	}
	if q.closed {
		return errors.new_literal(err_closed, .closed, 'queue is closed')
	}
	return T{}, false
}

// push pushes item from task context, blocking cooperatively up to ctx deadline/cancel.
// Fails immediately with err_isr_not_allowed if exec_ctx == .isr.
pub fn (mut q StaticQueue[T]) push(ctx &bctx.Context, exec_ctx ExecutionContext, item T) ! {
	if !q.valid || q.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized queue')
	}
	if exec_ctx == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'execution context is unset')
	}
	if exec_ctx == .isr {
		return errors.new_literal(err_isr_not_allowed, .unsupported, 'blocking push not allowed in ISR context')
	}
	if ctx == unsafe { nil } || !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
	}
	for {
		check_bctx(ctx)!
		if q.try_push_wait_step(item)! {
			return
		}
		check_bctx(ctx)!
		sleep_poll_step(ctx, q.poll_interval_ns)
	}
}

// pop pops the oldest item in task context, blocking cooperatively up to ctx deadline/cancel.
// Fails immediately with err_isr_not_allowed if exec_ctx == .isr.
pub fn (mut q StaticQueue[T]) pop(ctx &bctx.Context, exec_ctx ExecutionContext) !T {
	if !q.valid || q.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized queue')
	}
	if exec_ctx == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'execution context is unset')
	}
	if exec_ctx == .isr {
		return errors.new_literal(err_isr_not_allowed, .unsupported, 'blocking pop not allowed in ISR context')
	}
	if ctx == unsafe { nil } || !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
	}
	for {
		check_bctx(ctx)!
		val, got := q.try_pop()!
		if got {
			return val
		}
		check_bctx(ctx)!
		sleep_poll_step(ctx, q.poll_interval_ns)
	}
	return T{}
}

// len returns the current queued item count (synchronized; 0 if invalid).
pub fn (mut q StaticQueue[T]) len() int {
	if !q.valid || q.mtx == unsafe { nil } {
		return 0
	}
	q.mtx.lock()
	defer {
		q.mtx.unlock()
	}
	return q.ring.len()
}

// cap returns the fixed capacity of q (0 if invalid).
pub fn (q &StaticQueue[T]) cap() int {
	return if q.valid { q.ring.cap() } else { 0 }
}

// rejected_count returns the cumulative count of pushes rejected under OverflowPolicy.reject_new (synchronized).
pub fn (mut q StaticQueue[T]) rejected_count() u64 {
	if !q.valid || q.mtx == unsafe { nil } {
		return 0
	}
	q.mtx.lock()
	defer {
		q.mtx.unlock()
	}
	return q.rejected
}

// evicted_count returns the cumulative count of oldest items evicted under OverflowPolicy.drop_oldest (synchronized).
pub fn (mut q StaticQueue[T]) evicted_count() u64 {
	if !q.valid || q.mtx == unsafe { nil } {
		return 0
	}
	q.mtx.lock()
	defer {
		q.mtx.unlock()
	}
	return q.evicted
}

// is_closed reports whether q has been closed (synchronized).
pub fn (mut q StaticQueue[T]) is_closed() bool {
	if !q.valid || q.mtx == unsafe { nil } {
		return false
	}
	q.mtx.lock()
	defer {
		q.mtx.unlock()
	}
	return q.closed
}

// is_valid reports whether q is initialized and not destroyed.
pub fn (q &StaticQueue[T]) is_valid() bool {
	return q.valid
}

// close marks q closed idempotently under the queue mutex (single linearization point).
pub fn (mut q StaticQueue[T]) close() ! {
	if !q.valid || q.mtx == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized queue')
	}
	q.mtx.lock()
	defer {
		q.mtx.unlock()
	}
	q.closed = true
}

// destroy releases queue ring and mutex idempotently (requires quiescence: join all threads first).
pub fn (mut q StaticQueue[T]) destroy() {
	if q.mtx != unsafe { nil } {
		q.mtx.destroy()
		unsafe { free(q.mtx) }
	}
	q.ring.destroy()
	q = StaticQueue[T]{}
}

// new_event_flag constructs a single-word atomic 63-bit EventFlag with explicit poll interval.
pub fn new_event_flag(cfg EventFlagConfig) !EventFlag {
	if (cfg.initial_bits & event_flag_closed_bit) != 0 || cfg.poll_interval_ns == 0
		|| cfg.poll_interval_ns > u64(max_i64) {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid event flag config')
	}
	state := &EventFlagState{
		word: cfg.initial_bits & event_flag_user_mask
	}
	return EventFlag{
		state:            state
		poll_interval_ns: cfg.poll_interval_ns
		valid:            true
	}
}

// set atomically ORs mask (bits 0..62) into f and returns the resulting user bitmask.
pub fn (mut f EventFlag) set(mask u64) !u64 {
	if !f.valid || f.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized event flag')
	}
	if mask == 0 || (mask & event_flag_closed_bit) != 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid event flag mask')
	}
	for {
		cur := stdatomic.load_u64(&f.state.word)
		if (cur & event_flag_closed_bit) != 0 {
			return errors.new_literal(err_closed, .closed, 'event flag is closed')
		}
		next := cur | mask
		if stdatomic.compare_and_swap_u64(&f.state.word, cur, next) {
			return next & event_flag_user_mask
		}
	}
	return 0
}

// clear atomically clears mask (bits 0..62) in f and returns the resulting user bitmask.
pub fn (mut f EventFlag) clear(mask u64) !u64 {
	if !f.valid || f.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized event flag')
	}
	if mask == 0 || (mask & event_flag_closed_bit) != 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid event flag mask')
	}
	for {
		cur := stdatomic.load_u64(&f.state.word)
		if (cur & event_flag_closed_bit) != 0 {
			return errors.new_literal(err_closed, .closed, 'event flag is closed')
		}
		next := cur & ~mask
		if stdatomic.compare_and_swap_u64(&f.state.word, cur, next) {
			return next & event_flag_user_mask
		}
	}
	return 0
}

// peek atomically loads the current 63-bit user bitmask (0 if invalid).
pub fn (f &EventFlag) peek() u64 {
	if !f.valid || f.state == unsafe { nil } {
		return 0
	}
	return stdatomic.load_u64(&f.state.word) & event_flag_user_mask
}

// try_wait atomically checks mask under mode and optionally clears matched bits in a single CAS.
pub fn (mut f EventFlag) try_wait(mask u64, mode WaitMode, clear_on_match bool) !(u64, bool) {
	if !f.valid || f.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized event flag')
	}
	if mask == 0 || (mask & event_flag_closed_bit) != 0 || mode == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid event flag wait arguments')
	}
	for {
		cur := stdatomic.load_u64(&f.state.word)
		if (cur & event_flag_closed_bit) != 0 {
			return errors.new_literal(err_closed, .closed, 'event flag is closed')
		}
		bits := cur & event_flag_user_mask
		matched := if mode == .any_bits {
			(bits & mask) != 0
		} else {
			(bits & mask) == mask
		}
		if !matched {
			return bits, false
		}
		if !clear_on_match {
			return bits, true
		}
		next := cur & ~mask
		if stdatomic.compare_and_swap_u64(&f.state.word, cur, next) {
			return bits, true
		}
	}
	return 0, false
}

// wait cooperatively waits in task context until mask matches, closed, or ctx cancels/expires.
// Fails immediately with err_isr_not_allowed if exec_ctx == .isr.
pub fn (mut f EventFlag) wait(ctx &bctx.Context, exec_ctx ExecutionContext, mask u64, mode WaitMode, clear_on_match bool) !u64 {
	if !f.valid || f.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized event flag')
	}
	if exec_ctx == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'execution context is unset')
	}
	if exec_ctx == .isr {
		return errors.new_literal(err_isr_not_allowed, .unsupported, 'blocking wait not allowed in ISR context')
	}
	if ctx == unsafe { nil } || !ctx.is_initialized() {
		return errors.new_literal(err_invalid_context, .invalid_input, 'invalid context')
	}
	if mask == 0 || (mask & event_flag_closed_bit) != 0 || mode == .unset {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid event flag wait arguments')
	}
	for {
		check_bctx(ctx)!
		bits, ok := f.try_wait(mask, mode, clear_on_match)!
		if ok {
			return bits
		}
		check_bctx(ctx)!
		sleep_poll_step(ctx, f.poll_interval_ns)
	}
	return 0
}

// close atomically sets event_flag_closed_bit in the single state word (idempotent).
pub fn (mut f EventFlag) close() ! {
	if !f.valid || f.state == unsafe { nil } {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized event flag')
	}
	for {
		cur := stdatomic.load_u64(&f.state.word)
		if (cur & event_flag_closed_bit) != 0 {
			return
		}
		if stdatomic.compare_and_swap_u64(&f.state.word, cur, cur | event_flag_closed_bit) {
			return
		}
	}
}

// is_closed reports whether event_flag_closed_bit is set in f's atomic state word.
pub fn (f &EventFlag) is_closed() bool {
	if !f.valid || f.state == unsafe { nil } {
		return false
	}
	return (stdatomic.load_u64(&f.state.word) & event_flag_closed_bit) != 0
}

// is_valid reports whether f is initialized and not destroyed.
pub fn (f &EventFlag) is_valid() bool {
	return f.valid && f.state != unsafe { nil }
}

// destroy releases atomic state idempotently (requires quiescence: join all waiters first).
pub fn (mut f EventFlag) destroy() {
	if f.state != unsafe { nil } {
		unsafe { free(f.state) }
	}
	f = EventFlag{}
}

// new_task_table constructs a bounded generational TaskTable.
pub fn new_task_table(cfg TaskTableConfig) !TaskTable {
	if cfg.max_tasks <= 0 || cfg.min_priority > cfg.max_priority || cfg.min_stack_bytes == 0
		|| cfg.max_generation == 0 {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid task table config')
	}
	tasks := slots.new_slot_map[TaskRecord](slots.SlotMapConfig{
		capacity:       cfg.max_tasks
		max_generation: cfg.max_generation
		wrap_policy:    .retire_slot
		zero_on_remove: true
	}) or {
		errors.destroy_error(err)
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid slot map config')
	}
	return TaskTable{
		cfg:     cfg
		tasks:   tasks
		next_id: 1
		valid:   true
	}
}

// register validates spec and registers a new task in .ready state, returning its TaskRef.
pub fn (mut t TaskTable) register(spec TaskSpec) !TaskRef {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized task table')
	}
	if spec.name == '' || spec.priority < t.cfg.min_priority || spec.priority > t.cfg.max_priority
		|| spec.stack_bytes < t.cfg.min_stack_bytes {
		return errors.new_literal(err_invalid_config, .invalid_input, 'invalid task spec')
	}
	if t.next_id == max_u32 {
		return errors.new_literal(err_overflow, .invalid_input, 'task id overflow')
	}
	mut name_copy := spec.name.clone()
	rec := TaskRecord{
		id:          t.next_id
		name:        name_copy
		priority:    spec.priority
		stack_bytes: spec.stack_bytes
		state:       .ready
	}
	h := t.tasks.insert(rec) or {
		unsafe { name_copy.free() }
		code := errors.code_of(err)
		errors.destroy_error(err)
		if code == slots.err_exhausted {
			return errors.new_literal(err_limit_exceeded, .limit_exceeded, 'task table capacity exceeded')
		}
		return errors.new_literal(err_invalid_config, .invalid_input, 'failed to insert task')
	}
	assigned_id := t.next_id
	t.next_id++
	return TaskRef{
		handle:   h
		id:       assigned_id
		prio:     spec.priority
		stack_sz: spec.stack_bytes
	}
}

fn (t &TaskTable) lookup_task(ref TaskRef) !TaskRecord {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized task table')
	}
	if !ref.is_valid() {
		return errors.new_literal(err_stale_handle, .conflict, 'invalid task ref')
	}
	rec := t.tasks.get_checked(ref.handle) or {
		errors.destroy_error(err)
		return errors.new_literal(err_stale_handle, .conflict, 'stale or foreign task ref')
	}
	if rec.id != ref.id {
		return errors.new_literal(err_stale_handle, .conflict, 'task ref id mismatch')
	}
	return rec
}

// state returns the current TaskState of live handle ref.
pub fn (t &TaskTable) state(ref TaskRef) !TaskState {
	rec := t.lookup_task(ref)!
	return rec.state
}

// transition validates and updates the TaskState of live handle ref.
pub fn (mut t TaskTable) transition(ref TaskRef, next TaskState) ! {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized task table')
	}
	if next == .unset {
		return errors.new_literal(err_invalid_state, .conflict, 'cannot transition to unset state')
	}
	mut rec := t.lookup_task(ref)!
	if rec.state == .terminated {
		return errors.new_literal(err_invalid_state, .conflict, 'cannot transition out of terminated state')
	}
	rec.state = next
	t.tasks.replace(ref.handle, rec) or {
		errors.destroy_error(err)
		return errors.new_literal(err_stale_handle, .conflict, 'stale task ref')
	}
}

// terminate removes ref from the table, freeing its owned name and permanently invalidating ref.
pub fn (mut t TaskTable) terminate(ref TaskRef) ! {
	if !t.valid {
		return errors.new_literal(err_uninitialized, .invalid_input, 'uninitialized task table')
	}
	_ = t.lookup_task(ref)!
	mut removed := t.tasks.remove(ref.handle) or {
		errors.destroy_error(err)
		return errors.new_literal(err_stale_handle, .conflict, 'stale task ref')
	}
	unsafe { removed.name.free() }
}

// active_count returns the number of live registered tasks.
pub fn (t &TaskTable) active_count() int {
	return if t.valid { t.tasks.len() } else { 0 }
}

// cap returns the maximum task capacity of t.
pub fn (t &TaskTable) cap() int {
	return if t.valid { t.tasks.cap() } else { 0 }
}

// is_valid reports whether t is initialized and not destroyed.
pub fn (t &TaskTable) is_valid() bool {
	return t.valid
}

// destroy releases all task names and slot storage idempotently under -gc none.
pub fn (mut t TaskTable) destroy() {
	if t.valid {
		mut it := t.tasks.iter()
		for entry in it {
			mut name := entry.value.name
			unsafe { name.free() }
		}
	}
	t.tasks.destroy()
	t = TaskTable{}
}
